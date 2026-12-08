#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
BACKUP_HELPER="${SCRIPT_DIR}/../setup/_backup.sh"

readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0

print_result() {
	local test_name="$1"
	local passed="$2"
	local message="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))

	if [[ "$passed" -eq 0 ]]; then
		printf '%bPASS%b %s\n' "$TEST_GREEN" "$TEST_RESET" "$test_name"
		return 0
	fi

	printf '%bFAIL%b %s\n' "$TEST_RED" "$TEST_RESET" "$test_name"
	if [[ -n "$message" ]]; then
		printf '       %s\n' "$message"
	fi
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

print_info() { return 0; }
print_warning() { return 0; }
print_error() { return 0; }

BACKUP_KEEP_COUNT=10

# shellcheck disable=SC1090
source "$BACKUP_HELPER"

backup_file_exists() {
	local backup_root="$1"
	local backup_match
	for backup_match in "$backup_root"/*/source-tree/nested/file.txt; do
		if [[ -f "$backup_match" ]]; then
			return 0
		fi
	done
	return 1
}

test_directory_backup_uses_basename_target() {
	local test_home
	test_home="$(mktemp -d)"
	local source_dir="${test_home}/source-tree"
	mkdir -p "${source_dir}/nested"
	printf 'ok\n' >"${source_dir}/nested/file.txt"

	HOME="$test_home" create_backup_with_rotation "$source_dir" "agents"

	if backup_file_exists "${test_home}/.aidevops/agents-backups"; then
		print_result "directory backup preserves source basename" 0
	else
		print_result "directory backup preserves source basename" 1 "backup file missing"
	fi

	rm -rf "$test_home"
	return 0
}

test_directory_backup_tolerates_rsync_vanished_entries() {
	local test_home
	test_home="$(mktemp -d)"
	local source_dir="${test_home}/source-tree"
	local real_rsync
	mkdir -p "${source_dir}/nested"
	printf 'ok\n' >"${source_dir}/nested/file.txt"

	real_rsync="$(command -v rsync || true)"
	if [[ -z "$real_rsync" ]]; then
		print_result "directory backup tolerates rsync vanished entries" 1 "rsync unavailable"
		rm -rf "$test_home"
		return 0
	fi

	rsync() {
		"$real_rsync" "$@"
		return 24
	}

	local status=0
	if ! HOME="$test_home" create_backup_with_rotation "$source_dir" "agents"; then
		status=$?
	fi

	unset -f rsync

	if [[ "$status" -ne 0 ]]; then
		print_result "directory backup tolerates rsync vanished entries" 1 "status=${status}"
	elif backup_file_exists "${test_home}/.aidevops/agents-backups"; then
		print_result "directory backup tolerates rsync vanished entries" 0
	else
		print_result "directory backup tolerates rsync vanished entries" 1 "backup file missing"
	fi

	rm -rf "$test_home"
	return 0
}

make_snapshot_fixture() {
	local backup_root="$1"
	local snapshot_name="$2"
	mkdir -p "${backup_root}/${snapshot_name}"
	printf '%s\n' "$snapshot_name" >"${backup_root}/${snapshot_name}/data"
	return 0
}

test_retention_plan_combines_limits_and_preserves_newest() {
	local test_home=""
	local backup_root=""
	local plan=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/agents-backups"
	make_snapshot_fixture "$backup_root" "20260101_000001"
	make_snapshot_fixture "$backup_root" "20260102_000001"
	make_snapshot_fixture "$backup_root" "20260103_000001"
	make_snapshot_fixture "$backup_root" "20260104_000001"

	BACKUP_KEEP_COUNT=2
	BACKUP_MAX_AGE_DAYS=99999
	BACKUP_MAX_BYTES=4294967296
	plan=$(_backup_retention_plan "$backup_root")
	if [[ "$(printf '%s\n' "$plan" | wc -l | tr -d ' ')" == "2" ]] &&
		[[ "$plan" == *"20260101_000001"* ]] &&
		[[ "$plan" == *"20260102_000001"* ]] &&
		[[ "$plan" != *"20260104_000001"* ]]; then
		print_result "retention plan applies count limit and protects newest" 0
	else
		print_result "retention plan applies count limit and protects newest" 1 "$plan"
	fi

	BACKUP_KEEP_COUNT=10
	BACKUP_MAX_BYTES=1
	plan=$(_backup_retention_plan "$backup_root")
	if [[ "$plan" == *"bytes"* ]] && [[ "$plan" != *"20260104_000001"* ]]; then
		print_result "retention plan applies byte limit and protects newest" 0
	else
		print_result "retention plan applies byte limit and protects newest" 1 "$plan"
	fi

	rm -rf "$test_home"
	return 0
}

test_retention_fails_closed_and_stages_before_delete() {
	local test_home=""
	local backup_root=""
	local plan_file=""
	local forged_plan=""
	local newest_size=""
	local staged_match=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/agents-backups"
	make_snapshot_fixture "$backup_root" "20260101_000001"
	make_snapshot_fixture "$backup_root" "20260102_000001"
	BACKUP_KEEP_COUNT=1
	BACKUP_MAX_AGE_DAYS=99999
	BACKUP_MAX_BYTES=4294967296
	plan_file="${test_home}/plan.tsv"
	_backup_retention_plan "$backup_root" >"$plan_file"

	if _backup_retention_apply "$backup_root" "$plan_file" "wrong-token"; then
		print_result "retention apply rejects missing confirmation" 1 "unexpected success"
	elif [[ -d "${backup_root}/20260101_000001" ]]; then
		print_result "retention apply rejects missing confirmation" 0
	else
		print_result "retention apply rejects missing confirmation" 1 "candidate changed"
	fi
	forged_plan="${test_home}/forged-plan.tsv"
	newest_size=$(_backup_snapshot_size_bytes "${backup_root}/20260102_000001")
	printf '%s\t%s\t%s\n' "${backup_root}/20260102_000001" "$newest_size" "count" >"$forged_plan"
	if _backup_retention_apply "$backup_root" "$forged_plan" "$BACKUP_RETENTION_CONFIRMATION"; then
		print_result "apply-time classification protects newest backup" 1 "forged plan succeeded"
	elif [[ -d "${backup_root}/20260102_000001" ]]; then
		print_result "apply-time classification protects newest backup" 0
	else
		print_result "apply-time classification protects newest backup" 1 "newest backup changed"
	fi

	if AIDEVOPS_RETENTION_TEST_INTERRUPT_AFTER_STAGE=1 \
		_backup_retention_apply "$backup_root" "$plan_file" "$BACKUP_RETENTION_CONFIRMATION"; then
		print_result "interrupted retention leaves recoverable trash" 1 "unexpected success"
	else
		for staged_match in "${backup_root}/.retention-trash"/20260101_000001-*; do
			if [[ -d "$staged_match" && -d "${backup_root}/20260102_000001" ]]; then
				print_result "interrupted retention leaves recoverable trash" 0
				rm -rf "$test_home"
				return 0
			fi
		done
		print_result "interrupted retention leaves recoverable trash" 1 "staged candidate missing"
	fi

	rm -rf "$test_home"
	return 0
}

test_retention_unknown_snapshot_fails_closed() {
	local test_home=""
	local backup_root=""
	local plan=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/agents-backups"
	make_snapshot_fixture "$backup_root" "20260101_000001"
	make_snapshot_fixture "$backup_root" "20260102_000001"
	ln -s "${backup_root}/20260101_000001" "${backup_root}/20260103_000001"
	BACKUP_KEEP_COUNT=1
	if plan=$(_backup_retention_plan "$backup_root"); then
		print_result "unknown backup entry fails closed" 1 "classification unexpectedly succeeded: $plan"
	elif [[ -z "$plan" ]]; then
		print_result "unknown backup entry fails closed" 0
	else
		print_result "unknown backup entry fails closed" 1 "$plan"
	fi
	rm -rf "$test_home"
	return 0
}

test_unchanged_source_skips_new_snapshot() {
	local test_home
	test_home="$(mktemp -d)"
	local source_dir="${test_home}/source-tree"
	local count=0
	mkdir -p "$source_dir"
	printf 'ok\n' >"${source_dir}/file.txt"

	HOME="$test_home" create_backup_with_rotation "$source_dir" "agents" >/dev/null
	sleep 1
	HOME="$test_home" create_backup_with_rotation "$source_dir" "agents" >/dev/null
	count=$(find "${test_home}/.aidevops/agents-backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
	print_result "unchanged source skips new snapshot" "$([[ "$count" -eq 1 ]] && echo 0 || echo 1)" "snapshots=$count"

	sleep 1
	printf 'changed\n' >"${source_dir}/file.txt"
	HOME="$test_home" create_backup_with_rotation "$source_dir" "agents" >/dev/null
	count=$(find "${test_home}/.aidevops/agents-backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
	print_result "changed source creates new snapshot" "$([[ "$count" -eq 2 ]] && echo 0 || echo 1)" "snapshots=$count"

	rm -rf "$test_home"
	return 0
}

test_unchanged_single_file_skips_new_snapshot() {
	local test_home
	test_home="$(mktemp -d)"
	local source_file="${test_home}/opencode.json"
	local count=0
	printf '{"mcp":{"context7":{"enabled":false}}}\n' >"$source_file"

	# Stub tmutil so the test stays deterministic and avoids macOS cold-start latency.
	tmutil() {
		case "${1:-}" in
		isexcluded) printf '[Excluded]\t%s\n' "${2:-}" ;;
		*) return 0 ;;
		esac
		return 0
	}

	HOME="$test_home" create_backup_with_rotation "$source_file" "opencode" >/dev/null
	sleep 1
	HOME="$test_home" create_backup_with_rotation "$source_file" "opencode" >/dev/null
	count=$(find "${test_home}/.aidevops/opencode-backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
	print_result "unchanged single file skips new snapshot" "$([[ "$count" -eq 1 ]] && echo 0 || echo 1)" "snapshots=$count"

	sleep 1
	printf '{"mcp":{"context7":{"enabled":true}}}\n' >"$source_file"
	HOME="$test_home" create_backup_with_rotation "$source_file" "opencode" >/dev/null
	count=$(find "${test_home}/.aidevops/opencode-backups" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')
	print_result "changed single file creates new snapshot" "$([[ "$count" -eq 2 ]] && echo 0 || echo 1)" "snapshots=$count"

	unset -f tmutil
	rm -rf "$test_home"
	return 0
}

test_backup_exclusion_checks_isexcluded_before_addexclusion() {
	local test_home
	test_home="$(mktemp -d)"
	local source_file="${test_home}/opencode.json"
	local add_log="${test_home}/tmutil-add.log"
	local excluded_flag="${test_home}/is-excluded"
	local add_count=0
	printf '{"ok":1}\n' >"$source_file"

	tmutil() {
		case "${1:-}" in
		isexcluded)
			if [[ -f "$excluded_flag" ]]; then
				printf '[Excluded]\t%s\n' "${2:-}"
			else
				printf '[Included]\t%s\n' "${2:-}"
			fi
			;;
		addexclusion)
			printf '%s\n' "${2:-}" >>"$add_log"
			: >"$excluded_flag"
			;;
		esac
		return 0
	}

	HOME="$test_home" create_backup_with_rotation "$source_file" "opencode" >/dev/null
	sleep 1
	printf '{"ok":2}\n' >"$source_file"
	HOME="$test_home" create_backup_with_rotation "$source_file" "opencode" >/dev/null

	add_count=$(wc -l <"$add_log" | tr -d ' ')
	if [[ "$add_count" -eq 1 ]] && grep -Fxq "${test_home}/.aidevops/opencode-backups" "$add_log"; then
		print_result "tmutil addexclusion runs once on backup_base and skips excluded snapshots" 0
	else
		print_result "tmutil addexclusion runs once on backup_base and skips excluded snapshots" 1 "calls=${add_count}"
	fi

	unset -f tmutil
	rm -rf "$test_home"
	return 0
}

test_retention_prunes_legacy_json_and_directory_snapshots() {
	local test_home=""
	local backup_root=""
	local plan_file=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/opencode-backups"
	mkdir -p "$backup_root"
	printf '{"legacy":true}\n' >"${backup_root}/20260101_000001.json"
	make_snapshot_fixture "$backup_root" "20260102_000001"
	make_snapshot_fixture "$backup_root" "20260103_000001"

	BACKUP_KEEP_COUNT=1
	BACKUP_MAX_AGE_DAYS=99999
	BACKUP_MAX_BYTES=4294967296
	plan_file="${test_home}/legacy-plan.tsv"
	if _backup_retention_plan "$backup_root" >"$plan_file" &&
		_backup_retention_apply "$backup_root" "$plan_file" "$BACKUP_RETENTION_CONFIRMATION" &&
		[[ ! -e "${backup_root}/20260101_000001.json" ]] &&
		[[ ! -e "${backup_root}/20260102_000001" ]] &&
		[[ -d "${backup_root}/20260103_000001" ]]; then
		print_result "legacy YYYYMMDD_HHMMSS.json and old dirs prune while protecting newest" 0
	else
		print_result "legacy YYYYMMDD_HHMMSS.json and old dirs prune while protecting newest" 1 "$(cat "$plan_file" 2>/dev/null || true)"
	fi

	rm -rf "$test_home"
	return 0
}

test_retention_ignores_macos_metadata_under_dotglob() {
	local test_home=""
	local backup_root=""
	local plan=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/opencode-backups"
	make_snapshot_fixture "$backup_root" "20260101_000001"
	make_snapshot_fixture "$backup_root" "20260102_000001"
	: >"${backup_root}/.DS_Store"
	: >"${backup_root}/.metadata_never_index"

	BACKUP_KEEP_COUNT=1
	BACKUP_MAX_AGE_DAYS=99999
	BACKUP_MAX_BYTES=4294967296
	if plan=$(shopt -s dotglob && _backup_retention_plan "$backup_root") &&
		[[ "$plan" == *"20260101_000001"* ]] &&
		[[ "$plan" != *"20260102_000001"* ]]; then
		print_result "metadata dotfiles (.DS_Store/.metadata_never_index) do not block retention under dotglob" 0
	else
		print_result "metadata dotfiles (.DS_Store/.metadata_never_index) do not block retention under dotglob" 1 "$plan"
	fi

	rm -rf "$test_home"
	return 0
}

test_retention_symlink_json_and_unknown_log_offending_entry() {
	local test_home=""
	local backup_root=""
	local err_file=""
	local err_out=""
	test_home="$(mktemp -d)"
	backup_root="${test_home}/.aidevops/opencode-backups"
	err_file="${test_home}/err.log"
	make_snapshot_fixture "$backup_root" "20260101_000001"
	printf '{}\n' >"${test_home}/target.json"
	ln -s "${test_home}/target.json" "${backup_root}/20260102_000001.json"

	BACKUP_KEEP_COUNT=1
	if _backup_retention_plan "$backup_root" >/dev/null 2>"$err_file"; then
		print_result "symlinked legacy .json fails closed with offending name" 1 "unexpected success"
	else
		err_out=$(cat "$err_file")
		if [[ "$err_out" == *"symlink entry: 20260102_000001.json"* ]]; then
			print_result "symlinked legacy .json fails closed with offending name" 0
		else
			print_result "symlinked legacy .json fails closed with offending name" 1 "$err_out"
		fi
	fi

	rm -f "${backup_root}/20260102_000001.json"
	printf 'note\n' >"${backup_root}/stray-notes.txt"
	if _backup_retention_plan "$backup_root" >/dev/null 2>"$err_file"; then
		print_result "unknown file fails closed with offending name" 1 "unexpected success"
	else
		err_out=$(cat "$err_file")
		if [[ "$err_out" == *"unrecognized entry: stray-notes.txt"* ]]; then
			print_result "unknown file fails closed with offending name" 0
		else
			print_result "unknown file fails closed with offending name" 1 "$err_out"
		fi
	fi

	rm -rf "$test_home"
	return 0
}

main() {
	test_unchanged_source_skips_new_snapshot
	test_unchanged_single_file_skips_new_snapshot
	test_backup_exclusion_checks_isexcluded_before_addexclusion
	test_directory_backup_uses_basename_target
	test_directory_backup_tolerates_rsync_vanished_entries
	test_retention_plan_combines_limits_and_preserves_newest
	test_retention_fails_closed_and_stages_before_delete
	test_retention_unknown_snapshot_fails_closed
	test_retention_prunes_legacy_json_and_directory_snapshots
	test_retention_ignores_macos_metadata_under_dotglob
	test_retention_symlink_json_and_unknown_log_offending_entry

	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	if [[ "$TESTS_FAILED" -ne 0 ]]; then
		exit 1
	fi

	return 0
}

main "$@"
