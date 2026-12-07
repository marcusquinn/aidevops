#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# Durable, external lifecycle receipts for owner-safe full-loop cleanup.
# The receipt survives removal of the linked worktree and lets a later guarded
# cleanup process assume the lease and record the terminal CLEANED transition.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_FULL_LOOP_CLEANUP_RECEIPT_LOADED:-}" ]] && return 0
_FULL_LOOP_CLEANUP_RECEIPT_LOADED=1

_FULL_LOOP_RECEIPT_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
	# shellcheck source=./portable-stat.sh
	source "${_FULL_LOOP_RECEIPT_SCRIPT_DIR}/portable-stat.sh" || return 1
fi
unset _FULL_LOOP_RECEIPT_SCRIPT_DIR

_FULL_LOOP_CLEANUP_DEFERRED="CLEANUP_DEFERRED"
_FULL_LOOP_CLEANUP_LEASED="CLEANUP_LEASED"
_FULL_LOOP_CLEANUP_CLEANED="CLEANED"
_FULL_LOOP_EXECUTOR_COMPLETE="COMPLETE"
_FULL_LOOP_EXECUTOR_FINALIZATION_PENDING="FINALIZATION_PENDING"
_FULL_LOOP_CLEANUP_LEASE_PENDING="pending"
_FULL_LOOP_OWNER_SESSION_FALLBACK="full-loop-lifecycle"
_FULL_LOOP_RECEIPT_RELEASE_AUTHORIZED="authorized"
_FULL_LOOP_RECEIPT_RELEASE_PENDING="$_FULL_LOOP_CLEANUP_LEASE_PENDING"
_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED="published"
_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED="not-requested"
_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED="superseded"
_FULL_LOOP_RECEIPT_PATH_RECREATED="SUPERSEDED_BY_PATH_RECREATION"
_FULL_LOOP_RECEIPT_JSON_NUMBER_TYPE="number"
_FULL_LOOP_RECEIPT_JSON_STRING_TYPE="string"
_FULL_LOOP_RECEIPT_SHA40_REGEX='^[0-9a-f]{40}$'
_FULL_LOOP_RECEIPT_TIMESTAMP_REGEX='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'
_FULL_LOOP_RECEIPT_VERSION_TAG_REGEX='^v[0-9]+\.[0-9]+\.[0-9]+$'
_FULL_LOOP_RECREATED_RECEIPT_TRANSACTION_SCHEMA="aidevops.full-loop.recreated-receipts.transaction/v1"
_FULL_LOOP_RECEIPT_LOCK=""
_FULL_LOOP_CLEANUP_OWNER_PID=""
_FULL_LOOP_RECEIPT_JQ_CHUNK_SIZE=4000

_full_loop_validate_superseded_evidence() {
	local evidence_path="$1"
	local repo="$2"
	local pr_number="$3"
	local evidence_kind=""
	case "$evidence_path" in
	*.aggregate.json) evidence_kind="aggregate" ;;
	*.successor.json) evidence_kind="successor" ;;
	*) return 1 ;;
	esac
	jq -e --arg repo "$repo" --arg status "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" \
		--arg evidence_kind "$evidence_kind" --arg sha_regex "$_FULL_LOOP_RECEIPT_SHA40_REGEX" \
		--arg tag_regex "$_FULL_LOOP_RECEIPT_VERSION_TAG_REGEX" \
		--arg timestamp_regex "$_FULL_LOOP_RECEIPT_TIMESTAMP_REGEX" \
		--arg number_type "$_FULL_LOOP_RECEIPT_JSON_NUMBER_TYPE" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" --argjson pr "$pr_number" '
		. as $e
		| $e.repository == $repo and $e.pr_number == $pr and $e.status == $status
		and ($e.recorded_at | type == $string_type and test($timestamp_regex))
		and if $evidence_kind == "aggregate" then
			$e.schema_version == 1
			and ($e.source_merge | type == $string_type and test($sha_regex))
			and ($e.aggregate_pr | type == $number_type and . > 0 and floor == .)
			and ($e.aggregate_merge | type == $string_type and test($sha_regex))
			and ($e.release_tag | type == $string_type and test($tag_regex))
			and ($e.release_commit | type == $string_type and test($sha_regex))
		else $e.source_pr == $pr
			and ($e.source_merge | type == $string_type and test($sha_regex))
			and ($e.source_release_tag | type == $string_type and test($tag_regex))
			and ($e.source_release_commit | type == $string_type and test($sha_regex))
			and ($e.successor_pr | type == $number_type and . > 0 and floor == . and . != $pr)
			and ($e.successor_merge | type == $string_type and test($sha_regex))
			and ($e.release_tag | type == $string_type and test($tag_regex))
			and $e.release_tag != $e.source_release_tag
			and ($e.release_commit | type == $string_type and test($sha_regex))
			and $e.release_commit != $e.source_release_commit
			and ($e.release_workflow_run | type == $number_type and . > 0 and floor == .)
			and if $e.schema_version == 1 and $e.evidence_type == "post-publication-supersession" then
				($e.source_workflow_run | type == $number_type and . > 0 and floor == .)
				and $e.release_workflow_run != $e.source_workflow_run
			else $e.schema_version == 2 and $e.evidence_type == "protected-predecessor-supersession"
				and ($e.source_release_tag_object | type == $string_type and test($sha_regex))
				and ($e.source_protected_pr | type == $number_type and . > 0 and floor == .)
				and ($e.source_protected_pr_head | type == $string_type and test($sha_regex))
				and ($e.source_protected_pr_merged_at | type == $string_type and test($timestamp_regex))
			end
		end
	' "$evidence_path" >/dev/null 2>&1
	return $?
}

_full_loop_superseded_migration_evidence_path() {
	local release_path="$1"
	local repo="$2"
	local pr_number="$3"
	local aggregate_path="${release_path%.status}.aggregate.json"
	local successor_path="${release_path%.status}.successor.json"
	local evidence_path=""
	if [[ -f "$aggregate_path" ]]; then
		_full_loop_validate_superseded_evidence "$aggregate_path" "$repo" "$pr_number" || return 1
		evidence_path="$aggregate_path"
	fi
	if [[ -f "$successor_path" ]]; then
		[[ -z "$evidence_path" ]] || return 1
		_full_loop_validate_superseded_evidence "$successor_path" "$repo" "$pr_number" || return 1
		evidence_path="$successor_path"
	fi
	[[ -n "$evidence_path" ]] || return 1
	printf '%s\n' "$evidence_path"
	return 0
}

_full_loop_prepare_migrated_superseded_evidence() {
	local source_evidence="$1"
	local destination_evidence="$2"
	local old_repo="$3"
	local new_repo="$4"
	local now="$5"
	jq --arg repo "$new_repo" --arg old_repo "$old_repo" --arg now "$now" '
		.repository = $repo
		| .migration = {from_repository:$old_repo,to_repository:$repo,migrated_at:$now}
	' "$source_evidence" >"${destination_evidence}.tmp.$$"
	return $?
}

_full_loop_migrated_cleanup_receipt_matches_source() {
	local source_receipt="$1"
	local destination_receipt="$2"
	local old_repo="$3"
	local new_repo="$4"
	local pr_number="$5"
	[[ -f "$source_receipt" && ! -L "$source_receipt" ]] || return 1
	[[ -f "$destination_receipt" && ! -L "$destination_receipt" ]] || return 1
	jq -e --slurpfile destination "$destination_receipt" \
		--arg old_repo "$old_repo" --arg new_repo "$new_repo" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
		--arg timestamp_regex "$_FULL_LOOP_RECEIPT_TIMESTAMP_REGEX" --argjson pr "$pr_number" '
		.repository == $old_repo and .pr_number == $pr
		and ($destination | length) == 1
		and $destination[0].repository == $new_repo and $destination[0].pr_number == $pr
		and $destination[0].migration.from_repository == $old_repo
		and $destination[0].migration.to_repository == $new_repo
		and ($destination[0].migration.migrated_at | type == $string_type and test($timestamp_regex))
		and (del(.repository,.updated_at,.migration)
			== ($destination[0] | del(.repository,.updated_at,.migration)))
	' "$source_receipt" >/dev/null 2>&1
	return $?
}

_full_loop_migrated_evidence_matches_source() {
	local source_evidence="$1"
	local destination_evidence="$2"
	local old_repo="$3"
	local new_repo="$4"
	local pr_number="$5"
	_full_loop_validate_superseded_evidence "$source_evidence" "$old_repo" "$pr_number" || return 1
	_full_loop_validate_superseded_evidence "$destination_evidence" "$new_repo" "$pr_number" || return 1
	jq -e --slurpfile destination "$destination_evidence" \
		--arg old_repo "$old_repo" --arg new_repo "$new_repo" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
		--arg timestamp_regex "$_FULL_LOOP_RECEIPT_TIMESTAMP_REGEX" '
		($destination | length) == 1
		and $destination[0].migration.from_repository == $old_repo
		and $destination[0].migration.to_repository == $new_repo
		and ($destination[0].migration.migrated_at | type == $string_type and test($timestamp_regex))
		and (del(.repository,.migration) == ($destination[0] | del(.repository,.migration)))
	' "$source_evidence" >/dev/null 2>&1
	return $?
}

_full_loop_migrated_destination_matches() {
	local destination_receipt="$1"
	local destination_release="$2"
	local new_repo="$3"
	local old_repo="$4"
	local pr_number="$5"
	local release_status="$6"
	local destination_status=""
	local destination_evidence=""
	local aggregate_path="${destination_release%.status}.aggregate.json"
	local successor_path="${destination_release%.status}.successor.json"
	[[ -f "$destination_receipt" && ! -L "$destination_receipt" ]] || return 1
	[[ -f "$destination_release" && ! -L "$destination_release" ]] || return 1
	IFS= read -r destination_status <"$destination_release" || return 1
	jq -e --arg repo "$new_repo" --arg old_repo "$old_repo" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
		--arg timestamp_regex "$_FULL_LOOP_RECEIPT_TIMESTAMP_REGEX" --argjson pr "$pr_number" '
		.repository == $repo and .pr_number == $pr
		and .migration.from_repository == $old_repo and .migration.to_repository == $repo
		and (.migration.migrated_at | type == $string_type and test($timestamp_regex))
	' "$destination_receipt" >/dev/null 2>&1 || return 1
	[[ "$destination_status" == "$release_status" ]] || return 1
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		destination_evidence=$(_full_loop_superseded_migration_evidence_path \
			"$destination_release" "$new_repo" "$pr_number") || return 1
		[[ -f "$destination_evidence" && ! -L "$destination_evidence" ]] || return 1
	elif [[ -e "$aggregate_path" || -L "$aggregate_path" || -e "$successor_path" || -L "$successor_path" ]]; then
		return 1
	fi
	return 0
}

_full_loop_migration_source_matches() {
	local source_receipt="$1"
	local source_release="$2"
	local old_repo="$3"
	local pr_number="$4"
	local release_status="$5"
	local source_status=""
	local source_evidence=""
	local aggregate_path="${source_release%.status}.aggregate.json"
	local successor_path="${source_release%.status}.successor.json"
	[[ -f "$source_receipt" && ! -L "$source_receipt" ]] || return 1
	[[ -f "$source_release" && ! -L "$source_release" ]] || return 1
	jq -e --arg repo "$old_repo" --argjson pr "$pr_number" \
		'.repository == $repo and .pr_number == $pr' "$source_receipt" >/dev/null 2>&1 || return 1
	IFS= read -r source_status <"$source_release" || return 1
	[[ "$source_status" == "$release_status" ]] || return 1
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		source_evidence=$(_full_loop_superseded_migration_evidence_path \
			"$source_release" "$old_repo" "$pr_number") || return 1
		[[ -f "$source_evidence" && ! -L "$source_evidence" ]] || return 1
	elif [[ -e "$aggregate_path" || -L "$aggregate_path" || -e "$successor_path" || -L "$successor_path" ]]; then
		return 1
	fi
	return 0
}

_full_loop_cleanup_receipt_dir() {
	printf '%s\n' "${AIDEVOPS_FULL_LOOP_CLEANUP_DIR:-${HOME}/.aidevops/state/full-loop-cleanup}"
	return 0
}

