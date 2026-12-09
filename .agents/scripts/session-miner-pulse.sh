#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# session-miner-pulse.sh — Daily self-improvement pulse
#
# Extracts learning signals from coding assistant session data,
# compresses them, and logs TODO suggestions for harness improvements.
#
# Designed for OpenCode now, adaptable to Claude Code or other tools.
#
# Usage:
#   session-miner-pulse.sh                    # Run with defaults
#   session-miner-pulse.sh --since 24h        # Only sessions from last 24h
#   session-miner-pulse.sh --db /path/to.db   # Custom DB path
#   session-miner-pulse.sh --dry-run          # Show what would be logged, don't write
#
# Called by: supervisor pulse (daily), manual invocation
# Output: Suggestions written to stdout. Use with opencode run for analysis.

set -euo pipefail

# --- Configuration ---

_smp_dir="${BASH_SOURCE[0]%/*}"
[[ "$_smp_dir" == "${BASH_SOURCE[0]}" ]] && _smp_dir="."
SCRIPT_DIR="$(cd "$_smp_dir" && pwd)"

# Source shared-constants.sh for portable stat functions
# shellcheck source=shared-constants.sh
[[ -f "${SCRIPT_DIR}/shared-constants.sh" ]] && source "${SCRIPT_DIR}/shared-constants.sh"
# GH#41134: launcher-started interactive sessions live in per-project stores.
# Guarded like shared-constants.sh so function-only loads (tests sourcing via
# process substitution) still work; mine_all_stores reports a missing library.
# shellcheck source=opencode-db-inventory-lib.sh
[[ -f "${SCRIPT_DIR}/opencode-db-inventory-lib.sh" ]] && source "${SCRIPT_DIR}/opencode-db-inventory-lib.sh"
MINER_DIR="${SESSION_MINER_MINER_DIR:-${HOME}/.aidevops/.agent-workspace/session-miner}"
# Shipped with aidevops; copied to workspace on first run
EXTRACTOR_SRC="${SESSION_MINER_EXTRACTOR_SRC:-${SCRIPT_DIR}/session-miner/extract.py}"
COMPRESSOR_SRC="${SESSION_MINER_COMPRESSOR_SRC:-${SCRIPT_DIR}/session-miner/compress.py}"
EXTRACTOR="${MINER_DIR}/extract.py"
COMPRESSOR="${MINER_DIR}/compress.py"
STATE_FILE="${MINER_DIR}/state.json"
LEGACY_STATE_FILE="${SESSION_MINER_LEGACY_STATE_FILE:-${HOME}/.aidevops/.agent-workspace/work/session-miner/.last-pulse}"
LOCK_DIR="${MINER_DIR}/.pulse.lock"
ACTUATION_HELPER="${SESSION_MINER_ACTUATION_HELPER:-${SCRIPT_DIR}/session-miner-actuation-helper.sh}"
REPOS_JSON="${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}"

# Default: OpenCode DB
DEFAULT_DB="${SESSION_MINER_DEFAULT_DB:-${HOME}/.local/share/opencode/opencode.db}"

# Minimum interval between pulses (seconds) — default 20 hours
MIN_INTERVAL="${SESSION_MINER_INTERVAL:-72000}"

# --- Functions ---

log_info() {
	local msg="$1"
	echo "[session-miner] ${msg}" >&2
	return 0
}

log_error() {
	local msg="$1"
	echo "[session-miner] ERROR: ${msg}" >&2
	return 0
}

now_epoch() {
	local configured="${SESSION_MINER_NOW_EPOCH:-}"
	if [[ "$configured" =~ ^[0-9]+$ ]]; then
		printf '%s' "$configured"
		return 0
	fi
	date +%s
	return 0
}

state_existing_json() {
	if [[ -f "$STATE_FILE" ]] && jq -e 'type == "object"' "$STATE_FILE" >/dev/null 2>&1; then
		jq -c . "$STATE_FILE"
		return $?
	fi
	local legacy_epoch=0
	if [[ -f "$LEGACY_STATE_FILE" ]]; then
		legacy_epoch=$(<"$LEGACY_STATE_FILE")
		[[ "$legacy_epoch" =~ ^[0-9]+$ ]] || legacy_epoch=0
	fi
	jq -cn --argjson legacy_epoch "$legacy_epoch" '
		if $legacy_epoch > 0 then {
			schema_version: 1,
			status: "legacy_migrated",
			last_attempt_epoch: $legacy_epoch,
			last_success_epoch: $legacy_epoch,
			source_watermark_ms: null,
			duration_seconds: 0,
			counts: {},
			error_class: null,
			fingerprints: []
		} else {} end
	'
	return 0
}

