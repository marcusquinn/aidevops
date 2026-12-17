#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# manyreach-helper.sh - ManyReach API v2 integration for cold outreach automation
# Manages senders, campaigns, prospects, sequences, and stats via ManyReach API v2.
#
# Usage:
#   manyreach-helper.sh senders list [--page <n>] [--limit <n>] [--starting-after <id>] [--folder <f>] [--status <error|blacklisted>] [--warmup <true|false>] [--search <q>] [--json]
#   manyreach-helper.sh senders get <sender_id> [--json]
#   manyreach-helper.sh senders warmup-stats <sender_id> [--date-start <YYYY-MM-DD>] [--date-end <YYYY-MM-DD>] [--json]
#   manyreach-helper.sh senders campaign-stats <sender_id> [--date-start <YYYY-MM-DD>] [--date-end <YYYY-MM-DD>] [--json]
#   manyreach-helper.sh mailboxes ...                        (compatibility alias for senders)
#   manyreach-helper.sh campaigns list [--page <n>] [--limit <n>] [--starting-after <id>] [--status <s>] [--include-archived] [--json]
#   manyreach-helper.sh campaigns get <campaign_id> [--json]
#   manyreach-helper.sh campaigns create --name <name> [--from-email <emails>] [--from-name <name>] [--subject <s>] [--body <b>] [--json]
#   manyreach-helper.sh campaigns pause <campaign_id> [--json]
#   manyreach-helper.sh campaigns start <campaign_id> [--json]
#   manyreach-helper.sh campaigns resume <campaign_id> [--json] (compatibility alias for start)
#   manyreach-helper.sh campaigns delete <campaign_id>
#   manyreach-helper.sh prospects list [--campaign <id>] [--page <n>] [--limit <n>] [--starting-after <id>] [--email <e>] [--status <s>] [--search <q>] [--json]
#   manyreach-helper.sh prospects get <prospect_id> [--campaign <id>] [--json]
#   manyreach-helper.sh prospects add --email <email> [--campaign <id>] [--list <id>] [--first-name <n>] [--last-name <n>] [--company <c>] [--json]
#   manyreach-helper.sh prospects import --file <csv_file> [--campaign <id>] [--list <id>] [--add-only-if-new] [--not-in-other-campaign] [--json]
#   manyreach-helper.sh prospects unsubscribe <prospect_id> [--campaign <id>] [--json]
#   manyreach-helper.sh leads ...                            (compatibility alias for prospects)
#   manyreach-helper.sh sequences list --campaign <id> [--json]
#   manyreach-helper.sh sequences followups <sequence_id> [--json]
#   manyreach-helper.sh sequences get <sequence_id> [--json] (compatibility alias for followups)
#   manyreach-helper.sh sequences add-step --sequence <id> --subject <s> --body <b> [--delay-days <n>] [--wait-min <n> --wait-units <Minutes|Hours|Days>] [--json]
#   manyreach-helper.sh stats campaign <campaign_id> [--date-start <YYYY-MM-DD>] [--date-end <YYYY-MM-DD>] [--refresh] [--json]
#   manyreach-helper.sh stats sender <sender_id> [--date-start <YYYY-MM-DD>] [--date-end <YYYY-MM-DD>] [--json]
#   manyreach-helper.sh status
#   manyreach-helper.sh help
#
# Environment:
#   MANYREACH_API_KEY      - API key (X-API-Key header; loaded from env, gopass, or secret-helper)
#   MANYREACH_API_BASE     - Optional API base override (default: https://api.manyreach.com/api)
#   MANYREACH_API_VERSION  - Optional API version override (default: v2)
#
# API base: https://api.manyreach.com/api/v2
# Docs: https://docs.manyreach.com
# Schema: https://api.manyreach.com/swagger/docs/v2
#
# Part of aidevops outreach tooling (t1513, GH#43135)

set -euo pipefail

# Source shared constants (colors, log_* helpers)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

# Load credentials if available
# shellcheck source=/dev/null
[[ -f "${HOME}/.config/aidevops/credentials.sh" ]] && source "${HOME}/.config/aidevops/credentials.sh"

# =============================================================================
# Constants
# =============================================================================

readonly MANYREACH_API_BASE="${MANYREACH_API_BASE:-https://api.manyreach.com/api}"
readonly MANYREACH_API_VERSION="${MANYREACH_API_VERSION:-v2}"
readonly MANYREACH_API_URL="${MANYREACH_API_BASE%/}/${MANYREACH_API_VERSION}"
readonly VERSION="2.0.0"

readonly MR_COL_ID="ID"
readonly MR_COL_EMAIL="EMAIL"
readonly MR_COL_NAME="NAME"
readonly MR_COL_STATUS="STATUS"
readonly MR_LBL_SENT="Sent:"
readonly MR_KEY_SET_HINT="Set with: aidevops secret set MANYREACH_API_KEY"
readonly MR_Q_STATUS="status"
readonly MR_Q_DATE_START="dateStart"
readonly MR_Q_DATE_END="dateEnd"
readonly MR_Q_CAMPAIGN_ID="campaignId"
readonly MR_Q_LIST_ID="listId"
readonly MR_JQ_ITEMS='(.items // .data // [])[]'

# shellcheck disable=SC2034
LOG_PREFIX="manyreach"

# =============================================================================
# Validation & Query Helpers
# =============================================================================

_manyreach_require_jq() {
	if ! command -v jq &>/dev/null; then
		log_error "jq not found — install with: brew install jq"
		return 1
	fi
	return 0
}

_manyreach_require_opt_val() {
	local flag="$1"
	local remaining="$2"
	if [[ "$remaining" -lt 2 ]]; then
		log_error "${flag} requires a value"
		return 1
	fi
	return 0
}

_manyreach_require_pos_int() {
	local flag="$1"
	local val="$2"
	if [[ ! "$val" =~ ^[1-9][0-9]*$ ]]; then
		log_error "${flag} must be a positive integer"
		return 1
	fi
	return 0
}

_manyreach_require_nonneg_int() {
	local flag="$1"
	local val="$2"
	if [[ ! "$val" =~ ^[0-9]+$ ]]; then
		log_error "${flag} must be a non-negative integer"
		return 1
	fi
	return 0
}

_manyreach_validate_id() {
	local label="$1"
	local val="$2"
	if [[ -z "$val" ]]; then
		log_error "${label} required"
		return 1
	fi
	if [[ "$val" =~ [^A-Za-z0-9._-] ]]; then
		log_error "Invalid ${label}: contains unsupported characters"
		return 1
	fi
	return 0
}