_full_loop_cleanup_receipt_path() {
	local repo="$1"
	local pr_number="$2"
	local receipt_dir=""
	local safe_repo="${repo//\//_}"
	local receipt_path="" archived_path="" match=""

	[[ -n "$repo" && "$pr_number" =~ ^[0-9]+$ ]] || return 1
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 1
	receipt_path="$receipt_dir/$safe_repo-$pr_number.json"
	if [[ -e "$receipt_path" || -L "$receipt_path" ]]; then
		printf '%s\n' "$receipt_path"
		return 0
	fi
	# Identity consumers still need historical evidence. Never scan archives on
	# the hot path when the canonical receipt exists; ambiguous history fails closed.
	[[ ! -L "$receipt_dir/archive" ]] || return 1
	for match in "$receipt_dir"/archive/*/"$safe_repo-$pr_number.json"; do
		[[ -e "$match" || -L "$match" ]] || continue
		[[ -z "$archived_path" && ! -L "$match" && ! -L "${match%/*}" ]] || return 1
		archived_path="$match"
	done
	printf '%s\n' "${archived_path:-$receipt_path}"
	return 0
}

_full_loop_process_identity() {
	local owner_pid="$1"
	local identity=""

	[[ "$owner_pid" =~ ^[0-9]+$ ]] || return 1
	identity=$(ps -p "$owner_pid" -o lstart= 2>/dev/null || true)
	[[ -n "$identity" ]] || return 1
	printf '%s\n' "$identity"
	return 0
}

_full_loop_recreated_receipt_transaction_path_is_safe() {
	local receipt_dir="$1"
	local transaction_dir="$2"

	[[ -n "$receipt_dir" && -n "$transaction_dir" ]] || return 1
	case "$transaction_dir" in
	"${receipt_dir}"/.recreated-receipts.*) ;;
	*) return 1 ;;
	esac
	[[ -d "$transaction_dir" && ! -L "$transaction_dir" ]] || return 1
	return 0
}

_full_loop_remove_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local transaction_dir="$2"

	_full_loop_recreated_receipt_transaction_path_is_safe "$receipt_dir" "$transaction_dir" || return 1
	rm -rf "$transaction_dir" || return 1
	[[ ! -e "$transaction_dir" && ! -L "$transaction_dir" ]] || return 1
	return 0
}

_full_loop_recreated_receipt_transaction_state() {
	local transaction_dir="$1"
	local marker=""
	local marker_path=""
	local selected_state="none"
	local state_count=0

	[[ -d "$transaction_dir" && ! -L "$transaction_dir" ]] || return 1
	for marker in prepared committed rolled-back; do
		marker_path="${transaction_dir}/state.${marker}"
		[[ ! -L "$marker_path" ]] || return 1
		if [[ -f "$marker_path" ]]; then
			selected_state="$marker"
			state_count=$((state_count + 1))
		elif [[ -e "$marker_path" ]]; then
			return 1
		fi
	done
	[[ "$state_count" -le 1 ]] || return 1
	printf '%s\n' "$selected_state"
	return 0
}

_full_loop_recreated_receipt_transaction_schema_matches() {
	local transaction_dir="$1"
	local schema_path="${transaction_dir}/schema"
	local schema=""

	[[ -f "$schema_path" && ! -L "$schema_path" ]] || return 1
	IFS= read -r schema <"$schema_path" || return 1
	[[ "$schema" == "$_FULL_LOOP_RECREATED_RECEIPT_TRANSACTION_SCHEMA" ]] || return 1
	return 0
}

_full_loop_receipt_file_is_json_object() {
	local receipt_path="$1"

	jq -e 'type == "object"' "$receipt_path" >/dev/null 2>&1
	return $?
}

_full_loop_validate_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local transaction_dir="$2"
	local backup_dir="${transaction_dir}/backup"
	local staged_dir="${transaction_dir}/staged"
	local publish_dir="${transaction_dir}/publish"
	local restore_dir="${transaction_dir}/restore"
	local required_dir=""
	local backup_path=""
	local staged_path=""
	local destination_path=""
	local receipt_name=""
	local receipt_count=0

	_full_loop_recreated_receipt_transaction_path_is_safe "$receipt_dir" "$transaction_dir" || return 1
	_full_loop_recreated_receipt_transaction_schema_matches "$transaction_dir" || return 1
	for required_dir in "$backup_dir" "$staged_dir" "$publish_dir" "$restore_dir"; do
		[[ -d "$required_dir" && ! -L "$required_dir" ]] || return 1
	done
	for backup_path in "$backup_dir"/*.json; do
		[[ -e "$backup_path" || -L "$backup_path" ]] || continue
		[[ -f "$backup_path" && ! -L "$backup_path" ]] || return 1
		receipt_name="${backup_path##*/}"
		staged_path="${staged_dir}/${receipt_name}"
		destination_path="${receipt_dir}/${receipt_name}"
		[[ -f "$staged_path" && ! -L "$staged_path" ]] || return 1
		[[ ! -L "$destination_path" ]] || return 1
		[[ ! -e "$destination_path" || -f "$destination_path" ]] || return 1
		_full_loop_receipt_file_is_json_object "$backup_path" || return 1
		_full_loop_receipt_file_is_json_object "$staged_path" || return 1
		receipt_count=$((receipt_count + 1))
	done
	[[ "$receipt_count" -gt 0 ]] || return 1
	for staged_path in "$staged_dir"/*.json; do
		[[ -e "$staged_path" || -L "$staged_path" ]] || continue
		[[ -f "$staged_path" && ! -L "$staged_path" ]] || return 1
		receipt_name="${staged_path##*/}"
		[[ -f "${backup_dir}/${receipt_name}" && ! -L "${backup_dir}/${receipt_name}" ]] || return 1
	done
	return 0
}

_full_loop_rollback_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local transaction_dir="$2"
	local backup_dir="${transaction_dir}/backup"
	local restore_dir="${transaction_dir}/restore"
	local backup_path=""
	local restore_path=""
	local destination_path=""
	local receipt_name=""
	local transaction_state=""

	_full_loop_validate_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" || return 1
	transaction_state=$(_full_loop_recreated_receipt_transaction_state "$transaction_dir") || return 1
	[[ "$transaction_state" == "prepared" ]] || return 1
	for backup_path in "$backup_dir"/*.json; do
		[[ -f "$backup_path" && ! -L "$backup_path" ]] || return 1
		receipt_name="${backup_path##*/}"
		restore_path="${restore_dir}/${receipt_name}"
		destination_path="${receipt_dir}/${receipt_name}"
		rm -f "$restore_path" || return 1
		cp "$backup_path" "$restore_path" || return 1
		cmp -s "$backup_path" "$restore_path" || return 1
		if ! mv "$restore_path" "$destination_path"; then
			rm -f "$restore_path" || true
			return 1
		fi
		cmp -s "$backup_path" "$destination_path" || return 1
	done
	if ! mv "${transaction_dir}/state.prepared" "${transaction_dir}/state.rolled-back"; then
		return 1
	fi
	_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
	return 0
}

_full_loop_recover_recreated_receipt_transactions() {
	local receipt_dir="$1"
	local transaction_dir=""
	local transaction_state=""

	[[ -d "$receipt_dir" && ! -L "$receipt_dir" ]] || return 1
	for transaction_dir in "$receipt_dir"/.recreated-receipts.*; do
		[[ -e "$transaction_dir" || -L "$transaction_dir" ]] || continue
		_full_loop_recreated_receipt_transaction_path_is_safe "$receipt_dir" "$transaction_dir" || return 1
		transaction_state=$(_full_loop_recreated_receipt_transaction_state "$transaction_dir") || return 1
		case "$transaction_state" in
		prepared)
			_full_loop_rollback_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" || return 1
			;;
		committed | rolled-back | none)
			_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" || return 1
			;;
		*) return 1 ;;
		esac
	done
	return 0
}

# GH#38267: an owner file that is empty or lacks a leading decimal pid carries
# no liveness evidence; a holder killed mid-publication left one, which wedged
# every receipt mutation on the host until it was deleted by hand.
_full_loop_receipt_owner_unparseable() {
	local owner_path="$1"
	local owner_pid=""
	[[ -f "$owner_path" && ! -L "$owner_path" ]] || return 1
	IFS=' ' read -r owner_pid _ <"$owner_path" 2>/dev/null || true
	[[ "$owner_pid" =~ ^[0-9]+$ ]] && return 1
	return 0
}

# Succeeds when <path>'s mtime is at least <minimum_age> seconds old.
_full_loop_receipt_path_is_stale() {
	local path="$1"
	local minimum_age="$2"
	local path_mtime=""
	local now=""
	local path_age=0
	path_mtime=$(_file_mtime_epoch "$path") || return 1
	[[ "$path_mtime" =~ ^[0-9]+$ && "$path_mtime" -gt 0 ]] || return 1
	now=$(date '+%s') || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	path_age=$((now - path_mtime))
	[[ "$path_age" -lt 0 ]] && path_age=0
	[[ "$path_age" -ge "$minimum_age" ]] || return 1
	return 0
}

# Revalidate, after electing a reclaimer, that the lock is still in the exact
# stale state observed before election. A missing owner must still be missing
# (a holder may be publishing); an unparseable one must still be unparseable
# and stale (a legacy non-atomic writer refreshes the mtime as it truncates).
_full_loop_receipt_reclaim_still_valid() {
	local lock_dir="$1"
	local owner_path="$2"
	local had_owner="$3"
	local minimum_age="$4"
	[[ -d "$lock_dir" ]] || return 1
	if [[ "$had_owner" == 0 ]]; then
		[[ ! -e "$owner_path" ]] || return 1
		return 0
	fi
	_full_loop_receipt_owner_unparseable "$owner_path" || return 1
	_full_loop_receipt_path_is_stale "$owner_path" "$minimum_age" || return 1
	return 0
}

# Reclaim a lock with no owner, or an unparseable one, once it is older than
# the grace; the owner file's own mtime dates an unparseable record.
_full_loop_receipt_reclaim_stale_ownerless_lock() {
	local lock_dir="$1"
	local minimum_age="$2"
	local owner_path="${lock_dir}/owner"
	local reclaim_dir="${lock_dir}/.reclaim"
	local stamp_path="$lock_dir"
	local had_owner=0

	[[ "$minimum_age" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ -d "$lock_dir" && ! -L "$lock_dir" ]] || return 1
	if [[ -e "$owner_path" ]]; then
		_full_loop_receipt_owner_unparseable "$owner_path" || return 1
		stamp_path="$owner_path"
		had_owner=1
	fi
	_full_loop_receipt_path_is_stale "$stamp_path" "$minimum_age" || return 1

	# Elect one reclaimer, then revalidate ownership before removing the exact
	# lock directory. rmdir fails safely if an owner publishes meanwhile.
	mkdir "$reclaim_dir" 2>/dev/null || return 1
	if ! _full_loop_receipt_reclaim_still_valid "$lock_dir" "$owner_path" "$had_owner" "$minimum_age"; then
		rmdir "$reclaim_dir" 2>/dev/null || true
		return 1
	fi
	if [[ "$had_owner" == 1 ]] && ! rm -f "$owner_path" 2>/dev/null; then
		rmdir "$reclaim_dir" 2>/dev/null || true
		return 1
	fi
	rmdir "$reclaim_dir" 2>/dev/null || return 1
	rmdir "$lock_dir" 2>/dev/null || return 1
	return 0
}

# Real PID of the current (sub)shell. $$ is the top-level shell inside $(...),
# which hides dead subshell holders; `sh -c 'echo $PPID'` is portable to Bash 3.2.
_full_loop_receipt_self_pid() {
	sh -c 'echo "$PPID"'
	return 0
}

_full_loop_receipt_pid_start() {
	local pid="$1"
	local start=""
	start=$(LC_ALL=C ps -o lstart= -p "$pid" 2>/dev/null) || start=""
	start="${start//[[:space:]]/_}"
	printf '%s\n' "$start"
	return 0
}

# Succeeds when the recorded owner ("pid[ start]") is still the live process.
_full_loop_receipt_owner_alive() {
	local pid="$1"
	local recorded_start="$2"
	local current_start=""
	kill -0 "$pid" 2>/dev/null || return 1
	[[ -n "$recorded_start" ]] || return 0
	current_start=$(_full_loop_receipt_pid_start "$pid")
	[[ -z "$current_start" || "$current_start" == "$recorded_start" ]]
}

