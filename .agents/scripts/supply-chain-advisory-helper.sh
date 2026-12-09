#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
readonly SCRIPT_DIR
# shellcheck source=shared-constants.sh
source "$SCRIPT_DIR/shared-constants.sh" || true

[[ -z "${RED+x}" ]] && RED='\033[0;31m'
[[ -z "${GREEN+x}" ]] && GREEN='\033[0;32m'
[[ -z "${YELLOW+x}" ]] && YELLOW='\033[1;33m'
[[ -z "${BLUE+x}" ]] && BLUE='\033[0;34m'
[[ -z "${NC+x}" ]] && NC='\033[0m'

readonly ADVISORY_ID="keyv-shaihulud-2026-08"
readonly IOC_LIST_UPDATED="2026-08-07"
readonly IOC_LIST_STALE_DAYS=30
readonly OSV_MODE_OFFLINE="offline"
readonly OSV_STATUS_SKIPPED="skipped"
readonly OSV_VAL_UNKNOWN="unknown"
readonly ADVISORIES_DIR="${HOME}/.aidevops/advisories"
readonly DISMISSED_FILE="${ADVISORIES_DIR}/dismissed.txt"
readonly IOC_PATTERN='@tanstack/setup|github:tanstack/router#79ac49eedf774dd4b0cfa308722bc463cfe5885c|router_init\.js|tanstack_runner\.js|gh-token-monitor|com\.user\.gh-token-monitor|IfYouRevokeThisTokenItWillWipeTheComputerOfTheOwner|IfYouBlockThisAPIKeyItWillCrashTheLiveProductionServersOfAllThirdPartyClients|api\.masscan\.cloud|git-tanstack\.com|filev2\.getsession\.org|seed[123]\.getsession\.org|npm-cache\.com|pypi-get\.com|js-mirror\.com|tmp\.dpkg_14527\.lock|bun-dl-[[:alnum:]_.-]+|bun-v1\.3\.13([^0-9]|$)|Bun/1\.3\.13([^0-9]|$)|"preinstall"[[:space:]]*:[[:space:]]*"node setup\.mjs"'
readonly AFFECTED_PATTERN='((keyv@?6\.0\.0|flat-cache@?6\.1\.24|file-entry-cache@?11\.1\.6|cacheable-request@?13\.0\.20|cacheable@?2\.5\.1|cache-manager@?7\.2\.10|ecto@?5\.0\.1)|(@cacheable/memory@?2\.2\.1|@cacheable/node-cache@?3\.1\.2|@cacheable/utils@?2\.5\.1|@cacheable/net@?2\.1\.1)|(@tanstack/(router-utils|router-core|arktype-adapter|eslint-plugin-router|eslint-plugin-start|history|nitro-v2-vite-plugin|react-router|react-router-devtools|react-router-ssr-query|react-start|react-start-client|react-start-rsc|react-start-server|router-cli|router-devtools|router-devtools-core|router-generator|router-plugin|router-ssr-query-core|router-vite-plugin|solid-router|solid-router-devtools|solid-router-ssr-query|solid-start|solid-start-client|solid-start-server|start-client-core|start-fn-stubs|start-plugin-core|start-server-core|start-static-server-functions|start-storage-context|valibot-adapter|virtual-file-routes|vue-router|vue-router-devtools|vue-router-ssr-query|vue-start|vue-start-client|vue-start-server|zod-adapter)|@opensearch-project/opensearch|@mistralai/mistralai|safe-action|cmux-agent-mcp|nextmove-mcp|git-git-git|git-branch-selector)@?(1\.161\.11|1\.161\.14|1\.169\.5|1\.169\.8|1\.166\.12|1\.166\.15|1\.161\.9|1\.161\.12|0\.0\.4|0\.0\.7|1\.154\.12|1\.154\.15|1\.166\.16|1\.166\.19|1\.166\.18|1\.167\.68|1\.167\.71|1\.166\.51|1\.166\.54|0\.0\.47|0\.0\.50|1\.166\.55|1\.166\.58|1\.166\.46|1\.166\.49|1\.167\.6|1\.167\.9|1\.166\.45|1\.166\.48|1\.167\.38|1\.167\.41|1\.168\.3|1\.168\.6|1\.166\.53|1\.166\.56|1\.167\.65|1\.167\.33|1\.167\.36|1\.166\.44|1\.166\.47|1\.166\.38|1\.166\.41|1\.161\.10|1\.161\.13|1\.167\.61|1\.167\.64|1\.166\.50|1\.166\.57|3\.6\.2|2\.2\.3|2\.2\.4|0\.8\.3|0\.8\.4|0\.1\.[3-8]|1\.0\.(8|9|10|12)|1\.3\.(3|4|5|7)))([^0-9]|$)'
readonly MALWARE_SHA256_PATTERN='^(54dc7ea54a1317cca0e890a2770630cf7fa6c97813e0cb9d2caa93012b350668|fd3ca4007b225fdf8de7af4345a19179d5efa8c4bb9205f88cda806e5684b1eb|9fc2570b7cef51c1b8df116d144d11ff4096357be7d2c4c6367cfc2509cf1bcc)$'
SCAN_PATH_FINDINGS=0
SCAN_HASH_FINDINGS=0
SCAN_OSV_FINDINGS=0
SCAN_OSV_STATUS="none"
SCAN_OSV_REASON=""
SCAN_OSV_DB_STATUS=""