_manyreach_validate_campaign_id() {
	local val="$1"
	_manyreach_validate_id "Campaign ID" "$val"
}

_manyreach_validate_sender_id() {
	local val="$1"
	_manyreach_validate_id "Sender ID" "$val"
}

_manyreach_validate_prospect_id() {
	local val="$1"
	_manyreach_validate_id "Prospect ID" "$val"
}

_manyreach_validate_sequence_id() {
	local val="$1"
	_manyreach_validate_id "Sequence ID" "$val"
}

_manyreach_append_query() {
	local current="$1"
	local key="$2"
	local value="$3"
	local encoded=""
	encoded=$(jq -rn --arg v "$value" '$v | @uri') || return 1
	if [[ -z "$current" ]]; then
		printf '?%s=%s' "$key" "$encoded"
	else
		printf '%s&%s=%s' "$current" "$key" "$encoded"
	fi
	return 0
}

_manyreach_append_page_query() {
	local query="$1"
	local page="$2"
	local limit="$3"
	local starting_after="$4"
	[[ -n "$page" ]] && query=$(_manyreach_append_query "$query" "page" "$page")
	[[ -n "$limit" ]] && query=$(_manyreach_append_query "$query" "limit" "$limit")
	[[ -n "$starting_after" ]] && query=$(_manyreach_append_query "$query" "startingAfter" "$starting_after")
	printf '%s' "$query"
	return 0
}

# =============================================================================
# Credential Resolution
# =============================================================================

resolve_api_key() {
	local key=""
	if [[ -n "${MANYREACH_API_KEY:-}" ]]; then
		key="${MANYREACH_API_KEY}"
	elif command -v gopass &>/dev/null; then
		key=$(gopass show -o "aidevops/MANYREACH_API_KEY" 2>/dev/null || true)
	fi

	if [[ -z "$key" && -x "${SCRIPT_DIR}/secret-helper.sh" ]]; then
		key=$("${SCRIPT_DIR}/secret-helper.sh" get MANYREACH_API_KEY 2>/dev/null || true)
	fi

	[[ -n "$key" ]] || return 1

	# Strip CR/LF so stdin curl config cannot be injected with extra directives.
	key="${key//$'\r'/}"
	key="${key%%$'\n'*}"
	[[ -n "$key" ]] || return 1
	printf '%s' "$key"
	return 0
}

# =============================================================================
# API Request Helper
# =============================================================================

_manyreach_extract_error() {
	local response="$1"
	local fallback="$2"
	local msg=""
	msg=$(printf '%s' "$response" | jq -r '
		def err_fields:
			if (.errors | type) == "array" and (.errors | length) > 0 then
				" (" + ([.errors[] | "\(.field // "field"): \(.message // "invalid")"] | join("; ")) + ")"
			else "" end;
		((.detail // .title // .message // .error // "") | tostring) as $base
		| if ($base | length) > 0 then $base + err_fields
		  elif (.errors | type) == "array" and (.errors | length) > 0 then (err_fields | sub("^ \\("; "") | sub("\\)$"; ""))
		  else "" end
	' 2>/dev/null || true)
	if [[ -n "$msg" ]]; then
		printf '%s' "$msg"
	else
		printf '%s' "$fallback"
	fi
	return 0
}

_manyreach_extract_retry_after() {
	local hdr_file="$1"
	[[ -f "$hdr_file" ]] || return 0
	awk 'tolower($0) ~ /^retry-after:/ { sub(/^[^:]*:[[:space:]]*/, ""); gsub(/\r/, ""); print; exit }' "$hdr_file" 2>/dev/null || true
	return 0
}

_manyreach_handle_http_status() {
	local http_code="$1"
	local response="$2"
	local hdr_file="$3"
	local msg=""

	case "${http_code}" in
	200 | 201 | 204)
		[[ -n "${response}" ]] && printf '%s\n' "${response}"
		return 0
		;;
	400)
		msg=$(_manyreach_extract_error "${response}" "Bad request")
		log_error "Bad request (400): ${msg}"
		return 1
		;;
	401)
		msg=$(_manyreach_extract_error "${response}" "Invalid or missing X-API-Key")
		log_error "Unauthorized (401): ${msg}"
		log_info "${MR_KEY_SET_HINT}"
		return 1
		;;
	402)
		msg=$(_manyreach_extract_error "${response}" "Insufficient sending credits")
		log_error "Payment required (402): ${msg}"
		return 1
		;;
	403)
		msg=$(_manyreach_extract_error "${response}" "Insufficient permissions or plan tier")
		log_error "Forbidden (403): ${msg}"
		return 1
		;;
	404)
		msg=$(_manyreach_extract_error "${response}" "Resource does not exist")
		log_error "Not found (404): ${msg}"
		return 1
		;;
	422)
		msg=$(_manyreach_extract_error "${response}" "Validation failed")
		log_error "Validation error (422): ${msg}"
		return 1
		;;
	429)
		local retry_after=""
		retry_after=$(_manyreach_extract_retry_after "${hdr_file}")
		msg=$(_manyreach_extract_error "${response}" "Too many requests — wait before retrying")
		if [[ -n "${retry_after}" ]]; then
			log_error "Rate limited (429, Retry-After: ${retry_after}s): ${msg}"
		else
			log_error "Rate limited (429): ${msg}"
		fi
		return 1
		;;
	*)
		msg=$(_manyreach_extract_error "${response}" "Unknown error")
		log_error "API error (${http_code}): ${msg}"
		return 1
		;;
	esac
}