# GH#38095: name a timed-out lock's live holder without leaking local paths or
# argument values, which may carry credentials: the executable's basename plus,
# for an interpreter, its script's basename. No other argv word is ever kept.
_full_loop_receipt_holder_command() {
	local pid="$1"
	local raw=""
	local script=""
	local summary=""
	local -a words=()
	raw=$(LC_ALL=C ps -o command= -p "$pid" 2>/dev/null) || raw=""
	read -r -a words <<<"$raw" || true
	if [[ "${#words[@]}" -gt 0 ]]; then
		summary="${words[0]##*/}"
	fi
	if [[ "${#words[@]}" -gt 1 ]]; then
		script="${words[1]}"
		if [[ "$script" != -* && "$script" != *=* && "$script" =~ \.(sh|py|mjs|js|ts)$ ]]; then
			summary="${summary} ${script##*/}"
		fi
	fi
	summary=$(printf '%s' "$summary" | tr -cd '[:alnum:] ._+-')
	printf '%s\n' "${summary:0:80}"
	return 0
}

# Lock failure reason plus the holder's command when a live holder was seen.
_full_loop_receipt_lock_failure_detail() {
	printf '%s%s\n' "${_FULL_LOOP_RECEIPT_LOCK_FAILURE:-receipt-lock-timeout}" \
		"${_FULL_LOOP_RECEIPT_LOCK_HOLDER_CMD:+ holder-cmd=${_FULL_LOOP_RECEIPT_LOCK_HOLDER_CMD}}"
	return 0
}

# Publish "pid start" for a freshly created lock dir. GH#38267: build the
# record in a temp file outside the lock dir and rename it into place, so a
# writer killed mid-publication leaves an ownerless (reclaimable) lock, never
# an empty owner file. Failure (e.g. ENOSPC) removes the lock and returns 1.
_full_loop_receipt_lock_publish_owner() {
	local receipt_dir="$1"
	local lock_dir="$2"
	local owner_tmp="${receipt_dir}/.mutation.lock.owner.$$"
	local self_pid=""
	# Redirect straight to the file: a $(...) here would make sh's parent a
	# throwaway subshell instead of the real holder.
	_full_loop_receipt_self_pid >"$owner_tmp" 2>/dev/null || true
	IFS= read -r self_pid <"$owner_tmp" 2>/dev/null || self_pid=""
	[[ "$self_pid" =~ ^[0-9]+$ ]] || self_pid="$$"
	if printf '%s %s\n' "$self_pid" "$(_full_loop_receipt_pid_start "$self_pid")" >"$owner_tmp" &&
		mv -f "$owner_tmp" "${lock_dir}/owner" 2>/dev/null; then
		return 0
	fi
	rm -f "$owner_tmp" "${lock_dir}/owner" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 1
}

