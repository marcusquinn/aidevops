#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# gsc-inspect-helper.sh -- read-only Google Search Console CLI (GH#40919)
#
#   gsc-inspect-helper.sh sites
#   gsc-inspect-helper.sh sitemaps <site>
#   gsc-inspect-helper.sh inspect <site> <url>...
#
# For agents and runtimes without the agent-scoped gsc MCP. Prints one compact
# JSON object per line on stdout; errors go to stderr.
#
# Credentials: GSC_ACCESS_TOKEN (env, credentials.sh or gopass), else the ADC
# resolution in gsc-auth-lib.sh with the webmasters.readonly scope. User ADC
# sends its quota project as x-goog-user-project. The token reaches curl on
# stdin, never argv, and is never printed.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
if [[ -f "$SCRIPT_DIR/shared-constants.sh" ]]; then
	# shellcheck source=./shared-constants.sh
	source "$SCRIPT_DIR/shared-constants.sh"
fi
# shellcheck source=./gsc-auth-lib.sh
source "$SCRIPT_DIR/gsc-auth-lib.sh"

readonly GSC_INSPECT_SC_API="https://searchconsole.googleapis.com/webmasters/v3"
readonly GSC_INSPECT_URL_API="https://searchconsole.googleapis.com/v1/urlInspection/index:inspect"

_GSC_INSPECT_TOKEN=""
_GSC_INSPECT_QUOTA_PROJECT=""

_gsc_inspect_err() {
	local msg="$1"
	printf 'ERROR: %s\n' "$msg" >&2
	return 0
}

_gsc_inspect_urlencode() {
	local value="$1"
	printf '%s' "$value" | jq -sRr @uri
	return 0
}