# Make authenticated ManyReach API v2 request.
# Passes X-API-Key strictly on curl stdin (-K -) and unsets MANYREACH_API_KEY
# from curl's environment so credentials never appear in argv or child env.
# Args: method path [json_body]
manyreach_request() {
	local method="$1"
	local path="$2"
	local body="${3:-}"

	local api_key=""
	api_key=$(resolve_api_key) || {
		log_error "ManyReach API key not found"
		log_info "${MR_KEY_SET_HINT}"
		log_info "Or add MANYREACH_API_KEY to ~/.config/aidevops/credentials.sh"
		return 1
	}

	local escaped_key="${api_key//\\/\\\\}"
	escaped_key="${escaped_key//\"/\\\"}"

	local tmp_file=""
	local hdr_file=""
	local body_file=""
	tmp_file=$(mktemp)
	hdr_file=$(mktemp)

	local -a curl_args=(
		-sS
		--connect-timeout 15
		--max-time 30
		-K -
		-D "${hdr_file}"
		-o "${tmp_file}"
		-w "%{http_code}"
		-X "${method}"
		-H "Accept: application/json"
	)

	if [[ -n "$body" ]]; then
		body_file=$(mktemp)
		chmod 600 "${body_file}"
		printf '%s' "${body}" >"${body_file}"
		curl_args+=(-H "Content-Type: application/json" --data-binary "@${body_file}")
	fi

	local http_code=""
	local curl_rc=0
	http_code=$(printf 'header = "X-API-Key: %s"\n' "${escaped_key}" |
		env -u MANYREACH_API_KEY curl "${curl_args[@]}" "${MANYREACH_API_URL}${path}" 2>/dev/null) || curl_rc=$?

	local response=""
	[[ -f "${tmp_file}" ]] && response=$(cat "${tmp_file}")

	if [[ "${curl_rc}" -ne 0 ]]; then
		rm -f "${tmp_file}" "${hdr_file}" "${body_file}"
		log_error "API request failed: ${method} ${path}"
		return 1
	fi

	local status_rc=0
	_manyreach_handle_http_status "${http_code}" "${response}" "${hdr_file}" || status_rc=$?
	rm -f "${tmp_file}" "${hdr_file}" "${body_file}"
	return "${status_rc}"
}

# =============================================================================
# Output & Pagination Helpers
# =============================================================================

_manyreach_print_json() {
	local response="$1"
	printf '%s\n' "${response}" | jq . 2>/dev/null || printf '%s\n' "${response}"
	return 0
}

_manyreach_log_pagination() {
	local response="$1"
	local noun="$2"
	local shown=""
	local page=""
	local total=""
	local next_cursor=""
	shown=$(printf '%s' "${response}" | jq -r '(.items // .data // []) | length' 2>/dev/null || echo "0")
	page=$(printf '%s' "${response}" | jq -r '.pagination.currentPage // 1' 2>/dev/null || echo "1")
	total=$(printf '%s' "${response}" | jq -r '.pagination.totalItems // empty' 2>/dev/null || true)
	next_cursor=$(printf '%s' "${response}" | jq -r '.pagination.nextCursor // empty' 2>/dev/null || true)

	local summary="Showing ${shown} ${noun}(s) on page ${page}"
	[[ -n "${total}" ]] && summary="${summary} (${total} total)"
	[[ -n "${next_cursor}" ]] && summary="${summary}, nextCursor=${next_cursor}"
	log_info "${summary}"
	return 0
}

format_sender() {
	local json="$1"
	local id=""
	local email=""
	local status=""
	local warmup=""
	local daily_limit=""
	id=$(printf '%s' "${json}" | jq -r '.senderId // .id // "unknown"' 2>/dev/null || echo "unknown")
	email=$(printf '%s' "${json}" | jq -r '.email // ""' 2>/dev/null || echo "")
	status=$(printf '%s' "${json}" | jq -r 'if .disconnected == true then "disconnected" elif .paused == true then "paused" else "active" end' 2>/dev/null || echo "unknown")
	warmup=$(printf '%s' "${json}" | jq -r 'if .warmup == null then false else .warmup end' 2>/dev/null || echo "false")
	daily_limit=$(printf '%s' "${json}" | jq -r '.dailyLimit // 0' 2>/dev/null || echo "0")
	printf "%-10s  %-34s  %-13s  %-7s  %s\n" "${id}" "${email}" "${status}" "${warmup}" "${daily_limit}"
	return 0
}

format_campaign() {
	local json="$1"
	local id=""
	local name=""
	local status=""
	local created_at=""
	id=$(printf '%s' "${json}" | jq -r '.campaignId // .id // "unknown"' 2>/dev/null || echo "unknown")
	name=$(printf '%s' "${json}" | jq -r '.name // "unnamed"' 2>/dev/null || echo "unnamed")
	status=$(printf '%s' "${json}" | jq -r '.status // "unknown"' 2>/dev/null || echo "unknown")
	created_at=$(printf '%s' "${json}" | jq -r '.createdAt // .created_at // ""' 2>/dev/null || echo "")
	printf "%-10s  %-34s  %-12s  %s\n" "${id}" "${name}" "${status}" "${created_at}"
	return 0
}

format_prospect() {
	local json="$1"
	local id=""
	local email=""
	local first_name=""
	local last_name=""
	local company=""
	local status=""
	id=$(printf '%s' "${json}" | jq -r '.prospectId // .id // "unknown"' 2>/dev/null || echo "unknown")
	email=$(printf '%s' "${json}" | jq -r '.email // ""' 2>/dev/null || echo "")
	first_name=$(printf '%s' "${json}" | jq -r '.firstName // .first_name // ""' 2>/dev/null || echo "")
	last_name=$(printf '%s' "${json}" | jq -r '.lastName // .last_name // ""' 2>/dev/null || echo "")
	company=$(printf '%s' "${json}" | jq -r '.company // ""' 2>/dev/null || echo "")
	status=$(printf '%s' "${json}" | jq -r '.sendingStatus // .status // "unknown"' 2>/dev/null || echo "unknown")
	printf "%-10s  %-30s  %-22s  %-20s  %s\n" \
		"${id}" "${email}" "${first_name} ${last_name}" "${company}" "${status}"
	return 0
}

# =============================================================================
# Sender Commands (/api/v2/senders — also aliased as mailboxes)
# =============================================================================

cmd_senders() {
	local subcommand="${1:-list}"
	shift 2>/dev/null || true

	case "${subcommand}" in
	list) cmd_senders_list "$@" ;;
	get) cmd_senders_get "$@" ;;
	warmup-stats) cmd_senders_stats "warmup-stats" "$@" ;;
	campaign-stats) cmd_senders_stats "campaign-stats" "$@" ;;
	*)
		log_error "Unknown senders subcommand: ${subcommand}"
		log_info "Valid: list, get, warmup-stats, campaign-stats"
		return 1
		;;
	esac
}