_full_loop_receipt_lock_acquire() {
	local owner_start=""
	local holder_age=0
	local holder_mtime=""
	local receipt_dir=""
	local lock_dir=""
	local owner_pid=""
	local ownerless_lock_minimum_age="${AIDEVOPS_FULL_LOOP_RECEIPT_LOCK_OWNERLESS_GRACE_SECONDS:-5}"
	local attempt=0
	_FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-lock-timeout"
	_FULL_LOOP_RECEIPT_LOCK_HOLDER_CMD=""
	[[ "$ownerless_lock_minimum_age" =~ ^[1-9][0-9]*$ ]] || { _FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-lock-config-invalid"; return 1; }
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || { _FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-dir-unavailable"; return 1; }
	mkdir -p "$receipt_dir" || { _FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-dir-unavailable"; return 1; }
	lock_dir="${receipt_dir}/.mutation.lock.d"
	while [[ "$attempt" -lt 200 ]]; do
		if mkdir "$lock_dir" 2>/dev/null; then
			_full_loop_receipt_lock_publish_owner "$receipt_dir" "$lock_dir" || {
				_FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-lock-owner-write-failed"
				return 1
			}
			_FULL_LOOP_RECEIPT_LOCK="$lock_dir"
			if declare -F _full_loop_recover_recreated_receipt_transactions >/dev/null 2>&1 &&
				! _full_loop_recover_recreated_receipt_transactions "$receipt_dir"; then
				_full_loop_receipt_lock_release
				_FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-recovery-failed"
				return 1
			fi
			return 0
		fi
		owner_pid=""
		owner_start=""
		[[ -f "${lock_dir}/owner" ]] && IFS=' ' read -r owner_pid owner_start <"${lock_dir}/owner" || true
		if [[ "$owner_pid" =~ ^[0-9]+$ ]] && ! _full_loop_receipt_owner_alive "$owner_pid" "$owner_start"; then
			rm -f "${lock_dir}/owner" 2>/dev/null || true
			rmdir "$lock_dir" 2>/dev/null || true
			continue
		fi
		if _full_loop_receipt_reclaim_stale_ownerless_lock "$lock_dir" "$ownerless_lock_minimum_age"; then
			continue
		fi
		sleep 0.05
		attempt=$((attempt + 1))
	done
	if [[ "$owner_pid" =~ ^[0-9]+$ ]]; then
		holder_mtime=$(_file_mtime_epoch "$lock_dir" 2>/dev/null) || holder_mtime=""
		if [[ "$holder_mtime" =~ ^[0-9]+$ ]]; then
			holder_age=$(($(date '+%s') - holder_mtime))
			[[ "$holder_age" -lt 0 ]] && holder_age=0
		fi
		_FULL_LOOP_RECEIPT_LOCK_FAILURE="receipt-lock-timeout (holder ${owner_pid}, held ${holder_age}s)"
		_FULL_LOOP_RECEIPT_LOCK_HOLDER_CMD=$(_full_loop_receipt_holder_command "$owner_pid")
	fi
	return 1
}

_full_loop_receipt_lock_release() {
	[[ -n "$_FULL_LOOP_RECEIPT_LOCK" ]] || return 0
	rm -f "${_FULL_LOOP_RECEIPT_LOCK}/owner" 2>/dev/null || true
	rmdir "$_FULL_LOOP_RECEIPT_LOCK" 2>/dev/null || true
	_FULL_LOOP_RECEIPT_LOCK=""
	return 0
}

# Stable reason code for the last deferred-cleanup receipt failure (GH#34468).
# File scope (t18681): these must exist before the first lock release, because
# a fresh process can fail before it ever holds the receipt lock.
_FULL_LOOP_CLEANUP_FAILURE_REASON=""
_FULL_LOOP_RECEIPT_LOCK_FAILURE=""
_FULL_LOOP_RECEIPT_LOCK_HOLDER_CMD=""
_FULL_LOOP_REASON_WRITE_FAILED="receipt-write-failed"

# Record a stable failure reason (global + stderr) and return 1.
_full_loop_cleanup_fail() {
	local reason="$1"
	_FULL_LOOP_CLEANUP_FAILURE_REASON="$reason"
	printf 'cleanup-receipt-failure: %s\n' "$reason" >&2
	return 1
}

_full_loop_cleanup_deferred_matches() {
	local receipt_path="$1"
	local repo="$2"
	local pr_number="$3"
	local worktree="$4"
	local branch="$5"
	local owner_pid="$6"
	local owner_identity="$7"
	local owner_session="$8"
	local release_status="$9"
	local executor_completion_state="${10}"

	jq -e \
		--arg repo "$repo" --argjson pr_number "$pr_number" \
		--arg worktree "$worktree" --arg branch "$branch" \
		--argjson owner_pid "$owner_pid" --arg owner_identity "$owner_identity" \
		--arg owner_session "$owner_session" --arg release_status "$release_status" \
		--arg executor_completion_state "$executor_completion_state" \
		--arg cleanup_deferred "$_FULL_LOOP_CLEANUP_DEFERRED" \
		--arg cleanup_lease_pending "$_FULL_LOOP_CLEANUP_LEASE_PENDING" '
		.schema_version == 1
		and .repository == $repo and .pr_number == $pr_number
		and .worktree == $worktree and .branch == $branch
		and .executor_completion_state == $executor_completion_state
		and .resource_cleanup_state == $cleanup_deferred
		and .release_status == $release_status
		and .owner.pid == $owner_pid
		and .owner.process_identity == $owner_identity
		and .owner.session == $owner_session
		and .cleanup_lease == {state:$cleanup_lease_pending,pid:null,acquired_at:null}
	' "$receipt_path" >/dev/null 2>&1
	return $?
}

full_loop_write_cleanup_deferred() {
	local repo="$1"
	local pr_number="$2"
	local worktree="$3"
	local branch="$4"
	local owner_pid="$5"
	local owner_session="$6"
	local release_status="${7:-pending}"
	local executor_completion_state="${8:-$_FULL_LOOP_EXECUTOR_COMPLETE}"
	local receipt_path=""
	local owner_identity=""
	local now=""
	local temp_path=""

	_FULL_LOOP_CLEANUP_FAILURE_REASON=""
	[[ -n "$worktree" && -n "$branch" && "$owner_pid" =~ ^[0-9]+$ ]] || { _full_loop_cleanup_fail "invalid-receipt-arguments"; return 1; }
	[[ "$executor_completion_state" == "$_FULL_LOOP_EXECUTOR_FINALIZATION_PENDING" || "$executor_completion_state" == "$_FULL_LOOP_EXECUTOR_COMPLETE" ]] || { _full_loop_cleanup_fail "invalid-completion-state"; return 1; }
	command -v jq >/dev/null 2>&1 || { _full_loop_cleanup_fail "jq-unavailable"; return 1; }
	_full_loop_receipt_lock_acquire || { _full_loop_cleanup_fail "$(_full_loop_receipt_lock_failure_detail)"; return 1; }
	receipt_path=$(_full_loop_cleanup_receipt_path "$repo" "$pr_number") || {
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "receipt-path-unavailable"
		return 1
	}
	kill -0 "$owner_pid" 2>/dev/null || {
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "owner-not-live"
		return 1
	}
	owner_identity=$(_full_loop_process_identity "$owner_pid") || {
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "owner-identity-unavailable"
		return 1
	}
	if [[ -f "$receipt_path" ]]; then
		if _full_loop_cleanup_deferred_matches "$receipt_path" "$repo" "$pr_number" "$worktree" "$branch" \
			"$owner_pid" "$owner_identity" "$owner_session" "$release_status" "$executor_completion_state"; then
			_full_loop_receipt_lock_release
			printf '%s\n' "$receipt_path"
			return 0
		fi
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "receipt-mismatch"
		return 1
	fi
	# Admission events retain microseconds; do not backdate a same-second receipt.
	now=$(python3 -E -s -B -c 'from datetime import datetime, timezone; print(datetime.now(timezone.utc).isoformat(timespec="microseconds").replace("+00:00", "Z"))') || {
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "$_FULL_LOOP_REASON_WRITE_FAILED"
		return 1
	}
	temp_path="${receipt_path}.tmp.$$"
	jq -cn \
		--arg repo "$repo" --argjson pr_number "$pr_number" \
		--arg worktree "$worktree" --arg branch "$branch" \
		--argjson owner_pid "$owner_pid" --arg owner_identity "$owner_identity" \
		--arg owner_session "$owner_session" --arg release_status "$release_status" \
		--arg executor_completion_state "$executor_completion_state" \
		--arg state "$_FULL_LOOP_CLEANUP_DEFERRED" --arg now "$now" \
		--arg cleanup_lease_pending "$_FULL_LOOP_CLEANUP_LEASE_PENDING" \
		'{schema_version:1,repository:$repo,pr_number:$pr_number,worktree:$worktree,branch:$branch,
		  executor_completion_state:$executor_completion_state,resource_cleanup_state:$state,release_status:$release_status,
		  owner:{pid:$owner_pid,process_identity:$owner_identity,session:$owner_session},
		  cleanup_lease:{state:$cleanup_lease_pending,pid:null,acquired_at:null},created_at:$now,updated_at:$now,cleaned_at:null}' \
		>"$temp_path" || {
		rm -f "$temp_path"
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "$_FULL_LOOP_REASON_WRITE_FAILED"
		return 1
	}
	mv "$temp_path" "$receipt_path" || {
		rm -f "$temp_path"
		_full_loop_receipt_lock_release
		_full_loop_cleanup_fail "$_FULL_LOOP_REASON_WRITE_FAILED"
		return 1
	}
	_full_loop_receipt_lock_release
	printf '%s\n' "$receipt_path"
	return 0
}

_full_loop_cleanup_receipt_for_worktree_unlocked_fallback() {
	local worktree="$1"
	local receipt_dir=""
	local receipt_path=""
	local selected_path=""
	local selected_created_at=""
	local candidate_created_at=""
	local selected_is_migrated=0
	local candidate_is_migrated=0

	[[ -n "$worktree" ]] || return 1
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 1
	[[ -d "$receipt_dir" ]] || return 1
	for receipt_path in "$receipt_dir"/*.json; do
		[[ -f "$receipt_path" ]] || continue
		if jq -e --arg worktree "$worktree" --arg superseded "$_FULL_LOOP_RECEIPT_PATH_RECREATED" '
			.worktree == $worktree
			and ((.receipt_disposition.state // "") != $superseded)
		' "$receipt_path" >/dev/null 2>&1; then
			candidate_created_at=$(jq -r '(.created_at // "") | rtrimstr("Z")' "$receipt_path" 2>/dev/null || true)
			candidate_is_migrated=0
			jq -e --arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
				'.migration.from_repository | type == $string_type and length > 0' \
				"$receipt_path" >/dev/null 2>&1 && candidate_is_migrated=1
			if [[ -z "$selected_path" || "$candidate_created_at" > "$selected_created_at" ]] ||
				[[ "$candidate_created_at" == "$selected_created_at" && "$candidate_is_migrated" -eq 1 && "$selected_is_migrated" -ne 1 ]]; then
				selected_path="$receipt_path"
				selected_created_at="$candidate_created_at"
				selected_is_migrated="$candidate_is_migrated"
			fi
		fi
	done
	[[ -n "$selected_path" ]] || return 1
	printf '%s\n' "$selected_path"
	return 0
}

_full_loop_cleanup_receipt_for_worktree_unlocked() {
	local worktree="$1"
	local receipt_dir=""
	local selected_path=""
	local lookup_status=0

	[[ -n "$worktree" ]] || return 1
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 1
	[[ -d "$receipt_dir" ]] || return 1
	# A cleanup pass can perform this lookup hundreds of times. Process every
	# receipt in one jq invocation instead of launching jq once to three times
	# per file. Malformed JSON falls back to the conservative per-file scan,
	# which preserves the previous skip-invalid-file behaviour.
	selected_path=$(jq -nr \
		--arg worktree "$worktree" \
		--arg superseded "$_FULL_LOOP_RECEIPT_PATH_RECREATED" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" '
		reduce (
			inputs
			| select(type == "object")
			| select(.worktree == $worktree)
			| select((.receipt_disposition.state // "") != $superseded)
			| {
				path: input_filename,
				created_at: ((.created_at // "") | rtrimstr("Z")),
				is_migrated: (
					if (((.migration.from_repository? // null) | type) == $string_type
						and ((.migration.from_repository? // "") | length) > 0)
					then 1 else 0 end
				)
			}
		) as $candidate (
			null;
			if . == null
				or $candidate.created_at > .created_at
				or ($candidate.created_at == .created_at
					and $candidate.is_migrated == 1 and .is_migrated != 1)
			then $candidate else . end
		)
		| .path // empty
	' "$receipt_dir"/*.json 2>/dev/null) || lookup_status=$?
	if [[ "$lookup_status" -ne 0 ]]; then
		_full_loop_cleanup_receipt_for_worktree_unlocked_fallback "$worktree"
		return $?
	fi
	[[ -n "$selected_path" ]] || return 1
	printf '%s\n' "$selected_path"
	return 0
}

full_loop_cleanup_receipt_for_worktree() {
	local worktree="$1"
	local receipt_dir=""
	local selected_path=""
	local lookup_status=0

	[[ -n "$worktree" ]] || return 1
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 1
	[[ -d "$receipt_dir" ]] || return 1
	_full_loop_receipt_lock_acquire || return 1
	selected_path=$(_full_loop_cleanup_receipt_for_worktree_unlocked "$worktree") || lookup_status=$?
	_full_loop_receipt_lock_release
	[[ "$lookup_status" -eq 0 && -n "$selected_path" ]] || return 1
	printf '%s\n' "$selected_path"
	return 0
}

_full_loop_validate_receipt_chunk() {
	jq -ne --argjson count "$#" '
		reduce inputs as $receipt ({files: {}, valid: true};
			.files[input_filename] = true
			| .valid = (.valid and ($receipt | type == ({} | type))))
		| if (.files | length) == $count and .valid
		then $count else error("invalid receipt set") end
	' "$@" >/dev/null 2>&1
	return $?
}

_full_loop_valid_receipt_file_count() {
	local receipt_dir="$1"
	local receipt_path=""
	local receipt_file_count=0
	local -a chunk=()

	for receipt_path in "$receipt_dir"/*.json; do
		[[ -f "$receipt_path" ]] || continue
		[[ ! -L "$receipt_path" ]] || return 1
		chunk+=("$receipt_path")
		receipt_file_count=$((receipt_file_count + 1))
		if [[ "${#chunk[@]}" -ge "$_FULL_LOOP_RECEIPT_JQ_CHUNK_SIZE" ]]; then
			_full_loop_validate_receipt_chunk "${chunk[@]}" || return 1
			chunk=()
		fi
	done
	if [[ "${#chunk[@]}" -gt 0 ]]; then
		_full_loop_validate_receipt_chunk "${chunk[@]}" || return 1
	fi
	printf '%s\n' "$receipt_file_count"
	return 0
}

_full_loop_recreated_worktree_identity_matches() {
	local worktree="$1"
	local branch="$2"
	local head_sha="$3"
	local expected_root=""
	local actual_root=""
	local actual_branch=""
	local actual_head=""

	expected_root=$(cd "$worktree" 2>/dev/null && pwd -P) || return 1
	actual_root=$(git -C "$worktree" rev-parse --show-toplevel 2>/dev/null) || return 1
	actual_root=$(cd "$actual_root" 2>/dev/null && pwd -P) || return 1
	actual_branch=$(git -C "$worktree" branch --show-current 2>/dev/null) || return 1
	actual_head=$(git -C "$worktree" rev-parse --verify HEAD 2>/dev/null) || return 1
	[[ "$actual_root" == "$expected_root" && "$actual_branch" == "$branch" && "$actual_head" == "$head_sha" ]] || return 1
	return 0
}

_full_loop_active_recreated_receipts_are_cleaned() {
	local receipt_dir="$1"
	local worktree="$2"

	jq -es --arg worktree "$worktree" --arg superseded "$_FULL_LOOP_RECEIPT_PATH_RECREATED" \
		--arg cleaned "$_FULL_LOOP_CLEANUP_CLEANED" '
		[.[] | select(.worktree == $worktree
			and ((.receipt_disposition.state // "") != $superseded))]
		| length > 0 and all(.[]; .resource_cleanup_state == $cleaned)
	' "$receipt_dir"/*.json >/dev/null 2>&1 || return 1
	return 0
}

# GH#38149: one full-set pass for recreated-worktree reconciliation. Combines
# _full_loop_valid_receipt_file_count, _full_loop_cleanup_receipt_for_worktree_unlocked
# and _full_loop_active_recreated_receipts_are_cleaned so the global receipt
# lock is held for one jq parse of the hot set instead of three. Fails closed
# exactly like the separate validators: a symlink, malformed JSON, a non-object
# value or an empty file rejects the whole set.
# Caller must hold the receipt lock.
# Args: $1=receipt directory, $2=worktree path
# Stdout (on success), four lines:
#   1: valid receipt file count
#   2: number of unsuperseded receipts naming the worktree
#   3: 1 when every such receipt is CLEANED, otherwise 0
#   4: newest selected receipt path as a JSON string ("" when none)
# Returns: 0 valid set, 1 unsafe or invalid set
_full_loop_recreated_receipt_scan() {
	local receipt_dir="$1"
	local worktree="$2"
	local receipt_path=""
	local receipt_file_count=0

	for receipt_path in "$receipt_dir"/*.json; do
		[[ -f "$receipt_path" ]] || continue
		[[ ! -L "$receipt_path" ]] || return 1
		receipt_file_count=$((receipt_file_count + 1))
	done
	if [[ "$receipt_file_count" -eq 0 ]]; then
		printf '0\n0\n0\n""\n'
		return 0
	fi
	jq -nr --argjson count "$receipt_file_count" \
		--arg worktree "$worktree" \
		--arg superseded "$_FULL_LOOP_RECEIPT_PATH_RECREATED" \
		--arg cleaned "$_FULL_LOOP_CLEANUP_CLEANED" \
		--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" '
		reduce inputs as $receipt (
			{files: {}, valid: true, matched: 0, all_cleaned: true, selected: null};
			.files[input_filename] = true
			| if ($receipt | type) != ({} | type) then
				.valid = false
			elif $receipt.worktree == $worktree
				and (($receipt.receipt_disposition.state // "") != $superseded) then
				($receipt | {
					path: input_filename,
					created_at: (.created_at // "" | rtrimstr("Z")),
					is_migrated: (
						if (((.migration.from_repository? // null) | type) == $string_type
							and ((.migration.from_repository? // "") | length) > 0)
						then 1 else 0 end
					)
				}) as $candidate
				| .matched += 1
				| .all_cleaned = (.all_cleaned and ($receipt.resource_cleanup_state == $cleaned))
				| .selected = (
					if .selected == null
						or $candidate.created_at > .selected.created_at
						or ($candidate.created_at == .selected.created_at
							and $candidate.is_migrated == 1 and .selected.is_migrated != 1)
					then $candidate else .selected end
				)
			else . end
		)
		| if (.files | length) == $count and .valid then
			(.files | length | tostring),
			(.matched | tostring),
			(if .matched > 0 and .all_cleaned then "1" else "0" end),
			((.selected.path // "") | tojson)
		else error("invalid receipt set") end
	' "$receipt_dir"/*.json 2>/dev/null || return 1
	return 0
}

# Record a reconciliation sub-stage when the dispatch-stage recorder is loaded.
# Args: stage name, command and arguments. Returns the command's exit status.
_full_loop_receipt_substage_run() {
	local stage_name="$1"
	shift
	if declare -F _ds_substage_run >/dev/null 2>&1; then
		_ds_substage_run "$stage_name" "$@"
		return $?
	fi
	"$@"
	return $?
}

_full_loop_initialize_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local transaction_dir=""

	transaction_dir=$(mktemp -d "${receipt_dir}/.recreated-receipts.XXXXXX") || return 1
	chmod 700 "$transaction_dir" || {
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	}
	printf '%s\n' "$_FULL_LOOP_RECREATED_RECEIPT_TRANSACTION_SCHEMA" >"${transaction_dir}/schema" || {
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	}
	mkdir -p "${transaction_dir}/backup" "${transaction_dir}/staged" \
		"${transaction_dir}/publish" "${transaction_dir}/restore" || {
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	}
	printf '%s\n' "$transaction_dir"
	return 0
}

_full_loop_stage_recreated_receipt_file() {
	local receipt_path="$1"
	local transaction_dir="$2"
	local worktree="$3"
	local branch="$4"
	local head_sha="$5"
	local owner_pid="$6"
	local owner_session="$7"
	local now="$8"
	local generation_id="$9"
	local receipt_name="${receipt_path##*/}"
	local backup_path="${transaction_dir}/backup/${receipt_name}"
	local staged_path="${transaction_dir}/staged/${receipt_name}"

	cp "$receipt_path" "$backup_path" || return 1
	cmp -s "$receipt_path" "$backup_path" || return 1
	jq --arg disposition "$_FULL_LOOP_RECEIPT_PATH_RECREATED" \
		--arg now "$now" --arg generation_id "$generation_id" \
		--arg worktree "$worktree" --arg branch "$branch" --arg head "$head_sha" \
		--argjson owner_pid "$owner_pid" --arg owner_session "$owner_session" '
		.receipt_disposition = {
			state:$disposition,
			reason:"worktree-path-recreated",
			superseded_at:$now,
			replacement_generation:{
				id:$generation_id,
				worktree:$worktree,
				branch:$branch,
				head:$head,
				owner:{pid:$owner_pid,session:$owner_session}
			}
		}
		| .updated_at = $now
	' "$receipt_path" >"$staged_path" || return 1
	jq -e --arg disposition "$_FULL_LOOP_RECEIPT_PATH_RECREATED" \
		--arg generation_id "$generation_id" --arg worktree "$worktree" \
		--arg branch "$branch" --arg head "$head_sha" --argjson owner_pid "$owner_pid" \
		--arg owner_session "$owner_session" '
		.receipt_disposition.state == $disposition
		and .receipt_disposition.replacement_generation.id == $generation_id
		and .receipt_disposition.replacement_generation.worktree == $worktree
		and .receipt_disposition.replacement_generation.branch == $branch
		and .receipt_disposition.replacement_generation.head == $head
		and .receipt_disposition.replacement_generation.owner.pid == $owner_pid
		and .receipt_disposition.replacement_generation.owner.session == $owner_session
	' "$staged_path" >/dev/null 2>&1 || return 1
	return 0
}

