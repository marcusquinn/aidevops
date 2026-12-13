#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runtime utilities for dispatch-claim-helper.sh: identity, time and diagnostics.
# Sourced by the helper; configuration and sibling dependencies remain there.

[[ -n "${_DISPATCH_CLAIM_RUNTIME_LOADED:-}" ]] && return 0
_DISPATCH_CLAIM_RUNTIME_LOADED=1

_DCR_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_DCR_SCRIPT_DIR" == "${BASH_SOURCE[0]}" ]] && _DCR_SCRIPT_DIR="."
if ! declare -F _file_mtime_epoch >/dev/null 2>&1 && [[ -f "${_DCR_SCRIPT_DIR}/portable-stat.sh" ]]; then
	# shellcheck source=./portable-stat.sh
	source "${_DCR_SCRIPT_DIR}/portable-stat.sh" || true
fi

#######################################
# Generate a unique nonce for this claim attempt.
# Uses /dev/urandom for uniqueness; falls back to date+PID.
# Returns: nonce string on stdout
#######################################
_generate_nonce() {
	if [[ -r /dev/urandom ]]; then
		head -c 16 /dev/urandom | od -An -tx1 | tr -d ' \n'
	else
		printf '%s-%s' "$(date -u '+%s%N' 2>/dev/null || date -u '+%s')" "$$"
	fi
	return 0
}

#######################################
# Get current UTC timestamp in ISO 8601 format
#######################################
_now_utc() {
	date -u '+%Y-%m-%dT%H:%M:%SZ'
	return 0
}

#######################################
# Get current epoch seconds
#######################################
_now_epoch() {
	date -u '+%s'
	return 0
}