cmd_senders_list() {
	local page=""
	local limit=""
	local starting_after=""
	local folder=""
	local status=""
	local warmup=""
	local search=""
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--page)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			page="${val}"
			shift 2
			;;
		--limit)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			limit="${val}"
			shift 2
			;;
		--starting-after)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_nonneg_int "${opt}" "${val}" || return 1
			starting_after="${val}"
			shift 2
			;;
		--folder)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			folder="${val}"
			shift 2
			;;
		--status)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			status="${val}"
			shift 2
			;;
		--warmup)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			warmup="${val}"
			shift 2
			;;
		--search)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			search="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1

	local query=""
	[[ -n "$folder" ]] && query=$(_manyreach_append_query "$query" "folder" "$folder")
	[[ -n "$status" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_STATUS}" "$status")
	[[ -n "$warmup" ]] && query=$(_manyreach_append_query "$query" "warmup" "$warmup")
	[[ -n "$search" ]] && query=$(_manyreach_append_query "$query" "search" "$search")
	query=$(_manyreach_append_page_query "$query" "$page" "$limit" "$starting_after")

	local response=""
	response=$(manyreach_request "GET" "/senders${query}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "%-10s  %-34s  %-13s  %-7s  %s\n" "${MR_COL_ID}" "${MR_COL_EMAIL}" "${MR_COL_STATUS}" "WARMUP" "DAILY_LIMIT"
	printf "%s\n" "$(printf '%0.s-' {1..86})"
	printf '%s' "${response}" | jq -c "${MR_JQ_ITEMS}" 2>/dev/null | while IFS= read -r sender; do
		format_sender "${sender}"
	done
	_manyreach_log_pagination "${response}" "sender"
	return 0
}

cmd_senders_get() {
	local sender_id="${1:-}"
	local json_flag="${2:-}"
	local raw_json="false"
	_manyreach_validate_sender_id "${sender_id}" || return 1
	[[ "${json_flag}" == "--json" ]] && raw_json="true"
	_manyreach_require_jq || return 1

	local response=""
	response=$(manyreach_request "GET" "/senders/${sender_id}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local email=""
	local from_name=""
	local account_type=""
	local status=""
	local warmup=""
	local warmup_limit=""
	local daily_limit=""
	local reason=""
	email=$(printf '%s' "${response}" | jq -r '.email // ""')
	from_name=$(printf '%s' "${response}" | jq -r '.fromName // ""')
	account_type=$(printf '%s' "${response}" | jq -r '.accountType // "unknown"')
	status=$(printf '%s' "${response}" | jq -r 'if .disconnected == true then "disconnected" elif .paused == true then "paused" else "active" end')
	warmup=$(printf '%s' "${response}" | jq -r 'if .warmup == null then false else .warmup end')
	warmup_limit=$(printf '%s' "${response}" | jq -r '.warmupDailyLimit // 0')
	daily_limit=$(printf '%s' "${response}" | jq -r '.dailyLimit // 0')
	reason=$(printf '%s' "${response}" | jq -r '.disconnectionReason // ""')

	printf "Sender:       %s\n" "${sender_id}"
	printf "Email:        %s\n" "${email}"
	printf "From name:    %s\n" "${from_name}"
	printf "Type:         %s\n" "${account_type}"
	printf "Status:       %s\n" "${status}"
	printf "Warmup:       %s (daily limit: %s)\n" "${warmup}" "${warmup_limit}"
	printf "Daily limit:  %s\n" "${daily_limit}"
	[[ -n "${reason}" ]] && printf "Disconnect:   %s\n" "${reason}"
	return 0
}

cmd_senders_stats() {
	local kind="$1"
	shift
	local sender_id="${1:-}"
	shift 2>/dev/null || true
	_manyreach_validate_sender_id "${sender_id}" || return 1

	local date_start=""
	local date_end=""
	local raw_json="false"
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--date-start)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			date_start="${val}"
			shift 2
			;;
		--date-end)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			date_end="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1
	local query=""
	[[ -n "$date_start" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_DATE_START}" "$date_start")
	[[ -n "$date_end" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_DATE_END}" "$date_end")

	local response=""
	response=$(manyreach_request "GET" "/senders/${sender_id}/${kind}${query}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	if [[ "${kind}" == "warmup-stats" ]]; then
		printf "Sender Warmup Stats: %s (%s)\n" "${sender_id}" "$(printf '%s' "${response}" | jq -r '.email // ""')"
		printf "%-15s %s\n" "Warmup:" "$(printf '%s' "${response}" | jq -r '.warmup // false')"
		printf "%-15s %s\n" "Warmup score:" "$(printf '%s' "${response}" | jq -r '.warmupScore // 0')"
		printf "%-15s %s\n" "${MR_LBL_SENT}" "$(printf '%s' "${response}" | jq -r '.sent // 0')"
		printf "%-15s %s\n" "Not spam:" "$(printf '%s' "${response}" | jq -r '.notSpam // 0')"
		printf "%-15s %s\n" "Spam:" "$(printf '%s' "${response}" | jq -r '.spam // 0')"
	else
		printf "Sender Campaign Stats: %s (%s)\n" "${sender_id}" "$(printf '%s' "${response}" | jq -r '.email // ""')"
		printf "%-15s %s\n" "${MR_LBL_SENT}" "$(printf '%s' "${response}" | jq -r '.sent // 0')"
		printf "%-15s %s\n" "Initial sent:" "$(printf '%s' "${response}" | jq -r '.initialSent // 0')"
		printf "%-15s %s\n" "Opened:" "$(printf '%s' "${response}" | jq -r '.opened // 0')"
		printf "%-15s %s\n" "Clicked:" "$(printf '%s' "${response}" | jq -r '.clicked // 0')"
		printf "%-15s %s\n" "Replied:" "$(printf '%s' "${response}" | jq -r '.replied // 0')"
		printf "%-15s %s\n" "Hard bounced:" "$(printf '%s' "${response}" | jq -r '.hardBounced // 0')"
		printf "%-15s %s\n" "Soft bounced:" "$(printf '%s' "${response}" | jq -r '.softBounced // 0')"
	fi
	return 0
}

# =============================================================================
# Campaign Commands (/api/v2/campaigns)
# =============================================================================

cmd_campaigns() {
	local subcommand="${1:-list}"
	shift 2>/dev/null || true

	case "${subcommand}" in
	list) cmd_campaigns_list "$@" ;;
	get) cmd_campaigns_get "$@" ;;
	create) cmd_campaigns_create "$@" ;;
	pause) cmd_campaigns_action "pause" "$@" ;;
	start | resume) cmd_campaigns_action "start" "$@" ;;
	delete) cmd_campaigns_delete "$@" ;;
	*)
		log_error "Unknown campaigns subcommand: ${subcommand}"
		log_info "Valid: list, get, create, pause, start, resume, delete"
		return 1
		;;
	esac
}