_full_loop_prepare_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local worktree="$2"
	local branch="$3"
	local head_sha="$4"
	local owner_pid="$5"
	local owner_session="$6"
	local now="$7"
	local generation_id="${head_sha}:${owner_pid}:${now}"
	local transaction_dir=""
	local receipt_path=""
	local receipt_json=""
	local matching_paths=""
	local matching_count=0

	# Select in bulk too: scanning each unrelated receipt here would restore the
	# same lock-time bottleneck whenever an old path actually needs superseding.
	# Keep filenames JSON-encoded until each selected entry is decoded.
	matching_paths=$(jq -nc --arg worktree "$worktree" --arg cleaned "$_FULL_LOOP_CLEANUP_CLEANED" \
		--arg superseded "$_FULL_LOOP_RECEIPT_PATH_RECREATED" '
		inputs | select(.worktree == $worktree
			and .resource_cleanup_state == $cleaned
			and ((.receipt_disposition.state // "") != $superseded))
		| input_filename
	' "$receipt_dir"/*.json) || return 1
	transaction_dir=$(_full_loop_initialize_recreated_receipt_transaction "$receipt_dir") || return 1
	while IFS= read -r receipt_json; do
		[[ -n "$receipt_json" ]] || continue
		receipt_path=$(jq -r '.' <<<"$receipt_json") || return 1
		if [[ ! -f "$receipt_path" || -L "$receipt_path" ]]; then
			_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
			return 1
		fi
		if ! _full_loop_stage_recreated_receipt_file "$receipt_path" "$transaction_dir" \
			"$worktree" "$branch" "$head_sha" "$owner_pid" "$owner_session" "$now" "$generation_id"; then
			_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
			return 1
		fi
		matching_count=$((matching_count + 1))
	done <<<"$matching_paths"
	if [[ "$matching_count" -eq 0 ]] ||
		! _full_loop_validate_recreated_receipt_transaction "$receipt_dir" "$transaction_dir"; then
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	fi
	: >"${transaction_dir}/state.prepared.tmp" || {
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	}
	if ! mv "${transaction_dir}/state.prepared.tmp" "${transaction_dir}/state.prepared"; then
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 1
	fi
	printf '%s\n' "$transaction_dir"
	return 0
}

_full_loop_publish_recreated_receipt_file() {
	local receipt_dir="$1"
	local transaction_dir="$2"
	local receipt_name="$3"
	local staged_path="${transaction_dir}/staged/${receipt_name}"
	local publish_path="${transaction_dir}/publish/${receipt_name}"
	local destination_path="${receipt_dir}/${receipt_name}"

	rm -f "$publish_path" || return 1
	cp "$staged_path" "$publish_path" || return 1
	cmp -s "$staged_path" "$publish_path" || return 1
	mv "$publish_path" "$destination_path" || return 1
	cmp -s "$staged_path" "$destination_path" || return 1
	return 0
}

_full_loop_publish_recreated_receipt_transaction() {
	local receipt_dir="$1"
	local transaction_dir="$2"
	local backup_path=""
	local receipt_name=""
	local transaction_state=""

	_full_loop_validate_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" || return 1
	transaction_state=$(_full_loop_recreated_receipt_transaction_state "$transaction_dir") || return 1
	[[ "$transaction_state" == "prepared" ]] || return 1
	for backup_path in "$transaction_dir"/backup/*.json; do
		receipt_name="${backup_path##*/}"
		if ! _full_loop_publish_recreated_receipt_file "$receipt_dir" "$transaction_dir" "$receipt_name"; then
			_full_loop_rollback_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
			return 1
		fi
	done
	if mv "${transaction_dir}/state.prepared" "${transaction_dir}/state.committed"; then
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 0
	fi
	transaction_state=$(_full_loop_recreated_receipt_transaction_state "$transaction_dir" 2>/dev/null || true)
	if [[ "$transaction_state" == "committed" ]]; then
		_full_loop_remove_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
		return 0
	fi
	_full_loop_rollback_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" >/dev/null 2>&1 || true
	return 1
}

_full_loop_supersede_recreated_receipt_files() {
	local receipt_dir="$1"
	local worktree="$2"
	local branch="$3"
	local head_sha="$4"
	local owner_pid="$5"
	local owner_session="$6"
	local now="$7"
	local transaction_dir=""

	transaction_dir=$(_full_loop_prepare_recreated_receipt_transaction "$receipt_dir" "$worktree" "$branch" \
		"$head_sha" "$owner_pid" "$owner_session" "$now") || return 1
	_full_loop_publish_recreated_receipt_transaction "$receipt_dir" "$transaction_dir" || return 1
	return 0
}

# Print an actionable refusal reason on stderr. Callers capture stdout, so the
# reason still reaches the operator (GH#34002).
_full_loop_supersede_reason() {
	local reason="$1"

	printf 'Cleanup-receipt reconciliation refused: %s\n' "$reason" >&2
	return 0
}

# Preserve terminal cleanup history while retiring it as active lifecycle
# evidence when a manual add creates a new worktree generation at the same path.
# Every unsuperseded receipt for the path must already be CLEANED; an active
# non-terminal lifecycle is a conflict and fails closed.
# Args: $1=worktree, $2=branch, $3=head SHA, $4=owner PID, $5=owner session
# Prints the previously selected receipt path on success.
# Returns: 0 superseded, 1 conflict/mutation failure, 2 no matching receipt.
full_loop_supersede_cleaned_receipts_for_recreated_worktree() {
	local worktree="$1"
	local branch="$2"
	local head_sha="$3"
	local owner_pid="$4"
	local owner_session="$5"
	local receipt_dir=""
	local selected_path=""
	local selected_json=""
	local scan_output=""
	local now=""
	local receipt_file_count=0
	local matched_count=0
	local all_cleaned=0

	if [[ ! -d "$worktree" || -L "$worktree" || -z "$branch" ]]; then
		_full_loop_supersede_reason "worktree path is missing, a symlink, or branch is empty: ${worktree}"
		return 1
	fi
	if [[ ! "$head_sha" =~ ^[0-9a-fA-F]{40,64}$ || ! "$owner_pid" =~ ^[0-9]+$ ]]; then
		_full_loop_supersede_reason "head SHA or owner PID is not valid"
		return 1
	fi
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || {
		_full_loop_supersede_reason "cleanup receipt directory could not be resolved"
		return 1
	}
	[[ -d "$receipt_dir" ]] || return 2
	command -v git >/dev/null 2>&1 || { _full_loop_supersede_reason "git is not available"; return 1; }
	command -v jq >/dev/null 2>&1 || { _full_loop_supersede_reason "jq is not available"; return 1; }
	_full_loop_recreated_worktree_identity_matches "$worktree" "$branch" "$head_sha" || {
		_full_loop_supersede_reason "worktree root, branch or HEAD does not match the new generation (${worktree})"
		return 1
	}
	# GH#38149: lock wait and the full-set scan are timed separately so
	# contention can be told apart from hot-set size in dispatch-stages.tsv.
	_full_loop_receipt_substage_run precreate.verify.reconcile_lock _full_loop_receipt_lock_acquire || {
		_full_loop_supersede_reason "could not acquire the receipt lock: $(_full_loop_receipt_lock_failure_detail)"
		return 1
	}
	# One jq pass validates the whole set, selects the newest receipt for the
	# path and reports whether every unsuperseded match is CLEANED.
	scan_output=$(_full_loop_receipt_substage_run precreate.verify.reconcile_scan \
		_full_loop_recreated_receipt_scan "$receipt_dir" "$worktree") || {
		_full_loop_supersede_reason "a receipt in ${receipt_dir} is a symlink or not a JSON object"
		_full_loop_receipt_lock_release
		return 1
	}
	{
		IFS= read -r receipt_file_count
		IFS= read -r matched_count
		IFS= read -r all_cleaned
		IFS= read -r selected_json
	} <<<"$scan_output"
	if [[ ! "$receipt_file_count" =~ ^[0-9]+$ || ! "$matched_count" =~ ^[0-9]+$ ||
		! "$all_cleaned" =~ ^[01]$ || -z "$selected_json" ]]; then
		_full_loop_supersede_reason "receipt scan of ${receipt_dir} returned an unexpected result"
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$receipt_file_count" -eq 0 || "$matched_count" -eq 0 ]]; then
		_full_loop_receipt_lock_release
		return 2
	fi
	selected_path=$(jq -r '.' <<<"$selected_json" 2>/dev/null) || selected_path=""
	if [[ -z "$selected_path" ]]; then
		_full_loop_supersede_reason "receipt scan of ${receipt_dir} matched ${worktree} without a selectable receipt"
		_full_loop_receipt_lock_release
		return 1
	fi
	if ! _full_loop_recreated_worktree_identity_matches "$worktree" "$branch" "$head_sha"; then
		_full_loop_supersede_reason "worktree identity changed while the receipt lock was held"
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$all_cleaned" -ne 1 ]]; then
		_full_loop_supersede_reason "a receipt for ${worktree} is not CLEANED (active or deferred lifecycle, e.g. ${selected_path}); finish or clean it first"
		_full_loop_receipt_lock_release
		return 1
	fi

	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
		_full_loop_supersede_reason "could not read the clock"
		_full_loop_receipt_lock_release
		return 1
	}
	if ! _full_loop_supersede_recreated_receipt_files "$receipt_dir" "$worktree" "$branch" \
		"$head_sha" "$owner_pid" "$owner_session" "$now"; then
		_full_loop_supersede_reason "receipt supersede transaction failed in ${receipt_dir}; changes were rolled back"
		_full_loop_receipt_lock_release
		return 1
	fi
	_full_loop_receipt_lock_release
	printf '%s\n' "$selected_path"
	return 0
}

full_loop_cleanup_owner_alive() {
	local receipt_path="$1"
	local owner_pid=""
	local expected_identity=""
	local observed_identity=""
	local owner_record=""
	_FULL_LOOP_CLEANUP_OWNER_PID=""

	[[ -f "$receipt_path" ]] || return 1
	owner_record=$(jq -r '[.owner.pid // "", .owner.process_identity // ""] | @tsv' "$receipt_path" 2>/dev/null || true)
	IFS=$'\t' read -r owner_pid expected_identity <<<"$owner_record"
	_FULL_LOOP_CLEANUP_OWNER_PID="$owner_pid"
	[[ "$owner_pid" =~ ^[0-9]+$ && -n "$expected_identity" ]] || return 1
	kill -0 "$owner_pid" 2>/dev/null || return 1
	observed_identity=$(_full_loop_process_identity "$owner_pid") || return 1
	[[ "$observed_identity" == "$expected_identity" ]] || return 1
	return 0
}

# GH#32528: An interactive runtime hosts many sequential full-loops and can
# live for days, so owner liveness alone kept every merged worktree it touched.
# The deferral protects a runtime that may still use the worktree right after
# merge; once WORKTREE_DEFERRED_OWNER_MAX_HOURS (default 4, matching
# WORKTREE_CLEAN_GRACE_HOURS) has passed since the deferral was recorded, the
# lease expires. Downstream cwd, dirty-content, open-PR and merge-proof guards
# still decide removal. Missing or malformed timestamps fail closed.
full_loop_cleanup_owner_lease_aged() {
	local receipt_path="$1"
	local max_hours="${WORKTREE_DEFERRED_OWNER_MAX_HOURS:-4}"
	local age_seconds=""

	[[ "$max_hours" =~ ^[0-9]+$ && "$max_hours" -gt 0 ]] || max_hours=4
	[[ -f "$receipt_path" ]] || return 1
	age_seconds=$(jq -r '
		(.created_at // .updated_at // "") as $stamp
		| if ($stamp | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]{1,6})?Z$"))
		  then ($stamp | capture("^(?<whole>[^.Z]+)([.](?<fraction>[0-9]+))?Z$")) as $parts
		    | (now - (($parts.whole + "Z" | fromdateiso8601)
		      + ("0." + ($parts.fraction // "0") | tonumber))) | floor
		  else empty end
	' "$receipt_path" 2>/dev/null) || return 1
	[[ "$age_seconds" =~ ^[0-9]+$ ]] || return 1
	[[ "$age_seconds" -ge $((max_hours * 3600)) ]] || return 1
	return 0
}

# GH#37448: one OpenCode app PID serves every session, so a live owner PID
# cannot show whether the session that ran `complete` still needs its tree.
# That session records its explicit end on its own receipt. Only the exact
# receipt owner (PID, process identity and a declared, non-fallback session)
# can record it; any mismatch leaves the receipt unchanged.
# Args: repo, PR number, owner PID, owner session
# Returns: 0 when recorded (or already recorded), 1 otherwise.
full_loop_mark_cleanup_owner_relinquished() {
	local repo="$1"
	local pr_number="$2"
	local owner_pid="$3"
	local owner_session="$4"
	local receipt_path="" owner_identity="" now=""

	[[ "$pr_number" =~ ^[0-9]+$ && "$owner_pid" =~ ^[0-9]+$ && -n "$owner_session" ]] || return 1
	[[ "$owner_session" != "$_FULL_LOOP_OWNER_SESSION_FALLBACK" ]] || return 1
	receipt_path=$(_full_loop_cleanup_receipt_path "$repo" "$pr_number") || return 1
	[[ -f "$receipt_path" ]] || return 1
	owner_identity=$(_full_loop_process_identity "$owner_pid") || return 1
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
	_full_loop_receipt_lock_acquire || return 1
	if ! jq -e --arg repo "$repo" --argjson pr "$pr_number" --argjson pid "$owner_pid" \
		--arg identity "$owner_identity" --arg session "$owner_session" '
		.repository == $repo and .pr_number == $pr and .owner.pid == $pid
		and .owner.process_identity == $identity and .owner.session == $session
	' "$receipt_path" >/dev/null 2>&1; then
		_full_loop_receipt_lock_release
		return 1
	fi
	if full_loop_cleanup_owner_relinquished "$receipt_path"; then
		_full_loop_receipt_lock_release
		return 0
	fi
	if ! jq --arg now "$now" '
		.owner_relinquished = {pid: .owner.pid, process_identity: .owner.process_identity,
			session: .owner.session, at: $now}
		| .updated_at = $now
	' "$receipt_path" >"${receipt_path}.tmp.$$" || ! mv "${receipt_path}.tmp.$$" "$receipt_path"; then
		rm -f "${receipt_path}.tmp.$$" 2>/dev/null || true
		_full_loop_receipt_lock_release
		return 1
	fi
	_full_loop_receipt_lock_release
	return 0
}

# Succeeds only when the receipt carries a relinquish record that names its
# own owner exactly. Missing, partial or mismatched records fail closed.
full_loop_cleanup_owner_relinquished() {
	local receipt_path="$1"
	[[ -f "$receipt_path" ]] || return 1
	# Type selectors yield nothing on a wrong type, so jq -e fails closed.
	jq -e --arg fallback "$_FULL_LOOP_OWNER_SESSION_FALLBACK" '
		(.owner_relinquished | objects) as $record
		| (.owner.process_identity | strings) as $identity
		| (.owner.session | strings) as $session
		| ($identity | length) > 0 and ($session | length) > 0 and $session != $fallback
		and (.owner.pid | numbers) == $record.pid
		and $record.process_identity == $identity and $record.session == $session
	' "$receipt_path" >/dev/null 2>&1 || return 1
	return 0
}

full_loop_transition_cleanup_receipt() {
	local receipt_path="$1"
	local target_state="$2"
	local lease_pid="${3:-}"
	local current_state=""
	local now=""

	[[ -f "$receipt_path" ]] || return 1
	_full_loop_receipt_lock_acquire || return 1
	case "$target_state" in
	"$_FULL_LOOP_CLEANUP_DEFERRED" | "$_FULL_LOOP_CLEANUP_LEASED" | "$_FULL_LOOP_CLEANUP_CLEANED") ;;
	*)
		_full_loop_receipt_lock_release
		return 1
		;;
	esac
	current_state=$(jq -r '.resource_cleanup_state // empty' "$receipt_path" 2>/dev/null || true)
	case "${current_state}:${target_state}" in
	"${_FULL_LOOP_CLEANUP_DEFERRED}:${_FULL_LOOP_CLEANUP_DEFERRED}" | \
		"${_FULL_LOOP_CLEANUP_DEFERRED}:${_FULL_LOOP_CLEANUP_LEASED}" | \
		"${_FULL_LOOP_CLEANUP_DEFERRED}:${_FULL_LOOP_CLEANUP_CLEANED}" | \
		"${_FULL_LOOP_CLEANUP_LEASED}:${_FULL_LOOP_CLEANUP_LEASED}" | \
		"${_FULL_LOOP_CLEANUP_LEASED}:${_FULL_LOOP_CLEANUP_CLEANED}" | \
		"${_FULL_LOOP_CLEANUP_CLEANED}:${_FULL_LOOP_CLEANUP_CLEANED}") ;;
	*)
		_full_loop_receipt_lock_release
		return 1
		;;
	esac
	if [[ "$target_state" == "$_FULL_LOOP_CLEANUP_LEASED" ]]; then
		if [[ ! "$lease_pid" =~ ^[0-9]+$ ]]; then
			_full_loop_receipt_lock_release
			return 1
		fi
	fi
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
		_full_loop_receipt_lock_release
		return 1
	}
	jq --arg state "$target_state" --arg cleaned "$_FULL_LOOP_CLEANUP_CLEANED" \
		--arg now "$now" --arg lease_pid "$lease_pid" '
		.resource_cleanup_state = $state
		| .updated_at = $now
		| if $state == "CLEANUP_LEASED" then
			.cleanup_lease = {state:"acquired",pid:($lease_pid | tonumber),acquired_at:$now}
		  elif $state == $cleaned then
			.cleanup_lease.state = "released" | .cleaned_at = $now
		  else . end
	' "$receipt_path" >"${receipt_path}.tmp.$$" || {
		_full_loop_receipt_lock_release
		return 1
	}
	mv "${receipt_path}.tmp.$$" "$receipt_path" || {
		_full_loop_receipt_lock_release
		return 1
	}
	_full_loop_receipt_lock_release
	return 0
}