is_known_safe_ioc_self_reference() {
	local hit_line="$1"
	local hit_path="${hit_line%%:*}"

	case "$hit_path" in
	.agents/reference/npm-supply-chain-response.md | */.agents/reference/npm-supply-chain-response.md | .agents/scripts/supply-chain-advisory-helper.sh | */.agents/scripts/supply-chain-advisory-helper.sh | .agents/scripts/tests/test-supply-chain-advisory-helper.sh | */.agents/scripts/tests/test-supply-chain-advisory-helper.sh)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

print_usage() {
	cat <<EOF
Usage: $(basename "$0") <command> [path...]

Commands:
  scan [path...]       Scan repos.json repositories and ~/Git, or explicit paths
  startup-check        Emit one-line nudge when advisory is not dismissed
  dismiss              Dismiss the active Shai-Hulud advisory
  help                 Show this help

The scan is read-only. It does not install packages, revoke tokens, or delete files.
EOF
	return 0
}

ensure_advisory() {
	mkdir -p "$ADVISORIES_DIR"
	local advisory_file="${ADVISORIES_DIR}/${ADVISORY_ID}.advisory"
	if [[ ! -f "$advisory_file" ]]; then
		cat >"$advisory_file" <<EOF
[SECURITY ADVISORY] Keyv / Shai-Hulud npm compromise — run \`aidevops security supply-chain scan\`

Dismiss after scanning and mitigating: aidevops security dismiss ${ADVISORY_ID}
EOF
	fi
	return 0
}

is_dismissed() {
	if [[ -f "$DISMISSED_FILE" ]] && grep -qxF "$ADVISORY_ID" "$DISMISSED_FILE" 2>/dev/null; then
		return 0
	fi
	return 1
}

cmd_startup_check() {
	if is_dismissed; then
		echo ""
		return 0
	fi
	ensure_advisory
	echo "[SECURITY ADVISORY] Keyv/Shai-Hulud npm compromise: run \`aidevops security supply-chain scan\`; dismiss with \`aidevops security dismiss ${ADVISORY_ID}\` after mitigation."
	return 0
}

cmd_dismiss() {
	mkdir -p "$ADVISORIES_DIR"
	if ! is_dismissed; then
		printf '%s\n' "$ADVISORY_ID" >>"$DISMISSED_FILE"
	fi
	echo "Dismissed ${ADVISORY_ID}"
	return 0
}

collect_default_paths() {
	local repos_json="${HOME}/.config/aidevops/repos.json"
	if [[ -f "$repos_json" ]] && command -v jq >/dev/null 2>&1; then
		jq -r '.. | objects | .path? // empty' "$repos_json" 2>/dev/null | while IFS= read -r repo_path; do
			[[ -n "$repo_path" && -d "$repo_path" ]] && printf '%s\n' "$repo_path"
		done
	fi
	if command -v fd >/dev/null 2>&1 && [[ -d "${HOME}/Git" ]]; then
		fd -td -d 2 '^\.git$' "${HOME}/Git" 2>/dev/null | while IFS= read -r git_dir; do
			printf '%s\n' "${git_dir%/.git}"
		done
	elif [[ -d "${HOME}/Git" ]]; then
		echo -e "${YELLOW}[WARN]${NC} fd not installed; skipping automatic ~/Git repository discovery." >&2
	fi
	return 0
}

scan_path() {
	local target_path="$1"
	local findings=0
	local ioc_findings=0
	local ioc_self_references=0
	local rg_status=0
	local scan_error=0
	SCAN_PATH_FINDINGS=0
	if [[ ! -e "$target_path" ]]; then
		echo -e "${YELLOW}[WARN]${NC} Missing path: ${target_path}"
		return 0
	fi

	echo -e "${BLUE}Scanning:${NC} ${target_path}"
	if command -v rg >/dev/null 2>&1; then
		local ioc_output
		rg_status=0
		ioc_output=$(rg -nH --hidden --glob '!node_modules/.cache/**' --glob '!dist/**' --glob '!build/**' --glob '!.git/**' "$IOC_PATTERN" "$target_path") || rg_status=$?
		if [[ "$rg_status" -eq 0 ]]; then
			local hit_line
			while IFS= read -r hit_line; do
				[[ -z "$hit_line" ]] && continue
				if is_known_safe_ioc_self_reference "$hit_line"; then
					ioc_self_references=$((ioc_self_references + 1))
					continue
				fi
				printf '%s\n' "$hit_line"
				ioc_findings=$((ioc_findings + 1))
			done <<<"$ioc_output"
			if [[ "$ioc_findings" -gt 0 ]]; then
				findings=$((findings + 1))
			fi
			if [[ "$ioc_self_references" -gt 0 ]]; then
				echo -e "${YELLOW}[INFO]${NC} Ignored ${ioc_self_references} known-safe scanner self-reference IOC match(es)."
			fi
		elif [[ "$rg_status" -gt 1 ]]; then
			echo -e "${YELLOW}[WARN]${NC} ripgrep IOC scan failed for ${target_path} (exit ${rg_status})."
			scan_error="$rg_status"
		fi
		local affected_output
		rg_status=0
		affected_output=$(rg -nH --hidden --glob '!node_modules/**' --glob '!.git/**' --glob 'pnpm-lock.yaml' --glob 'package-lock.json' --glob 'yarn.lock' --glob 'bun.lock*' --glob 'package.json' "$AFFECTED_PATTERN" "$target_path") || rg_status=$?
		if [[ "$rg_status" -eq 0 ]]; then
			printf '%s\n' "$affected_output"
			findings=$((findings + 1))
		elif [[ "$rg_status" -gt 1 ]]; then
			echo -e "${YELLOW}[WARN]${NC} ripgrep affected-package scan failed for ${target_path} (exit ${rg_status})."
			scan_error="$rg_status"
		fi
	else
		echo -e "${YELLOW}[WARN]${NC} ripgrep not installed; install rg for supply-chain scans."
		return 127
	fi
	if [[ "$scan_error" -ne 0 ]]; then
		return "$scan_error"
	fi
	SCAN_PATH_FINDINGS="$findings"
	if [[ "$findings" -gt 0 ]]; then
		return 1
	fi
	return 0
}

hash_file_sha256() {
	local candidate_path="$1"
	if command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$candidate_path" | cut -d ' ' -f 1
		return 0
	fi
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$candidate_path" | cut -d ' ' -f 1
		return 0
	fi
	return 127
}

scan_malware_hashes() {
	local target_path="$1"
	local candidate_path=""
	local candidate_hash=""
	local findings=0
	local hash_status=0
	SCAN_HASH_FINDINGS=0
	while IFS= read -r candidate_path; do
		[[ -n "$candidate_path" ]] || continue
		hash_status=0
		candidate_hash=$(hash_file_sha256 "$candidate_path") || hash_status=$?
		[[ "$hash_status" -eq 0 ]] || return 2
		if [[ "$candidate_hash" =~ $MALWARE_SHA256_PATTERN ]]; then
			echo -e "${RED}[IOC]${NC} Known malware hash: ${candidate_path}"
			findings=$((findings + 1))
		fi
	done < <(rg --files --hidden --no-ignore --glob '!.git/**' --glob 'setup.mjs' --glob 'Math_Symbol.js' --glob 'math_init.js' "$target_path" 2>/dev/null)
	SCAN_HASH_FINDINGS="$findings"
	if [[ "$findings" -gt 0 ]]; then
		return 1
	fi
	return 0
}

check_home_persistence() {
	local findings=0
	local path
	for path in \
		"${HOME}/Library/LaunchAgents/com.user.gh-token-monitor.plist" \
		"${HOME}/.local/bin/gh-token-monitor.sh" \
		"${HOME}/.config/gh-token-monitor/token" \
		"${HOME}/.config/systemd/user/gh-token-monitor.service"; do
		if [[ -e "$path" ]]; then
			echo -e "${RED}[IOC]${NC} Persistence artifact present: ${path}"
			findings=$((findings + 1))
		fi
	done
	return "$findings"
}

_now_epoch() {
	if [[ -n "${AIDEVOPS_SUPPLY_CHAIN_NOW_EPOCH:-}" && "${AIDEVOPS_SUPPLY_CHAIN_NOW_EPOCH}" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$AIDEVOPS_SUPPLY_CHAIN_NOW_EPOCH"
		return 0
	fi
	date -u +%s
	return 0
}

_iso_date_to_epoch() {
	local iso_date="$1"
	local epoch=""
	epoch=$(date -j -u -f '%Y-%m-%dT%H:%M:%SZ' "${iso_date}T00:00:00Z" '+%s' 2>/dev/null) ||
		epoch=$(date -u -d "${iso_date}T00:00:00Z" '+%s' 2>/dev/null) ||
		return 1
	[[ "$epoch" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$epoch"
	return 0
}

_format_epoch_utc() {
	local epoch="$1"
	local formatted=""
	formatted=$(date -u -r "$epoch" '+%Y-%m-%d %H:%M UTC' 2>/dev/null) ||
		formatted=$(date -u -d "@${epoch}" '+%Y-%m-%d %H:%M UTC' 2>/dev/null) ||
		return 1
	printf '%s\n' "$formatted"
	return 0
}

report_ioc_freshness() {
	local now_epoch updated_epoch age_days
	now_epoch=$(_now_epoch) || now_epoch=0
	if updated_epoch=$(_iso_date_to_epoch "$IOC_LIST_UPDATED") && [[ "$now_epoch" -ge "$updated_epoch" ]]; then
		age_days=$(((now_epoch - updated_epoch) / 86400))
		if [[ "$age_days" -gt "$IOC_LIST_STALE_DAYS" ]]; then
			echo -e "${YELLOW}[WARN]${NC} Built-in host IOC list last updated ${IOC_LIST_UPDATED} (${age_days}d old, >${IOC_LIST_STALE_DAYS}d); host-only indicators may be stale."
		else
			echo -e "${BLUE}[INFO]${NC} Built-in host IOC list last updated ${IOC_LIST_UPDATED} (${age_days}d old)."
		fi
	else
		echo -e "${BLUE}[INFO]${NC} Built-in host IOC list last updated ${IOC_LIST_UPDATED}."
	fi
	return 0
}

_target_has_lockfiles() {
	local target_path="$1"
	if [[ -f "$target_path" ]]; then
		local base
		base=$(basename "$target_path")
		case "$base" in
		package-lock.json | pnpm-lock.yaml | yarn.lock | bun.lock | requirements*.txt | poetry.lock | uv.lock)
			return 0
			;;
		*)
			return 1
			;;
		esac
	fi
	[[ -d "$target_path" ]] || return 1
	if command -v rg >/dev/null 2>&1; then
		local lock_files=""
		lock_files=$(rg --files --hidden --glob '!node_modules/**' --glob '!.git/**' \
			--glob 'package-lock.json' --glob 'pnpm-lock.yaml' --glob 'yarn.lock' \
			--glob 'bun.lock' --glob 'requirements*.txt' --glob 'poetry.lock' \
			--glob 'uv.lock' "$target_path" 2>/dev/null) || true
		[[ -n "$lock_files" ]] && return 0
	fi
	return 1
}

# Prints "<newest_epoch>|<utc_timestamp>|<age_days>" when an offline OSV all.zip DB exists.
_osv_find_offline_db() {
	local -a roots=()
	if [[ -n "${OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY:-}" ]]; then
		roots+=(
			"${OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY}/osv-scanner"
			"${OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY}/osv-scalibr"
			"${OSV_SCANNER_LOCAL_DB_CACHE_DIRECTORY}"
		)
	fi
	local xdg_cache="${XDG_CACHE_HOME:-${HOME}/.cache}"
	roots+=(
		"${xdg_cache}/osv-scanner"
		"${xdg_cache}/osv-scalibr"
		"${HOME}/Library/Caches/osv-scanner"
		"${HOME}/Library/Caches/osv-scalibr"
	)

	local newest_epoch=0
	local root db_file mtime
	for root in "${roots[@]}"; do
		[[ -d "$root" ]] || continue
		while IFS= read -r db_file; do
			[[ -f "$db_file" ]] || continue
			mtime=$(_file_mtime_epoch "$db_file" 2>/dev/null || echo "0")
			if [[ "$mtime" =~ ^[0-9]+$ && "$mtime" -gt "$newest_epoch" ]]; then
				newest_epoch="$mtime"
			fi
		done < <(find "$root" -maxdepth 3 -type f -name 'all.zip' 2>/dev/null)
	done

	[[ "$newest_epoch" -gt 0 ]] || return 1
	local formatted now_epoch age_days=0
	formatted=$(_format_epoch_utc "$newest_epoch") || formatted="$newest_epoch"
	now_epoch=$(_now_epoch) || now_epoch="$newest_epoch"
	if [[ "$now_epoch" -ge "$newest_epoch" ]]; then
		age_days=$(((now_epoch - newest_epoch) / 86400))
	fi
	printf '%s|%s|%s\n' "$newest_epoch" "$formatted" "$age_days"
	return 0
}

_osv_extract_mal_findings() {
	local json_file="$1"
	jq -r --arg unk "$OSV_VAL_UNKNOWN" '
		.results[]? as $res |
		$res.packages[]? as $pkg |
		($pkg.vulnerabilities // [])[]? as $v |
		(
			[
				(if (($v.id // "") | startswith("MAL-")) then $v.id else empty end),
				(($v.aliases // [])[]? | select(startswith("MAL-")))
			] | unique
		) as $mal_ids |
		select(($mal_ids | length) > 0) |
		$mal_ids[] as $mal_id |
		[
			($res.source.path // $unk),
			($pkg.package.name // $unk),
			($pkg.package.version // $unk),
			($pkg.package.ecosystem // $unk),
			$mal_id
		] | @tsv
	' "$json_file" 2>/dev/null | sort -u
}

_run_osv_command() {
	local osv_bin="$1"
	local target_path="$2"
	local mode="$3"
	local json_out="$4"
	local err_out="$5"
	local -a args=("scan" "source" "--no-resolve" "--format" "json")
	if [[ "$mode" == "$OSV_MODE_OFFLINE" ]]; then
		args+=("--offline" "--offline-vulnerabilities")
	fi
	if [[ -f "$target_path" ]]; then
		args+=("--lockfile" "$target_path")
	else
		args+=("-r" "$target_path")
	fi
	local rc=0
	"$osv_bin" "${args[@]}" >"$json_out" 2>"$err_out" || rc=$?
	return "$rc"
}

_osv_format_db_status() {
	local mode="$1"
	local offline_db_info="$2"
	if [[ "$mode" == "$OSV_MODE_OFFLINE" ]]; then
		local db_ts="$OSV_VAL_UNKNOWN" db_age="?"
		if [[ -n "$offline_db_info" ]]; then
			IFS='|' read -r _ db_ts db_age <<<"$offline_db_info"
		fi
		printf 'offline DB (%s, %sd old)\n' "$db_ts" "$db_age"
		return 0
	fi
	local now_epoch now_utc
	now_epoch=$(_now_epoch) || now_epoch=0
	now_utc=$(_format_epoch_utc "$now_epoch") || now_utc="now"
	printf 'live OSV API (%s)\n' "$now_utc"
	return 0
}

_osv_report_mal_json() {
	local target_path="$1"
	local json_out="$2"
	if [[ ! -s "$json_out" ]] || ! jq -e 'type == "object"' "$json_out" >/dev/null 2>&1; then
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="failed to parse osv-scanner JSON output"
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV lockfile check failed to parse JSON for ${target_path}."
		return 3
	fi
	local mal_hits=""
	if ! mal_hits=$(_osv_extract_mal_findings "$json_out"); then
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="failed to parse osv-scanner JSON output"
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV lockfile check failed to parse JSON for ${target_path}."
		return 3
	fi
	if [[ -z "$mal_hits" ]]; then
		return 0
	fi
	local src_path pkg_name pkg_ver pkg_eco mal_id findings=0
	while IFS=$'\t' read -r src_path pkg_name pkg_ver pkg_eco mal_id; do
		[[ -n "$mal_id" ]] || continue
		echo -e "${RED}[OSV-MAL]${NC} ${src_path}: ${pkg_name}@${pkg_ver} (${pkg_eco}) -> ${mal_id}"
		findings=$((findings + 1))
	done <<<"$mal_hits"
	SCAN_OSV_FINDINGS="$findings"
	SCAN_OSV_STATUS="findings"
	return 1
}

# Scans lockfiles under target_path using pinned osv-scanner and reports only OSV MAL-* hits.
# Returns: 0 (none or clean), 1 (MAL-* findings), 3 (unknown/skipped — never clean).
scan_osv_lockfiles() {
	local target_path="$1"
	local osv_bin="$2"
	local offline_db_info="$3"
	SCAN_OSV_FINDINGS=0
	SCAN_OSV_STATUS="none"
	SCAN_OSV_REASON=""
	SCAN_OSV_DB_STATUS=""

	if ! _target_has_lockfiles "$target_path"; then
		return 0
	fi
	if [[ -z "$osv_bin" || ! -x "$osv_bin" ]]; then
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="pinned osv-scanner not installed"
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV lockfile check skipped for ${target_path}: pinned osv-scanner not installed."
		return 3
	fi
	if ! command -v jq >/dev/null 2>&1; then
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="jq not installed"
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV lockfile check skipped for ${target_path}: jq not installed."
		return 3
	fi

	local json_out err_out
	json_out=$(mktemp) || {
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="mktemp failed"
		return 3
	}
	err_out=$(mktemp) || {
		rm -f "$json_out"
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="mktemp failed"
		return 3
	}

	local mode="online"
	[[ "${AIDEVOPS_SUPPLY_CHAIN_OSV_OFFLINE:-0}" == "1" ]] && mode="$OSV_MODE_OFFLINE"

	local osv_rc=0
	_run_osv_command "$osv_bin" "$target_path" "$mode" "$json_out" "$err_out" || osv_rc=$?
	if [[ "$mode" == "online" && "$osv_rc" -ne 0 && "$osv_rc" -ne 1 && "$osv_rc" -ne 128 && -n "$offline_db_info" ]]; then
		mode="$OSV_MODE_OFFLINE"
		osv_rc=0
		_run_osv_command "$osv_bin" "$target_path" "$OSV_MODE_OFFLINE" "$json_out" "$err_out" || osv_rc=$?
	fi

	if [[ "$osv_rc" -ne 0 && "$osv_rc" -ne 1 && "$osv_rc" -ne 128 ]]; then
		local err_summary
		err_summary=$(tail -n 1 "$err_out" 2>/dev/null || echo "exit ${osv_rc}")
		rm -f "$json_out" "$err_out"
		SCAN_OSV_STATUS="$OSV_STATUS_SKIPPED"
		SCAN_OSV_REASON="OSV query failed (${err_summary:-exit ${osv_rc}})"
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV lockfile check skipped/failed for ${target_path}: ${err_summary:-exit ${osv_rc}}"
		return 3
	fi

	SCAN_OSV_DB_STATUS=$(_osv_format_db_status "$mode" "$offline_db_info")
	local parse_rc=0
	if [[ "$osv_rc" -eq 1 ]]; then
		_osv_report_mal_json "$target_path" "$json_out" || parse_rc=$?
	fi
	rm -f "$json_out" "$err_out"
	if [[ "$parse_rc" -ne 0 ]]; then
		return "$parse_rc"
	fi
	SCAN_OSV_STATUS="clean"
	return 0
}

_report_offline_db_freshness() {
	local offline_db_info="$1"
	[[ -n "$offline_db_info" ]] || return 0
	local _db_epoch db_ts db_age
	IFS='|' read -r _db_epoch db_ts db_age <<<"$offline_db_info"
	if [[ "$db_age" =~ ^[0-9]+$ && "$db_age" -gt "$IOC_LIST_STALE_DAYS" ]]; then
		echo -e "${YELLOW}[WARN]${NC} Local offline OSV database last updated ${db_ts} (${db_age}d old, >${IOC_LIST_STALE_DAYS}d)."
	else
		echo -e "${BLUE}[INFO]${NC} Local offline OSV database detected (updated ${db_ts}, ${db_age}d old)."
	fi
	return 0
}

_print_scan_summary() {
	local total_findings="$1"
	local scan_errors="$2"
	local osv_scanned_targets="$3"
	local osv_skipped_targets="$4"
	local osv_skip_reason="$5"
	local osv_db_status="$6"
	local osv_bin="$7"

	if [[ "$total_findings" -gt 0 ]]; then
		echo -e "${RED}Potential supply-chain compromise indicators found.${NC}"
		echo "Isolate affected hosts before revoking tokens; then rotate credentials from a trusted machine."
		return 1
	fi
	if [[ "$scan_errors" -gt 0 ]]; then
		echo -e "${YELLOW}[WARN]${NC} Supply-chain scan incomplete due to ${scan_errors} scan error(s)."
		return 2
	fi
	if [[ "$osv_skipped_targets" -gt 0 ]]; then
		echo -e "${YELLOW}[UNKNOWN]${NC} OSV malicious-package lockfile check UNKNOWN/SKIPPED for ${osv_skipped_targets} path(s) (${osv_skip_reason:-unavailable})."
		if [[ -z "$osv_bin" ]]; then
			echo "Install pinned osv-scanner: security-helper.sh scanners install osv-scanner"
		fi
		echo -e "${YELLOW}No known Shai-Hulud indicators found in scanned paths (host IOC list: ${IOC_LIST_UPDATED}), but OSV lockfile check is UNKNOWN/SKIPPED.${NC}"
		return 2
	fi
	if [[ "$osv_scanned_targets" -gt 0 ]]; then
		echo -e "${GREEN}[OK]${NC} OSV malicious-package lockfile check clean across ${osv_scanned_targets} path(s) (${osv_db_status:-OSV})."
		echo -e "${GREEN}No known Shai-Hulud indicators or OSV MAL-* lockfile matches found in scanned paths.${NC}"
	else
		echo -e "${BLUE}[INFO]${NC} OSV lockfile check: no supported lockfiles found in scanned paths."
		echo -e "${GREEN}No known Shai-Hulud indicators found in scanned paths.${NC}"
	fi
	echo "Dismiss after any separate CI/log review: aidevops security dismiss ${ADVISORY_ID}"
	return 0
}

cmd_scan() {
	ensure_advisory
	report_ioc_freshness

	local osv_bin=""
	if [[ -x "${SCRIPT_DIR}/security-scanners-helper.sh" ]]; then
		osv_bin=$("${SCRIPT_DIR}/security-scanners-helper.sh" bin osv-scanner 2>/dev/null) || osv_bin=""
	fi
	local offline_db_info=""
	offline_db_info=$(_osv_find_offline_db 2>/dev/null) || offline_db_info=""
	_report_offline_db_freshness "$offline_db_info"

	local total_findings=0 scan_errors=0 scan_status=0
	local osv_scanned_targets=0 osv_skipped_targets=0 osv_skip_reason="" osv_db_status=""
	local paths=()
	if [[ "$#" -gt 0 ]]; then
		paths=("$@")
	else
		while IFS= read -r path; do
			paths+=("$path")
		done < <(collect_default_paths | sort -u)
	fi

	check_home_persistence || total_findings=$((total_findings + $?))
	local path
	if [[ "${#paths[@]}" -gt 0 ]]; then
		for path in "${paths[@]}"; do
			scan_path "$path" || {
				scan_status=$?
				if [[ "$scan_status" -eq 1 ]]; then
					total_findings=$((total_findings + SCAN_PATH_FINDINGS))
				else
					scan_errors=$((scan_errors + 1))
				fi
			}
			scan_malware_hashes "$path" || {
				scan_status=$?
				if [[ "$scan_status" -eq 1 ]]; then
					total_findings=$((total_findings + SCAN_HASH_FINDINGS))
				else
					scan_errors=$((scan_errors + 1))
				fi
			}
			scan_status=0
			scan_osv_lockfiles "$path" "$osv_bin" "$offline_db_info" || scan_status=$?
			if [[ "$scan_status" -eq 1 ]]; then
				total_findings=$((total_findings + SCAN_OSV_FINDINGS))
				osv_scanned_targets=$((osv_scanned_targets + 1))
				[[ -n "$SCAN_OSV_DB_STATUS" ]] && osv_db_status="$SCAN_OSV_DB_STATUS"
			elif [[ "$scan_status" -eq 3 ]]; then
				osv_skipped_targets=$((osv_skipped_targets + 1))
				[[ -z "$osv_skip_reason" && -n "$SCAN_OSV_REASON" ]] && osv_skip_reason="$SCAN_OSV_REASON"
			elif [[ "$SCAN_OSV_STATUS" == "clean" ]]; then
				osv_scanned_targets=$((osv_scanned_targets + 1))
				[[ -n "$SCAN_OSV_DB_STATUS" ]] && osv_db_status="$SCAN_OSV_DB_STATUS"
			fi
		done
	fi

	_print_scan_summary "$total_findings" "$scan_errors" "$osv_scanned_targets" \
		"$osv_skipped_targets" "$osv_skip_reason" "$osv_db_status" "$osv_bin"
	return $?
}

main() {
	local command="${1:-help}"
	shift || true
	case "$command" in
	scan | check)
		cmd_scan "$@"
		;;
	startup-check)
		cmd_startup_check "$@"
		;;
	dismiss)
		cmd_dismiss "$@"
		;;
	help | --help | -h)
		print_usage
		;;
	*)
		echo -e "${RED}Unknown command:${NC} ${command}"
		print_usage
		return 1
		;;
	esac
	return 0
}

main "$@"