cmd_campaigns_list() {
	local page=""
	local limit=""
	local starting_after=""
	local status=""
	local include_archived="false"
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--page)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			page="${val}"
			shift 2
			;;
		--limit)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			limit="${val}"
			shift 2
			;;
		--starting-after)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_nonneg_int "${opt}" "${val}" || return 1
			starting_after="${val}"
			shift 2
			;;
		--status)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			status="${val}"
			shift 2
			;;
		--include-archived)
			include_archived="true"
			shift
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1

	local query=""
	[[ "${include_archived}" == "true" ]] && query=$(_manyreach_append_query "$query" "includeArchived" "true")
	[[ -n "$status" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_STATUS}" "$status")
	query=$(_manyreach_append_page_query "$query" "$page" "$limit" "$starting_after")

	local response=""
	response=$(manyreach_request "GET" "/campaigns${query}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "%-10s  %-34s  %-12s  %s\n" "${MR_COL_ID}" "${MR_COL_NAME}" "${MR_COL_STATUS}" "CREATED"
	printf "%s\n" "$(printf '%0.s-' {1..86})"
	printf '%s' "${response}" | jq -c "${MR_JQ_ITEMS}" 2>/dev/null | while IFS= read -r campaign; do
		format_campaign "${campaign}"
	done
	_manyreach_log_pagination "${response}" "campaign"
	return 0
}

cmd_campaigns_get() {
	local campaign_id="${1:-}"
	local json_flag="${2:-}"
	local raw_json="false"
	_manyreach_validate_campaign_id "${campaign_id}" || return 1
	[[ "${json_flag}" == "--json" ]] && raw_json="true"
	_manyreach_require_jq || return 1

	local response=""
	response=$(manyreach_request "GET" "/campaigns/${campaign_id}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "Campaign:   %s\n" "$(printf '%s' "${response}" | jq -r '.name // "unnamed"')"
	printf "ID:         %s\n" "$(printf '%s' "${response}" | jq -r '.campaignId // .id // "'"${campaign_id}"'"')"
	printf "Status:     %s\n" "$(printf '%s' "${response}" | jq -r '.status // "unknown"')"
	printf "From:       %s\n" "$(printf '%s' "${response}" | jq -r '.fromEmails // .from_email // ""')"
	printf "Prospects:  %s (active: %s)\n" \
		"$(printf '%s' "${response}" | jq -r '.prospectCount // 0')" \
		"$(printf '%s' "${response}" | jq -r '.activeProspectCount // 0')"
	printf "Sent:       %s\n" "$(printf '%s' "${response}" | jq -r '.sentCount // 0')"
	printf "Opens:      %s\n" "$(printf '%s' "${response}" | jq -r '.openCount // 0')"
	printf "Clicks:     %s\n" "$(printf '%s' "${response}" | jq -r '.clickCount // 0')"
	printf "Replies:    %s\n" "$(printf '%s' "${response}" | jq -r '.replyCount // 0')"
	printf "Bounces:    %s\n" "$(printf '%s' "${response}" | jq -r '.bounceCount // 0')"
	return 0
}

cmd_campaigns_create() {
	local name=""
	local from_emails=""
	local from_name=""
	local subject=""
	local email_body=""
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--name)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			name="${val}"
			shift 2
			;;
		--from-email | --from-emails)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			from_emails="${val}"
			shift 2
			;;
		--from-name)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			from_name="${val}"
			shift 2
			;;
		--subject)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			subject="${val}"
			shift 2
			;;
		--body)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			email_body="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	[[ -z "${name}" ]] && {
		log_error "--name is required"
		return 1
	}
	_manyreach_require_jq || return 1

	local payload=""
	payload=$(jq -n \
		--arg name "${name}" \
		--arg fromEmails "${from_emails}" \
		--arg fromName "${from_name}" \
		--arg subject "${subject}" \
		--arg body "${email_body}" \
		'{name: $name}
		 + (if ($fromEmails | length) > 0 then {fromEmails: $fromEmails} else {} end)
		 + (if ($fromName | length) > 0 then {fromName: $fromName} else {} end)
		 + (if ($subject | length) > 0 then {subject: $subject} else {} end)
		 + (if ($body | length) > 0 then {body: $body} else {} end)')

	local response=""
	response=$(manyreach_request "POST" "/campaigns" "${payload}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local id=""
	id=$(printf '%s' "${response}" | jq -r '.campaignId // .id // "unknown"' 2>/dev/null || echo "unknown")
	log_success "Campaign created (draft): ${name} (ID: ${id})"
	return 0
}

cmd_campaigns_action() {
	local action="$1"
	local campaign_id="${2:-}"
	local json_flag="${3:-}"
	local raw_json="false"
	_manyreach_validate_campaign_id "${campaign_id}" || return 1
	[[ "${json_flag}" == "--json" ]] && raw_json="true"

	local response=""
	response=$(manyreach_request "POST" "/campaigns/${campaign_id}/${action}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local new_status=""
	new_status=$(printf '%s' "${response}" | jq -r '.status // empty' 2>/dev/null || true)
	if [[ -n "${new_status}" ]]; then
		log_success "Campaign ${campaign_id}: ${action} -> ${new_status}"
	else
		log_success "Campaign ${campaign_id}: ${action} complete"
	fi
	return 0
}

cmd_campaigns_delete() {
	local campaign_id="${1:-}"
	_manyreach_validate_campaign_id "${campaign_id}" || return 1

	manyreach_request "DELETE" "/campaigns/${campaign_id}" >/dev/null || return 1
	log_success "Campaign ${campaign_id} deleted"
	return 0
}

# =============================================================================
# Prospect Commands (/api/v2/prospects — also aliased as leads)
# =============================================================================

cmd_prospects() {
	local subcommand="${1:-list}"
	shift 2>/dev/null || true

	case "${subcommand}" in
	list) cmd_prospects_list "$@" ;;
	get) cmd_prospects_get "$@" ;;
	add) cmd_prospects_add "$@" ;;
	import) cmd_prospects_import "$@" ;;
	unsubscribe) cmd_prospects_unsubscribe "$@" ;;
	*)
		log_error "Unknown prospects subcommand: ${subcommand}"
		log_info "Valid: list, get, add, import, unsubscribe"
		return 1
		;;
	esac
}