full_loop_finalize_cleanup_receipt() {
	local repo="$1"
	local pr_number="$2"
	local release_status="$3"
	local expected_worktree="${4:-}"
	local expected_branch="${5:-}"
	local expected_owner_pid="${6:-}"
	local expected_owner_session="${7:-}"
	local receipt_path=""
	local current_release=""
	local current_executor=""
	local expected_owner_identity=""
	local require_exact_evidence=0
	local now=""
	[[ $# -eq 3 || $# -eq 7 ]] || return 1
	[[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED" ]] || return 1
	if [[ $# -eq 7 ]]; then
		[[ -n "$expected_worktree" && -n "$expected_branch" && "$expected_owner_pid" =~ ^[0-9]+$ ]] || return 1
		expected_owner_identity=$(_full_loop_process_identity "$expected_owner_pid") || return 1
		require_exact_evidence=1
	fi
	receipt_path=$(_full_loop_cleanup_receipt_path "$repo" "$pr_number") || return 1
	[[ -f "$receipt_path" ]] || return 1
	_full_loop_receipt_lock_acquire || return 1
	if [[ "$require_exact_evidence" -eq 1 ]]; then
		if ! jq -e \
			--arg repo "$repo" --argjson pr "$pr_number" \
			--arg worktree "$expected_worktree" --arg branch "$expected_branch" \
			--argjson owner_pid "$expected_owner_pid" --arg owner_identity "$expected_owner_identity" \
			--arg owner_session "$expected_owner_session" --arg release_status "$release_status" \
			--arg release_pending "$_FULL_LOOP_RECEIPT_RELEASE_PENDING" \
			--arg release_authorized "$_FULL_LOOP_RECEIPT_RELEASE_AUTHORIZED" \
			--arg release_not_requested "$_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED" \
			--arg cleanup_deferred "$_FULL_LOOP_CLEANUP_DEFERRED" \
			--arg executor_complete "$_FULL_LOOP_EXECUTOR_COMPLETE" \
			--arg executor_pending "$_FULL_LOOP_EXECUTOR_FINALIZATION_PENDING" \
			--arg cleanup_lease_pending "$_FULL_LOOP_CLEANUP_LEASE_PENDING" '
			.schema_version == 1
			and .repository == $repo and .pr_number == $pr
			and .worktree == $worktree and .branch == $branch
			and (.executor_completion_state == $executor_pending or .executor_completion_state == $executor_complete)
			and .resource_cleanup_state == $cleanup_deferred
			and (
				.release_status == $release_status
				or .release_status == $release_pending
				or (.release_status == $release_authorized and $release_status != $release_not_requested)
			)
			and .owner.pid == $owner_pid
			and .owner.process_identity == $owner_identity
			and .owner.session == $owner_session
			and .cleanup_lease == {state:$cleanup_lease_pending,pid:null,acquired_at:null}
		' "$receipt_path" >/dev/null 2>&1; then
			_full_loop_receipt_lock_release
			return 1
		fi
	elif ! jq -e --arg repo "$repo" --argjson pr "$pr_number" \
		'.repository == $repo and .pr_number == $pr' "$receipt_path" >/dev/null 2>&1; then
		_full_loop_receipt_lock_release
		return 1
	fi
	current_executor=$(jq -r '.executor_completion_state // empty' "$receipt_path" 2>/dev/null || true)
	current_release=$(jq -r '.release_status // empty' "$receipt_path" 2>/dev/null || true)
	if [[ "$current_executor" != "$_FULL_LOOP_EXECUTOR_FINALIZATION_PENDING" && "$current_executor" != "$_FULL_LOOP_EXECUTOR_COMPLETE" ]]; then
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$current_release" == "$_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED" || "$current_release" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" || "$current_release" == "$_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED" ]] &&
		[[ "$current_release" != "$release_status" ]]; then
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$current_executor" == "$_FULL_LOOP_EXECUTOR_COMPLETE" && "$current_release" == "$release_status" ]]; then
		_full_loop_receipt_lock_release
		return 0
	fi
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
		_full_loop_receipt_lock_release
		return 1
	}
	jq --arg release_status "$release_status" --arg now "$now" --arg executor_complete "$_FULL_LOOP_EXECUTOR_COMPLETE" '
		.executor_completion_state = $executor_complete
		| .release_status = $release_status
		| .updated_at = $now
	' "$receipt_path" >"${receipt_path}.tmp.$$" || {
		_full_loop_receipt_lock_release
		return 1
	}
	mv "${receipt_path}.tmp.$$" "$receipt_path" || {
		_full_loop_receipt_lock_release
		return 1
	}
	_full_loop_receipt_lock_release
	return 0
}

_full_loop_reconcile_complete_migration() {
	local old_repo="$1"
	local new_repo="$2"
	local pr_number="$3"
	local source_receipt="$4"
	local source_release="$5"
	local destination_receipt="$6"
	local destination_release="$7"
	local release_status="$8"
	local source_status=""
	local source_evidence=""
	local destination_evidence=""
	local source_aggregate="${source_release%.status}.aggregate.json"
	local source_successor="${source_release%.status}.successor.json"

	[[ -f "$destination_receipt" && ! -L "$destination_receipt" ]] || return 2
	_full_loop_migrated_destination_matches "$destination_receipt" "$destination_release" \
		"$new_repo" "$old_repo" "$pr_number" "$release_status" || return 2
	if [[ -e "$source_receipt" || -L "$source_receipt" ]]; then
		[[ -f "$source_receipt" && ! -L "$source_receipt" ]] || return 1
		_full_loop_migrated_cleanup_receipt_matches_source "$source_receipt" "$destination_receipt" \
			"$old_repo" "$new_repo" "$pr_number" || return 3
	fi
	if [[ -e "$source_release" || -L "$source_release" ]]; then
		[[ -f "$source_release" && ! -L "$source_release" ]] || return 1
		IFS= read -r source_status <"$source_release" || return 1
		[[ "$source_status" == "$release_status" ]] || return 1
	fi
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		[[ ! -L "$source_aggregate" && ! -L "$source_successor" ]] || return 1
		destination_evidence=$(_full_loop_superseded_migration_evidence_path \
			"$destination_release" "$new_repo" "$pr_number") || return 1
		if [[ -e "$source_aggregate" || -e "$source_successor" ]]; then
			source_evidence=$(_full_loop_superseded_migration_evidence_path \
				"$source_release" "$old_repo" "$pr_number") || return 1
			_full_loop_migrated_evidence_matches_source "$source_evidence" "$destination_evidence" \
				"$old_repo" "$new_repo" "$pr_number" || return 1
		fi
	elif [[ -e "$source_aggregate" || -L "$source_aggregate" || -e "$source_successor" || -L "$source_successor" ]]; then
		return 1
	fi
	rm -f "$source_receipt" "$source_release" "$source_aggregate" "$source_successor"
	return $?
}

_full_loop_prepare_partial_migration_retry() {
	local old_repo="$1"
	local new_repo="$2"
	local pr_number="$3"
	local source_receipt="$4"
	local source_evidence="$5"
	local destination_receipt="$6"
	local destination_release="$7"
	local destination_evidence="$8"
	local release_status="$9"
	local destination_status=""
	local aggregate_path="${destination_release%.status}.aggregate.json"
	local successor_path="${destination_release%.status}.successor.json"
	local artifacts_present=0

	if [[ -e "$destination_receipt" || -L "$destination_receipt" ||
		-e "$destination_release" || -L "$destination_release" ||
		-e "$aggregate_path" || -L "$aggregate_path" ||
		-e "$successor_path" || -L "$successor_path" ]]; then
		artifacts_present=1
	fi
	[[ "$artifacts_present" -eq 1 ]] || return 0
	if [[ -e "$destination_receipt" || -L "$destination_receipt" ]]; then
		_full_loop_migrated_cleanup_receipt_matches_source "$source_receipt" "$destination_receipt" \
			"$old_repo" "$new_repo" "$pr_number" || return 1
	fi
	if [[ -e "$destination_release" || -L "$destination_release" ]]; then
		[[ -f "$destination_release" && ! -L "$destination_release" ]] || return 1
		IFS= read -r destination_status <"$destination_release" || return 1
		[[ "$destination_status" == "$release_status" ]] || return 1
	fi
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		[[ -n "$source_evidence" && -n "$destination_evidence" ]] || return 1
		case "$destination_evidence" in
		*.aggregate.json) [[ ! -e "$successor_path" && ! -L "$successor_path" ]] || return 1 ;;
		*.successor.json) [[ ! -e "$aggregate_path" && ! -L "$aggregate_path" ]] || return 1 ;;
		*) return 1 ;;
		esac
		if [[ -e "$destination_evidence" || -L "$destination_evidence" ]]; then
			_full_loop_migrated_evidence_matches_source "$source_evidence" "$destination_evidence" \
				"$old_repo" "$new_repo" "$pr_number" || return 1
		fi
	elif [[ -e "$aggregate_path" || -L "$aggregate_path" || -e "$successor_path" || -L "$successor_path" ]]; then
		return 1
	fi
	rm -f "$destination_receipt" "$destination_release" "$aggregate_path" "$successor_path"
	return $?
}

