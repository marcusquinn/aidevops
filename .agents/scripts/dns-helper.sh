#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
set -euo pipefail

# DNS Management Helper Script
# Record-level DNS management. Cloudflare supports records/add/delete with
# secret-store tokens and fail-closed record selection (GH#40780). Broader
# Cloudflare operations (proxy settings, DNSSEC, import/export, bulk changes)
# belong to the cf CLI: tools/api/cloudflare-cf-cli.md.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# No 2>/dev/null here: under Bash 3.2 shared-constants.sh re-execs this script
# with modern bash, and the re-exec would inherit the silenced stderr.
# shellcheck source=./shared-constants.sh
source "$SCRIPT_DIR/shared-constants.sh" || exit 1

readonly HELP_USAGE_INFO="Use '$0 help' for usage information"
readonly DNS_JSON_HEADER="Content-Type: application/json"
readonly CF_API_BASE="https://api.cloudflare.com/client/v4"
readonly CF_SECRET_PATTERN='^[A-Z][A-Z0-9_]*$'
readonly CF_HEX32_PATTERN='^[0-9a-f]{32}$'
readonly CF_TOKEN_PATTERN='^[A-Za-z0-9._~-]+$'
readonly CF_DEFAULT_TTL=300
readonly CF_PAGE_SIZE=100
readonly EXIT_AMBIGUOUS=2
readonly RC_REEXEC=3
readonly CF_END_OF_OPTIONS="--end-of-options"

readonly PROVIDER_CLOUDFLARE="cloudflare"
readonly PROVIDER_NAMECHEAP="namecheap"
readonly PROVIDER_ROUTE53="route53"

readonly CF_USAGE_RECORDS="records cloudflare <account> <domain> [--type T] [--name N] [--json]"
readonly CF_USAGE_ADD="add cloudflare <account> <domain> <name> <type> <value> [--ttl N] [--priority N] [--proxied true|false] [--dry-run]"
readonly CF_USAGE_DELETE="delete cloudflare <account> <domain> <name> --type T [--content C] [--priority N] [--dry-run]"
readonly CF_USAGE_DELETE_ID="delete cloudflare <account> <domain> --id RECORD_ID [--dry-run]"
readonly CF_SECRET_HINT_FLAGS="--provider cloudflare --account <account-ref> --zones"

# Original argv, replayed when the helper re-runs under secret injection.
DNS_HELPER_ARGS=()

# Cloudflare request state. The token is never printed or placed on argv.
CF_TOKEN=""
CF_ZONE_ID=""
CF_REEXEC_SECRET=""
CF_FQDN=""
CF_BODY=""
CF_POS=()
CF_OPT_TYPE=""
CF_OPT_NAME=""
CF_OPT_CONTENT=""
CF_OPT_PRIORITY=""
CF_OPT_TTL=""
CF_OPT_PROXIED=""
CF_OPT_ID=""
CF_OPT_SECRET=""
CF_OPT_DRY_RUN=0
CF_OPT_JSON=0

# --- configuration ------------------------------------------------------------

# Provider configs resolve from the script directory, never the caller's cwd:
# DNS_HELPER_CONFIG_DIR, then repository-root configs/, then configs/ beside
# the deployed agents tree.
dns_config_dirs() {
	if [[ -n "${DNS_HELPER_CONFIG_DIR:-}" ]]; then
		printf '%s\n' "$DNS_HELPER_CONFIG_DIR"
		return 0
	fi
	printf '%s\n' "${SCRIPT_DIR}/../../configs" "${SCRIPT_DIR}/../configs"
	return 0
}

# Print the first existing file named NAME in the config dirs, else the
# primary candidate path (used in error messages).
dns_config_file() {
	local file_name="$1"
	local dir first=""
	while IFS= read -r dir; do
		[[ -n "$first" ]] || first="${dir}/${file_name}"
		if [[ -f "${dir}/${file_name}" ]]; then
			printf '%s\n' "${dir}/${file_name}"
			return 0
		fi
	done < <(dns_config_dirs)
	printf '%s\n' "$first"
	return 0
}

get_provider_config() {
	local provider="$1"
	dns_config_file "${provider}-dns-config.json"
	return 0
}

check_provider_config() {
	local provider="$1"
	local config_file
	config_file=$(get_provider_config "$provider")
	if [[ -f "$config_file" ]]; then
		return 0
	fi
	print_error "Configuration file not found: $config_file"
	case "$provider" in
	"$PROVIDER_CLOUDFLARE" | "$PROVIDER_NAMECHEAP" | "$PROVIDER_ROUTE53")
		print_info "Copy and customize: cp $(dns_config_file "${provider}-dns-config.json.txt") $config_file"
		;;
	*)
		print_error "Unknown DNS provider: $provider"
		print_info "Supported providers: cloudflare, namecheap"
		;;
	esac
	return 1
}