cmd_prospects_list() {
	local campaign_id=""
	local page=""
	local limit=""
	local starting_after=""
	local email=""
	local status=""
	local search=""
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--page)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			page="${val}"
			shift 2
			;;
		--limit)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			limit="${val}"
			shift 2
			;;
		--starting-after)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_nonneg_int "${opt}" "${val}" || return 1
			starting_after="${val}"
			shift 2
			;;
		--email)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			email="${val}"
			shift 2
			;;
		--status)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			status="${val}"
			shift 2
			;;
		--search)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			search="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1

	local query=""
	local endpoint="/prospects"
	if [[ -n "${campaign_id}" ]]; then
		endpoint="/campaigns/${campaign_id}/prospects"
		[[ -n "$status" ]] && query=$(_manyreach_append_query "$query" "sendingStatus" "$status")
	else
		[[ -n "$email" ]] && query=$(_manyreach_append_query "$query" "email" "$email")
		[[ -n "$status" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_STATUS}" "$status")
		[[ -n "$search" ]] && query=$(_manyreach_append_query "$query" "search" "$search")
	fi
	query=$(_manyreach_append_page_query "$query" "$page" "$limit" "$starting_after")

	local response=""
	response=$(manyreach_request "GET" "${endpoint}${query}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "%-10s  %-30s  %-22s  %-20s  %s\n" "${MR_COL_ID}" "${MR_COL_EMAIL}" "${MR_COL_NAME}" "COMPANY" "${MR_COL_STATUS}"
	printf "%s\n" "$(printf '%0.s-' {1..104})"
	printf '%s' "${response}" | jq -c "${MR_JQ_ITEMS}" 2>/dev/null | while IFS= read -r prospect; do
		format_prospect "${prospect}"
	done
	_manyreach_log_pagination "${response}" "prospect"
	return 0
}

cmd_prospects_get() {
	local prospect_id="${1:-}"
	shift 2>/dev/null || true
	_manyreach_validate_prospect_id "${prospect_id}" || return 1

	local campaign_id=""
	local raw_json="false"
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1

	local endpoint="/prospects/${prospect_id}"
	[[ -n "${campaign_id}" ]] && endpoint="/campaigns/${campaign_id}/prospects/${prospect_id}"

	local response=""
	response=$(manyreach_request "GET" "${endpoint}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "Prospect: %s\n" "$(printf '%s' "${response}" | jq -r '.prospectId // .id // "'"${prospect_id}"'"')"
	printf "Email:    %s\n" "$(printf '%s' "${response}" | jq -r '.email // ""')"
	printf "Name:     %s %s\n" \
		"$(printf '%s' "${response}" | jq -r '.firstName // .first_name // ""')" \
		"$(printf '%s' "${response}" | jq -r '.lastName // .last_name // ""')"
	printf "Company:  %s\n" "$(printf '%s' "${response}" | jq -r '.company // ""')"
	printf "Status:   %s (active: %s)\n" \
		"$(printf '%s' "${response}" | jq -r '.sendingStatus // .status // "unknown"')" \
		"$(printf '%s' "${response}" | jq -r 'if .sendingActive == null then "unknown" else .sendingActive end')"
	return 0
}

cmd_prospects_add() {
	local campaign_id=""
	local list_id=""
	local email=""
	local first_name=""
	local last_name=""
	local company=""
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--list)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			list_id="${val}"
			shift 2
			;;
		--email)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			email="${val}"
			shift 2
			;;
		--first-name)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			first_name="${val}"
			shift 2
			;;
		--last-name)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			last_name="${val}"
			shift 2
			;;
		--company)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			company="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	[[ -z "${email}" ]] && {
		log_error "--email is required"
		return 1
	}
	_manyreach_require_jq || return 1

	local record=""
	record=$(jq -n \
		--arg email "${email}" \
		--arg firstName "${first_name}" \
		--arg lastName "${last_name}" \
		--arg company "${company}" \
		'{email: $email}
		 + (if ($firstName | length) > 0 then {firstName: $firstName} else {} end)
		 + (if ($lastName | length) > 0 then {lastName: $lastName} else {} end)
		 + (if ($company | length) > 0 then {company: $company} else {} end)')

	local response=""
	if [[ -n "${campaign_id}" ]]; then
		local query=""
		query=$(_manyreach_append_query "$query" "${MR_Q_CAMPAIGN_ID}" "${campaign_id}")
		[[ -n "${list_id}" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_LIST_ID}" "${list_id}")
		local bulk_body=""
		bulk_body=$(jq -n --argjson item "${record}" '{prospects: [$item]}')
		response=$(manyreach_request "POST" "/prospects/bulk${query}" "${bulk_body}") || return 1
	else
		local single_body="${record}"
		if [[ -n "${list_id}" ]]; then
			single_body=$(printf '%s' "${record}" | jq --argjson lid "${list_id}" '. + {baseListId: $lid}')
		fi
		response=$(manyreach_request "POST" "/prospects" "${single_body}") || return 1
	fi

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local id=""
	id=$(printf '%s' "${response}" | jq -r '.prospectId // .prospectIds[0] // .id // "unknown"' 2>/dev/null || echo "unknown")
	log_success "Prospect added: ${email} (ID: ${id})"
	return 0
}

_manyreach_csv_to_bulk_json() {
	local csv_file="$1"
	if ! command -v python3 &>/dev/null; then
		log_error "python3 is required to convert CSV to ManyReach v2 bulk JSON"
		return 1
	fi
	python3 -c '
import csv, json, sys
aliases = {
    "email": "email", "first_name": "firstName", "firstname": "firstName",
    "last_name": "lastName", "lastname": "lastName", "company": "company",
    "industry": "industry", "city": "city", "state": "state", "country": "country",
    "website": "website", "phone": "phone", "domain": "domain",
    "job_position": "jobPosition", "jobposition": "jobPosition",
    "location": "location", "notes": "notes", "icebreaker": "icebreaker",
    "company_size": "companySize", "companysize": "companySize",
}
for i in range(1, 21):
    aliases[f"custom{i}"] = f"custom{i}"
with open(sys.argv[1], "r", encoding="utf-8-sig", newline="") as fh:
    reader = csv.DictReader(fh)
    if not reader.fieldnames or "email" not in [f.strip().lower() for f in reader.fieldnames if f]:
        sys.stderr.write("CSV must include an email column\n")
        sys.exit(1)
    prospects = []
    for row in reader:
        item = {}
        for k, v in row.items():
            if not k or v is None:
                continue
            val = v.strip()
            if not val:
                continue
            mapped = aliases.get(k.strip().lower())
            if mapped:
                item[mapped] = val
        if item.get("email"):
            prospects.append(item)
if not prospects:
    sys.stderr.write("CSV contains no rows with an email address\n")
    sys.exit(1)
print(json.dumps({"prospects": prospects}))
' "${csv_file}"
}

cmd_prospects_import() {
	local campaign_id=""
	local list_id=""
	local csv_file=""
	local add_only_if_new="false"
	local not_in_other="false"
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--list)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_pos_int "${opt}" "${val}" || return 1
			list_id="${val}"
			shift 2
			;;
		--file)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			csv_file="${val}"
			shift 2
			;;
		--add-only-if-new)
			add_only_if_new="true"
			shift
			;;
		--not-in-other-campaign)
			not_in_other="true"
			shift
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	[[ -z "${csv_file}" ]] && {
		log_error "--file is required"
		return 1
	}
	[[ ! -f "${csv_file}" ]] && {
		log_error "File not found: ${csv_file}"
		return 1
	}
	_manyreach_require_jq || return 1

	local bulk_body=""
	bulk_body=$(_manyreach_csv_to_bulk_json "${csv_file}") || return 1

	local query=""
	[[ -n "${list_id}" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_LIST_ID}" "${list_id}")
	[[ -n "${campaign_id}" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_CAMPAIGN_ID}" "${campaign_id}")
	[[ "${add_only_if_new}" == "true" ]] && query=$(_manyreach_append_query "$query" "addOnlyIfNew" "true")
	[[ "${not_in_other}" == "true" ]] && query=$(_manyreach_append_query "$query" "notInOtherCampaign" "true")

	local response=""
	response=$(manyreach_request "POST" "/prospects/bulk${query}" "${bulk_body}") || return 1

	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local processed=""
	local inserted=""
	local updated=""
	local duplicates=""
	local campaign_added=""
	processed=$(printf '%s' "${response}" | jq -r '.totalProcessed // 0')
	inserted=$(printf '%s' "${response}" | jq -r '.prospectsInserted // 0')
	updated=$(printf '%s' "${response}" | jq -r '.prospectsUpdated // 0')
	duplicates=$(printf '%s' "${response}" | jq -r '.duplicatesInBatch // 0')
	campaign_added=$(printf '%s' "${response}" | jq -r '.campaignAdded // 0')
	log_success "Import complete: ${processed} processed (${inserted} inserted, ${updated} updated, ${duplicates} duplicate, ${campaign_added} added to campaign)"
	return 0
}

cmd_prospects_unsubscribe() {
	local prospect_id="${1:-}"
	shift 2>/dev/null || true
	_manyreach_validate_prospect_id "${prospect_id}" || return 1

	local campaign_id=""
	local raw_json="false"
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	local endpoint="/prospects/${prospect_id}"
	[[ -n "${campaign_id}" ]] && endpoint="/campaigns/${campaign_id}/prospects/${prospect_id}"

	local response=""
	response=$(manyreach_request "PATCH" "${endpoint}" '{"sendingStatus":"Unsub","sendingActive":false}') || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	log_success "Prospect ${prospect_id} marked unsubscribed (sendingStatus=Unsub, sendingActive=false)"
	return 0
}

# =============================================================================
# Sequence Commands (/api/v2/campaigns/{id}/sequences, /api/v2/sequences/{id}/followups)
# =============================================================================

cmd_sequences() {
	local subcommand="${1:-list}"
	shift 2>/dev/null || true

	case "${subcommand}" in
	list) cmd_sequences_list "$@" ;;
	followups | get) cmd_sequences_followups "$@" ;;
	add-step | add-followup) cmd_sequences_add_followup "$@" ;;
	*)
		log_error "Unknown sequences subcommand: ${subcommand}"
		log_info "Valid: list, followups, get, add-step, add-followup"
		return 1
		;;
	esac
}