_full_loop_write_migrated_cleanup_receipt() {
	local old_repo="$1"
	local new_repo="$2"
	local release_status="$3"
	local source_receipt="$4"
	local destination_receipt="$5"
	local destination_release="$6"
	local source_evidence="$7"
	local destination_evidence="$8"
	local now=""

	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || return 1
	mkdir -p "${destination_release%/*}" || return 1
	jq --arg repo "$new_repo" --arg old_repo "$old_repo" --arg now "$now" '
		.repository = $repo
		| .updated_at = $now
		| .migration = {from_repository:$old_repo,to_repository:$repo,migrated_at:$now}
	' "$source_receipt" >"${destination_receipt}.tmp.$$" || return 1
	printf '%s\n' "$release_status" >"${destination_release}.tmp.$$" || {
		rm -f "${destination_receipt}.tmp.$$"
		return 1
	}
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		_full_loop_prepare_migrated_superseded_evidence \
			"$source_evidence" "$destination_evidence" "$old_repo" "$new_repo" "$now" || {
			rm -f "${destination_receipt}.tmp.$$" "${destination_release}.tmp.$$" "${destination_evidence}.tmp.$$"
			return 1
		}
		mv "${destination_evidence}.tmp.$$" "$destination_evidence" || {
			rm -f "${destination_receipt}.tmp.$$" "${destination_release}.tmp.$$" "${destination_evidence}.tmp.$$"
			return 1
		}
	fi
	mv "${destination_receipt}.tmp.$$" "$destination_receipt" || {
		rm -f "${destination_release}.tmp.$$"
		[[ -z "$destination_evidence" ]] || rm -f "$destination_evidence"
		return 1
	}
	if ! mv "${destination_release}.tmp.$$" "$destination_release"; then
		rm -f "$destination_receipt"
		[[ -z "$destination_evidence" ]] || rm -f "$destination_evidence"
		return 1
	fi
	return 0
}

full_loop_migrate_cleanup_receipt() {
	local old_repo="$1"
	local new_repo="$2"
	local pr_number="$3"
	local source_release="$4"
	local destination_release="$5"
	local release_status="$6"
	local source_receipt=""
	local destination_receipt=""
	local source_evidence=""
	local destination_evidence=""
	local existing_destination_rc=0
	[[ "$old_repo" != "$new_repo" ]] || return 1
	[[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED" ]] || return 1
	_full_loop_receipt_lock_acquire || return 1
	source_receipt=$(_full_loop_cleanup_receipt_path "$old_repo" "$pr_number") &&
		destination_receipt=$(_full_loop_cleanup_receipt_path "$new_repo" "$pr_number") || {
		_full_loop_receipt_lock_release
		return 1
	}

	_full_loop_reconcile_complete_migration "$old_repo" "$new_repo" "$pr_number" \
		"$source_receipt" "$source_release" "$destination_receipt" "$destination_release" \
		"$release_status" || existing_destination_rc=$?
	case "$existing_destination_rc" in
	0)
		_full_loop_receipt_lock_release
		return 0
		;;
	2) ;;
	3)
		_full_loop_receipt_lock_release
		return 0
		;;
	*)
		_full_loop_receipt_lock_release
		return 1
		;;
	esac
	if ! _full_loop_migration_source_matches "$source_receipt" "$source_release" \
		"$old_repo" "$pr_number" "$release_status"; then
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" ]]; then
		source_evidence=$(_full_loop_superseded_migration_evidence_path \
			"$source_release" "$old_repo" "$pr_number") || {
			_full_loop_receipt_lock_release
			return 1
		}
		case "$source_evidence" in
		*.aggregate.json) destination_evidence="${destination_release%.status}.aggregate.json" ;;
		*.successor.json) destination_evidence="${destination_release%.status}.successor.json" ;;
		*)
			_full_loop_receipt_lock_release
			return 1
			;;
		esac
	fi
	if ! _full_loop_prepare_partial_migration_retry "$old_repo" "$new_repo" "$pr_number" \
		"$source_receipt" "$source_evidence" "$destination_receipt" "$destination_release" \
		"$destination_evidence" "$release_status"; then
		_full_loop_receipt_lock_release
		return 1
	fi
	if ! _full_loop_write_migrated_cleanup_receipt \
		"$old_repo" "$new_repo" "$release_status" "$source_receipt" \
		"$destination_receipt" "$destination_release" "$source_evidence" "$destination_evidence"; then
		_full_loop_receipt_lock_release
		return 1
	fi
	rm -f "$source_release" "$source_receipt" "$source_evidence" || {
		_full_loop_receipt_lock_release
		return 1
	}
	_full_loop_receipt_lock_release
	return 0
}

full_loop_update_cleanup_release_status() {
	local repo="$1"
	local pr_number="$2"
	local release_status="$3"
	local receipt_path=""
	local current_release=""
	local now=""

	[[ "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED" || "$release_status" == "$_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED" ]] || return 1
	_full_loop_receipt_lock_acquire || return 1
	receipt_path=$(_full_loop_cleanup_receipt_path "$repo" "$pr_number") || {
		_full_loop_receipt_lock_release
		return 1
	}
	if [[ ! -f "$receipt_path" ]]; then
		_full_loop_receipt_lock_release
		return 0
	fi
	if ! jq -e --arg repo "$repo" --argjson pr "$pr_number" \
		'.repository == $repo and .pr_number == $pr' "$receipt_path" >/dev/null 2>&1; then
		_full_loop_receipt_lock_release
		return 1
	fi
	current_release=$(jq -r '.release_status // empty' "$receipt_path" 2>/dev/null || true)
	case "${current_release}:${release_status}" in
	"pending:${_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED}" | \
		"pending:${_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED}" | \
		"pending:${_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED}" | \
		"authorized:${_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED}" | \
		"authorized:${_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED}" | \
		"${_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED}:${_FULL_LOOP_RECEIPT_RELEASE_PUBLISHED}" | \
		"${_FULL_LOOP_RECEIPT_RELEASE_NOT_REQUESTED}:${_FULL_LOOP_RECEIPT_RELEASE_SUPERSEDED}" | \
		"${release_status}:${release_status}") ;;
	*)
		_full_loop_receipt_lock_release
		return 1
		;;
	esac
	if [[ "$current_release" == "$release_status" ]]; then
		_full_loop_receipt_lock_release
		return 0
	fi
	now=$(date -u '+%Y-%m-%dT%H:%M:%SZ') || {
		_full_loop_receipt_lock_release
		return 1
	}
	jq --arg release_status "$release_status" --arg now "$now" \
		'.release_status = $release_status | .updated_at = $now' \
		"$receipt_path" >"${receipt_path}.tmp.$$" || {
		_full_loop_receipt_lock_release
		return 1
	}
	mv "${receipt_path}.tmp.$$" "$receipt_path" || {
		_full_loop_receipt_lock_release
		return 1
	}
	_full_loop_receipt_lock_release
	return 0
}

full_loop_mark_cleanup_receipt_cleaned() {
	local receipt_path="$1"
	local worktree="$2"
	local cleanup_log="${3:-${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}}"

	# shellcheck source=./full-loop-cleanup-evidence.sh
	source "${BASH_SOURCE[0]%/*}/full-loop-cleanup-evidence.sh" || return 1
	full_loop_verify_cleanup_evidence "$receipt_path" "$worktree" "$cleanup_log" || return 1
	full_loop_transition_cleanup_receipt "$receipt_path" "$_FULL_LOOP_CLEANUP_CLEANED"
	return $?
}

full_loop_mark_cleanup_cleaned_for_identity() {
	local repo="$1"
	local pr_number="$2"
	local worktree="$3"
	local cleanup_log="${4:-${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}}"
	local receipt_path=""

	receipt_path=$(_full_loop_cleanup_receipt_path "$repo" "$pr_number") || return 1
	[[ -f "$receipt_path" ]] || return 1
	jq -e --arg repo "$repo" --argjson pr_number "$pr_number" --arg worktree "$worktree" '
		.repository == $repo and .pr_number == $pr_number and .worktree == $worktree
	' "$receipt_path" >/dev/null 2>&1 || return 1
	full_loop_mark_cleanup_receipt_cleaned "$receipt_path" "$worktree" "$cleanup_log"
	return $?
}

full_loop_mark_cleanup_cleaned_for_worktree() {
	local worktree="$1"
	local cleanup_log="${2:-${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}}"
	local receipt_path=""

	receipt_path=$(full_loop_cleanup_receipt_for_worktree "$worktree") || return 1
	full_loop_mark_cleanup_receipt_cleaned "$receipt_path" "$worktree" "$cleanup_log"
	return $?
}

# Move one destination month's batch of archive candidates with a single mv.
# Caller holds the receipt lock. Every path is checked before anything moves:
# a symlinked source, archive root or destination, or a name collision,
# fails closed without moving anything from the batch.
# Args: $1=receipt directory, $2=month (YYYY-MM), $3...=receipt paths
# Returns: 0 moved (or empty batch), 1 unsafe/colliding batch or mv failure
_full_loop_archive_receipt_batch() {
	local receipt_dir="$1"
	local month="$2"
	local destination="${receipt_dir}/archive/${month}"
	local receipt_path=""

	shift 2
	[[ "$#" -gt 0 ]] || return 0
	[[ ! -L "${receipt_dir}/archive" && ! -L "$destination" ]] || return 1
	mkdir -p "$destination" || return 1
	for receipt_path in "$@"; do
		[[ ! -L "$receipt_path" ]] || return 1
		[[ ! -e "${destination}/${receipt_path##*/}" && ! -L "${destination}/${receipt_path##*/}" ]] || return 1
	done
	mv -- "$@" "${destination}/" || return 1
	return 0
}