list_providers() {
	local dir config_file template_file provider description accounts domains
	print_info "Configured DNS providers:"
	while IFS= read -r dir; do
		for config_file in "$dir"/*-dns-config.json; do
			[[ -f "$config_file" ]] || continue
			provider=$(basename "$config_file" -dns-config.json)
			description=$(jq -r '.description // "DNS provider"' "$config_file" 2>/dev/null || echo "DNS provider")
			echo "  ✅ $provider: $description ($config_file)"
			accounts=$(jq -r '.accounts | keys[]?' "$config_file" 2>/dev/null | tr '\n' ' ')
			[[ -z "$accounts" ]] || echo "     Accounts: $accounts"
			domains=$(jq -r '.domains[]?' "$config_file" 2>/dev/null | tr '\n' ' ')
			[[ -z "$domains" ]] || echo "     Domains: $domains"
		done
	done < <(dns_config_dirs)
	print_info "Templates (copy to <name>.json to configure):"
	while IFS= read -r dir; do
		for template_file in "$dir"/*-dns-config.json.txt; do
			[[ -f "$template_file" ]] || continue
			provider=$(basename "$template_file" -dns-config.json.txt)
			echo "  📝 $provider: $template_file"
		done
	done < <(dns_config_dirs)
	print_info "Cloudflare also works without a config: store CLOUDFLARE_<ACCOUNT>_API_TOKEN in the secret store"
	return 0
}

# --- Cloudflare: arguments ----------------------------------------------------

cf_upper() {
	local value="$1"
	printf '%s' "$value" | tr '[:lower:]' '[:upper:]'
	return 0
}

cf_lower() {
	local value="$1"
	printf '%s' "$value" | tr '[:upper:]' '[:lower:]'
	return 0
}

cf_set_option() {
	local option="$1"
	local value="$2"
	case "$option" in
	--type) CF_OPT_TYPE=$(cf_upper "$value") ;;
	--name) CF_OPT_NAME="$value" ;;
	--content) CF_OPT_CONTENT="$value" ;;
	--priority) CF_OPT_PRIORITY="$value" ;;
	--ttl) CF_OPT_TTL="$value" ;;
	--proxied) CF_OPT_PROXIED="$value" ;;
	--id) CF_OPT_ID="$value" ;;
	--secret) CF_OPT_SECRET="$value" ;;
	*) return 1 ;;
	esac
	return 0
}

# Split flags from positionals; `--` ends option parsing (values may start with -).
# CF_END_OF_OPTIONS is the same marker carried through secret re-exec, because
# `aidevops secret NAME -- CMD` drops every literal `--` from CMD's arguments.
cf_parse_args() {
	local -a argv=("$@")
	local count="$#"
	local i=0 arg
	local options_done=0
	while [[ "$i" -lt "$count" ]]; do
		arg="${argv[$i]}"
		i=$((i + 1))
		if [[ "$options_done" -eq 1 ]]; then
			CF_POS+=("$arg")
			continue
		fi
		case "$arg" in
		--type | --name | --content | --priority | --ttl | --proxied | --id | --secret)
			# An empty value would silently drop the filter (e.g. --content "$unset").
			if [[ "$i" -ge "$count" || -z "${argv[$i]}" ]]; then
				print_error "$arg needs a non-empty value"
				return 1
			fi
			cf_set_option "$arg" "${argv[$i]}" || return 1
			i=$((i + 1))
			;;
		--dry-run) CF_OPT_DRY_RUN=1 ;;
		--json) CF_OPT_JSON=1 ;;
		-- | "$CF_END_OF_OPTIONS") options_done=1 ;;
		--*)
			print_error "Unknown option: $arg"
			return 1
			;;
		*) CF_POS+=("$arg") ;;
		esac
	done
	return 0
}

cf_validate_options() {
	if [[ -n "$CF_OPT_TYPE" && ! "$CF_OPT_TYPE" =~ ^[A-Z0-9]+$ ]]; then
		print_error "Invalid --type: $CF_OPT_TYPE"
		return 1
	fi
	if [[ -n "$CF_OPT_PRIORITY" ]] && { [[ ! "$CF_OPT_PRIORITY" =~ ^[0-9]{1,5}$ ]] || ((10#$CF_OPT_PRIORITY > 65535)); }; then
		print_error "Invalid --priority: use 0-65535"
		return 1
	fi
	CF_OPT_PRIORITY="${CF_OPT_PRIORITY:+$((10#$CF_OPT_PRIORITY))}"
	if [[ -n "$CF_OPT_TTL" ]] && { [[ ! "$CF_OPT_TTL" =~ ^[0-9]{1,5}$ ]] ||
		{ ((10#$CF_OPT_TTL != 1)) && { ((10#$CF_OPT_TTL < 30)) || ((10#$CF_OPT_TTL > 86400)); }; }; }; then
		print_error "Invalid --ttl: use 1 (automatic) or 60-86400 seconds (30 on Enterprise zones)"
		return 1
	fi
	CF_OPT_TTL="${CF_OPT_TTL:+$((10#$CF_OPT_TTL))}"
	if [[ -n "$CF_OPT_PROXIED" && "$CF_OPT_PROXIED" != "true" && "$CF_OPT_PROXIED" != "false" ]]; then
		print_error "Invalid --proxied: use true or false"
		return 1
	fi
	if [[ -n "$CF_OPT_ID" && ! "$CF_OPT_ID" =~ $CF_HEX32_PATTERN ]]; then
		print_error "Invalid --id: Cloudflare record IDs are 32 hex characters"
		return 1
	fi
	return 0
}

# Check positional counts for an action before any credential or API work.
cf_check_usage() {
	local action="$1"
	local count="${#CF_POS[@]}"
	if [[ -n "$CF_OPT_ID" && "$action" != "delete" ]]; then
		print_error "--id is only valid with delete"
		return 1
	fi
	# An ID names one record; extra filters would be silently ignored.
	if [[ -n "$CF_OPT_ID" && -n "${CF_OPT_TYPE}${CF_OPT_CONTENT}${CF_OPT_PRIORITY}" ]]; then
		print_error "--id selects one record; do not combine it with --type, --content or --priority"
		return 1
	fi
	case "$action" in
	list)
		[[ "$count" -eq 2 ]] && return 0
		print_error "Usage: $CF_USAGE_RECORDS"
		;;
	add)
		[[ "$count" -eq 5 && -n "${CF_POS[2]}" && -n "${CF_POS[4]}" ]] && return 0
		print_error "Usage: $CF_USAGE_ADD"
		;;
	delete)
		[[ -n "$CF_OPT_ID" && "$count" -eq 2 ]] && return 0
		# A name alone never selects a record: require --type (or --id).
		[[ -z "$CF_OPT_ID" && "$count" -eq 3 && -n "${CF_POS[2]}" && -n "$CF_OPT_TYPE" ]] && return 0
		print_error "Usage: $CF_USAGE_DELETE"
		print_error "       $CF_USAGE_DELETE_ID"
		;;
	*)
		print_error "Unknown action: $action. Supported actions: records, add, delete"
		;;
	esac
	return 1
}

# Zone names as Cloudflare stores them: lowercase LDH labels (punycode for IDNs).
cf_valid_domain() {
	local domain="$1"
	if [[ "$domain" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
		return 0
	fi
	print_error "Invalid domain '$domain': use the zone name, e.g. example.com (punycode for IDNs)"
	return 1
}

# Record names: `@` or the zone itself is the apex; FQDNs inside the zone are
# kept; anything else is relative to the zone. Labels may hold `_` and `*`.
cf_fqdn() {
	local name="$1"
	local domain="$2"
	name=$(cf_lower "${name%.}")
	if [[ ! "$name" =~ ^(@|[a-z0-9_*]([a-z0-9_*.-]*[a-z0-9_*])?)$ ]]; then
		print_error "Invalid record name '$name': use @, a label such as www or _dmarc, or an FQDN in $domain"
		return 1
	fi
	if [[ "$name" == "@" || "$name" == "$domain" ]]; then
		printf '%s' "$domain"
	elif [[ "$name" == *".${domain}" ]]; then
		printf '%s' "$name"
	else
		printf '%s.%s' "$name" "$domain"
	fi
	return 0
}

# --- Cloudflare: record payloads ----------------------------------------------

# TXT content must be quoted RFC 1035 character strings of at most 255
# characters each; longer values (DKIM keys) become several strings. jq's @json
# escapes `"` and `\` exactly as zone-file character strings do. Values that are
# already quoted pass through unchanged.
cf_txt_quote() {
	local value="$1"
	if [[ "$value" == *[[:cntrl:]]* ]]; then
		print_error "TXT values must not contain control characters"
		return 1
	fi
	if [[ ${#value} -ge 2 && "$value" == \"*\" ]]; then
		printf '%s' "$value"
		return 0
	fi
	jq -rn --arg v "$value" \
		'[range(0; ($v | length); 255) as $i | $v[$i:($i + 255)] | @json] | if length == 0 then "\"\"" else join(" ") end'
	return $?
}

# CAA records use a structured data object: "<flags> <tag> <value>".
cf_caa_data() {
	local raw="$1"
	local flags="" tag="" value=""
	read -r flags tag value <<<"$raw" || true
	value="${value#\"}"
	value="${value%\"}"
	if [[ ! "$flags" =~ ^[0-9]{1,3}$ ]] || ((10#$flags > 255)) || [[ -z "$tag" || -z "$value" ]]; then
		print_error "CAA value must be '<flags> <tag> <value>', e.g. '0 issue letsencrypt.org'"
		return 1
	fi
	jq -cn --argjson flags "$((10#$flags))" --arg tag "$tag" --arg value "$value" \
		'{flags: $flags, tag: $tag, value: $value}'
	return $?
}

cf_record_body() {
	local fqdn="$1"
	local type="$2"
	local value="$3"
	local content="$value" data=""
	case "$type" in
	A | AAAA | CNAME | MX | NS | PTR) ;;
	TXT) content=$(cf_txt_quote "$value") || return 1 ;;
	CAA)
		data=$(cf_caa_data "$value") || return 1
		content=""
		;;
	*)
		print_error "Record type $type is not supported by this helper; use: cf dns records create --body '<json>' (tools/api/cloudflare-cf-cli.md)"
		return 1
		;;
	esac
	if [[ "$type" == "MX" && -z "$CF_OPT_PRIORITY" ]]; then
		print_error "MX records need --priority N"
		return 1
	fi
	if [[ "$type" != "MX" && -n "$CF_OPT_PRIORITY" ]]; then
		print_error "--priority applies only to MX records"
		return 1
	fi
	if [[ -n "$CF_OPT_PROXIED" && "$type" != "A" && "$type" != "AAAA" && "$type" != "CNAME" ]]; then
		print_error "--proxied applies only to A, AAAA and CNAME records"
		return 1
	fi
	jq -cn --arg type "$type" --arg name "$fqdn" --arg content "$content" --arg data "$data" \
		--arg ttl "${CF_OPT_TTL:-$CF_DEFAULT_TTL}" --arg priority "$CF_OPT_PRIORITY" --arg proxied "$CF_OPT_PROXIED" \
		'{type: $type, name: $name, ttl: ($ttl | tonumber)}
		+ (if $content != "" then {content: $content} else {} end)
		+ (if $data != "" then {data: ($data | fromjson)} else {} end)
		+ (if $priority != "" then {priority: ($priority | tonumber)} else {} end)
		+ (if $proxied != "" then {proxied: ($proxied == "true")} else {} end)'
	return $?
}

# --- Cloudflare: credentials --------------------------------------------------

cf_secret_name_for_account() {
	local account="$1"
	local segment
	segment=$(cf_upper "$account" | tr -c 'A-Z0-9' '_')
	printf 'CLOUDFLARE_%s_API_TOKEN' "$segment"
	return 0
}

# True when NAME can be injected by the secret store (never inside a re-exec).
cf_secret_stored() {
	local name="$1"
	[[ -z "${DNS_HELPER_SECRET_REEXEC:-}" ]] || return 1
	command -v aidevops >/dev/null 2>&1 || return 1
	aidevops secret check "$name" >/dev/null 2>&1 </dev/null || return 1
	return 0
}

# Re-run this helper with NAME injected; the value never reaches argv. Literal
# `--` arguments become CF_END_OF_OPTIONS so secret injection keeps them.
cf_secret_reexec() {
	local name="$1"
	local status=0 arg
	local -a replay=()
	for arg in "${DNS_HELPER_ARGS[@]}"; do
		if [[ "$arg" == "--" ]]; then
			replay+=("$CF_END_OF_OPTIONS")
		else
			replay+=("$arg")
		fi
	done
	DNS_HELPER_SECRET_REEXEC=1 DNS_HELPER_CF_SECRET="$name" \
		aidevops secret "$name" -- "$SCRIPT_DIR/dns-helper.sh" "${replay[@]}" || status=$?
	return "$status"
}

cf_token_from_config() {
	local account="$1"
	local config_file token=""
	config_file=$(get_provider_config "$PROVIDER_CLOUDFLARE")
	[[ -f "$config_file" ]] || return 1
	token=$(jq -r --arg a "$account" \
		'(if has("accounts") then .accounts[$a].api_token else .api_token end) // empty' \
		"$config_file" 2>/dev/null) || token=""
	if [[ -z "$token" || "$token" == *YOUR_* || "$token" == *_HERE ]]; then
		return 1
	fi
	CF_TOKEN="$token"
	return 0
}

# Use the secret registry's zone ownership when it names exactly one
# Cloudflare credential. Returns RC_REEXEC when that secret needs injection.
cf_token_from_owner() {
	local domain="$1"
	local owner_json="" candidates="" count=0
	command -v aidevops >/dev/null 2>&1 || return 1
	owner_json=$(aidevops secret owner "$domain" --json 2>/dev/null </dev/null) || owner_json=""
	[[ -n "$owner_json" ]] || return 1
	candidates=$(jq -r '[.matches[]?.credentials[]? | select(startswith("CLOUDFLARE_"))] | unique | .[]' \
		<<<"$owner_json" 2>/dev/null) || candidates=""
	count=$(printf '%s\n' "$candidates" | awk 'NF {n++} END {print n + 0}')
	if [[ "$count" -gt 1 ]]; then
		print_error "Several Cloudflare credentials hold $domain: $(printf '%s' "$candidates" | tr '\n' ' ')"
		print_info "Choose one with --secret NAME"
		return 1
	fi
	[[ "$count" -eq 1 && "$candidates" =~ $CF_SECRET_PATTERN ]] || return 1
	if [[ -n "${!candidates:-}" ]]; then
		CF_TOKEN="${!candidates}"
		return 0
	fi
	if cf_secret_stored "$candidates"; then
		CF_REEXEC_SECRET="$candidates"
		return "$RC_REEXEC"
	fi
	return 1
}

# Token order: --secret/DNS_HELPER_CF_SECRET or CLOUDFLARE_<ACCOUNT>_API_TOKEN
# (environment, then secret store), JSON config, then `aidevops secret owner`.
cf_resolve_token() {
	local account="$1"
	local domain="$2"
	local explicit="${3:-${DNS_HELPER_CF_SECRET:-}}"
	local name rc=0
	name="${explicit:-$(cf_secret_name_for_account "$account")}"
	if [[ ! "$name" =~ $CF_SECRET_PATTERN ]]; then
		print_error "Invalid secret name '$name': use UPPER_SNAKE, e.g. CLOUDFLARE_<ACCOUNT>_API_TOKEN"
		return 1
	fi
	if [[ -n "${!name:-}" ]]; then
		CF_TOKEN="${!name}"
		return 0
	fi
	if cf_secret_stored "$name"; then
		CF_REEXEC_SECRET="$name"
		return "$RC_REEXEC"
	fi
	if [[ -n "$explicit" ]]; then
		print_error "Selected secret is not stored: $name"
		print_info "Store it with: aidevops secret set $name $CF_SECRET_HINT_FLAGS $domain"
		return 1
	fi
	cf_token_from_config "$account" && return 0
	cf_token_from_owner "$domain" || rc=$?
	[[ "$rc" -ne 1 ]] && return "$rc"
	print_error "No Cloudflare token for account '$account' (zone $domain)"
	print_info "Store one: aidevops secret set $name $CF_SECRET_HINT_FLAGS $domain"
	print_info "Find the credential holding a zone: aidevops secret owner $domain"
	print_info "Or configure $(get_provider_config "$PROVIDER_CLOUDFLARE") from cloudflare-dns-config.json.txt"
	return 1
}

# --- Cloudflare: API ----------------------------------------------------------

cf_uri() {
	local value="$1"
	jq -rn --arg v "$value" '$v | @uri'
	return $?
}

# Call the API with the bearer header on curl's stdin config (-K -). Prints the
# response; fails unless Cloudflare reports success.
cf_api() {
	local method="$1"
	local path="$2"
	local body="${3:-}"
	local response="" status=0 errors=""
	local -a args=(-sS --max-time 30 -K - -X "$method" -H "$DNS_JSON_HEADER")
	[[ -z "$body" ]] || args+=(--data-binary "$body")
	response=$(printf 'header = "Authorization: Bearer %s"\n' "$CF_TOKEN" |
		curl "${args[@]}" "${CF_API_BASE}/${path}") || status=$?
	if [[ "$status" -ne 0 ]]; then
		print_error "Cloudflare API request failed: $method $path (curl exit $status)"
		return 1
	fi
	if ! jq -e '.success == true' >/dev/null 2>&1 <<<"$response"; then
		errors=$(jq -r '[.errors[]? | "\(.code): \(.message)"] | join("; ")' <<<"$response" 2>/dev/null) || errors=""
		print_error "Cloudflare API error on $method $path: ${errors:-unexpected response}"
		return 1
	fi
	printf '%s\n' "$response"
	return 0
}

cf_resolve_zone() {
	local account="$1"
	local domain="$2"
	local config_file zone_id="" response
	config_file=$(get_provider_config "$PROVIDER_CLOUDFLARE")
	if [[ -f "$config_file" ]]; then
		zone_id=$(jq -r --arg a "$account" --arg d "$domain" \
			'(if has("accounts") then .accounts[$a].zones[$d] else .zones[$d] end) // empty' \
			"$config_file" 2>/dev/null) || zone_id=""
	fi
	if [[ "$zone_id" =~ $CF_HEX32_PATTERN ]]; then
		CF_ZONE_ID="$zone_id"
		return 0
	fi
	response=$(cf_api GET "zones?name=$(cf_uri "$domain")&per_page=5") || return 1
	zone_id=$(jq -r --arg d "$domain" \
		'[.result[]? | select(.name == $d) | .id] | if length == 1 then .[0] else empty end' <<<"$response") || zone_id=""
	if [[ ! "$zone_id" =~ $CF_HEX32_PATTERN ]]; then
		print_error "Zone $domain is not visible to this token (it needs Zone:Read on the zone)"
		return 1
	fi
	CF_ZONE_ID="$zone_id"
	return 0
}

# All records matching an optional exact name and type, across every page.
cf_list_records() {
	local fqdn="${1:-}"
	local type="${2:-}"
	local page=1 total=1 query response page_records pages=""
	while [[ "$page" -le "$total" ]]; do
		query="per_page=${CF_PAGE_SIZE}&page=${page}"
		[[ -z "$fqdn" ]] || query="${query}&name=$(cf_uri "$fqdn")"
		[[ -z "$type" ]] || query="${query}&type=${type}"
		response=$(cf_api GET "zones/${CF_ZONE_ID}/dns_records?${query}") || return 1
		page_records=$(jq -c '.result // []' <<<"$response") || return 1
		pages="${pages}${page_records}"$'\n'
		total=$(jq -r '.result_info.total_pages // 1' <<<"$response" 2>/dev/null) || total=1
		[[ "$total" =~ ^[0-9]+$ ]] || total=1
		page=$((page + 1))
	done
	# Merge once over stdin: large zones never pass through argv.
	jq -cs 'add // []' <<<"$pages"
	return $?
}

# Exact selection: name/type again client-side, then content and priority.
# TXT content matches verbatim or in the quoted form `add` sends (split at 255
# characters). CAA ignores quotes and a trailing dot but keeps case (iodef URLs
# are case-sensitive); other types also ignore case.
cf_filter_records() {
	local records="$1"
	local fqdn="$2"
	local quoted="$CF_OPT_CONTENT"
	if [[ -n "$CF_OPT_CONTENT" ]]; then
		quoted=$(cf_txt_quote "$CF_OPT_CONTENT" 2>/dev/null) || quoted="$CF_OPT_CONTENT"
	fi
	jq -c --arg n "$fqdn" --arg t "$CF_OPT_TYPE" --arg c "$CF_OPT_CONTENT" --arg q "$quoted" \
		--arg p "$CF_OPT_PRIORITY" '
		def unquoted: gsub("\""; "") | rtrimstr(".");
		def loose($type): if $type == "CAA" then unquoted else ascii_downcase | unquoted end;
		map(select(
			(.type // "") as $rt
			| ((.name // "") | ascii_downcase) == $n
			and ($t == "" or $rt == $t)
			and ($c == "" or .content == $c or .content == $q
				or ($rt != "TXT" and ((.content // "") | loose($rt)) == ($c | loose($rt))))
			and ($p == "" or ((.priority // -1) | tostring) == $p)))' <<<"$records"
	return $?
}

cf_print_records() {
	local records="$1"
	jq -r '["ID", "TYPE", "NAME", "CONTENT", "PRIORITY", "TTL", "PROXIED"],
		(.[] | [.id, .type, .name, (.content // ""), ((.priority // "-") | tostring),
			((.ttl // "-") | tostring), ((.proxied // false) | tostring)]) | @tsv' <<<"$records"
	return $?
}

# --- Cloudflare: commands -----------------------------------------------------

cf_cmd_records() {
	local domain="$1"
	local records count
	records=$(cf_list_records "$CF_FQDN" "$CF_OPT_TYPE") || return 1
	if [[ "$CF_OPT_JSON" -eq 1 ]]; then
		printf '%s\n' "$records"
		return 0
	fi
	count=$(jq 'length' <<<"$records") || return 1
	print_info "$count DNS record(s) in $domain"
	cf_print_records "$records" || return 1
	return 0
}

cf_cmd_add() {
	local response summary
	response=$(cf_api POST "zones/${CF_ZONE_ID}/dns_records" "$CF_BODY") || return 1
	summary=$(jq -r '.result | "\(.type) \(.name) \(.content // "") (id \(.id))"' <<<"$response") || summary="record"
	print_success "Created $summary"
	return 0
}

cf_cmd_delete() {
	local matches count record_id
	if [[ -n "$CF_OPT_ID" ]]; then
		matches=$(cf_api GET "zones/${CF_ZONE_ID}/dns_records/${CF_OPT_ID}") || return 1
		matches=$(jq -c '[.result | select(type == "object")]' <<<"$matches") || return 1
	else
		matches=$(cf_list_records "$CF_FQDN" "$CF_OPT_TYPE") || return 1
		matches=$(cf_filter_records "$matches" "$CF_FQDN") || return 1
	fi
	count=$(jq 'length' <<<"$matches") || return 1
	if [[ "$count" -eq 0 ]]; then
		print_error "No matching record; nothing deleted"
		return 1
	fi
	if [[ "$count" -gt 1 ]]; then
		print_error "$count records match; nothing deleted. Narrow with --content, --priority or --id:"
		cf_print_records "$matches" >&2
		return "$EXIT_AMBIGUOUS"
	fi
	print_info "Selected record:"
	cf_print_records "$matches" >&2
	if [[ "$CF_OPT_DRY_RUN" -eq 1 ]]; then
		print_info "Dry run: nothing deleted"
		return 0
	fi
	record_id=$(jq -r '.[0].id' <<<"$matches") || return 1
	cf_api DELETE "zones/${CF_ZONE_ID}/dns_records/${record_id}" >/dev/null || return 1
	print_success "Deleted record $record_id"
	return 0
}

# Cloudflare DNS operations: cloudflare_dns <list|add|delete> <args...>
cloudflare_dns() {
	local action="$1"
	shift
	local account domain rc=0
	cf_parse_args "$@" || return 1
	cf_validate_options || return 1
	cf_check_usage "$action" || return 1
	account="${CF_POS[0]}"
	if [[ ! "$account" =~ ^[A-Za-z0-9][A-Za-z0-9_-]*$ ]]; then
		print_error "Invalid account '$account': use the config/secret account name, e.g. personal"
		return 1
	fi
	domain=$(cf_lower "${CF_POS[1]%.}")
	cf_valid_domain "$domain" || return 1
	if [[ "$action" == "list" && -n "$CF_OPT_NAME" ]]; then
		CF_FQDN=$(cf_fqdn "$CF_OPT_NAME" "$domain") || return 1
	elif [[ "$action" != "list" && -z "$CF_OPT_ID" ]]; then
		CF_FQDN=$(cf_fqdn "${CF_POS[2]}" "$domain") || return 1
	fi
	if [[ "$action" == "add" ]]; then
		CF_BODY=$(cf_record_body "$CF_FQDN" "$(cf_upper "${CF_POS[3]}")" "${CF_POS[4]}") || return 1
		if [[ "$CF_OPT_DRY_RUN" -eq 1 ]]; then
			print_info "Dry run: request body (nothing created)"
			printf '%s\n' "$CF_BODY"
			return 0
		fi
	fi
	cf_resolve_token "$account" "$domain" "$CF_OPT_SECRET" || rc=$?
	if [[ "$rc" -eq "$RC_REEXEC" ]]; then
		cf_secret_reexec "$CF_REEXEC_SECRET"
		return $?
	fi
	[[ "$rc" -eq 0 ]] || return 1
	if [[ ! "$CF_TOKEN" =~ $CF_TOKEN_PATTERN ]]; then
		print_error "The Cloudflare token contains unexpected characters; check the stored value"
		return 1
	fi
	cf_resolve_zone "$account" "$domain" || return 1
	case "$action" in
	list) cf_cmd_records "$domain" || return $? ;;
	add) cf_cmd_add || return $? ;;
	delete) cf_cmd_delete || return $? ;;
	esac
	return 0
}

# --- Namecheap ----------------------------------------------------------------

# Namecheap DNS operations: namecheap_dns <list|add> <domain>
namecheap_dns() {
	local action="$1"
	local domain="${2:-}"
	local config_file api_user api_key client_ip url response
	check_provider_config "$PROVIDER_NAMECHEAP" || return 1
	config_file=$(get_provider_config "$PROVIDER_NAMECHEAP")
	api_user=$(jq -r '.api_credentials.api_user // empty' "$config_file") || return 1
	api_key=$(jq -r '.api_credentials.api_key // empty' "$config_file") || return 1
	client_ip=$(jq -r '.api_credentials.client_ip // empty' "$config_file") || return 1
	if [[ -z "$api_key" || "$api_key" == *YOUR_* ]]; then
		print_error "Namecheap API credentials not configured in $config_file"
		return 1
	fi
	if [[ -z "$domain" ]]; then
		print_error "Usage: records namecheap <domain>"
		return 1
	fi
	# Every value below lands in a quoted curl config line: a quote, backslash,
	# control character or query separator could redirect the request.
	domain=$(cf_lower "${domain%.}")
	cf_valid_domain "$domain" || return 1
	if [[ ! "${api_user}${api_key}${client_ip}" =~ ^[A-Za-z0-9._:-]+$ ]]; then
		print_error "Namecheap credentials in $config_file contain unexpected characters"
		return 1
	fi
	case "$action" in
	list)
		print_info "Listing DNS records for $domain..."
		url="https://api.namecheap.com/xml.response?ApiUser=${api_user}&ApiKey=${api_key}&UserName=${api_user}&Command=namecheap.domains.dns.getHosts&ClientIp=${client_ip}&SLD=${domain%.*}&TLD=${domain##*.}"
		# URL (with the API key) travels on curl's stdin config, not argv.
		response=$(printf 'url = "%s"\n' "$url" | curl -sS --max-time 30 -K -) || return 1
		printf '%s\n' "$response"
		if [[ "$response" == *'Status="ERROR"'* ]]; then
			print_error "Namecheap API returned an error (see <Errors> above)"
			return 1
		fi
		;;
	add)
		print_warning "Namecheap requires getting all records, modifying, and setting all at once"
		print_info "Use the Namecheap web interface or implement full record management"
		;;
	*)
		print_error "Unknown action: $action. Supported actions: records"
		return 1
		;;
	esac
	return 0
}

# --- dispatcher ---------------------------------------------------------------

# dns_operation <action> <provider> <provider args...>
dns_operation() {
	local action="$1"
	local provider="${2:-}"
	if [[ $# -ge 2 ]]; then
		shift 2
	else
		shift "$#"
	fi
	case "$provider" in
	"$PROVIDER_CLOUDFLARE")
		cloudflare_dns "$action" "$@" || return $?
		;;
	"$PROVIDER_NAMECHEAP")
		namecheap_dns "$action" "$@" || return $?
		;;
	"$PROVIDER_ROUTE53")
		print_warning "Route 53 is not implemented in this helper; use the AWS CLI (aws route53)"
		return 1
		;;
	spaceship)
		print_info "Use spaceship-helper.sh for Spaceship DNS"
		return 1
		;;
	1and1 | ionos | dnsmadeeasy)
		print_warning "$provider DNS API integration not yet implemented; use the provider web interface"
		return 1
		;;
	*)
		print_error "Unknown DNS provider: ${provider:-<none>}"
		print_info "$HELP_USAGE_INFO"
		return 1
		;;
	esac
	return 0
}

show_help() {
	cat <<EOF
DNS Management Helper Script
Usage: $0 <command> <provider> [args] [options]

Commands:
  list                                        List configured providers and templates
  $CF_USAGE_RECORDS
  $CF_USAGE_ADD
  $CF_USAGE_DELETE
  $CF_USAGE_DELETE_ID
  records namecheap <domain>                  List Namecheap host records
  help                                        Show this help

Cloudflare names: '@' or the zone is the apex; 'www' becomes www.<domain>; an
FQDN inside the zone is used as given.

Delete never guesses: it needs --type (or --id), and when several records
match it lists them, deletes nothing and exits 2. Narrow with
--content/--priority or use --id.
Add record types: A, AAAA, CNAME, MX (needs --priority), TXT (quoted
automatically), NS, PTR, CAA ('<flags> <tag> <value>'). Other types and
broader zone operations: cf CLI (tools/api/cloudflare-cf-cli.md).

Cloudflare token, first match wins:
  1. --secret NAME (or DNS_HELPER_CF_SECRET=NAME)
  2. CLOUDFLARE_<ACCOUNT>_API_TOKEN from the environment or secret store
  3. configs/cloudflare-dns-config.json (.accounts.<account>.api_token)
  4. the single Cloudflare credential 'aidevops secret owner <domain>' names
Zone IDs come from the config file, else from the API (Zone:Read).

Examples:
  $0 records cloudflare personal example.com --type MX
  $0 add cloudflare personal example.com www A 192.0.2.10
  $0 add cloudflare personal example.com @ MX smtp.google.com --priority 1
  $0 add cloudflare personal example.com @ TXT 'v=spf1 include:_spf.google.com ~all'
  $0 add cloudflare personal example.com @ CAA '0 issue letsencrypt.org'
  $0 delete cloudflare personal example.com @ --type MX --content mx-verification.google.com
  $0 delete cloudflare personal example.com --id 0123456789abcdef0123456789abcdef --dry-run

Exit codes: 0 success, 1 error, 2 ambiguous delete (nothing deleted).
EOF
	return 0
}

main() {
	local command="${1:-help}"
	local status=0
	DNS_HELPER_ARGS=("$@")
	[[ $# -eq 0 ]] || shift
	case "$command" in
	list) list_providers || status=$? ;;
	records) dns_operation list "$@" || status=$? ;;
	add) dns_operation add "$@" || status=$? ;;
	delete) dns_operation delete "$@" || status=$? ;;
	help | -h | --help) show_help ;;
	*)
		print_error "Unknown command: $command"
		print_info "$HELP_USAGE_INFO"
		status=1
		;;
	esac
	return "$status"
}

main "$@"