cmd_sequences_list() {
	local campaign_id=""
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--campaign)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_campaign_id "${val}" || return 1
			campaign_id="${val}"
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	[[ -z "${campaign_id}" ]] && {
		log_error "--campaign is required"
		return 1
	}
	_manyreach_require_jq || return 1

	local response=""
	response=$(manyreach_request "GET" "/campaigns/${campaign_id}/sequences") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "%-10s  %-28s  %-16s  %s\n" "${MR_COL_ID}" "${MR_COL_NAME}" "SHORT_NAME" "CONDITION"
	printf "%s\n" "$(printf '%0.s-' {1..80})"
	printf '%s' "${response}" | jq -c "${MR_JQ_ITEMS}" 2>/dev/null | while IFS= read -r seq; do
		printf "%-10s  %-28s  %-16s  %s\n" \
			"$(printf '%s' "${seq}" | jq -r '.sequenceId // .id // "unknown"')" \
			"$(printf '%s' "${seq}" | jq -r '.name // ""')" \
			"$(printf '%s' "${seq}" | jq -r '.shortName // ""')" \
			"$(printf '%s' "${seq}" | jq -r '.conditionReply // ""')"
	done
	_manyreach_log_pagination "${response}" "sequence"
	return 0
}

cmd_sequences_followups() {
	local sequence_id="${1:-}"
	local json_flag="${2:-}"
	local raw_json="false"
	_manyreach_validate_sequence_id "${sequence_id}" || return 1
	[[ "${json_flag}" == "--json" ]] && raw_json="true"
	_manyreach_require_jq || return 1

	local response=""
	response=$(manyreach_request "GET" "/sequences/${sequence_id}/followups") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "%-10s  %-40s  %-14s  %s\n" "${MR_COL_ID}" "SUBJECT" "WAIT" "SENT/REPLIED"
	printf "%s\n" "$(printf '%0.s-' {1..84})"
	printf '%s' "${response}" | jq -c "${MR_JQ_ITEMS}" 2>/dev/null | while IFS= read -r step; do
		printf "%-10s  %-40s  %-14s  %s/%s\n" \
			"$(printf '%s' "${step}" | jq -r '.followupId // .id // "unknown"')" \
			"$(printf '%s' "${step}" | jq -r '.subject // ""')" \
			"$(printf '%s' "${step}" | jq -r '"\(.waitMin // 0) \(.waitUnits // "Days")"')" \
			"$(printf '%s' "${step}" | jq -r '.sentCount // 0')" \
			"$(printf '%s' "${step}" | jq -r '.replyCount // 0')"
	done
	_manyreach_log_pagination "${response}" "followup"
	return 0
}

cmd_sequences_add_followup() {
	local sequence_id=""
	local subject=""
	local body=""
	local wait_min="1"
	local wait_units="Days"
	local raw_json="false"

	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--sequence)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_validate_sequence_id "${val}" || return 1
			sequence_id="${val}"
			shift 2
			;;
		--subject)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			subject="${val}"
			shift 2
			;;
		--body)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			body="${val}"
			shift 2
			;;
		--delay-days)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_nonneg_int "${opt}" "${val}" || return 1
			wait_min="${val}"
			wait_units="Days"
			shift 2
			;;
		--wait-min)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			_manyreach_require_nonneg_int "${opt}" "${val}" || return 1
			wait_min="${val}"
			shift 2
			;;
		--wait-units)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			case "${val}" in
			Minutes | Hours | Days) wait_units="${val}" ;;
			*)
				log_error "--wait-units must be Minutes, Hours, or Days"
				return 1
				;;
			esac
			shift 2
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	[[ -z "${sequence_id}" ]] && {
		log_error "--sequence is required"
		return 1
	}
	[[ -z "${subject}" ]] && {
		log_error "--subject is required"
		return 1
	}
	[[ -z "${body}" ]] && {
		log_error "--body is required"
		return 1
	}
	_manyreach_require_jq || return 1

	local req_body=""
	req_body=$(jq -n \
		--arg s "${subject}" \
		--arg b "${body}" \
		--argjson w "${wait_min}" \
		--arg u "${wait_units}" \
		'{subject: $s, body: $b, waitMin: $w, waitUnits: $u}')

	local response=""
	response=$(manyreach_request "POST" "/sequences/${sequence_id}/followups" "${req_body}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	local id=""
	id=$(printf '%s' "${response}" | jq -r '.followupId // .id // "unknown"' 2>/dev/null || echo "unknown")
	log_success "Sequence follow-up added (ID: ${id})"
	return 0
}

