#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Profile README Render Library — Content Generation and Markdown Rendering
# =============================================================================
# Functions for rendering profile stats sections into markdown:
#   1. Apps     — macOS/Linux app name mapping and screen time section
#   2. Tables   — model usage table rendering with savings calculations
#   3. Generate — high-level section generators and cmd_generate entry point
#
# Usage: source "${SCRIPT_DIR}/profile-readme-render-lib.sh"
#        (Sourced automatically by profile-readme-helper.sh)
#
# Dependencies:
#   - profile-readme-data-lib.sh (format_*, cost_*, token_*, model usage)
#   - SCRIPT_DIR — set by orchestrator; this file provides a fallback
#   - sqlite3 (optional), jq
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PROFILE_README_RENDER_LIB_LOADED:-}" ]] && return 0
_PROFILE_README_RENDER_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback — needed when sourced from test harnesses
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

PROFILE_STATUS_UNAVAILABLE="unavailable"
PROFILE_BOOLEAN_TRUE="true"

# =============================================================================
# Apps — App Name Mapping and Screen Time Section
# =============================================================================

# --- Map bundle ID to friendly app name ---
_friendly_app_name() {
	local bundle="$1"
	case "$bundle" in
	# System apps
	com.apple.mail) echo "Mail" ;;
	com.apple.finder) echo "Finder" ;;
	com.apple.MobileSMS) echo "Messages" ;;
	com.apple.Photos) echo "Photos" ;;
	com.apple.Preview) echo "Preview" ;;
	com.apple.Safari) echo "Safari" ;;
	com.apple.iCal) echo "Calendar" ;;
	com.apple.systempreferences) echo "System Settings" ;;
	com.apple.AddressBook) echo "Contacts" ;;
	com.apple.Terminal) echo "Terminal" ;;
	com.apple.dt.Xcode) echo "Xcode" ;;
	com.apple.Notes) echo "Notes" ;;
	# Third-party apps
	org.tabby) echo "Tabby" ;;
	com.brave.Browser) echo "Brave Browser" ;;
	com.tinyspeck.slackmacgap) echo "Slack" ;;
	net.whatsapp.WhatsApp) echo "WhatsApp" ;;
	org.whispersystems.signal-desktop) echo "Signal" ;;
	com.spotify.client) echo "Spotify" ;;
	org.mozilla.firefox) echo "Firefox" ;;
	com.google.Chrome) echo "Chrome" ;;
	com.microsoft.VSCode) echo "VS Code" ;;
	com.google.antigravity) echo "Antigravity" ;;
	com.google.antigravity-ide) echo "Antigravity IDE" ;;
	ai.opencode.desktop) echo "OpenCode" ;;
	com.tddworks.claudebar) echo "ClaudeBar" ;;
	com.anthropic.claudefordesktop) echo "Claude" ;;
	com.openai.codex) echo "Codex" ;;
	com.canva.affinity) echo "Affinity" ;;
	org.libreoffice.script) echo "LibreOffice" ;;
	com.webcatalog.juli.facebook) echo "Facebook" ;;
	# Brave PWAs — extract from known mappings
	com.brave.Browser.app.mjoklplbddabcmpepnokjaffbmgbkkgg) echo "GitHub" ;;
	com.brave.Browser.app.lodlkdfmihgonocnmddehnfgiljnadcf) echo "X" ;;
	com.brave.Browser.app.agimnkijcaahngcdmfeangaknmldooml) echo "YouTube" ;;
	com.brave.Browser.app.imdajkchfecmmahjodnfnpihejhejdgo) echo "Amazon" ;;
	com.brave.Browser.app.ggjocahimgaohmigbfhghnlfcnjemagj) echo "Grok" ;;
	com.brave.Browser.app.mmkpebkcahljniimmcipdlmdonpnlild) echo "Nextcloud Talk" ;;
	com.brave.Browser.app.bkmlmojhimpoiaopgajnfcgdknkaklcc) echo "Nextcloud Talk 2" ;;
	com.brave.Browser.app.ohghonlafcimfigiajnmhdklcbjlbfda) echo "LinkedIn" ;;
	com.brave.Browser.app.akpamiohjfcnimfljfndmaldlcfphjmp) echo "Instagram" ;;
	com.brave.Browser.app.fmpnliohjhemenmnlpbfagaolkdacoja) echo "Claude" ;;
	com.brave.Browser.app.cadlkienfkclaiaibeoongdcgmdikeeg) echo "ChatGPT" ;;
	com.brave.Browser.app.gogeloecmlhfmifbfchpldmjclnfoiho) echo "Search Console" ;;
	com.brave.Browser.app.fbamlndehdinmdbhpcihcihhmjmmpgjn) echo "TradingView" ;;
	com.brave.Browser.app.fbjnhnmfhfifmkmokgjddadhphahbkpp) echo "Spaceship" ;;
	com.brave.Browser.app.mnhkaebcjjhencmpkapnbdaogjamfbcj) echo "Google Maps" ;;
	com.brave.Browser.app.kpmdbogdmbfckbgdfdffkleoleokbhod) echo "Perplexity" ;;
	com.brave.Browser.app.allndljdpmepdafjbbilonjhdgmlohlh) echo "X Pro" ;;
	com.brave.Browser.app.*)
		# Unknown Brave PWA — try to extract a readable suffix
		echo "Brave PWA"
		;;
	*)
		# Unknown — use last component of bundle ID
		local short
		short="${bundle##*.}"
		echo "$short"
		;;
	esac
	return 0
}