_full_loop_collect_archive_candidates() {
	local receipt_dir="$1"
	local cutoff="$2"
	local batch_limit="$3"
	local receipt_path="" chunk_out="" all_out=""
	local -a chunk=()
	# shellcheck disable=SC2016 # jq variables inside single-quoted filter.
	local jq_filter='
		def epoch: if type == $string_type and test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\\.[0-9]+)?Z$")
			then try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null else null end;
		reduce inputs as $r ({seen: {}, candidates: []};
			input_filename as $path
			| if .seen[$path] then error("multiple receipt documents") else .seen[$path] = true end
			| if $r.resource_cleanup_state == "CLEANED" then
				[$r | paths(scalars) as $p | ($r | getpath($p)) as $value
					| select((($p[-1] | type) == $string_type and ($p[-1] | endswith("_at")))
						or (($value | type) == $string_type and ($value | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))))
					| $value | select(. != null) | epoch] as $times
				| if ($times | length) > 0 and all($times[]; . != null) and ($times | max) < $cutoff
					then .candidates += [[$path, ($times | max | strftime("%Y-%m"))]] else . end
			  else . end)
		| .candidates[] | @tsv'

	for receipt_path in "$receipt_dir"/*.json; do
		[[ -f "$receipt_path" ]] || continue
		chunk+=("$receipt_path")
		if [[ "${#chunk[@]}" -ge "$_FULL_LOOP_RECEIPT_JQ_CHUNK_SIZE" ]]; then
			chunk_out=$(jq -nr --argjson cutoff "$cutoff" \
				--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
				"$jq_filter" "${chunk[@]}" 2>/dev/null) || return 1
			[[ -n "$chunk_out" ]] && all_out="${all_out:+${all_out}$'\n'}${chunk_out}"
			chunk=()
		fi
	done
	if [[ "${#chunk[@]}" -gt 0 ]]; then
		chunk_out=$(jq -nr --argjson cutoff "$cutoff" \
			--arg string_type "$_FULL_LOOP_RECEIPT_JSON_STRING_TYPE" \
			"$jq_filter" "${chunk[@]}" 2>/dev/null) || return 1
		[[ -n "$chunk_out" ]] && all_out="${all_out:+${all_out}$'\n'}${chunk_out}"
	fi
	[[ -n "$all_out" ]] || return 0
	printf '%s\n' "$all_out" | sort -t $'\t' -k2,2 -k1,1 | awk -v limit="$batch_limit" 'NR <= limit { print }'
	return 0
}

# Archive only after validating the complete hot set. This housekeeping runs
# from cleanup, never from worktree admission, and shares the mutation lock.
# GH#38458: drains up to AIDEVOPS_CLEANUP_RECEIPT_ARCHIVE_BATCH (default 1024,
# 1-4096) per run with one mv per destination month. GH#42054: scans in 500-file
# chunks to avoid OS ARG_MAX limits on large backlogs.
_full_loop_archive_cleanup_receipts() {
	local receipt_dir="$1"
	local days="${AIDEVOPS_CLEANUP_RECEIPT_ARCHIVE_DAYS:-7}"
	local batch_limit="${AIDEVOPS_CLEANUP_RECEIPT_ARCHIVE_BATCH:-1024}"
	local now="" last="" candidates="" receipt_path="" month="" batch_month=""
	local file_count=""
	local -a batch=()

	[[ "$days" =~ ^[0-9]+$ && ${#days} -le 4 ]] || return 1
	(( 10#$days != 0 )) || return 0
	if [[ ! "$batch_limit" =~ ^[0-9]{1,4}$ ]] || (( 10#$batch_limit < 1 || 10#$batch_limit > 4096 )); then
		batch_limit=1024
	fi
	batch_limit=$((10#$batch_limit))
	now=$(date +%s) || return 1
	_full_loop_receipt_lock_acquire || return 1
	if [[ -L "$receipt_dir/.archive-housekeeping" ]]; then
		_full_loop_receipt_lock_release
		return 1
	fi
	last=$(jq -r '.last_run // 0' "$receipt_dir/.archive-housekeeping" 2>/dev/null || true)
	if [[ "$last" =~ ^[0-9]+$ ]] && (( now - last < 3600 )); then
		_full_loop_receipt_lock_release
		return 0
	fi
	printf '{"last_run":%s}\n' "$now" >"$receipt_dir/.archive-housekeeping" || {
		_full_loop_receipt_lock_release
		return 1
	}
	for receipt_path in "$receipt_dir"/*.json; do
		if [[ -L "$receipt_path" ]]; then
			_full_loop_receipt_lock_release
			return 1
		fi
	done
	if ! file_count=$(_full_loop_valid_receipt_file_count "$receipt_dir"); then
		_full_loop_receipt_lock_release
		return 1
	fi
	if [[ "$file_count" -eq 0 ]]; then
		_full_loop_receipt_lock_release
		return 0
	fi
	candidates=$(_full_loop_collect_archive_candidates "$receipt_dir" "$((now - 10#$days * 86400))" "$batch_limit") || {
		_full_loop_receipt_lock_release
		return 1
	}
	# Candidates arrive sorted by month; flush one batch per month (Bash 3.2:
	# indexed arrays only).
	while IFS=$'\t' read -r receipt_path month; do
		[[ -n "$receipt_path" && "$month" =~ ^[0-9]{4}-[0-9]{2}$ ]] || continue
		if [[ -n "$batch_month" && "$month" != "$batch_month" ]]; then
			_full_loop_archive_receipt_batch "$receipt_dir" "$batch_month" "${batch[@]}" || {
				_full_loop_receipt_lock_release
				return 1
			}
			batch=()
		fi
		batch_month="$month"
		batch+=("$receipt_path")
	done <<<"$candidates"
	if [[ "${#batch[@]}" -gt 0 ]]; then
		_full_loop_archive_receipt_batch "$receipt_dir" "$batch_month" "${batch[@]}" || {
			_full_loop_receipt_lock_release
			return 1
		}
	fi
	_full_loop_receipt_lock_release
	return 0
}

_full_loop_scan_pending_chunk() {
	local cleaned="$1"
	shift
	local out="" path=""
	if out=$(jq -nr --arg cleaned "$cleaned" '
		inputs
		| select((type) == ({} | type))
		| select((.resource_cleanup_state // "") != $cleaned)
		| select((.worktree // "") | length > 0)
		| [input_filename, .worktree, (.repository // ""), (.branch // ""), (.created_at // "")]
		| @tsv
	' "$@" 2>/dev/null); then
		[[ -n "$out" ]] && printf '%s\n' "$out"
		return 0
	fi
	for path in "$@"; do
		jq -r --arg cleaned "$cleaned" --arg path "$path" '
			select((type) == ({} | type))
			| select((.resource_cleanup_state // "") != $cleaned)
			| select((.worktree // "") | length > 0)
			| [$path, .worktree, (.repository // ""), (.branch // ""), (.created_at // "")]
			| @tsv
		' "$path" 2>/dev/null || true
	done
	return 0
}

_full_loop_emit_missing_pending_chunk() {
	local chunk_out="" receipt_path="" worktree="" repo="" branch="" created_at=""
	chunk_out=$(_full_loop_scan_pending_chunk "$_FULL_LOOP_CLEANUP_CLEANED" "$@")
	while IFS=$'\t' read -r receipt_path worktree repo branch created_at; do
		[[ -n "$worktree" && ! -e "$worktree" && ! -L "$worktree" ]] || continue
		printf '%s\t%s\t%s\t%s\t%s\n' "$receipt_path" "$worktree" "$repo" "$branch" "$created_at"
	done <<<"$chunk_out"
	return 0
}

_full_loop_collect_missing_pending_receipts() {
	local receipt_dir="$1"
	local receipt_path=""
	local -a chunk=()
	for receipt_path in "$receipt_dir"/*.json; do
		[[ -f "$receipt_path" && ! -L "$receipt_path" ]] || continue
		chunk+=("$receipt_path")
		if [[ "${#chunk[@]}" -ge "$_FULL_LOOP_RECEIPT_JQ_CHUNK_SIZE" ]]; then
			_full_loop_emit_missing_pending_chunk "${chunk[@]}"
			chunk=()
		fi
	done
	if [[ "${#chunk[@]}" -gt 0 ]]; then
		_full_loop_emit_missing_pending_chunk "${chunk[@]}"
	fi
	return 0
}

_full_loop_reconcile_via_registry() {
	local batch_tsv="$1"
	local scripts_dir="${BASH_SOURCE[0]%/*}"
	local state_dir="" registry_script="${scripts_dir}/../worker-lifecycle/worker-registry.py"
	local result=""
	[[ -n "$batch_tsv" && -f "$registry_script" && -f "${scripts_dir}/worker-lifecycle-state.sh" ]] || return 0
	# shellcheck source=./worker-lifecycle-state.sh
	source "${scripts_dir}/worker-lifecycle-state.sh" || return 0
	state_dir=$(worker_lifecycle_state_dir) || return 0
	[[ -n "$state_dir" && -d "$state_dir" ]] || return 0
	result=$(python3 -E -s -B "$registry_script" --state-dir "$state_dir" \
		verify-retirement-batch <<<"$batch_tsv" 2>/dev/null) || return 0
	jq -r '.verified[]? // empty' <<<"$result" 2>/dev/null || true
	return 0
}

_full_loop_partition_log_matches() {
	local cleanup_log="$1"
	local pending_file="$2"
	awk -F'\t' '
		NR == FNR {
			idx = index($0, "worktree-removed: ")
			if (idx > 0) {
				rest = substr($0, idx + 18)
				sep = index(rest, " —")
				if (sep > 1) removed[substr(rest, 1, sep - 1)] = 1
			}
			next
		}
		$2 in removed { print "M\t" $1; next }
		{ print "U\t" $0 }
	' "$cleanup_log" "$pending_file"
	return 0
}

full_loop_reconcile_cleanup_receipts() {
	local receipt_dir=""
	local cleanup_log="${AIDEVOPS_CLEANUP_LOG:-${HOME}/.aidevops/logs/cleanup_worktrees.log}"
	local pending_tsv="" partitioned="" unmatched_tsv="" registry_matched=""
	local receipt_path="" tag="" payload="" tmp_pending=""

	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 0
	[[ -d "$receipt_dir" ]] || return 0
	pending_tsv=$(_full_loop_collect_missing_pending_receipts "$receipt_dir")
	if [[ -n "$pending_tsv" ]]; then
		if [[ -f "$cleanup_log" ]]; then
			tmp_pending=$(mktemp "${TMPDIR:-/tmp}/full-loop-reconcile.XXXXXX") || tmp_pending=""
			if [[ -n "$tmp_pending" ]]; then
				printf '%s\n' "$pending_tsv" >"$tmp_pending"
				partitioned=$(_full_loop_partition_log_matches "$cleanup_log" "$tmp_pending")
				rm -f "$tmp_pending"
				while IFS=$'\t' read -r tag payload; do
					if [[ "$tag" == "M" && -n "$payload" ]]; then
						full_loop_transition_cleanup_receipt "$payload" "$_FULL_LOOP_CLEANUP_CLEANED" || true
					elif [[ "$tag" == "U" && -n "$payload" ]]; then
						unmatched_tsv="${unmatched_tsv:+${unmatched_tsv}$'\n'}${payload}"
					fi
				done <<<"$partitioned"
			fi
		else
			unmatched_tsv="$pending_tsv"
		fi
		if [[ -n "$unmatched_tsv" ]]; then
			registry_matched=$(_full_loop_reconcile_via_registry "$unmatched_tsv")
			while IFS= read -r receipt_path; do
				[[ -n "$receipt_path" ]] || continue
				full_loop_transition_cleanup_receipt "$receipt_path" "$_FULL_LOOP_CLEANUP_CLEANED" || true
			done <<<"$registry_matched"
		fi
	fi
	_full_loop_archive_cleanup_receipts "$receipt_dir" || true
	return 0
}