# GH#37883: store " issue=<n> repo=<slug>" in the named variable so parallel
# dispatch rounds produce attributable stage lines; empty when either value is
# absent or malformed. Uses printf -v to avoid a subshell per stage line.
# Args: output variable name, issue number, repo slug
_dch_stage_context() {
	local _dsc_out="$1" _dsc_issue="${2:-}" _dsc_repo="${3:-}"
	printf -v "$_dsc_out" '%s' ""
	[[ "$_dsc_issue" =~ ^[1-9][0-9]*$ && "$_dsc_repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 0
	printf -v "$_dsc_out" ' issue=%s repo=%s' "$_dsc_issue" "$_dsc_repo"
	return 0
}

# Emit per-call latency to runner diagnostics without exposing response bodies.
# issue_number/repo_slug are read from the calling function's scope.
_dch_timed() {
	local stage="$1" started="$SECONDS" rc=0 _dcht_context=""
	shift
	"$@" || rc=$?
	_dch_stage_context _dcht_context "${issue_number:-}" "${repo_slug:-}"
	if [[ -n "${AIDEVOPS_DISPATCH_CLAIM_CALL_LOG:-}" ]]; then
		printf '[dispatch-claim] stage=%s elapsed_s=%s rc=%s%s\n' \
			"$stage" "$((SECONDS - started))" "$rc" "$_dcht_context" >>"$AIDEVOPS_DISPATCH_CLAIM_CALL_LOG"
	else
		printf '[dispatch-claim] stage=%s elapsed_s=%s rc=%s%s\n' \
			"$stage" "$((SECONDS - started))" "$rc" "$_dcht_context" >&2
	fi
	return "$rc"
}

_dch_snapshot_valid() {
	local path="${DISPATCH_CLAIM_SNAPSHOT_FILE:-}"
	[[ -n "$path" && "$path" == "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-claim."* && -f "$path" && ! -L "$path" && -O "$path" ]]
}

# GH#38352: the layer-6 free-verdict hint written by pulse-dispatch-dedup-layers.sh
# (_dedup_assignment_verdict_record) must be a private regular file directly in
# the private hint directory under the same temp root as the claim snapshot
# (t19022: the hints moved out of the shared root).
_dch_assignment_verdict_file_valid() {
	local path="${DISPATCH_ASSIGNMENT_VERDICT_FILE:-}"
	local dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/dispatch-assignment-verdicts"
	[[ -n "$path" && "$path" == "${dir}/"* && "${path#"${dir}/"}" != */* ]] || return 1
	[[ -d "$dir" && ! -L "$dir" && -O "$dir" && -f "$path" && ! -L "$path" && -O "$path" ]] || return 1
	# The directory must also carry no group/other write bits; a find error
	# prints nothing, so this fails closed.
	[[ "$(find "$dir" -maxdepth 0 ! -perm -020 ! -perm -002 -print 2>/dev/null)" == "$dir" ]] || return 1
	return 0
}

# Record the reuse decision in the pulse call log only; standalone callers and
# captured guard output never see it.
_dch_assignment_verdict_log() {
	local result="$1" detail="$2" _dcvl_context=""
	[[ -n "${AIDEVOPS_DISPATCH_CLAIM_CALL_LOG:-}" ]] || return 0
	_dch_stage_context _dcvl_context "${issue_number:-}" "${repo_slug:-}"
	printf '[dispatch-claim] assignment_guard_reuse=%s detail=%s%s\n' \
		"$result" "$detail" "$_dcvl_context" >>"$AIDEVOPS_DISPATCH_CLAIM_CALL_LOG"
	return 0
}

#######################################
# GH#38352: decide whether the pre-claim assignment guard may reuse the layer-6
# "not assigned" verdict of this launch instead of re-running is-assigned.
# Every input must match, otherwise the full guard runs as before:
#   - the hint names this issue, repo and runner and is at most
#     DISPATCH_ASSIGNMENT_VERDICT_MAX_AGE (default 600, max 1800) seconds old;
#   - the validated claim-precheck comment snapshot has no comment created or
#     edited since 30s before layer 6 started (clock-skew margin);
#   - one fresh issue read shows the same state, assignees and labels that
#     layer 6 evaluated.
# Deleted comments can only relax a block. The post-consensus final guard and
# the claim race read the live issue regardless of this decision.
# Args: issue number, repo slug, runner login
# Returns: 0 when the verdict is reusable, 1 otherwise
#######################################
_dch_assignment_verdict_reusable() {
	local issue_number="$1" repo_slug="$2" runner="$3"
	local record="" version="" started="" v_issue="" v_repo="" v_runner="" v_meta="" now="" live_meta=""
	local max_age="${DISPATCH_ASSIGNMENT_VERDICT_MAX_AGE:-600}"
	_dch_assignment_verdict_file_valid || return 1
	[[ "$max_age" =~ ^[0-9]+$ ]] || max_age=600
	((max_age <= 1800)) || max_age=1800
	IFS= read -r record <"$DISPATCH_ASSIGNMENT_VERDICT_FILE" || record=""
	IFS=$'\t' read -r version started v_issue v_repo v_runner v_meta <<<"$record"
	if [[ "$version" != v1 || ! "$started" =~ ^[0-9]+$ || "$v_issue" != "$issue_number" ||
		"$v_repo" != "$repo_slug" || "$v_runner" != "$runner" || -z "$v_meta" ]]; then
		_dch_assignment_verdict_log miss identity
		return 1
	fi
	now=$(_now_epoch)
	if ! [[ "$now" =~ ^[0-9]+$ ]] || ((now < started || now - started > max_age)); then
		_dch_assignment_verdict_log miss age
		return 1
	fi
	if ! _dch_snapshot_valid || [[ ! -s "$DISPATCH_CLAIM_SNAPSHOT_FILE" ]] ||
		! jq -e --argjson since "$((started - 30))" --arg list array '
			[(if (type == $list and ((.[0]? | type) == $list)) then .[] else . end)[] |
				(.created_at, .updated_at)] |
			all(.[]; type == "string" and (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) < $since)
		' "$DISPATCH_CLAIM_SNAPSHOT_FILE" >/dev/null 2>&1; then
		_dch_assignment_verdict_log miss comments
		return 1
	fi
	live_meta=$(gh api "repos/${repo_slug}/issues/${issue_number}" 2>/dev/null | jq -cSe --arg list array '
		select((.assignees | type) == $list and (.labels | type) == $list and (.state | type) == "string") |
		{state: (.state | ascii_upcase),
		assignees: ([.assignees[] | (.login? // .) | strings | ascii_downcase] | sort),
		labels: ([.labels[] | (.name? // .) | strings] | sort)}' 2>/dev/null) || live_meta=""
	if [[ -z "$live_meta" || "$live_meta" != "$v_meta" ]]; then
		_dch_assignment_verdict_log miss metadata
		return 1
	fi
	_dch_assignment_verdict_log hit layer6
	return 0
}

_resolve_device_id() {
	local device_id="${AIDEVOPS_DEVICE_ID:-}"
	if [[ -n "$device_id" && ! "$device_id" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]]; then
		printf 'Warning: invalid AIDEVOPS_DEVICE_ID ignored\n' >&2
		device_id=""
	fi
	if [[ -z "$device_id" && -r "$AIDEVOPS_DEVICE_ID_FILE" ]]; then
		device_id=$(tr -d '[:space:]' <"$AIDEVOPS_DEVICE_ID_FILE" 2>/dev/null || true)
		[[ "$device_id" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]{0,63}$ ]] || device_id=""
	fi
	if [[ -z "$device_id" ]]; then
		device_id="device-$(_now_epoch)-$$-${RANDOM:-0}"
		mkdir -p "${AIDEVOPS_DEVICE_ID_FILE%/*}" 2>/dev/null || true
		(umask 077; printf '%s\n' "$device_id" >"$AIDEVOPS_DEVICE_ID_FILE") 2>/dev/null || true
	fi
	printf '%s' "$device_id"
	return 0
}

#######################################
# Parse ISO 8601 timestamp to epoch seconds
# Args: $1 = ISO timestamp (YYYY-MM-DDTHH:MM:SSZ)
# Returns: epoch seconds via stdout
#######################################
_iso_to_epoch() {
	local ts="$1"
	# Try GNU date first (Linux), then BSD date (macOS)
	date -u -d "$ts" '+%s' 2>/dev/null ||
		TZ=UTC date -j -f '%Y-%m-%dT%H:%M:%SZ' "$ts" '+%s' 2>/dev/null ||
		printf '%s' "0"
	return 0
}

#######################################
# Extract the sanitized facts of an attempted=false gh-transport read deferral
# (GH#42340). Only an allowlisted kind and a numeric epoch survive; raw stderr,
# reasons and tokens never do.
# Args: $1 = stderr text
# Stdout: "<deferred_by> <retry_at>" (retry_at is an integer epoch or unknown)
# Returns: 0 when a read deferral was reported, 1 otherwise
#######################################
_dch_read_deferral_facts() {
	local err_text="$1"
	local pattern='error_kind=github-api-read-deferred attempted=false deferred_by=([a-z_]{1,32})( retry_at=([0-9]{1,10})([.][0-9]+)?([[:space:]]|$))?'
	local deferred_by="" retry_at="unknown"

	[[ "$err_text" =~ $pattern ]] || return 1
	deferred_by="${BASH_REMATCH[1]}"
	[[ -z "${BASH_REMATCH[3]}" ]] || retry_at="${BASH_REMATCH[3]}"
	printf '%s %s\n' "$deferred_by" "$retry_at"
	return 0
}

#######################################
# Parse a gh-transport read deferral wait duration (seconds).
# Matches only attempted=false local_admission deferrals, and primary_cooldown
# deferrals when $3 is 1 (the caller holds an absolute deadline, GH#42340),
# with an advertised retry_at within remaining_budget. Never retries sent
# writes or unknown errors.
# Args: $1 = stderr text, $2 = remaining budget seconds,
#       $3 = 1 to also accept primary_cooldown (default 0)
# Stdout: wait duration in seconds
# Returns: 0 when retryable within budget, 1 otherwise
#######################################
_dch_local_admission_wait_seconds() {
	local err_text="$1"
	local remaining_budget="$2"
	local allow_primary="${3:-0}"
	local retry_at="" now="" round_up=0 wait_s=0 kind="local_admission"

	if [[ "$allow_primary" == 1 && "$err_text" == *"error_kind=github-api-read-deferred attempted=false deferred_by=primary_cooldown retry_at="* ]]; then
		kind="primary_cooldown"
	fi
	[[ "$err_text" == *"error_kind=github-api-read-deferred attempted=false deferred_by=${kind} retry_at="* ]] || return 1
	retry_at="${err_text##*deferred_by="${kind}" retry_at=}"
	retry_at="${retry_at%%[[:space:]]*}"
	[[ "$retry_at" =~ ^[0-9]{1,10}([.][0-9]+)?$ ]] || return 1
	now=$(_now_epoch) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	[[ ! "$retry_at" =~ [.][0-9]*[1-9] ]] || round_up=1
	wait_s=$((10#${retry_at%%.*} + round_up - 10#$now))
	((wait_s > 0)) || wait_s=1
	((wait_s <= remaining_budget)) || return 1
	printf '%s\n' "$wait_s"
	return 0
}

#######################################
# Remaining seconds before an optional absolute wait deadline (GH#42340).
# DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH lets a caller cap every wait at, for
# example, its prelaunch lease expiry; it can only shorten the budget.
# Stdout: seconds remaining (may be <= 0)
# Returns: 0 when a valid deadline is set, 1 otherwise
#######################################
_dch_read_deadline_remaining() {
	local deadline_epoch="${DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH:-}" now=""
	[[ "$deadline_epoch" =~ ^[0-9]{1,10}$ ]] || return 1
	now=$(_now_epoch) || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || return 1
	printf '%s\n' "$((10#$deadline_epoch - 10#$now))"
	return 0
}

#######################################
# Run an idempotent GitHub read command, waiting out short gh-transport
# local_admission deferrals when DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS > 0.
# With DISPATCH_CLAIM_READ_DEFER_DEADLINE_EPOCH set, waits are also capped at
# that deadline and short primary_cooldown deferrals are waited on too.
# An unrecovered deferral reports one sanitized DISPATCH_CLAIM_READ_DEFERRED
# outcome=unrecovered line (kind and epoch only, GH#42340).
# Preserves stdout-only output and never echoes raw stderr or tokens.
# Args: $1 = metric label, $2... = command and arguments
# Returns: command exit status
#######################################
_dch_gh_read_with_deferral() {
	local metric_label="$1"
	shift
	local budget="${DISPATCH_CLAIM_READ_DEFER_BUDGET_SECONDS:-0}"
	local max_retries="${DISPATCH_CLAIM_READ_DEFER_MAX_RETRIES:-3}"
	local deadline=0 attempts=0 rc=0 wait_s=0 remaining=0
	local err_file="" out_file="" err_text="" allow_primary=0 epoch_remaining="" facts=""

	[[ "$budget" =~ ^[0-9]{1,3}$ ]] && ((10#$budget <= 300)) || budget=0
	[[ "$max_retries" =~ ^[0-9]{1,2}$ ]] && ((10#$max_retries <= 5)) || max_retries=3
	if ((10#$budget <= 0)); then
		"$@" 2>/dev/null
		return $?
	fi
	_dch_read_deadline_remaining >/dev/null && allow_primary=1

	err_file=$(mktemp "${TMPDIR:-/tmp}/dch-read-err.XXXXXX") || return 1
	out_file=$(mktemp "${TMPDIR:-/tmp}/dch-read-out.XXXXXX") || {
		rm -f "$err_file"
		return 1
	}
	deadline=$((SECONDS + 10#$budget))
	while true; do
		rc=0
		"$@" >"$out_file" 2>"$err_file" || rc=$?
		if [[ "$rc" -eq 0 ]]; then
			cat "$out_file"
			rm -f "$err_file" "$out_file"
			return 0
		fi
		err_text=$(<"$err_file")
		remaining=$((deadline - SECONDS))
		if [[ "$allow_primary" -eq 1 ]]; then
			epoch_remaining=$(_dch_read_deadline_remaining) || epoch_remaining=0
			((epoch_remaining >= remaining)) || remaining="$epoch_remaining"
		fi
		if ((attempts < 10#$max_retries && remaining > 0)) &&
			wait_s=$(_dch_local_admission_wait_seconds "$err_text" "$remaining" "$allow_primary"); then
			attempts=$((attempts + 1))
			printf 'DISPATCH_CLAIM_READ_DEFERRED op=%s wait_s=%s attempt=%s/%s\n' \
				"$metric_label" "$wait_s" "$attempts" "$max_retries" >&2
			sleep "$wait_s" || break
			continue
		fi
		break
	done
	# Preflight callers need the original final diagnostic to distinguish a
	# deferred read from an API failure. Default claim behavior stays sanitized.
	if [[ "${DISPATCH_CLAIM_READ_PRESERVE_ERROR:-0}" == 1 ]]; then
		printf '%s\n' "$err_text" >&2
	fi
	if facts=$(_dch_read_deferral_facts "$err_text"); then
		printf 'DISPATCH_CLAIM_READ_DEFERRED op=%s outcome=unrecovered deferred_by=%s retry_at=%s\n' \
			"$metric_label" "${facts%% *}" "${facts#* }" >&2
	fi
	err_text=""
	rm -f "$err_file" "$out_file"
	return "$rc"
}

_dcr_sha256_prefix() {
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum | awk '{print substr($1, 1, 24)}'
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 | awk '{print substr($1, 1, 24)}'
	else
		cksum | awk '{printf "%s-%s\n", $1, $2}'
	fi
	return 0
}

_dcr_auth_fingerprint() {
	local gh_bin="" config_dir="" hosts_file="" hosts_digest=""
	gh_bin=$(command -v gh 2>/dev/null || true)
	config_dir="${GH_CONFIG_DIR:-${XDG_CONFIG_HOME:-${HOME}/.config}/gh}"
	hosts_file="${config_dir}/hosts.yml"
	# Fail closed (skip caching) when hosts.yml is a symlink or unreadable so
	# link-target rotations cannot leave a stale cached login.
	if [[ -L "$hosts_file" || (-e "$hosts_file" && (! -f "$hosts_file" || ! -r "$hosts_file")) ]]; then
		return 1
	fi
	if [[ -f "$hosts_file" ]]; then
		hosts_digest=$(_dcr_sha256_prefix <"$hosts_file" 2>/dev/null) || return 1
		[[ -n "$hosts_digest" ]] || return 1
	fi
	printf 'v2\ntoken=%s\ngithub_token=%s\nent_token=%s\ngithub_ent_token=%s\nhost=%s\nconfig_dir=%s\ngh=%s\nhosts=%s\n' \
		"${GH_TOKEN:-}" "${GITHUB_TOKEN:-}" "${GH_ENTERPRISE_TOKEN:-}" "${GITHUB_ENTERPRISE_TOKEN:-}" \
		"${GH_HOST:-}" "$config_dir" "$gh_bin" "$hosts_digest" | _dcr_sha256_prefix
	return 0
}

_dcr_valid_github_login() {
	local login="${1:-}"
	[[ "$login" =~ ^[A-Za-z0-9]$ || "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,37}[A-Za-z0-9]$ ]]
}

#######################################
# Resolve the current runner's GitHub login.
# Uses a short-TTL file cache keyed by the SHA-256 auth fingerprint
# (DISPATCH_CLAIM_RUNNER_IDENTITY_TTL, default 300s; 0 disables) so token,
# config, or gh-binary changes invalidate immediately. Collaborator
# write-permission guards in shared-gh-wrappers-safe-edit.sh remain uncached.
# Args: $1 = optional override login
# Returns: login string on stdout
#######################################
_resolve_runner() {
	local override="${1:-}"
	if [[ -n "$override" ]]; then
		printf '%s' "$override"
		return 0
	fi
	local ttl="${DISPATCH_CLAIM_RUNNER_IDENTITY_TTL:-300}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=300
	local cache_dir="${AIDEVOPS_CACHE_DIR:-${HOME}/.aidevops/cache}"
	local fp="" fp_after="" cache_file="" now=0 mtime=0 cached="" login="" tmp_file=""
	if [[ "$ttl" -gt 0 && "$(type -t gh 2>/dev/null || true)" != "function" ]] && declare -F _file_mtime_epoch >/dev/null 2>&1; then
		fp=$(_dcr_auth_fingerprint) || fp=""
		if [[ -n "$fp" ]]; then
			cache_file="${cache_dir}/dispatch-claim-runner-${fp}"
			if [[ -f "$cache_file" && ! -L "$cache_file" ]]; then
				now=$(date -u '+%s')
				mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null || printf '0')
				[[ "$mtime" =~ ^[0-9]+$ ]] || mtime=0
				if [[ "$mtime" -gt 0 && $((now - mtime)) -ge 0 && $((now - mtime)) -lt "$ttl" ]]; then
					IFS= read -r cached <"$cache_file" 2>/dev/null || cached=""
					if _dcr_valid_github_login "$cached"; then
						printf '%s' "$cached"
						return 0
					fi
				fi
			fi
		fi
	fi
	# Try gh API (honoring bounded local_admission deferral when opted in), fall back to whoami
	if login=$(_dch_gh_read_with_deferral runner_identity gh api user --jq '.login') && [[ -n "$login" ]]; then
		if [[ -n "$cache_file" && "$ttl" -gt 0 ]] && _dcr_valid_github_login "$login"; then
			# Re-verify auth fingerprint post-lookup so concurrent hosts.yml
			# rotation during gh api user cannot persist a mismatched login.
			fp_after=$(_dcr_auth_fingerprint) || fp_after=""
			if [[ -n "$fp_after" && "$fp_after" == "$fp" ]] && mkdir -p "$cache_dir" 2>/dev/null; then
				chmod 700 "$cache_dir" 2>/dev/null || true
				tmp_file=$(mktemp "${cache_dir}/.dispatch-claim-runner.XXXXXX" 2>/dev/null || true)
				if [[ -n "$tmp_file" ]]; then
					chmod 600 "$tmp_file" 2>/dev/null || true
					if printf '%s\n' "$login" >"$tmp_file" 2>/dev/null; then
						mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
					else
						rm -f "$tmp_file" 2>/dev/null || true
					fi
				fi
			fi
		fi
		printf '%s' "$login"
		return 0
	fi
	whoami
	return 0
}

#######################################
# t2401: Resolve the framework version from AIDEVOPS_VERSION_FILE.
# Returns: semver string on stdout, "unknown" when file is missing/empty.
# Always exit 0 — claim emission must never fail on a missing VERSION file.
#######################################
_resolve_version() {
	if declare -F aidevops_find_version >/dev/null 2>&1; then
		local detected
		detected=$(aidevops_find_version 2>/dev/null || printf '%s' "$AIDEVOPS_UNKNOWN_VERSION")
		if [[ -n "$detected" && "$detected" != "$AIDEVOPS_UNKNOWN_VERSION" ]]; then
			printf '%s' "$detected"
			return 0
		fi
	fi
	if [[ -r "$AIDEVOPS_VERSION_FILE" ]]; then
		local ver
		ver=$(head -n1 "$AIDEVOPS_VERSION_FILE" 2>/dev/null | tr -d '[:space:]')
		if [[ -n "$ver" ]]; then
			printf '%s' "$ver"
			return 0
		fi
	fi
	printf '%s' "$AIDEVOPS_UNKNOWN_VERSION"
	return 0
}