# --- Get top apps by screen time percentage (macOS only) ---
# Returns JSON array: [{"app":"Name","today_pct":N,"week_pct":N,"month_pct":N}, ...]
_get_top_apps() {
	local knowledge_db="${AIDEVOPS_KNOWLEDGE_DB:-${HOME}/Library/Application Support/Knowledge/knowledgeC.db}"

	if [[ "$(uname -s)" != "Darwin" ]] || [[ ! -f "$knowledge_db" ]]; then
		echo "[]"
		return 0
	fi

	local app_data
	app_data=$(python3 "${SCRIPT_DIR}/screen-time-interval-engine.py" apps \
		--os-type Darwin --db "$knowledge_db" 2>/dev/null) || app_data="[]"
	local app_rows=""
	local bundle today_pct week_pct month_pct name
	while IFS=$'\t' read -r bundle today_pct week_pct month_pct; do
		[[ -n "$bundle" ]] || continue
		name=$(_friendly_app_name "$bundle")
		app_rows="${app_rows}${name}	${today_pct:-0}	${week_pct:-0}	${month_pct:-0}"$'\n'
	done < <(printf '%s' "$app_data" | jq -r '.[] | [.bundle, .today_pct, .week_pct, .month_pct] | @tsv')

	printf '%s' "$app_rows" | jq -Rn '[inputs | split("\t") | {app: .[0], today_pct: (.[1] | tonumber), week_pct: (.[2] | tonumber), month_pct: (.[3] | tonumber)}]'
	return 0
}

# =============================================================================
# Tables — Model Usage Table Rendering
# =============================================================================