# =============================================================================
# Stats Commands
# =============================================================================

cmd_stats() {
	local subcommand="${1:-}"
	shift 2>/dev/null || true

	case "${subcommand}" in
	campaign) cmd_stats_campaign "$@" ;;
	sender) cmd_senders_stats "campaign-stats" "$@" ;;
	*)
		log_error "Unknown stats subcommand: ${subcommand:-}"
		log_info "Valid: campaign, sender"
		return 1
		;;
	esac
}

cmd_stats_campaign() {
	local campaign_id="${1:-}"
	shift 2>/dev/null || true
	_manyreach_validate_campaign_id "${campaign_id}" || return 1

	local date_start=""
	local date_end=""
	local refresh="false"
	local raw_json="false"
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		local val="${2:-}"
		case "${opt}" in
		--date-start)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			date_start="${val}"
			shift 2
			;;
		--date-end)
			_manyreach_require_opt_val "${opt}" "$#" || return 1
			date_end="${val}"
			shift 2
			;;
		--refresh)
			refresh="true"
			shift
			;;
		--json)
			raw_json="true"
			shift
			;;
		*)
			log_error "Unknown option: ${opt}"
			return 1
			;;
		esac
	done

	_manyreach_require_jq || return 1

	local query=""
	[[ -n "$date_start" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_DATE_START}" "$date_start")
	[[ -n "$date_end" ]] && query=$(_manyreach_append_query "$query" "${MR_Q_DATE_END}" "$date_end")
	[[ "${refresh}" == "true" ]] && query=$(_manyreach_append_query "$query" "refresh" "true")

	local response=""
	response=$(manyreach_request "GET" "/campaigns/${campaign_id}/stats${query}") || return 1
	if [[ "${raw_json}" == "true" ]]; then
		_manyreach_print_json "${response}"
		return 0
	fi

	printf "Campaign Stats: %s\n" "${campaign_id}"
	printf "%-15s %s\n" "${MR_LBL_SENT}" "$(printf '%s' "${response}" | jq -r '(.sentSeries.count // [] | add) // 0')"
	printf "%-15s %s\n" "Initial sent:" "$(printf '%s' "${response}" | jq -r '(.sentInitialSeries.count // [] | add) // 0')"
	printf "%-15s %s\n" "Opened:" "$(printf '%s' "${response}" | jq -r '(.opensSeries.count // [] | add) // 0')"
	printf "%-15s %s\n" "Clicked:" "$(printf '%s' "${response}" | jq -r '(.clicksSeries.count // [] | add) // 0')"
	printf "%-15s %s\n" "Replied:" "$(printf '%s' "${response}" | jq -r '(.replySeries.count // [] | add) // 0')"
	printf "%-15s %s\n" "Unspammed:" "$(printf '%s' "${response}" | jq -r '(.unspamSeries.count // [] | add) // 0')"
	return 0
}

# =============================================================================
# Status Command
# =============================================================================

cmd_status() {
	log_info "ManyReach Helper v${VERSION}"

	if resolve_api_key >/dev/null 2>&1; then
		log_success "API key configured (X-API-Key)"
	else
		log_error "API key not configured"
		log_info "${MR_KEY_SET_HINT}"
		return 1
	fi

	_manyreach_require_jq || return 1
	log_success "jq available"

	log_info "Testing API v2 connectivity (GET /senders)..."
	local response=""
	if response=$(manyreach_request "GET" "/senders?page=1&limit=1"); then
		local total=""
		total=$(printf '%s' "${response}" | jq -r '.pagination.totalItems // ((.items // .data // []) | length)' 2>/dev/null || echo "0")
		log_success "API reachable — ${total} sender(s) available"
	else
		log_error "API connectivity test failed"
		return 1
	fi

	return 0
}

# =============================================================================
# Help & Main Dispatch
# =============================================================================

cmd_help() {
	sed -n '2,/^set -/p' "$0" | sed '/^set -/d' | sed 's/^# \?//'
	return 0
}

main() {
	local command="${1:-help}"
	shift 2>/dev/null || true

	case "${command}" in
	senders | mailboxes) cmd_senders "$@" ;;
	campaigns) cmd_campaigns "$@" ;;
	prospects | leads) cmd_prospects "$@" ;;
	sequences) cmd_sequences "$@" ;;
	stats) cmd_stats "$@" ;;
	status) cmd_status ;;
	help | -h | --help) cmd_help ;;
	version | -v | --version)
		echo "manyreach-helper.sh v${VERSION}"
		return 0
		;;
	*)
		log_error "Unknown command: ${command}"
		cmd_help
		return 1
		;;
	esac
}

main "$@"