state_write() {
	local status="$1"
	local error_class="$2"
	local duration_seconds="$3"
	local counts_json="$4"
	local watermark="$5"
	local fingerprints_json="$6"
	local mark_success="$7"
	# GH#41134: {source_watermarks_ms: {<db path>: ms}, stores: {...}} on success.
	local stores_json="${8:-}"
	[[ -n "$stores_json" ]] || stores_json='{}'
	local now=0 existing='{}' tmp_file=""
	now=$(now_epoch)
	existing=$(state_existing_json) || existing='{}'
	mkdir -p "$MINER_DIR"
	tmp_file=$(mktemp "${MINER_DIR}/.state.XXXXXX") || return 1
	if ! printf '%s' "$existing" | jq \
		--arg status "$status" \
		--arg error_class "$error_class" \
		--arg watermark "$watermark" \
		--argjson now "$now" \
		--argjson interval "$MIN_INTERVAL" \
		--argjson duration "$duration_seconds" \
		--argjson counts "$counts_json" \
		--argjson fingerprints "$fingerprints_json" \
		--argjson stores "$stores_json" \
		--argjson mark_success "$mark_success" '
		.schema_version = 1
		| .status = $status
		| .last_attempt_epoch = $now
		| .duration_seconds = $duration
		| .counts = $counts
		| .error_class = (if $error_class == "" then null else $error_class end)
		| .fingerprints = (((.fingerprints // []) + $fingerprints) | unique)
		| if $mark_success then
			.last_success_epoch = $now
			| if ($watermark | test("^[0-9]+$")) then .source_watermark_ms = ($watermark | tonumber) else . end
			| if ($stores | has("source_watermarks_ms")) then
				.source_watermarks_ms = ((.source_watermarks_ms // {}) + $stores.source_watermarks_ms)
			  else . end
			| if ($stores | has("stores")) then .stores = $stores.stores else . end
		  else . end
		| .schedule = {
			interval_seconds: $interval,
			next_due_epoch: ((.last_success_epoch // 0) + $interval)
		}
	' >"$tmp_file"; then
		rm -f "$tmp_file"
		return 1
	fi
	mv "$tmp_file" "$STATE_FILE"
	return 0
}

state_status_json() {
	local now=0 existing='{}'
	now=$(now_epoch)
	existing=$(state_existing_json) || existing='{}'
	printf '%s' "$existing" | jq \
		--argjson now "$now" \
		--argjson interval "$MIN_INTERVAL" '
		.schema_version = 1
		| .status = (.status // "never_run")
		| .schedule = ((.schedule // {}) + {
			interval_seconds: $interval,
			next_due_epoch: ((.last_success_epoch // 0) + $interval),
			due: ($now >= ((.last_success_epoch // 0) + $interval))
		})
		| .freshness = {
			last_attempt_epoch: (.last_attempt_epoch // null),
			last_success_epoch: (.last_success_epoch // null),
			stale: (($now - (.last_success_epoch // 0)) > ($interval * 2))
		}
		| .source_watermark_ms = (.source_watermark_ms // null)
		| .source_watermarks_ms = (.source_watermarks_ms // {})
		| .stores = (.stores // null)
		| .duration_seconds = (.duration_seconds // 0)
		| .counts = (.counts // {})
		| .error_class = (.error_class // null)
		| .fingerprints = (.fingerprints // [])
	'
	return $?
}

print_status() {
	local json_output="$1"
	local health='{}'
	health=$(state_status_json) || return 1
	if [[ "$json_output" == true ]]; then
		printf '%s\n' "$health"
	else
		printf 'session-miner: %s; due=%s; last_success=%s; watermark_ms=%s; stores=%s; error=%s\n' \
			"$(printf '%s' "$health" | jq -r '.status')" \
			"$(printf '%s' "$health" | jq -r '.schedule.due')" \
			"$(printf '%s' "$health" | jq -r '.freshness.last_success_epoch // "never"')" \
			"$(printf '%s' "$health" | jq -r '.source_watermark_ms // "none"')" \
			"$(printf '%s' "$health" | jq -r 'if .stores then "\(.stores.mined)/\(.stores.total) mined, \(.stores.failed) failed" else "none" end')" \
			"$(printf '%s' "$health" | jq -r '.error_class // "none"')"
	fi
	return 0
}

check_lock() {
	mkdir -p "$MINER_DIR"
	if mkdir "$LOCK_DIR" 2>/dev/null; then
		printf '%s\n' "$$" >"${LOCK_DIR}/pid"
		return 0
	fi
	if [[ -d "$LOCK_DIR" ]]; then
		local lock_age lock_mtime lock_pid=""
		lock_mtime=$(_file_mtime_epoch "$LOCK_DIR")
		lock_age=$(($(now_epoch) - lock_mtime))
		[[ "$lock_age" -ge 0 ]] || lock_age=0
		if [[ -f "${LOCK_DIR}/pid" ]]; then
			lock_pid=$(<"${LOCK_DIR}/pid")
		fi
		if [[ "$lock_pid" =~ ^[0-9]+$ ]] && kill -0 "$lock_pid" 2>/dev/null; then
			log_info "Another pulse is running (pid: ${lock_pid}, lock age: ${lock_age}s). Exiting."
			return 1
		fi
		# Stale lock (>1 hour)
		if [[ "${lock_age}" -gt 3600 ]]; then
			log_info "Removing stale lock (${lock_age}s old)"
			rm -rf "$LOCK_DIR"
			if mkdir "$LOCK_DIR" 2>/dev/null; then
				printf '%s\n' "$$" >"${LOCK_DIR}/pid"
				return 0
			fi
		else
			log_info "Another pulse is running (lock age: ${lock_age}s). Exiting."
			return 1
		fi
	fi
	return 1
}

release_lock() {
	local lock_pid=""
	if [[ -f "${LOCK_DIR}/pid" ]]; then
		lock_pid=$(<"${LOCK_DIR}/pid")
	fi
	if [[ "$lock_pid" == "$$" ]]; then
		rm -rf "$LOCK_DIR"
	fi
	return 0
}

check_interval() {
	local existing='{}' last_run=0 now=0
	existing=$(state_existing_json) || existing='{}'
	last_run=$(printf '%s' "$existing" | jq -r '.last_success_epoch // 0') || last_run=0
	now=$(now_epoch)
	if [[ "$last_run" =~ ^[0-9]+$ && "$last_run" -gt 0 ]]; then
		local elapsed=$((now - last_run))
		if [[ "${elapsed}" -lt "${MIN_INTERVAL}" ]]; then
			local remaining=$((MIN_INTERVAL - elapsed))
			log_info "Last pulse was ${elapsed}s ago. Next in ${remaining}s. Skipping."
			return 1
		fi
	fi
	return 0
}

detect_db() {
	local db_path="$1"

	if [[ -n "${db_path}" ]] && [[ -f "${db_path}" ]]; then
		echo "${db_path}"
		return 0
	fi

	# OpenCode
	if [[ -f "${DEFAULT_DB}" ]]; then
		echo "${DEFAULT_DB}"
		return 0
	fi

	# Claude Code (future — placeholder)
	# local claude_db="${HOME}/.claude/sessions.db"
	# if [[ -f "${claude_db}" ]]; then
	#     echo "${claude_db}"
	#     return 0
	# fi

	log_error "No session database found"
	return 1
}

# store_key <db> — stable watermark key: the DB path with its directory resolved.
store_key() {
	local db_path="$1"
	# GH#42118: native harness sources are keyed "harness:<name>", not a path.
	if [[ "$db_path" == harness:* ]]; then
		printf '%s' "$db_path"
		return 0
	fi
	local dir="${db_path%/*}"
	[[ "$dir" != "$db_path" ]] || dir="."
	dir=$(cd "$dir" 2>/dev/null && pwd -P) || dir="${db_path%/*}"
	printf '%s/%s' "$dir" "${db_path##*/}"
	return 0
}

# store_since <key> <primary> <fallback> — a store's own watermark. The legacy
# scalar belongs to the primary store; a store seen for the first time starts
# at <fallback> (the primary's previous watermark) so the first run after
# upgrade does not mine every historical session at once.
store_since() {
	local key="$1"
	local primary="$2"
	local fallback="$3"
	local value=""
	value=$(state_existing_json | jq -r --arg key "$key" --argjson primary "$primary" '
		(.source_watermarks_ms // {})[$key]
		// (if $primary then .source_watermark_ms else null end)
		// empty
	') || value=""
	[[ -n "$value" ]] || value="$fallback"
	printf '%s' "$value"
	return 0
}

# counts_add <a> <b> — sum signal counts; actuation is counted once per run.
counts_add() {
	local left="$1"
	local right="$2"
	jq -cn --argjson a "$left" --argjson b "$right" '
		(($a | keys) + ($b | keys) | unique | map(select(. != "actuated")))
		| map({key: ., value: (($a[.] // 0) + ($b[.] // 0))}) | from_entries
	'
	return $?
}

_sqlite_has_table() {
	local db_path="$1"
	local table_name="$2"
	local found=""
	found=$(sqlite3 -readonly "$db_path" "SELECT 1 FROM sqlite_master WHERE type='table' AND name='${table_name}' LIMIT 1;" 2>/dev/null || true)
	[[ "$found" == "1" ]]
	return $?
}

count_new_sessions() {
	local db_path="$1"
	local since_ts="$2"

	local count=0 v2_count=0 v1_count=0
	if _sqlite_has_table "$db_path" "session_v2"; then
		v2_count=$(sqlite3 -readonly "${db_path}" "SELECT COUNT(*) FROM session_v2 WHERE time_created > ${since_ts};" 2>/dev/null || echo 0)
		[[ "$v2_count" =~ ^[0-9]+$ ]] || v2_count=0
	fi
	if _sqlite_has_table "$db_path" "session"; then
		v1_count=$(sqlite3 -readonly "${db_path}" "SELECT COUNT(*) FROM session WHERE time_created > ${since_ts};" 2>/dev/null || echo 0)
		[[ "$v1_count" =~ ^[0-9]+$ ]] || v1_count=0
	fi
	if [[ "$v2_count" -gt 0 && "$v1_count" -gt 0 ]]; then
		count=$(sqlite3 -readonly "${db_path}" "SELECT COUNT(*) FROM (SELECT id FROM session_v2 WHERE time_created > ${since_ts} UNION SELECT id FROM session WHERE time_created > ${since_ts});" 2>/dev/null || echo $((v2_count + v1_count)))
	else
		count=$((v2_count + v1_count))
	fi
	echo "${count}"
	return 0
}

# store_unchanged_since <db> <since_ms> — GH#41185: succeed only when a cheap
# read-only probe proves the store has nothing newer than <since_ms>, so the
# full extraction (a scan of every part/message row) can be skipped. Supports
# OpenCode V1 (session/message/part), OpenCode V2 (session_v2/session_message),
# and hybrid databases containing both generations.
store_unchanged_since() {
	local db_path="$1"
	local since_ms="$2"
	local changed="" has_v2=false has_v1=false
	[[ "$since_ms" =~ ^[0-9]+$ ]] || return 1
	if [[ "$db_path" == harness:* ]]; then
		[[ "$(native_harness_probe "${db_path#harness:}" "$since_ms")" == unchanged ]] || return 1
		return 0
	fi
	[[ -z "${AIDEVOPS_VAULT_MANAGED_SESSION_HISTORY+x}" ]] || return 1
	command -v sqlite3 >/dev/null 2>&1 || return 1
	if _sqlite_has_table "$db_path" "session_v2" && _sqlite_has_table "$db_path" "session_message"; then
		has_v2=true
	fi
	if _sqlite_has_table "$db_path" "session" && _sqlite_has_table "$db_path" "message" && _sqlite_has_table "$db_path" "part"; then
		has_v1=true
	fi
	[[ "$has_v2" == true || "$has_v1" == true ]] || return 1
	if [[ "$has_v2" == true ]]; then
		changed=$(sqlite3 -readonly "$db_path" "SELECT
			EXISTS(SELECT 1 FROM session_v2 WHERE time_updated > ${since_ms})
			OR EXISTS(SELECT 1 FROM session_message WHERE time_created > ${since_ms});" 2>/dev/null) || return 1
		[[ "$changed" == 0 ]] || return 1
	fi
	if [[ "$has_v1" == true ]]; then
		changed=$(sqlite3 -readonly "$db_path" "SELECT
			EXISTS(SELECT 1 FROM session WHERE time_updated > ${since_ms})
			OR EXISTS(SELECT 1 FROM message WHERE time_created > ${since_ms})
			OR EXISTS(SELECT 1 FROM (SELECT time_created FROM part ORDER BY rowid DESC LIMIT 1000)
				WHERE time_created > ${since_ms});" 2>/dev/null) || return 1
		[[ "$changed" == 0 ]] || return 1
	fi
	return 0
}

# set_source_args <ref> — GH#42118: select the extractor source. A "harness:<name>"
# ref reads that harness natively; anything else is an OpenCode SQLite --db path.
set_source_args() {
	local ref="$1"
	if [[ "$ref" == harness:* ]]; then
		_source_args=(--harness "${ref#harness:}")
	else
		_source_args=(--db "$ref")
	fi
	return 0
}

# native_harness_probe <harness> [since_ms] — prints changed|unchanged|absent|error
# from the extractor's read-only --probe (exit 0/3/4). Always returns 0.
native_harness_probe() {
	local harness="$1"
	local since_ms="${2:-}"
	local -a args=(--harness "$harness" --probe)
	local rc=0
	[[ -z "$since_ms" ]] || args+=(--since-ms "$since_ms")
	python3 "$EXTRACTOR" "${args[@]}" >/dev/null 2>&1 || rc=$?
	case "$rc" in
	0) printf 'changed' ;;
	3) printf 'unchanged' ;;
	4) printf 'absent' ;;
	*) printf 'error' ;;
	esac
	return 0
}

# extractor_supports_harness — succeeds when the deployed extractor has the
# native --harness reader interface (older deployments keep the mirror path).
extractor_supports_harness() {
	local help=""
	[[ -f "$EXTRACTOR" ]] || return 1
	help=$(python3 "$EXTRACTOR" --help 2>&1) || return 1
	grep -q -- '--harness' <<<"$help" || return 1
	return 0
}

run_extraction() {
	local db_path="$1"
	local output_dir="$2"
	local since_ms="$3"

	if [[ ! -f "${EXTRACTOR}" ]]; then
		log_error "Extractor not found at ${EXTRACTOR}"
		return 1
	fi

	log_info "Running extraction from ${db_path}..."
	set_source_args "$db_path"
	local -a args=("${_source_args[@]}" --format chunks --output "$output_dir")
	[[ -z "$since_ms" ]] || args+=(--since-ms "$since_ms")
	python3 "$EXTRACTOR" "${args[@]}" 2>&1
	return $?
}

run_compression() {
	local chunks_dir="$1"

	if [[ ! -f "${COMPRESSOR}" ]]; then
		log_error "Compressor not found at ${COMPRESSOR}"
		return 1
	fi

	log_info "Running compression..."
	python3 "${COMPRESSOR}" "${chunks_dir}" 2>&1
	return $?
}

run_repo_scoped_extraction() {
	local db_path="$1"
	local output_dir="$2"
	local repo_dir="$3"
	local since_ms="$4"

	if [[ ! -f "${EXTRACTOR}" ]]; then
		log_error "Extractor not found at ${EXTRACTOR}"
		return 1
	fi

	log_info "Running repo-scoped extraction from ${db_path} for ${repo_dir}..."
	set_source_args "$db_path"
	local -a args=("${_source_args[@]}" --format chunks --output "$output_dir" --repo-dir "$repo_dir")
	[[ -z "$since_ms" ]] || args+=(--since-ms "$since_ms")
	python3 "$EXTRACTOR" "${args[@]}" 2>&1
	return $?
}

first_chunks_dir() {
	local output_dir="$1"
	local candidate=""
	for candidate in "$output_dir"/chunks_*; do
		if [[ -d "$candidate" ]]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	return 1
}

run_repo_scoped_pipeline() {
	local db_path="$1"
	local repo_dir="$2"
	local slug="$3"
	local since_ms="$4"

	local slug_safe
	slug_safe="${slug//\//_}"
	local scoped_output_dir="${_output_dir}/contributor_${slug_safe}"
	mkdir -p "${scoped_output_dir}"

	local extract_output
	extract_output=$(run_repo_scoped_extraction "$db_path" "$scoped_output_dir" "$repo_dir" "$since_ms" 2>&1) || {
		log_error "Repo-scoped extraction failed for ${slug}: ${extract_output}"
		return 1
	}

	local chunks_dir
	chunks_dir=$(first_chunks_dir "$scoped_output_dir") || chunks_dir=""
	if [[ -z "${chunks_dir}" ]]; then
		log_error "No repo-scoped chunks directory found for ${slug} in ${scoped_output_dir}"
		return 1
	fi

	local compression_output
	compression_output=$(run_compression "${chunks_dir}" 2>&1) || {
		log_error "Repo-scoped compression failed for ${slug}: ${compression_output}"
		return 1
	}

	local scoped_compressed_file="${scoped_output_dir}/compressed_signals.json"
	if [[ ! -f "${scoped_compressed_file}" ]]; then
		log_error "Repo-scoped compressed signals file not produced for ${slug}"
		return 1
	fi

	printf '%s\n' "${scoped_compressed_file}"
	return 0
}

# _summary_print_header prints the pulse summary header with steerage and error counts.
_summary_print_header() {
	local compressed_file="$1"
	python3 -c "
import json
from pathlib import Path
data = json.loads(Path('${compressed_file}').read_text())
steerage = data.get('steerage', {})
errors = data.get('errors', {}).get('patterns', [])
total_steerage = sum(len(v) for v in steerage.values())
top_errors = [p for p in errors if p['count'] > 10]
print('## Session Miner Pulse Summary')
print()
print(f'Unique steerage signals: {total_steerage}')
print(f'Error patterns (>10 occurrences): {len(top_errors)}')
print()
" 2>/dev/null
	return $?
}

# _summary_print_error_patterns prints top error patterns and steerage categories,
# plus suggested harness improvements for uncovered high-frequency errors.
_summary_print_error_patterns() {
	local compressed_file="$1"
	python3 -c "
import json
from pathlib import Path
data = json.loads(Path('${compressed_file}').read_text())
steerage = data.get('steerage', {})
errors = data.get('errors', {}).get('patterns', [])
top_errors = [p for p in errors if p['count'] > 10]
top_errors.sort(key=lambda x: -x['count'])
cat_counts = {k: len(v) for k, v in steerage.items()}

if top_errors:
    print('### Top Error Patterns')
    for p in top_errors[:10]:
        recovery = p.get('recovery_patterns', [])
        recovery_str = f' -> recovery: {recovery[0][:60]}' if recovery else ''
        print(f'  {p[\"tool\"]}:{p[\"error_category\"]} ({p[\"count\"]}x){recovery_str}')
        for item in (p.get('rule_breakdown') or [])[:5]:
            r_name = item.get('rule', '')
            r_hits = item.get('count', 0)
            print(f'    - {r_name} ({r_hits}x)')
    print()

if cat_counts:
    print('### Steerage Categories')
    for cat, count in sorted(cat_counts.items(), key=lambda x: -x[1]):
        print(f'  {cat}: {count}')
    print()

harness_covered = {'edit_stale_read', 'not_read_first', 'edit_mismatch'}
uncovered = [p for p in top_errors if p['error_category'] not in harness_covered]
if uncovered:
    print('### Suggested Harness Improvements')
    for p in uncovered[:5]:
        print(f'  - {p[\"tool\"]}:{p[\"error_category\"]} ({p[\"count\"]}x) — consider adding prevention rule')
    print()
" 2>/dev/null
	return $?
}

# _summary_print_git_productivity prints git correlation and per-project productivity stats.
_summary_print_git_productivity() {
	local compressed_file="$1"
	python3 -c "
import json
from pathlib import Path
data = json.loads(Path('${compressed_file}').read_text())
git_data = data.get('git_correlation', {})
git_summary = git_data.get('summary', {})
if not git_summary:
    raise SystemExit(0)

total_s = git_summary.get('total_sessions', 0)
productive_s = git_summary.get('productive_sessions', 0)
rate = git_summary.get('productivity_rate', 0)
total_commits = git_summary.get('total_commits', 0)
avg_cpm = git_summary.get('avg_commits_per_message', 0)
print('### Git Productivity')
print(f'  Sessions with git data: {total_s}')
print(f'  Productive sessions (>=1 commit): {productive_s} ({rate:.0%})')
print(f'  Total commits: {total_commits}')
print(f'  Avg commits/message (productive): {avg_cpm:.3f}')
print()

project_stats = git_data.get('project_stats', {})
if project_stats:
    print('### Productivity by Project')
    for project, ps in sorted(project_stats.items(), key=lambda x: -x[1].get('total_commits', 0))[:10]:
        print(f'  {project}: {ps[\"productive_sessions\"]}/{ps[\"sessions\"]} productive, '
              f'{ps[\"total_commits\"]} commits, {ps[\"total_lines_changed\"]} lines')
    print()

top_sessions = git_data.get('top_productive_sessions', [])
if top_sessions:
    print('### Most Productive Sessions')
    for s in top_sessions[:5]:
        print(f'  {s[\"title\"][:60]} — {s[\"commits\"]} commits/{s[\"messages\"]} msgs '
              f'(ratio: {s[\"ratio\"]:.2f}, {s[\"duration_min\"]:.0f}min)')
    print()
" 2>/dev/null
	return $?
}

# _summary_print_instruction_candidates prints detected instruction candidates per target file.
_summary_print_instruction_candidates() {
	local compressed_file="$1"
	python3 -c "
import json
import re
from pathlib import Path

REDACTION_PLACEHOLDER = '[REDACTED secret-adjacent instruction candidate]'
SECRET_ADJACENT_PATTERN = re.compile(
    r'\\b(credential(?:s)?|password(?:s)?|token(?:s)?|api\\s*key(?:s)?|secret(?:s)?|'
    r'authorization|bearer|private\\s+key(?:s)?)\\b',
    re.IGNORECASE,
)

def display_text(candidate):
    text = candidate.get('display_text') or candidate.get('text', '')
    if SECRET_ADJACENT_PATTERN.search(text):
        return REDACTION_PLACEHOLDER
    return text

data = json.loads(Path('${compressed_file}').read_text())
instruction_candidates = data.get('instruction_candidates', {})
total_candidates = sum(len(v) for v in instruction_candidates.values())
if total_candidates == 0:
    raise SystemExit(0)

print('### Instruction Candidates')
print(f'  Total: {total_candidates} candidate(s) detected across sessions')
print()
for target_file, candidates in sorted(instruction_candidates.items()):
    if not candidates:
        continue
    print(f'  Target: {target_file} ({len(candidates)} candidate(s))')
    for c in candidates[:5]:
        conf = c.get('confidence', 0)
        cat = c.get('category', 'general')
        text = display_text(c)[:120].replace('\n', ' ')
        session = c.get('session_title', '')[:40]
        print(f'    [{conf:.0%} {cat}] \"{text}\"')
        if session:
            print(f'      (from: {session})')
    if len(candidates) > 5:
        print(f'    ... and {len(candidates) - 5} more')
    print()
" 2>/dev/null
	return $?
}

# generate_summary prints a human-readable pulse summary from a compressed signals file.
# Delegates to focused helpers: header, error patterns, git productivity, instruction candidates.
generate_summary() {
	local compressed_file="$1"

	if [[ ! -f "${compressed_file}" ]]; then
		log_error "Compressed signals file not found"
		return 1
	fi

	_summary_print_header "${compressed_file}" || return 1
	_summary_print_error_patterns "${compressed_file}" || return 1
	_summary_print_git_productivity "${compressed_file}" || true
	_summary_print_instruction_candidates "${compressed_file}" || true
	return 0
}

generate_feedback_actions() {
	local compressed_file="$1"
	local actions_file="$2"
	local report_file="$3"
	local metrics_file="$4"

	if [[ ! -f "${compressed_file}" ]]; then
		log_error "Compressed signals file not found"
		return 1
	fi

	python3 - "${compressed_file}" "${actions_file}" "${report_file}" "${metrics_file}" <<'PY'
import json
import sys
import re
from datetime import datetime, timezone
from pathlib import Path

REDACTION_PLACEHOLDER = "[REDACTED secret-adjacent instruction candidate]"
RULE_BREAKDOWN_KEY = "rule_breakdown"
SECRET_ADJACENT_PATTERN = re.compile(
    r"\b(credential(?:s)?|password(?:s)?|token(?:s)?|api\s*key(?:s)?|secret(?:s)?|"
    r"authorization|bearer|private\s+key(?:s)?)\b",
    re.IGNORECASE,
)


def display_instruction_candidate_text(candidate):
    text = candidate.get("display_text") or candidate.get("text", "")
    if SECRET_ADJACENT_PATTERN.search(text):
        return REDACTION_PLACEHOLDER
    return text

compressed_path = Path(sys.argv[1])
actions_path = Path(sys.argv[2])
report_path = Path(sys.argv[3])
metrics_path = Path(sys.argv[4])

data = json.loads(compressed_path.read_text())
errors = data.get("errors", {}).get("patterns", [])

severity_weights = {
    "high": 4,
    "medium": 2,
    "low": 1,
}

high_impact_categories = {
    "permission",
    "not_read_first",
    "edit_stale_read",
}

def action_kind(pattern):
    count = pattern.get("count", 0)
    model_count = pattern.get("model_count", 0)
    category = pattern.get("error_category", "other")
    severity = pattern.get("severity", "low")

    is_common = count >= 8 or (count >= 4 and model_count >= 2)
    is_outlier = (category in high_impact_categories and count >= 1) or (severity == "high" and model_count >= 1)

    if is_common:
        return "common"
    if is_outlier:
        return "outlier"
    return None


def build_actions(patterns):
    actions = []
    for p in patterns:
        kind = action_kind(p)
        if kind is None:
            continue

        tool = p.get("tool", "unknown")
        category = p.get("error_category", "other")
        count = int(p.get("count", 0))
        models = p.get("models", [])
        model_count = int(p.get("model_count", 0))
        severity = p.get("severity", "low")
        score = (count * severity_weights.get(severity, 1)) + (model_count * 3)

        tag = f"session-miner:{tool}:{category}"
        title = f"session-miner: reduce {tool} {category} failures"
        why = "Cross-model recurring failure pattern" if model_count >= 2 else "High-impact outlier requiring harness hardening"

        rule_breakdown = p.get(RULE_BREAKDOWN_KEY) or []
        breakdown_lines = []
        if rule_breakdown:
            breakdown_lines.append("")
            breakdown_lines.append("## Top Policy Rule Breakdown")
            for item in rule_breakdown[:5]:
                breakdown_lines.append(f"- `{item['rule']}` ({item['count']}x)")

        body = "\n".join([
            "## Summary",
            f"- Source: session-miner feedback loop ({kind} lane)",
            f"- Pattern: `{tool}:{category}`",
            f"- Frequency: {count}",
            f"- Models affected: {model_count} ({', '.join(models) if models else 'unknown'})",
            f"- Severity: {severity}",
            *breakdown_lines,
            "",
            "## Why This Matters",
            f"- {why}",
            "- Improvements should remain model-agnostic: fix the harness/process, not a model-specific workaround.",
            "",
            "## Suggested Actions",
            "- Add or tighten preventive guidance in prompts/scripts",
            "- Add/expand validation checks for this error class",
            "- Add regression verification for this failure mode",
            "",
            "## Verification",
            "- Re-run session-miner pulse and compare this pattern's frequency against baseline",
            "",
            f"Signal tag: `{tag}`",
        ])

        action_entry = {
            "title": title,
            "tag": tag,
            "kind": kind,
            "tool": tool,
            "error_category": category,
            "count": count,
            "models": models,
            "model_count": model_count,
            "severity": severity,
            "score": score,
            "body": body,
        }
        if rule_breakdown:
            action_entry[RULE_BREAKDOWN_KEY] = rule_breakdown
        actions.append(action_entry)

    actions.sort(key=lambda x: (-x["score"], -x["count"], x["title"]))
    return actions


actions = build_actions(errors)

metrics = {
    "generated_at": datetime.now(timezone.utc).isoformat(),
    "patterns": {
        f"{p.get('tool', 'unknown')}:{p.get('error_category', 'other')}": {
            "count": int(p.get("count", 0)),
            "model_count": int(p.get("model_count", 0)),
            "severity": p.get("severity", "low"),
        }
        for p in errors
    },
}

previous_metrics = {}
if metrics_path.exists():
    try:
        previous_metrics = json.loads(metrics_path.read_text())
    except (OSError, json.JSONDecodeError):
        previous_metrics = {}

previous_patterns = previous_metrics.get("patterns", {})
delta_lines = []
for key, cur in sorted(metrics["patterns"].items()):
    prev_count = int(previous_patterns.get(key, {}).get("count", 0))
    diff = cur["count"] - prev_count
    if diff != 0:
        trend = "increased" if diff > 0 else "decreased"
        delta_lines.append(f"- `{key}` {trend} by {abs(diff)} ({prev_count} -> {cur['count']})")

payload = {
    "generated_at": metrics["generated_at"],
    "total_actions": len(actions),
    "actions": actions,
    "delta": delta_lines,
}

actions_path.write_text(json.dumps(payload, indent=2), encoding="utf-8")
metrics_path.write_text(json.dumps(metrics, indent=2), encoding="utf-8")

lines = [
    "# Session Miner Feedback Actions",
    "",
    f"Generated: {metrics['generated_at']}",
    f"Total candidate actions: {len(actions)}",
    "",
    "## Candidate Actions",
]

if actions:
    for action in actions:
        lines.extend([
            f"- [{action['kind']}] {action['title']}",
            f"  - pattern: `{action['tool']}:{action['error_category']}`",
            f"  - count: {action['count']}, models: {action['model_count']}, severity: {action['severity']}",
            f"  - tag: `{action['tag']}`",
        ])
        for item in (action.get(RULE_BREAKDOWN_KEY) or [])[:5]:
            lines.append(f"  - rule: `{item['rule']}` ({item['count']}x)")
else:
    lines.append("- No action candidates matched current thresholds")

lines.extend(["", "## Pattern Delta Since Last Pulse"])
if delta_lines:
    lines.extend(delta_lines)
else:
    lines.append("- No count changes detected from previous pulse")

# Instruction candidates section
instruction_candidates = data.get("instruction_candidates", {})
total_candidates = sum(len(v) for v in instruction_candidates.values())
lines.extend(["", "## Instruction Candidates"])
if total_candidates > 0:
    lines.append(f"Total: {total_candidates} candidate(s) detected — review and add to instruction files as appropriate.")
    lines.append("")
    for target_file, candidates in sorted(instruction_candidates.items()):
        if not candidates:
            continue
        lines.append(f"### {target_file} ({len(candidates)} candidate(s))")
        for c in candidates[:10]:
            conf = c.get("confidence", 0)
            cat = c.get("category", "general")
            text = display_instruction_candidate_text(c)[:200].replace("\n", " ")
            session = c.get("session_title", "")[:60]
            lines.append(f"- [{conf:.0%} / {cat}] {text}")
            if session:
                lines.append(f"  _(from session: {session})_")
        if len(candidates) > 10:
            lines.append(f"- ... and {len(candidates) - 10} more (see compressed_signals.json)")
        lines.append("")
else:
    lines.append("- No instruction candidates detected in this pulse")

report_path.write_text("\n".join(lines) + "\n", encoding="utf-8")
print(f"Generated {len(actions)} action candidates")
print(f"Actions file: {actions_path}")
print(f"Report file: {report_path}")
print(f"Metrics baseline: {metrics_path}")
PY

	return $?
}

# add_store_counts <counts> — add one store's signal counts to the run total.
add_store_counts() {
	local counts="$1"
	local total="${_total_counts:-}"
	[[ -n "$total" ]] || total='{}'
	_total_counts=$(counts_add "$total" "$counts") || return 1
	return 0
}

# --- Main helpers ---

parse_since_ms() {
	local value="$1"
	if [[ "$value" =~ ^[0-9]{13}$ ]]; then
		printf '%s' "$value"
		return 0
	fi
	local pattern='^([0-9]+)(s|m|h|d)$'
	if [[ "$value" =~ $pattern ]]; then
		local amount="${BASH_REMATCH[1]}"
		local unit="${BASH_REMATCH[2]}"
		local multiplier=1
		case "$unit" in
		s) multiplier=1 ;;
		m) multiplier=60 ;;
		h) multiplier=3600 ;;
		d) multiplier=86400 ;;
		esac
		local now=0 since_epoch=0
		now=$(now_epoch)
		since_epoch=$((now - (amount * multiplier)))
		[[ "$since_epoch" -ge 0 ]] || since_epoch=0
		printf '%s' $((since_epoch * 1000))
		return 0
	fi
	log_error "Invalid --since value: ${value}; use epoch milliseconds or <number>[s|m|h|d]"
	return 1
}

# parse_args sets script-level command and pipeline options.
parse_args() {
	_db_override=""
	_dry_run=false
	_force=false
	_create_issues=false
	_status_only=false
	_json_output=false
	_since_override_ms=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--db)
			[[ $# -ge 2 ]] || return 1
			_db_override="$2"
			shift 2
			;;
		--dry-run)
			_dry_run=true
			shift
			;;
		--force)
			_force=true
			shift
			;;
		--create-issues)
			_create_issues=true
			shift
			;;
		--since)
			[[ $# -ge 2 ]] || return 1
			_since_override_ms=$(parse_since_ms "$2") || return 1
			shift 2
			;;
		--status)
			_status_only=true
			shift
			;;
		--json)
			_json_output=true
			shift
			;;
		*)
			log_error "Unknown argument: $1"
			return 1
			;;
		esac
	done
	if [[ "$_json_output" == true && "$_status_only" != true ]]; then
		log_error "--json currently requires --status"
		return 1
	fi
	return 0
}

sync_scripts() {
	mkdir -p "${MINER_DIR}"
	# Copy all Python modules from source to workspace (not just extract.py + compress.py).
	# Resilient to future refactoring: any new .py added to scripts/session-miner/ is
	# automatically deployed. Fixes regression from t1944 which added 5 helper modules
	# (extract_chunking.py, extract_errors.py, extract_git.py, extract_shared.py,
	# extract_steerage.py) without updating this copy logic. Ref: GH#18383.
	local _miner_src_dir="${EXTRACTOR_SRC%/*}"
	local _py_src
	local _py_dst
	for _py_src in "${_miner_src_dir}"/*.py; do
		[[ -f "${_py_src}" ]] || continue
		_py_dst="${MINER_DIR}/$(basename "${_py_src}")"
		if [[ ! -f "${_py_dst}" || "${_py_src}" -nt "${_py_dst}" ]]; then
			cp "${_py_src}" "${_py_dst}"
		fi
	done
	# Per-harness reader adapters live in the readers/ subpackage (GH#42118).
	if [[ -d "${_miner_src_dir}/readers" ]]; then
		mkdir -p "${MINER_DIR}/readers"
		for _py_src in "${_miner_src_dir}/readers"/*.py; do
			[[ -f "${_py_src}" ]] || continue
			_py_dst="${MINER_DIR}/readers/$(basename "${_py_src}")"
			if [[ ! -f "${_py_dst}" || "${_py_src}" -nt "${_py_dst}" ]]; then
				cp "${_py_src}" "${_py_dst}"
			fi
		done
	fi
	if [[ -f "$COMPRESSOR_SRC" ]]; then
		_py_dst="${MINER_DIR}/compress.py"
		if [[ ! -f "$_py_dst" || "$COMPRESSOR_SRC" -nt "$_py_dst" ]]; then
			cp "$COMPRESSOR_SRC" "$_py_dst"
		fi
	fi
	return 0
}

# validate_db_size checks the DB is large enough to mine.
# Prints the db_path on success; returns 1 if too small or not found.
validate_db_size() {
	local db_path="$1"
	local db_size
	db_size=$(_file_size_bytes "${db_path}")
	if [[ "${db_size}" -lt 1000 ]]; then
		log_info "Database too small (${db_size} bytes). Nothing to mine."
		return 1
	fi
	return 0
}

# run_pipeline runs extraction + compression and verifies output.
# Sets _output_dir, _compressed_file, _feedback_actions_file,
# _feedback_report_file, _feedback_metrics_file on success.
validate_compressed_metadata() {
	local compressed_file="$1"
	local since_ms="$2"
	jq -e --arg since "$since_ms" '
		.stats.extraction_metadata as $metadata
		| ($metadata | type) == "object"
		and ($metadata | has("window_start_ms"))
		and ($metadata | has("source_high_water_ms"))
		and (if $since == "" then $metadata.window_start_ms == null else $metadata.window_start_ms == ($since | tonumber) end)
		and (($metadata.source_high_water_ms == null) or (($metadata.source_high_water_ms | type) == "number"))
	' "$compressed_file" >/dev/null 2>&1
	return $?
}

run_pipeline() {
	local db_path="$1"
	local since_ms="$2"
	local primary="${3:-true}"
	_pipeline_error_class=""
	local extractor_help=""
	extractor_help=$(python3 "$EXTRACTOR" --help 2>&1) || extractor_help=""
	if ! grep -q -- '--since-ms' <<<"$extractor_help"; then
		log_error "Extractor does not expose the required --since-ms capability"
		_pipeline_error_class="extractor_capability_missing"
		return 1
	fi

	# One pulse_* directory per run; per-project stores nest inside it so
	# cleanup_old_pulses retention still counts runs, not stores.
	if [[ -z "${_run_dir:-}" ]]; then
		local run_ts
		run_ts=$(date +%Y%m%d_%H%M%S)
		_run_dir=$(mktemp -d "${MINER_DIR}/pulse_${run_ts}.XXXXXX") || {
			_run_dir=""
			_pipeline_error_class="output_directory_failed"
			return 1
		}
		_output_dir="$_run_dir"
	else
		_output_dir=$(mktemp -d "${_run_dir}/store.XXXXXX") || {
			_pipeline_error_class="output_directory_failed"
			return 1
		}
	fi

	local extract_output
	extract_output=$(run_extraction "$db_path" "$_output_dir" "$since_ms" 2>&1) || {
		log_error "Extraction failed: ${extract_output}"
		_pipeline_error_class="extraction_failed"
		return 1
	}

	local chunks_dir
	chunks_dir=$(first_chunks_dir "$_output_dir") || chunks_dir=""
	if [[ -z "${chunks_dir}" ]]; then
		log_error "No chunks directory found in ${_output_dir}"
		_pipeline_error_class="extraction_output_missing"
		return 1
	fi

	run_compression "${chunks_dir}" 2>&1 || {
		log_error "Compression failed"
		_pipeline_error_class="compression_failed"
		return 1
	}

	_compressed_file="${_output_dir}/compressed_signals.json"
	local feedback_dir="$MINER_DIR"
	[[ "$primary" == true ]] || feedback_dir="$_output_dir"
	_feedback_actions_file="${feedback_dir}/feedback_actions.json"
	_feedback_report_file="${feedback_dir}/feedback_actions.md"
	_feedback_metrics_file="${feedback_dir}/feedback_metrics.json"

	if [[ ! -f "${_compressed_file}" ]]; then
		log_error "Compressed signals file not produced at ${_compressed_file}"
		_pipeline_error_class="compression_output_missing"
		return 1
	fi
	if ! validate_compressed_metadata "$_compressed_file" "$since_ms"; then
		log_error "Compressed output lacks compatible extraction watermark metadata"
		_pipeline_error_class="watermark_validation_failed"
		return 1
	fi
	_new_watermark_ms=$(jq -r '.stats.extraction_metadata.source_high_water_ms // empty' "$_compressed_file") || _new_watermark_ms=""
	_counts_json=$(jq -c '{
		steerage: ([.steerage // {} | .[] | length] | add // 0),
		errors: ((.errors.patterns // []) | length),
		instruction_candidates: ([.instruction_candidates // {} | .[] | length] | add // 0),
		actuated: 0
	}' "$_compressed_file") || {
		_pipeline_error_class="count_validation_failed"
		return 1
	}
	return 0
}

# output_results prints summary and feedback, optionally creates issues,
# and records the pulse timestamp when not in dry-run mode.
output_results() {
	local dry_run="$1"

	local summary
	summary=$(generate_summary "${_compressed_file}" 2>&1)

	local feedback_output
	feedback_output=$(generate_feedback_actions "${_compressed_file}" "${_feedback_actions_file}" "${_feedback_report_file}" "${_feedback_metrics_file}" 2>&1) || {
		log_error "Feedback action generation failed: ${feedback_output}"
		return 1
	}

	if [[ "${dry_run}" == true ]]; then
		echo "--- DRY RUN ---"
		echo "${summary}"
		echo "${feedback_output}"
		echo "--- Would evaluate qualified role-routed actuation candidates ---"
	else
		echo "${summary}"
		echo "${feedback_output}"
		log_info "Pulse complete. Output: ${_output_dir}"
		log_info "Compressed signals: ${_compressed_file}"
		log_info "Feedback actions: ${_feedback_actions_file}"
		log_info "Feedback report: ${_feedback_report_file}"
		log_info "Run 'opencode run --dir ~/Git/REPO --title \"Session miner analysis\" \"Analyse ${_compressed_file} against the current harness and suggest improvements\"' for deep analysis."
	fi
	return 0
}

# _actuation_fingerprints and _actuation_status accumulate across the stores of
# one run (initialised in main), so a later store never re-files a candidate an
# earlier store already actuated (GH#41134).
run_actuation() {
	local since_ms="$1"
	[[ "$_create_issues" == true ]] || return 0
	[[ "$_dry_run" != true ]] || return 0
	[[ -x "$ACTUATION_HELPER" && -f "$REPOS_JSON" ]] || return 1

	local known_fingerprints='[]'
	known_fingerprints=$(state_existing_json | jq -c --argjson run "$_actuation_fingerprints" \
		'(.fingerprints // []) + $run | unique') || known_fingerprints='[]'
	local framework_entry='{}' framework_path="" framework_slug="" framework_signals="" result="" receipts='[]'
	framework_entry=$(jq -c '
		[.initialized_repos[]? | select(.slug == "marcusquinn/aidevops" and .role == "maintainer")]
		| if length == 1 then .[0] else {} end
	' "$REPOS_JSON" 2>/dev/null) || framework_entry='{}'
	framework_path=$(printf '%s' "$framework_entry" | jq -r '.path // ""') || framework_path=""
	framework_slug=$(printf '%s' "$framework_entry" | jq -r '.slug // ""') || framework_slug=""
	if [[ -z "$framework_slug" ]]; then
		_actuation_status="skipped_no_framework_registration"
		_counts_json=$(printf '%s' "$_counts_json" | jq -c '.actuated = 0') || return 1
		return 0
	fi
	[[ -n "$framework_path" && -d "$framework_path" ]] || return 1
	framework_signals=$(run_repo_scoped_pipeline "$_db_path" "$framework_path" "$framework_slug" "$since_ms") || return 1
	validate_compressed_metadata "$framework_signals" "$since_ms" || return 1
	result=$("$ACTUATION_HELPER" maintainer --signals "$framework_signals" --repos "$REPOS_JSON" \
		--known-fingerprints "$known_fingerprints") || return 1
	receipts=$(printf '%s' "$result" | jq -c '.fingerprints // []') || return 1
	_actuation_fingerprints=$(printf '%s' "$_actuation_fingerprints" | jq -c --argjson receipts "$receipts" '. + $receipts | unique') || return 1

	local contributor_entry=""
	while IFS= read -r contributor_entry; do
		[[ -n "$contributor_entry" ]] || continue
		local slug="" repo_dir="" scoped_signals=""
		slug=$(printf '%s' "$contributor_entry" | jq -r '.slug') || return 1
		repo_dir=$(printf '%s' "$contributor_entry" | jq -r '.path // ""') || return 1
		[[ -n "$repo_dir" && -d "$repo_dir" ]] || return 1
		scoped_signals=$(run_repo_scoped_pipeline "$_db_path" "$repo_dir" "$slug" "$since_ms") || return 1
		validate_compressed_metadata "$scoped_signals" "$since_ms" || return 1
		result=$("$ACTUATION_HELPER" contributor --signals "$scoped_signals" --repos "$REPOS_JSON" --slug "$slug") || return 1
		receipts=$(printf '%s' "$result" | jq -c '.fingerprints // []') || return 1
		_actuation_fingerprints=$(printf '%s' "$_actuation_fingerprints" | jq -c --argjson receipts "$receipts" '. + $receipts | unique') || return 1
	done < <(jq -c '.initialized_repos[]? | select(.maintenance != false and .pulse == true and .role == "contributor")' "$REPOS_JSON" 2>/dev/null)

	_counts_json=$(printf '%s' "$_counts_json" | jq -c --argjson count "$(printf '%s' "$_actuation_fingerprints" | jq 'length')" '.actuated = $count') || return 1
	return 0
}

cleanup_old_pulses() {
	local old_dirs
	# head -n -7 is GNU-only; use awk to keep all except the last 7 (newest) entries
	old_dirs=$(find "${MINER_DIR}" -maxdepth 1 -type d -name "pulse_*" | sort | awk -v n=7 '{a[NR]=$0} END{for(i=1;i<=NR-n;i++) print a[i]}' 2>/dev/null || true)
	if [[ -n "${old_dirs}" ]]; then
		echo "${old_dirs}" | while read -r dir; do
			rm -rf "${dir}"
		done
		log_info "Cleaned up old pulse directories"
	fi
	return 0
}

record_failed_run() {
	local error_class="$1"
	local started_epoch="$2"
	local status="${3:-failed}"
	local ended_epoch=0 duration=0 counts='{}'
	ended_epoch=$(now_epoch)
	duration=$((ended_epoch - started_epoch))
	[[ "$duration" -ge 0 ]] || duration=0
	if [[ -n "${_counts_json:-}" ]]; then
		counts="$_counts_json"
	else
		counts=$(state_existing_json | jq -c '.counts // {}') || counts='{}'
	fi
	if [[ "${_dry_run:-false}" != true ]]; then
		state_write "$status" "$error_class" "$duration" "$counts" keep '[]' false || true
	fi
	return 0
}

# --- Main ---

main() {
	parse_args "$@" || return 1
	if ! [[ "$MIN_INTERVAL" =~ ^[0-9]+$ && "$MIN_INTERVAL" -gt 0 ]]; then
		log_error "SESSION_MINER_INTERVAL must be a positive integer"
		return 1
	fi
	if [[ "$_status_only" == true ]]; then
		print_status "$_json_output"
		return $?
	fi

	sync_scripts

	# Check interval (skip if too recent, unless forced)
	if [[ "${_force}" != true ]]; then
		if ! check_interval; then
			local existing_counts='{}'
			existing_counts=$(state_existing_json | jq -c '.counts // {}') || existing_counts='{}'
			[[ "$_dry_run" == true ]] || state_write not_due "" 0 "$existing_counts" keep '[]' false
			return 0
		fi
	fi

	# Acquire lock
	check_lock || return 0
	trap release_lock EXIT
	local started_epoch=0
	started_epoch=$(now_epoch)
	local existing_counts='{}'
	existing_counts=$(state_existing_json | jq -c '.counts // {}') || existing_counts='{}'
	[[ "$_dry_run" == true ]] || state_write running "" 0 "$existing_counts" keep '[]' false || return 1

	# Find and validate database
	local db_path
	db_path=$(detect_db "${_db_override}") || {
		record_failed_run database_unavailable "$started_epoch"
		return 1
	}
	log_info "Using database: ${db_path}"

	_run_dir=""
	_actuation_fingerprints='[]'
	_actuation_status="healthy"
	_store_watermarks='{}'
	_total_counts=""
	_primary_watermark=""
	_stores_total=0
	_stores_mined=0
	_stores_failed=0
	local primary_since=""
	primary_since=$(store_since "$(store_key "$db_path")" true "")

	# The shared (or --db) store keeps its historical failure semantics.
	if ! mine_store "$db_path" true "$primary_since"; then
		local status=failed
		[[ "$_store_error_class" != actuation_deferred ]] || status=deferred
		record_failed_run "$_store_error_class" "$started_epoch" "$status"
		return 1
	fi
	[[ -n "$_db_override" ]] || mine_interactive_stores "$db_path" "$primary_since"
	[[ -n "$_db_override" ]] || mine_native_harnesses "$primary_since"
	[[ -n "$_db_override" ]] || mine_external_store "$db_path" "$primary_since"
	[[ "$_dry_run" == true ]] || write_run_state "$started_epoch" || return 1

	cleanup_old_pulses

	return 0
}

# native_harness_list — the native harnesses to mine (space separated); empty
# disables native mining. Default: Antigravity (App + CLI) and Claude Code.
native_harness_list() {
	printf '%s' "${SESSION_MINER_NATIVE_HARNESSES-antigravity claude-code}"
	return 0
}

# GH#42118: mine each present non-OpenCode harness through its native reader
# (read-only, no mirror DB). Every harness has its own "harness:<name>"
# watermark; an absent harness is skipped and a failing one keeps its boundary
# without blocking the others.
mine_native_harnesses() {
	local primary_since="$1"
	local list="" harness="" ref="" since=""
	local -a harnesses=()
	list=$(native_harness_list)
	[[ -n "$list" ]] || return 0
	extractor_supports_harness || return 0
	read -r -a harnesses <<<"$list"
	[[ "${#harnesses[@]}" -gt 0 ]] || return 0
	for harness in "${harnesses[@]}"; do
		ref="harness:${harness}"
		since="$_since_override_ms"
		[[ -n "$since" ]] || since=$(store_since "$ref" false "$primary_since")
		case "$(native_harness_probe "$harness" "$since")" in
		absent | error) continue ;;
		esac
		if ! mine_store "$ref" false "$primary_since"; then
			_stores_failed=$((_stores_failed + 1))
			pin_store_boundary "$ref" "$primary_since"
			log_error "Harness ${harness} skipped (${_store_error_class}); its watermark is unchanged"
		fi
	done
	return 0
}

# t19628/GH#42117 (Option B, deprecated by GH#42118): sync external harness
# transcripts (Antigravity App + CLI) into an aidevops-owned mirror DB
# (`external-sessions.db`) and mine it through the existing pipeline with its
# own watermark. Native readers replace it whenever the deployed extractor
# supports --harness; SESSION_MINER_EXTERNAL_SYNC=1 keeps the mirror
# explicitly. An existing mirror is never deleted. Never touches live
# opencode.db. Fail-open when external harnesses are absent or sync fails.
mine_external_store() {
	local primary_db="$1"
	local primary_since="$2"
	local ingestor="${MINER_DIR}/ingest_external.py"
	local external_db="${SESSION_MINER_EXTERNAL_DB:-${MINER_DIR}/external-sessions.db}"
	[[ "${SESSION_MINER_EXTERNAL_SYNC:-1}" != "0" ]] || return 0
	if [[ "${SESSION_MINER_EXTERNAL_SYNC:-}" != "1" && -n "$(native_harness_list)" ]] && extractor_supports_harness; then
		log_info "external-sessions.db mirror retired: native harness readers are active (set SESSION_MINER_EXTERNAL_SYNC=1 to keep it)"
		return 0
	fi
	[[ -f "$ingestor" ]] || return 0
	if ! command -v python3 >/dev/null 2>&1; then
		log_error "External session sync skipped: python3 not available"
		return 0
	fi
	if ! python3 "$ingestor" --out-db "$external_db" >/dev/null; then
		log_error "External session mirror sync failed; skipping ${external_db}"
		return 0
	fi
	[[ -f "$external_db" && ! "$external_db" -ef "$primary_db" ]] || return 0
	if ! mine_store "$external_db" false "$primary_since"; then
		_stores_failed=$((_stores_failed + 1))
		pin_store_boundary "$external_db" "$primary_since"
		log_error "External store ${external_db} skipped (${_store_error_class}); its watermark is unchanged"
	fi
	return 0
}

# GH#41134: also mine each per-project interactive store beside the primary
# <db>. A failing store keeps its own watermark and is retried next run.
mine_interactive_stores() {
	local db_path="$1"
	local primary_since="$2"
	local store=""
	if ! declare -F opencode_db_inventory >/dev/null; then
		# No store was attempted, so store totals stay unchanged.
		log_error "opencode-db-inventory-lib.sh not found in ${SCRIPT_DIR}; per-project stores were not mined"
		return 0
	fi
	while IFS= read -r -d '' store; do
		[[ ! "$store" -ef "$db_path" ]] || continue
		if ! mine_store "$store" false "$primary_since"; then
			_stores_failed=$((_stores_failed + 1))
			pin_store_boundary "$store" "$primary_since"
			log_error "Store ${store} skipped (${_store_error_class}); its watermark is unchanged"
		fi
	done < <(opencode_db_inventory "$db_path")
	# Also mine the isolated OpenCode 2 database when present and not excluded
	# by an explicit test-scoped OPENCODE_INTERACTIVE_ROOT without V2 overrides.
	local v2_store=""
	if [[ -z "${OPENCODE_INTERACTIVE_ROOT:-}" || -n "${AIDEVOPS_OPENCODE_V2_DATA_HOME:-}${AIDEVOPS_OPENCODE_V2_ROOT:-}" ]]; then
		if declare -F opencode_db_v2_path >/dev/null 2>&1; then
			v2_store=$(opencode_db_v2_path || true)
		else
			local v2_data="${AIDEVOPS_OPENCODE_V2_DATA_HOME:-${AIDEVOPS_OPENCODE_V2_ROOT:+${AIDEVOPS_OPENCODE_V2_ROOT}/data}}"
			v2_data="${v2_data:-${HOME}/.aidevops/runtimes/opencode-v2/data}"
			local v2_candidate="${v2_data}/opencode/opencode.db"
			[[ -f "$v2_candidate" && ! -L "$v2_candidate" ]] && v2_store="$v2_candidate"
		fi
	fi
	if [[ -n "$v2_store" && ! "$v2_store" -ef "$db_path" ]]; then
		if ! mine_store "$v2_store" false "$primary_since"; then
			_stores_failed=$((_stores_failed + 1))
			pin_store_boundary "$v2_store" "$primary_since"
			log_error "Store ${v2_store} skipped (${_store_error_class}); its watermark is unchanged"
		fi
	fi
	return 0
}

# pin_store_boundary <db> <fallback_since> — after a failed attempt, record the
# boundary the store was mined from. A saved watermark is re-recorded as is; a
# new store pins its first fallback so a later, advanced primary watermark does
# not skip the interval it never finished mining. An unbounded first attempt
# pins 0, which stays unbounded (every timestamp is newer).
pin_store_boundary() {
	local db_path="$1"
	local fallback_since="$2"
	local key="" boundary=""
	key=$(store_key "$db_path")
	boundary=$(store_since "$key" false "$fallback_since")
	[[ -n "$boundary" ]] || boundary=0
	[[ "$boundary" =~ ^[0-9]+$ ]] || return 0
	_store_watermarks=$(printf '%s' "$_store_watermarks" | jq -c --arg key "$key" --argjson value "$boundary" \
		'. + {($key): $value}') || return 1
	return 0
}

# write_run_state <started_epoch> — persist the completed run across all stores.
write_run_state() {
	local started_epoch="$1"
	local ended_epoch=0 duration=0 watermark="$_primary_watermark" counts="$_total_counts" stores_json='{}'
	ended_epoch=$(now_epoch)
	duration=$((ended_epoch - started_epoch))
	[[ "$duration" -ge 0 ]] || duration=0
	[[ -n "$watermark" ]] || watermark=keep
	if [[ -z "$counts" ]]; then
		# Every store replayed an already-mined interval: keep reported counts.
		counts=$(state_existing_json | jq -c '.counts // {}') || counts='{}'
	else
		counts=$(printf '%s' "$counts" | jq -c --argjson fingerprints "$_actuation_fingerprints" \
			'.actuated = ($fingerprints | length)') || return 1
	fi
	stores_json=$(jq -cn --argjson watermarks "$_store_watermarks" \
		--argjson total "$_stores_total" --argjson mined "$_stores_mined" --argjson failed "$_stores_failed" \
		'{source_watermarks_ms: $watermarks, stores: {total: $total, mined: $mined, failed: $failed}}') || return 1
	state_write "$_actuation_status" "" "$duration" "$counts" "$watermark" "$_actuation_fingerprints" true "$stores_json" || return 1
	return 0
}

# mine_store <db> <primary> <fallback_since> — extract, report and actuate one
# store. Repo-scoped extraction and redaction run per store, unchanged. Its
# watermark is recorded only after its extraction validated and its actuation
# succeeded. Sets _store_error_class on failure.
mine_store() {
	local db_path="$1"
	local primary="$2"
	local fallback_since="$3"
	local key="" since_ms="" watermark="" replayed=false
	_store_error_class=""
	_stores_total=$((_stores_total + 1))
	key=$(store_key "$db_path")
	if [[ "$db_path" != harness:* ]] && ! validate_db_size "$db_path"; then
		add_store_counts '{"steerage":0,"errors":0,"instruction_candidates":0}' || return 1
		return 0
	fi
	since_ms="$_since_override_ms"
	[[ -n "$since_ms" ]] || since_ms=$(store_since "$key" "$primary" "$fallback_since")
	_db_path="$db_path"
	_counts_json=""
	_new_watermark_ms=""
	if store_unchanged_since "$db_path" "$since_ms"; then
		# Same outcome as a replayed interval, without the full scan.
		log_info "No new data in ${db_path} since ${since_ms}; extraction skipped"
		replayed=true
	else
		[[ "$primary" == true ]] || log_info "Mining interactive store: ${db_path}"
		run_pipeline "$db_path" "$since_ms" "$primary" || {
			_store_error_class="${_pipeline_error_class:-pipeline_failed}"
			return 1
		}
		[[ -z "$since_ms" || "$_new_watermark_ms" != "$since_ms" ]] || replayed=true
		# Generate local reports before any network write.
		output_results "${_dry_run}" || {
			_store_error_class=report_generation_failed
			return 1
		}
	fi
	if [[ "$replayed" != true ]]; then
		run_actuation "$since_ms" || {
			_store_error_class=actuation_deferred
			return 1
		}
		add_store_counts "$_counts_json" || return 1
	fi

	watermark="$_new_watermark_ms"
	[[ -n "$watermark" ]] || watermark="$since_ms"
	if [[ "$watermark" =~ ^[0-9]+$ ]]; then
		_store_watermarks=$(printf '%s' "$_store_watermarks" | jq -c --arg key "$key" --argjson value "$watermark" \
			'. + {($key): $value}') || return 1
	fi
	[[ "$primary" != true ]] || _primary_watermark="$watermark"
	_stores_mined=$((_stores_mined + 1))
	return 0
}

main "$@"