# --- Merge model rows that share a display name ---
# Dated IDs (claude-opus-4-6-20250610) and their undated alias render with the
# same cleaned name; summing them avoids duplicate table rows (GH#32744).
# Session hours stay unknown (null) when any merged row lacks them; a session
# that used both IDs is counted once per ID.
_merge_model_rows_by_display_name() {
	local model_json="$1"
	local merged
	merged=$(printf '%s' "$model_json" | jq -c --arg array_type "${PROFILE_JSON_ARRAY_TYPE:-array}" '
		if type != $array_type then . else
			map(. + {model: ((.model // "") | sub("-[0-9]{8}$"; ""))})
			| group_by(.model)
			| map(
				if length == 1 then .[0] else
					reduce .[] as $row (.[0] + {requests: 0, input_tokens: 0, output_tokens: 0,
						cache_read_tokens: 0, cache_write_tokens: 0, session_count: 0, session_hours: 0, cost_total: 0};
						.requests += ($row.requests // 0)
						| .input_tokens += ($row.input_tokens // 0)
						| .output_tokens += ($row.output_tokens // 0)
						| .cache_read_tokens += ($row.cache_read_tokens // 0)
						| .cache_write_tokens += ($row.cache_write_tokens // 0)
						| .session_count += ($row.session_count // 0)
						| .cost_total += ($row.cost_total // 0)
						| .session_hours = (if .session_hours == null or $row.session_hours == null
							then null else .session_hours + $row.session_hours end))
				end)
		end' 2>/dev/null) || merged=""
	if [[ -n "$merged" ]]; then
		printf '%s\n' "$merged"
	else
		printf '%s\n' "$model_json"
	fi
	return 0
}

# --- Render one model usage table row ---
# Hit rate is the share of all prompt tokens served from cache. Cache writes are
# uncached prompt tokens (Anthropic reports them separately from input), so
# omitting them overstated Claude rows as 100% (GH#32744).
_render_model_usage_row() {
	local row="$1"
	local model requests input output cache cache_write cache_hit_pct session_count session_hours
	IFS=$'\t' read -r model requests input output cache cache_write cache_hit_pct session_count session_hours < <(
		echo "$row" | jq -r '
			((.input_tokens // 0) + (.cache_write_tokens // 0) + (.cache_read_tokens // 0)) as $prompt
			| [.model, (.requests // 0), (.input_tokens // 0), (.output_tokens // 0), (.cache_read_tokens // 0),
				(.cache_write_tokens // 0),
				(if $prompt > 0 then (((.cache_read_tokens // 0) / $prompt * 1000 | round) / 10) else 0 end),
				(.session_count // 0), (.session_hours // "unknown")]
			| @tsv'
	)
	local f_session_hours="—"
	if [[ "$session_hours" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
		f_session_hours="$(_format_number "$(_format_hours "$session_hours")")h"
	fi
	printf '| %s | %s | %s | %s | %s | %s | %s%% | %s | %s |' \
		"$(_clean_model_name "$model")" "$(_format_number "$requests")" "$(_format_tokens "$input")" \
		"$(_format_tokens "$output")" "$(_format_tokens "$cache")" "$(_format_tokens "$cache_write")" \
		"$(_format_hours "$cache_hit_pct")" "$(_format_number "$session_count")" "$f_session_hours"
	return 0
}

# --- Render a model usage table ---
# Usage: _render_model_usage_table <heading> <model_json> <token_totals_json>
# Outputs a markdown table with model usage, cache efficiency, and session totals.
_render_model_usage_table() {
	local heading="$1"
	local model_json="$2"
	local token_totals="$3"

	# Skip entirely if no model data
	local model_count
	model_count=$(echo "$model_json" | jq -r 'if type == "array" then [.[] | select((.requests // 0) > 0)] | length else 0 end' 2>/dev/null)
	if [[ "${model_count:-0}" == "0" ]]; then
		return 0
	fi
	model_json=$(_merge_model_rows_by_display_name "$model_json")

	local total_sessions=0
	local model_rows="" row
	total_sessions=$(echo "$model_json" | jq -r '[.[] | .total_session_count // 0] | max // 0' 2>/dev/null || printf '0\n')
	if [[ "$total_sessions" -eq 0 ]]; then
		total_sessions=$(echo "$model_json" | jq -r '[.[] | .session_count // 0] | add // 0' 2>/dev/null || printf '0\n')
	fi

	while IFS= read -r row; do
		model_rows="${model_rows}$(_render_model_usage_row "$row")
"
	done < <(echo "$model_json" | jq -c 'sort_by(-(.requests // 0)) | .[] | select((.requests // 0) > 0)')

	# Totals over the same rendered rows; hours stay unknown if any row lacks them.
	local total_requests total_input total_output total_cache total_cache_write total_session_hours
	IFS=$'\t' read -r total_requests total_input total_output total_cache total_cache_write total_session_hours < <(
		echo "$model_json" | jq -r '[.[] | select((.requests // 0) > 0)]
			| [(map(.requests // 0) | add), (map(.input_tokens // 0) | add), (map(.output_tokens // 0) | add),
				(map(.cache_read_tokens // 0) | add), (map(.cache_write_tokens // 0) | add),
				(if all(.[]; (.session_hours | type) == "number" and .session_hours >= 0)
					then (map(.session_hours) | add) else "unknown" end)]
			| @tsv'
	)

	local f_total_req f_total_in f_total_out f_total_cache f_total_cache_write f_total_sessions f_total_session_hours
	f_total_req=$(_format_number "$total_requests")
	f_total_in=$(_format_tokens "$total_input")
	f_total_out=$(_format_tokens "$total_output")
	f_total_cache=$(_format_tokens "$total_cache")
	f_total_cache_write=$(_format_tokens "$total_cache_write")
	f_total_sessions=$(_format_number "$total_sessions")
	if [[ "$total_session_hours" =~ ^[0-9]+([.][0-9]+)?$ ]]; then
		f_total_session_hours="$(_format_number "$(_format_hours "$total_session_hours")")h"
	else
		f_total_session_hours="—"
	fi

	# Token totals for footer
	local all_tokens cache_pct
	all_tokens=$(echo "$token_totals" | jq -r '.total_all')
	cache_pct=$(echo "$token_totals" | jq -r '.cache_hit_pct')
	local f_all_tokens
	f_all_tokens=$(_format_tokens "$all_tokens")

	cat <<EOF

## ${heading}

| Model | Requests | Input | Output | Cache read | Cache write | Cache Hit-Rate % | Session Count | Session Hours |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
${model_rows}| **Total** | **${f_total_req}** | **${f_total_in}** | **${f_total_out}** | **${f_total_cache}** | **${f_total_cache_write}** | **${cache_pct}%** | **${f_total_sessions}** | **${f_total_session_hours}** |

_${f_all_tokens} total tokens processed. ${cache_pct}% cache hit rate._
EOF

	return 0
}

# --- Map harness identifier to display name ---
_harness_display_name() {
	local harness="$1"
	case "$harness" in
	opencode) echo "OpenCode" ;;
	opencode-v2) echo "OpenCode 2" ;;
	antigravity) echo "Antigravity" ;;
	agy) echo "Antigravity CLI (agy)" ;;
	antigravity-ide) echo "Antigravity IDE" ;;
	claude-code) echo "Claude Code" ;;
	codex) echo "Codex" ;;
	amp) echo "Amp" ;;
	hermes) echo "Hermes" ;;
	pi) echo "Pi" ;;
	gemini-cli) echo "Gemini CLI" ;;
	*) echo "$harness" ;;
	esac
	return 0
}

# --- Render one AI harness usage table row ---
_render_harness_usage_row() {
	local row="$1"
	local label req_30d tok_30d req_all tok_all sess_all
	IFS=$'\t' read -r label req_30d tok_30d req_all tok_all sess_all < <(
		printf '%s' "$row" | jq -r '[
			(.label // .harness // "Unknown"),
			(.requests_30d // 0),
			(.tokens_30d // 0),
			(.requests_all // 0),
			(.tokens_all // 0),
			(.sessions_all // 0)
		] | @tsv'
	)
	printf '| %s | %s | %s | %s | %s | %s |' \
		"$label" "$(_format_number "$req_30d")" "$(_format_tokens "$tok_30d")" \
		"$(_format_number "$req_all")" "$(_format_tokens "$tok_all")" "$(_format_number "$sess_all")"
	return 0
}

# --- Render the AI Harness Usage table when multiple or non-OpenCode harnesses exist ---
_render_harness_usage_table() {
	local harnesses_json="$1"
	if ! printf '%s' "$harnesses_json" | jq -e --arg array_type "${PROFILE_JSON_ARRAY_TYPE:-array}" '
		type == $array_type
		and ([.[] | select((.requests_all // 0) > 0)] as $active
			| (($active | length) >= 2) or any($active[]; (.harness // "") != "opencode"))
	' >/dev/null 2>&1; then
		return 0
	fi

	local rows="" row=""
	while IFS= read -r row; do
		rows="${rows}$(_render_harness_usage_row "$row")
"
	done < <(printf '%s' "$harnesses_json" | jq -c 'sort_by(-(.requests_all // 0), .harness) | .[] | select((.requests_all // 0) > 0)')

	local tot_req_30d tot_tok_30d tot_req_all tot_tok_all tot_sess_all
	IFS=$'\t' read -r tot_req_30d tot_tok_30d tot_req_all tot_tok_all tot_sess_all < <(
		printf '%s' "$harnesses_json" | jq -r '
			[.[] | select((.requests_all // 0) > 0)]
			| [
				(map(.requests_30d // 0) | add // 0),
				(map(.tokens_30d // 0) | add // 0),
				(map(.requests_all // 0) | add // 0),
				(map(.tokens_all // 0) | add // 0),
				(map(.sessions_all // 0) | add // 0)
			] | @tsv'
	)

	cat <<EOF

## AI Harness Usage

| Harness | Requests (30d) | Tokens (30d) | Requests (all time) | Tokens (all time) | Sessions (all time) |
| --- | ---: | ---: | ---: | ---: | ---: |
${rows}| **Total** | **$(_format_number "$tot_req_30d")** | **$(_format_tokens "$tot_tok_30d")** | **$(_format_number "$tot_req_all")** | **$(_format_tokens "$tot_tok_all")** | **$(_format_number "$tot_sess_all")** |

_Counts combine local harness logs across installed coding assistants (OpenCode, OpenCode 2, Antigravity, agy, Claude Code, Codex, Amp, Hermes, Pi, Gemini CLI). Terminal multiplexers such as Herdr attribute usage to each underlying harness without double-counting._
EOF
	return 0
}

# --- Re-emit the published model usage sections when the source is incomplete ---
# Usage: _render_preserved_model_usage_sections <previous_readme_path>
# Copies every "## AI Model Usage" and "## AI Harness Usage" section inside
# the STATS markers verbatim, in the same shape the renderers emit. Without a
# previous README it states that usage is still being indexed instead of
# rendering an unrelated fallback population (t19429).
_render_preserved_model_usage_sections() {
	local previous_readme="${1:-}"
	local sections=""
	if [[ -n "$previous_readme" && -f "$previous_readme" ]]; then
		sections=$(awk '
			/<!-- STATS-START -->/ { in_stats = 1; next }
			/<!-- STATS-END -->/ { in_stats = 0; keep = 0; next }
			/^## / { keep = in_stats && ($0 ~ /^## AI (Model|Harness) Usage/) }
			keep { print }
		' "$previous_readme")
	fi
	if [[ -n "$sections" ]]; then
		printf '\n%s\n' "$sections"
		return 0
	fi
	cat <<'EOF'

## AI Model Usage

_Model usage is still being indexed from local observability data and will appear after a later update._
EOF
	return 0
}

# --- Re-emit the published "Work with AI" section when session time is incomplete ---
# Usage: _render_preserved_work_with_ai_section <previous_readme_path>
# Prints the previous "## Work with AI" section inside the STATS markers
# verbatim, or nothing (return 1) when none was published (t19433).
_render_preserved_work_with_ai_section() {
	local previous_readme="${1:-}"
	local section=""
	if [[ -n "$previous_readme" && -f "$previous_readme" ]]; then
		section=$(awk '
			/<!-- STATS-START -->/ { in_stats = 1; next }
			/<!-- STATS-END -->/ { in_stats = 0; keep = 0; next }
			/^## / { keep = in_stats && ($0 ~ /^## Work with AI/) }
			keep { print }
		' "$previous_readme")
	fi
	[[ -n "$section" ]] || return 1
	printf '%s\n' "$section"
	return 0
}

# =============================================================================
# Generate — Section Generators and cmd_generate Entry Point
# =============================================================================

# --- Extract and format session time variables for all periods ---
# Populates variables in the caller's scope via stdout as shell assignments.
# Usage: eval "$(_generate_session_time_vars <day_json> <week_json> <month_json> <year_json>)"
_generate_session_time_vars() {
	local day_json="$1"
	local week_json="$2"
	local month_json="$3"
	local year_json="$4"

	local day_human day_interactive_machine day_worker_human day_worker day_total day_interactive day_workers
	day_human=$(_format_hours "$(echo "$day_json" | jq -r '(.interactive_human_hours // 0)')")
	day_interactive_machine=$(_format_hours "$(echo "$day_json" | jq -r '(.interactive_machine_hours // 0)')")
	day_worker_human=$(_format_hours "$(echo "$day_json" | jq -r '(.worker_human_hours // 0)')")
	day_worker=$(_format_hours "$(echo "$day_json" | jq -r '(.worker_machine_hours // 0)')")
	day_total=$(_format_hours "$(echo "$day_json" | jq -r '(.total_human_hours // 0) + (.total_machine_hours // 0)')")
	# Keep counts raw here; _generate_work_with_ai_table formats them once.
	# Pre-formatting creates comma strings that _format_number later rejects as
	# non-numeric, turning 1,000+ session counts into 0.
	day_interactive=$(echo "$day_json" | jq -r '(.interactive_sessions // 0)')
	day_workers=$(echo "$day_json" | jq -r '(.worker_sessions // 0)')

	local week_human week_interactive_machine week_worker_human week_worker week_total week_interactive week_workers
	week_human=$(_format_hours "$(echo "$week_json" | jq -r '(.interactive_human_hours // 0)')")
	week_interactive_machine=$(_format_hours "$(echo "$week_json" | jq -r '(.interactive_machine_hours // 0)')")
	week_worker_human=$(_format_hours "$(echo "$week_json" | jq -r '(.worker_human_hours // 0)')")
	week_worker=$(_format_hours "$(echo "$week_json" | jq -r '(.worker_machine_hours // 0)')")
	week_total=$(_format_hours "$(echo "$week_json" | jq -r '(.total_human_hours // 0) + (.total_machine_hours // 0)')")
	week_interactive=$(echo "$week_json" | jq -r '(.interactive_sessions // 0)')
	week_workers=$(echo "$week_json" | jq -r '(.worker_sessions // 0)')

	local month_human month_interactive_machine month_worker_human month_worker month_total month_interactive month_workers
	month_human=$(_format_hours "$(echo "$month_json" | jq -r '(.interactive_human_hours // 0)')")
	month_interactive_machine=$(_format_hours "$(echo "$month_json" | jq -r '(.interactive_machine_hours // 0)')")
	month_worker_human=$(_format_hours "$(echo "$month_json" | jq -r '(.worker_human_hours // 0)')")
	month_worker=$(_format_hours "$(echo "$month_json" | jq -r '(.worker_machine_hours // 0)')")
	month_total=$(_format_hours "$(echo "$month_json" | jq -r '(.total_human_hours // 0) + (.total_machine_hours // 0)')")
	month_interactive=$(echo "$month_json" | jq -r '(.interactive_sessions // 0)')
	month_workers=$(echo "$month_json" | jq -r '(.worker_sessions // 0)')

	local year_human year_interactive_machine year_worker_human year_worker year_total year_interactive year_workers
	year_human=$(_format_hours "$(echo "$year_json" | jq -r '(.interactive_human_hours // 0)')")
	year_interactive_machine=$(_format_hours "$(echo "$year_json" | jq -r '(.interactive_machine_hours // 0)')")
	year_worker_human=$(_format_hours "$(echo "$year_json" | jq -r '(.worker_human_hours // 0)')")
	year_worker=$(_format_hours "$(echo "$year_json" | jq -r '(.worker_machine_hours // 0)')")
	year_total=$(_format_hours "$(echo "$year_json" | jq -r '(.total_human_hours // 0) + (.total_machine_hours // 0)')")
	year_interactive=$(echo "$year_json" | jq -r '(.interactive_sessions // 0)')
	year_workers=$(echo "$year_json" | jq -r '(.worker_sessions // 0)')

	# Emit as shell variable assignments for eval
	printf 'day_human=%q day_interactive_machine=%q day_worker_human=%q day_worker=%q day_total=%q day_interactive=%q day_workers=%q\n' \
		"$day_human" "$day_interactive_machine" "$day_worker_human" "$day_worker" "$day_total" "$day_interactive" "$day_workers"
	printf 'week_human=%q week_interactive_machine=%q week_worker_human=%q week_worker=%q week_total=%q week_interactive=%q week_workers=%q\n' \
		"$week_human" "$week_interactive_machine" "$week_worker_human" "$week_worker" "$week_total" "$week_interactive" "$week_workers"
	printf 'month_human=%q month_interactive_machine=%q month_worker_human=%q month_worker=%q month_total=%q month_interactive=%q month_workers=%q\n' \
		"$month_human" "$month_interactive_machine" "$month_worker_human" "$month_worker" "$month_total" "$month_interactive" "$month_workers"
	printf 'year_human=%q year_interactive_machine=%q year_worker_human=%q year_worker=%q year_total=%q year_interactive=%q year_workers=%q\n' \
		"$year_human" "$year_interactive_machine" "$year_worker_human" "$year_worker" "$year_total" "$year_interactive" "$year_workers"
	return 0
}

# --- Generate the Top Apps by Screen Time markdown section ---
# Outputs the full markdown block, or nothing if no app data available.
_generate_top_apps_section() {
	local top_apps_json
	top_apps_json=$(_get_top_apps)

	if ! printf '%s' "$top_apps_json" | jq -e 'length > 0' >/dev/null 2>&1; then
		return 0
	fi

	local app_rows
	app_rows=$(printf '%s' "$top_apps_json" | jq -r '
		def pct: if . == 0 then "--" else (tostring + "%") end;
		.[] | "| \(.app) | \(.today_pct | pct) | \(.week_pct | pct) | \(.month_pct | pct) |"
	')

	cat <<EOF

## Top Apps by Screen Time

| App | Yesterday | Prior 7 Days | Prior 28 Days |
| --- | ---: | ---: | ---: |
${app_rows}
_Top 10 apps by foreground time share across completed local calendar days. Mac only._
EOF
	return 0
}

# --- Generate the Work with AI markdown table ---
# Usage: _generate_work_with_ai_table <screen_json> <day_json> <week_json> <month_json> <year_json> [input_json]
_generate_screen_time_vars() {
	local screen_json="$1"
	local values screen_today screen_week screen_month screen_year screen_status year_estimated screen_source
	local screen_detail screen_note none="none"
	# screen_detail names why periods are unavailable (e.g. no sampler samples
	# yet); screen_note dates the start of Linux input sampling inside the
	# 28-day window so partial early periods are not read as low usage.
	if ! values=$(printf '%s' "$screen_json" | jq -er --arg unavailable "$PROFILE_STATUS_UNAVAILABLE" --arg none "$none" --arg unknown unknown '
		if type != "object" then error("screen payload must be an object") else . end |
		[
			(if .today_hours == null then $unavailable else ((.today_hours * 10 | round / 10 | tostring) + "h") end),
			(if .week_hours == null then $unavailable else ((.week_hours * 10 | round / 10 | tostring) + "h") end),
			(if .month_hours == null then $unavailable else ((.month_hours * 10 | round / 10 | tostring) + "h") end),
			(if .year_hours == null then $unavailable else ((.year_hours | round | tostring) + "h") end),
			([.periods?.day?.status // $unavailable, .periods?.week?.status // $unavailable, .periods?.month?.status // $unavailable, .periods?.year?.status // $unavailable] | unique | join(", ")),
			(.periods?.year?.estimated // false),
			(.periods?.month?.source // $unavailable),
			(.periods | if type == "object" then [.[] | objects | select(.status == $unavailable) | .reason | strings | select(. != $unknown)] else [] end |
				unique | if length > 0 then " (" + join(", ") + ")" else $none end),
			(.periods?.month? // {} | if (.observed_since_epoch | type) == "number" and .observed_since_epoch > (.period_start_epoch // 0)
				then " Input sampling began " + (.observed_since_epoch | floor | strflocaltime("%Y-%m-%d")) +
					((.coverage_days | numbers | " (" + tostring + " of 28 days sampled)") // "") +
					"; earlier days are not counted."
				else $none end)
		] | @tsv
	'); then
		echo "Warning: screen-time payload is invalid; rendering unavailable values" >&2
		printf -v values '%s\t%s\t%s\t%s\t%s\tfalse\t%s\t%s\t%s' \
			"$PROFILE_STATUS_UNAVAILABLE" "$PROFILE_STATUS_UNAVAILABLE" "$PROFILE_STATUS_UNAVAILABLE" \
			"$PROFILE_STATUS_UNAVAILABLE" "$PROFILE_STATUS_UNAVAILABLE" "$PROFILE_STATUS_UNAVAILABLE" "$none" "$none"
	fi
	IFS=$'\t' read -r screen_today screen_week screen_month screen_year screen_status year_estimated screen_source screen_detail screen_note <<<"$values"
	[[ "$screen_detail" == "$none" ]] && screen_detail=""
	[[ "$screen_note" == "$none" ]] && screen_note=""
	local year_prefix="" year_suffix=""
	if [[ "$year_estimated" == "$PROFILE_BOOLEAN_TRUE" ]]; then
		year_prefix="~"
		year_suffix="*"
	fi
	printf 'screen_today=%q screen_week=%q screen_month=%q screen_year=%q screen_status=%q screen_source=%q year_prefix=%q year_suffix=%q screen_detail=%q screen_note=%q\n' \
		"$screen_today" "$screen_week" "$screen_month" "$screen_year" "$screen_status" "$screen_source" "$year_prefix" "$year_suffix" \
		"$screen_detail" "$screen_note"
	return 0
}

# --- macOS input-activity row and footnote (same 5-minute idle rule as Linux) ---
# Usage: _generate_input_activity_vars <input_json> <label>
# Emits input_row and input_note assignments for eval.
_generate_input_activity_vars() {
	local input_json="$1"
	local label="$2"
	local screen_today screen_week screen_month screen_year screen_status screen_source year_prefix year_suffix screen_detail screen_note
	eval "$(_generate_screen_time_vars "$input_json")"
	local input_row input_note estimate_note=""
	[[ -n "$year_suffix" ]] && estimate_note=" *365-day estimate uses sampled calendar coverage."
	input_row="| ${label} | ${screen_today} | ${screen_week} | ${screen_month} | ${year_prefix}${screen_year}${year_suffix} |"
	input_note="_Input activity from ${screen_source} (time from each keyboard, mouse or trackpad input until 5 idle minutes); collection status: ${screen_status}${screen_detail}.${screen_note}${estimate_note}_"
	printf 'input_row=%q input_note=%q\n' "$input_row" "$input_note"
	return 0
}

# --- Describe which Linux input sources the latest sample could read ---
# Usage: _input_evidence_note <screen_json>
# Outputs a sentence (leading space) or nothing when evidence is absent.
_input_evidence_note() {
	local screen_json="$1"
	printf '%s' "$screen_json" | jq -r '
		[(.evidence // []) | arrays | .[]] as $kinds |
		if ($kinds | length) == 0 then ""
		else
			($kinds | any(. == "gnome-idle-monitor" or . == "screensaver-idle" or . == "xprintidle" or . == "logind-idle-hint" or . == "fixture-desktop-idle")) as $desktop |
			($kinds | any(. == "tty-atime")) as $terminal |
			" Latest sample measured: " + (
				if $desktop and $terminal then "desktop and terminal input"
				elif $desktop then "desktop input"
				elif ($kinds | any(. == "graphical-idle-unavailable")) then "terminal input only; a desktop session was present but its idle time was unreadable, so desktop work is not counted"
				elif ($kinds | any(. == "locked")) then "no input (session locked)"
				elif $terminal then "terminal input only; no desktop session on this host"
				else "no readable input source" end) + "."
		end' 2>/dev/null || true
	return 0
}

_generate_work_count_vars() {
	local day_interactive="$1" week_interactive="$2" month_interactive="$3" year_interactive="$4"
	local day_workers="$5" week_workers="$6" month_workers="$7" year_workers="$8"
	local month_total="$9"
	shift 9
	local year_total="$1"
	printf 'f_day_int=%q f_week_int=%q f_month_int=%q f_year_int=%q f_day_wrk=%q f_week_wrk=%q f_month_wrk=%q f_year_wrk=%q f_month_total=%q f_year_total=%q\n' \
		"$(_format_number "$day_interactive")" "$(_format_number "$week_interactive")" \
		"$(_format_number "$month_interactive")" "$(_format_number "$year_interactive")" \
		"$(_format_number "$day_workers")" "$(_format_number "$week_workers")" \
		"$(_format_number "$month_workers")" "$(_format_number "$year_workers")" \
		"$(_format_number "$month_total")" "$(_format_number "$year_total")"
	return 0
}

_period_unavailable_assignments() {
	local period_json="$1"
	shift
	if ! printf '%s' "$period_json" | jq -e --arg unavailable "$PROFILE_STATUS_UNAVAILABLE" '(.status // "ok") == $unavailable' >/dev/null 2>&1; then
		return 0
	fi
	local variable_name
	for variable_name in "$@"; do
		printf '%s=%q ' "$variable_name" "$PROFILE_STATUS_UNAVAILABLE"
	done
	printf '\n'
	return 0
}

_format_work_hour_cell() {
	local value="$1"
	if [[ "$value" == "$PROFILE_STATUS_UNAVAILABLE" ]]; then
		printf '%s' "$value"
	else
		printf '%sh' "$value"
	fi
	return 0
}

_profile_period_json() {
	local periods_json="$1"
	local period_key="$2"
	printf '%s' "$periods_json" | jq -c --arg key "$period_key" --arg unavailable "$PROFILE_STATUS_UNAVAILABLE" '.[$key] // {status:$unavailable}'
	return 0
}

# --- Format a footnote listing assistant harnesses included in session time ---
_format_session_harnesses_note() {
	local year_json="$1"
	if ! printf '%s' "$year_json" | jq -e --arg array_type "${PROFILE_JSON_ARRAY_TYPE:-array}" '
		(.harnesses | type) == $array_type
		and (((.harnesses | length) >= 2) or any(.harnesses[]; . != "opencode"))
	' >/dev/null 2>&1; then
		return 0
	fi
	local harness="" labels=""
	while IFS= read -r harness; do
		[[ -n "$harness" ]] || continue
		local name
		name=$(_harness_display_name "$harness")
		if [[ -n "$labels" ]]; then
			labels="${labels}, ${name}"
		else
			labels="$name"
		fi
	done < <(printf '%s' "$year_json" | jq -r '.harnesses[]')
	if [[ -n "$labels" ]]; then
		printf '\n\n_Assistant session sources: %s._' "$labels"
	fi
	return 0
}

_generate_work_with_ai_table() {
	local screen_json="$1"
	local day_json="$2"
	local week_json="$3"
	local month_json="$4"
	local year_json="$5"
	# Optional macOS input-activity payload (screen-time-helper.sh input-stats).
	local input_json="${6:-}"

	local screen_today screen_week screen_month screen_year screen_status screen_source year_prefix year_suffix screen_detail screen_note
	eval "$(_generate_screen_time_vars "$screen_json")"

	# Extract and format session time variables for all periods
	local day_human day_interactive_machine day_worker_human day_worker day_total day_interactive day_workers
	local week_human week_interactive_machine week_worker_human week_worker week_total week_interactive week_workers
	local month_human month_interactive_machine month_worker_human month_worker month_total month_interactive month_workers
	local year_human year_interactive_machine year_worker_human year_worker year_total year_interactive year_workers
	eval "$(_generate_session_time_vars "$day_json" "$week_json" "$month_json" "$year_json")"

	local f_day_int f_week_int f_month_int f_year_int
	local f_day_wrk f_week_wrk f_month_wrk f_year_wrk
	local f_month_total f_year_total
	eval "$(_generate_work_count_vars "$day_interactive" "$week_interactive" "$month_interactive" "$year_interactive" \
		"$day_workers" "$week_workers" "$month_workers" "$year_workers" "$month_total" "$year_total")"

	# A failed collector is not a valid zero. Preserve legitimate zero values only
	# when the corresponding period explicitly reports status=ok.
	eval "$(_period_unavailable_assignments "$day_json" day_human day_interactive_machine day_worker_human day_worker day_total f_day_int f_day_wrk)"
	eval "$(_period_unavailable_assignments "$week_json" week_human week_interactive_machine week_worker_human week_worker week_total f_week_int f_week_wrk)"
	eval "$(_period_unavailable_assignments "$month_json" month_human month_interactive_machine month_worker_human month_worker f_month_total f_month_int f_month_wrk)"
	eval "$(_period_unavailable_assignments "$year_json" year_human year_interactive_machine year_worker_human year_worker f_year_total f_year_int f_year_wrk)"

	# Platform labels: macOS screen time is display-on time; Linux has no display
	# store, so its row is input activity. A macOS input-activity row uses the
	# Linux rule so the two platforms can be compared like for like.
	local os_type screen_label note_label="Screen time" input_row="" input_note="" evidence_note=""
	os_type="$(uname -s)"
	case "$os_type" in
	Darwin)
		screen_label="Screen time (Mac)"
		if [[ -n "$input_json" ]]; then
			eval "$(_generate_input_activity_vars "$input_json" "Input activity (Mac)")"
		fi
		;;
	Linux)
		screen_label="Input activity (Linux)"
		note_label="Input activity"
		evidence_note=$(_input_evidence_note "$screen_json")
		;;
	*)
		screen_label="Screen time"
		;;
	esac
	local screen_rows="| ${screen_label} | ${screen_today} | ${screen_week} | ${screen_month} | ${year_prefix}${screen_year}${year_suffix} |"
	local year_estimate_note=""
	[[ -n "$year_suffix" ]] && year_estimate_note=" *365-day estimate uses observed calendar coverage."
	local screen_notes="_${note_label} from ${screen_source}; collection status: ${screen_status}${screen_detail}.${screen_note}${evidence_note}${year_estimate_note}_"
	if [[ -n "$input_row" ]]; then
		screen_rows+=$'\n'"${input_row}"
		screen_notes+=$'\n\n'"${input_note}"
	fi

	local session_coverage_note=""
	local session_observed_days
	session_observed_days=$(echo "$year_json" | jq -r '(.observed_days // 0 | floor)')
	if [[ "$session_observed_days" =~ ^[0-9]+$ ]] &&
		[[ "$session_observed_days" -gt 0 && "$session_observed_days" -lt 330 ]]; then
		session_coverage_note=$'\n\n'"_AI session 365-day totals cover ${session_observed_days} days of local assistant session history (not extrapolated)._"
	fi
	local session_harnesses_note=""
	session_harnesses_note=$(_format_session_harnesses_note "$year_json")

	cat <<EOF
## Work with AI

| Metric | Yesterday | Prior 7 Days | Prior 28 Days | Prior 365 Days |
| --- | ---: | ---: | ---: | ---: |
${screen_rows}
| Interactive human attention | $(_format_work_hour_cell "$day_human") | $(_format_work_hour_cell "$week_human") | $(_format_work_hour_cell "$month_human") | $(_format_work_hour_cell "$year_human") |
| Interactive AI generation | $(_format_work_hour_cell "$day_interactive_machine") | $(_format_work_hour_cell "$week_interactive_machine") | $(_format_work_hour_cell "$month_interactive_machine") | $(_format_work_hour_cell "$year_interactive_machine") |
| Worker-classified human attention | $(_format_work_hour_cell "$day_worker_human") | $(_format_work_hour_cell "$week_worker_human") | $(_format_work_hour_cell "$month_worker_human") | $(_format_work_hour_cell "$year_worker_human") |
| Worker/headless AI generation | $(_format_work_hour_cell "$day_worker") | $(_format_work_hour_cell "$week_worker") | $(_format_work_hour_cell "$month_worker") | $(_format_work_hour_cell "$year_worker") |
| Additive observed work | $(_format_work_hour_cell "$day_total") | $(_format_work_hour_cell "$week_total") | $(_format_work_hour_cell "$f_month_total") | $(_format_work_hour_cell "$f_year_total") |
| Interactive sessions | ${f_day_int} | ${f_week_int} | ${f_month_int} | ${f_year_int} |
| Worker sessions | ${f_day_wrk} | ${f_week_wrk} | ${f_month_wrk} | ${f_year_wrk} |

${screen_notes}

_Periods are completed local calendar days ending at midnight; today is excluded._

_Human attention is unioned wall-clock time, so overlapping sessions are not double-counted. AI generation is additive machine work across sessions; it is not wall-clock concurrency._${session_coverage_note}${session_harnesses_note}
EOF
	return 0
}

# --- Generate the stats markdown ---
cmd_generate() {
	# Gather all data
	local screen_json input_json=""
	screen_json=$(_get_screen_time)
	# Linux screen time already is input activity; macOS adds a matching row.
	if [[ "$(uname -s)" == "Darwin" ]]; then
		input_json=$(_get_input_activity)
	fi

	local session_periods day_json week_json month_json year_json
	session_periods=$(_get_profile_session_times)
	day_json=$(_profile_period_json "$session_periods" "day")
	week_json=$(_profile_period_json "$session_periods" "week")
	month_json=$(_profile_period_json "$session_periods" "28d")
	year_json=$(_profile_period_json "$session_periods" "year")

	local model_usage_bundle model_json_7d model_json_30d model_json_all model_usage_status harnesses_json
	model_usage_bundle=$(_get_profile_model_usage_bundle)
	model_usage_status=$(printf '%s' "$model_usage_bundle" | jq -r '.status // "ok"')
	model_json_7d=$(printf '%s' "$model_usage_bundle" | jq -c '.week // []')
	model_json_30d=$(printf '%s' "$model_usage_bundle" | jq -c '.recent // []')
	model_json_all=$(printf '%s' "$model_usage_bundle" | jq -c '.all // []')
	harnesses_json=$(printf '%s' "$model_usage_bundle" | jq -c '.harnesses // []')

	local token_totals_7d token_totals_30d token_totals_all
	token_totals_7d=$(_token_totals_from_model_usage "$model_json_7d")
	token_totals_30d=$(_token_totals_from_model_usage "$model_json_30d")
	token_totals_all=$(_token_totals_from_model_usage "$model_json_all")

	# Detect if there's any meaningful data to display.
	local has_data=false
	local has_session_time has_model_usage has_screen_time
	has_session_time=$(echo "$month_json" | jq -r '((.total_human_hours + .total_machine_hours) // 0) > 0')
	has_model_usage=$(echo "$model_json_all" | jq -r '((if type == "array" then length else 0 end) // 0) > 0')
	[[ "$model_usage_status" != "$PROFILE_STATUS_INCOMPLETE" ]] || has_model_usage="$PROFILE_BOOLEAN_TRUE"
	has_screen_time=$(echo "$screen_json" | jq -r '(.month_hours // 0) > 0')

	# Incomplete session collection must reach preservation, not the placeholder.
	local session_incomplete preserved_work=""
	session_incomplete=$(printf '%s' "$session_periods" | jq -r --arg s "$PROFILE_STATUS_INCOMPLETE" 'any(.[]?; .status? == $s)' 2>/dev/null || printf 'false')

	if [[ "$session_incomplete" == "$PROFILE_BOOLEAN_TRUE" ]] ||
		[[ "$has_session_time" == "$PROFILE_BOOLEAN_TRUE" ]] ||
		[[ "$has_model_usage" == "$PROFILE_BOOLEAN_TRUE" ]] ||
		[[ "$has_screen_time" == "$PROFILE_BOOLEAN_TRUE" ]]; then
		has_data="$PROFILE_BOOLEAN_TRUE"
	fi

	if [[ "$has_data" != "$PROFILE_BOOLEAN_TRUE" ]]; then
		cat <<'EOF'
## Work with AI

_Stats will appear here automatically once [aidevops](https://aidevops.sh) has been running locally. Includes AI session hours, model usage, token costs, and screen time._
EOF
		return 0
	fi

	if [[ "$session_incomplete" == "$PROFILE_BOOLEAN_TRUE" ]] &&
		preserved_work=$(_render_preserved_work_with_ai_section "${PROFILE_PREVIOUS_README:-}"); then
		printf '%s\n' "$preserved_work"
	else
		_generate_work_with_ai_table "$screen_json" "$day_json" "$week_json" "$month_json" "$year_json" "$input_json"
	fi
	if [[ "$model_usage_status" == "$PROFILE_STATUS_INCOMPLETE" ]]; then
		_render_preserved_model_usage_sections "${PROFILE_PREVIOUS_README:-}"
	else
		_render_model_usage_table "AI Model Usage (last 7 days)" "$model_json_7d" "$token_totals_7d"
		_render_model_usage_table "AI Model Usage (last 30 days)" "$model_json_30d" "$token_totals_30d"
		_render_model_usage_table "AI Model Usage (all time)" "$model_json_all" "$token_totals_all"
		_render_harness_usage_table "$harnesses_json"
	fi
	_generate_top_apps_section

	return 0
}