# A property is sc-domain:<domain> or a URL-prefix property (http/https).
_gsc_inspect_valid_site() {
	local site="$1"
	[[ "$site" =~ ^sc-domain:[A-Za-z0-9.-]+$ || "$site" =~ ^https?://[^[:space:]]+$ ]] || return 1
	return 0
}

# Resolve the quota project and token once, in the main shell, before any
# request. The quota project resolves first so a minted ADC token is never
# mistaken for a static GSC_ACCESS_TOKEN.
_gsc_inspect_auth() {
	if declare -F aidevops_load_secret >/dev/null 2>&1; then
		aidevops_load_secret GSC_QUOTA_PROJECT || true
		aidevops_load_secret GSC_ACCESS_TOKEN || true
	fi
	_GSC_INSPECT_QUOTA_PROJECT=$(gsc_resolve_quota_project) || return 1

	if [[ -n "${GSC_ACCESS_TOKEN:-}" ]]; then
		_GSC_INSPECT_TOKEN="$GSC_ACCESS_TOKEN"
	else
		local cred_file
		cred_file=$(gsc_adc_credential_file)
		if [[ -z "$cred_file" || ! -f "$cred_file" ]]; then
			_gsc_inspect_err "GSC credentials not configured. Set via: aidevops secret set GSC_ACCESS_TOKEN (or GOOGLE_APPLICATION_CREDENTIALS, ~/.config/aidevops/gsc-credentials.json, or gcloud auth application-default login)"
			return 1
		fi
		_GSC_INSPECT_TOKEN=$(gsc_adc_access_token "$cred_file") || {
			_gsc_inspect_err "GSC credentials found at $cred_file, but the access token request failed. Run: gcloud auth application-default login (keyless: add --impersonate-service-account=<sa>)"
			return 1
		}
	fi

	if [[ "$_GSC_INSPECT_TOKEN" =~ [[:space:]] ]]; then
		_gsc_inspect_err "GSC access token contains whitespace; check GSC_ACCESS_TOKEN"
		return 1
	fi
	return 0
}

# _gsc_inspect_call <method> <url> [json-body]
# Print the response body. Return 1 on transport failure or a non-2xx status,
# with the status and API message on stderr. Request headers are never printed.
_gsc_inspect_call() {
	local method="$1"
	local url="$2"
	local body="${3:-}"
	local -a args=(-sS -X "$method" "$url" -H @- -w '\n%{http_code}')
	if [[ -n "$body" ]]; then
		args+=(-H "Content-Type: application/json" -d "$body")
	fi
	if [[ -n "$_GSC_INSPECT_QUOTA_PROJECT" ]]; then
		args+=(-H "x-goog-user-project: $_GSC_INSPECT_QUOTA_PROJECT")
	fi

	local out code msg
	out=$(printf 'Authorization: Bearer %s\n' "$_GSC_INSPECT_TOKEN" | curl "${args[@]}") || {
		_gsc_inspect_err "$method $url failed (transport error)"
		return 1
	}
	code="${out##*$'\n'}"
	out="${out%$'\n'*}"
	if [[ "$code" != 2* ]]; then
		msg=$(printf '%s' "$out" | jq -r '.error.message // empty' 2>/dev/null) || msg=""
		_gsc_inspect_err "$method $url returned HTTP $code${msg:+: $msg}"
		printf '%s\n' "$out"
		return 1
	fi
	printf '%s\n' "$out"
	return 0
}

cmd_sites() {
	local resp
	resp=$(_gsc_inspect_call GET "$GSC_INSPECT_SC_API/sites") || return 1
	printf '%s\n' "$resp" | jq -c '.siteEntry[]? | {siteUrl, permissionLevel}' || {
		_gsc_inspect_err "Unparseable sites response"
		return 1
	}
	return 0
}

cmd_sitemaps() {
	local site="$1"
	local enc_site resp
	enc_site=$(_gsc_inspect_urlencode "$site")
	resp=$(_gsc_inspect_call GET "$GSC_INSPECT_SC_API/sites/$enc_site/sitemaps") || return 1
	printf '%s\n' "$resp" |
		jq -c '.sitemap[]? | {path, lastSubmitted, lastDownloaded, isPending, warnings, errors, contents}' || {
		_gsc_inspect_err "Unparseable sitemaps response"
		return 1
	}
	return 0
}

# Inspect URLs one at a time. A failed URL prints an error line and the rest
# continue; the command then returns 1.
cmd_inspect() {
	local site="$1"
	shift
	local url body resp failed=0
	for url in "$@"; do
		body=$(jq -nc --arg u "$url" --arg s "$site" '{inspectionUrl: $u, siteUrl: $s}')
		if resp=$(_gsc_inspect_call POST "$GSC_INSPECT_URL_API" "$body"); then
			printf '%s\n' "$resp" | jq -c --arg u "$url" '{inspectionUrl: $u} +
				((.inspectionResult.indexStatusResult // {}) | {verdict, coverageState,
				robotsTxtState, pageFetchState, googleCanonical, userCanonical,
				lastCrawlTime, crawledAs, referringUrls})' && continue
			_gsc_inspect_err "Unparseable inspection response for $url"
			resp=""
		fi
		jq -nc --arg u "$url" --arg r "$resp" \
			'{inspectionUrl: $u, error: (($r | fromjson? | objects | .error | objects | {code, status, message}) // "request failed")}'
		failed=1
	done
	if [[ "$failed" -ne 0 ]]; then
		return 1
	fi
	return 0
}

show_help() {
	cat <<'EOF'
Usage: gsc-inspect-helper.sh <command> [args]

Read-only Google Search Console CLI. One JSON object per line on stdout.

Commands:
  sites                     Properties: siteUrl, permissionLevel
  sitemaps <site>           Submitted sitemaps: path, lastSubmitted,
                            lastDownloaded, isPending, warnings, errors, contents
  inspect <site> <url>...   URL Inspection: verdict, coverageState,
                            robotsTxtState, pageFetchState, googleCanonical,
                            userCanonical, lastCrawlTime, crawledAs, referringUrls

<site> is sc-domain:example.com or a URL-prefix property (https://example.com/).

Credentials (first found): GSC_ACCESS_TOKEN (aidevops secret set
GSC_ACCESS_TOKEN), GOOGLE_APPLICATION_CREDENTIALS,
~/.config/aidevops/gsc-credentials.json, gcloud default ADC. User ADC needs
quota_project_id or GSC_QUOTA_PROJECT. Exits 1 on missing credentials or any
API error.
EOF
	return 0
}

main() {
	local cmd="${1:-help}"
	if [[ $# -gt 0 ]]; then
		shift
	fi

	case "$cmd" in
	help | -h | --help)
		show_help
		return 0
		;;
	sites | sitemaps | inspect) ;;
	*)
		_gsc_inspect_err "Unknown command: $cmd"
		show_help >&2
		return 1
		;;
	esac

	local dep
	for dep in curl jq; do
		command -v "$dep" >/dev/null 2>&1 || {
			_gsc_inspect_err "$dep is required but not installed"
			return 1
		}
	done

	local site=""
	if [[ "$cmd" != "sites" ]]; then
		site="${1:-}"
		if ! _gsc_inspect_valid_site "$site"; then
			_gsc_inspect_err "Invalid or missing <site>: '$site' (use sc-domain:example.com or https://example.com/)"
			return 1
		fi
		shift
	fi
	if [[ "$cmd" == "inspect" && $# -eq 0 ]]; then
		_gsc_inspect_err "inspect requires at least one URL"
		return 1
	fi

	_gsc_inspect_auth || return 1

	case "$cmd" in
	sites) cmd_sites ;;
	sitemaps) cmd_sitemaps "$site" ;;
	inspect) cmd_inspect "$site" "$@" ;;
	esac
	return $?
}

main "$@"
