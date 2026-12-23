#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Status Library — status command helper functions
# =============================================================================
# Helper functions for `aidevops status`, extracted from aidevops.sh to keep
# the CLI orchestrator below the large-file gate while preserving behaviour.
#
# Usage: source "${INSTALL_DIR}/aidevops-status-lib.sh"
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_STATUS_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_STATUS_LIB_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

_file_discovery_readiness_lib="${SCRIPT_DIR%/aidevops-cli}/file-discovery-readiness.sh"
_rtk_readiness_lib="${SCRIPT_DIR%/aidevops-cli}/rtk-readiness.sh"
if [[ -f "$_file_discovery_readiness_lib" ]]; then
	# shellcheck source=../file-discovery-readiness.sh
	source "$_file_discovery_readiness_lib"
fi
if [[ -f "$_rtk_readiness_lib" ]]; then
	# shellcheck source=../rtk-readiness.sh
	source "$_rtk_readiness_lib"
fi
unset _file_discovery_readiness_lib _rtk_readiness_lib

_status_file_discovery_readiness() {
	local fd_state="unavailable"
	if declare -F aidevops_fd_state >/dev/null 2>&1; then
		fd_state=$(aidevops_fd_state || true)
	fi
	case "$fd_state" in
	ready) print_success "fd" ;;
	compatibility) print_error "fd - fdfind is installed but the required fd command is unavailable; run: aidevops setup" ;;
	*) print_error "fd - not installed; run: aidevops setup" ;;
	esac
	check_cmd rg && print_success "rg" || print_error "rg - not installed; run: aidevops setup"
	return 0
}

_status_rtk_readiness() {
	local rtk_version="" rtk_tested_version="" rtk_state="unavailable"
	if declare -F aidevops_rtk_tested_version >/dev/null 2>&1 &&
		declare -F aidevops_rtk_installed_version >/dev/null 2>&1 &&
		declare -F aidevops_rtk_version_state >/dev/null 2>&1; then
		rtk_tested_version=$(aidevops_rtk_tested_version)
		rtk_version=$(aidevops_rtk_installed_version)
		rtk_state=$(aidevops_rtk_version_state "$rtk_version" "$rtk_tested_version")
	fi
	case "$rtk_state" in
	missing) print_warning "RTK - not installed (optional; run: aidevops setup)" ;;
	unknown) print_warning "RTK - available, version unknown (tested baseline v${rtk_tested_version})" ;;
	older) print_warning "RTK v${rtk_version} - older than tested baseline v${rtk_tested_version}; run: aidevops setup" ;;
	tested) print_success "RTK v${rtk_version} (tested baseline)" ;;
	newer-untested) print_warning "RTK v${rtk_version} - available, newer than tested baseline v${rtk_tested_version}; compatibility unverified" ;;
	*) print_warning "RTK - readiness unavailable (optional tool)" ;;
	esac
	return 0
}

_status_recommended_tools() {
	print_header "Recommended Tools"
	if [[ "$(uname)" == "Darwin" ]]; then
		check_dir "/Applications/Tabby.app" && print_success "Tabby terminal" || print_warning "Tabby terminal - not installed"
		if check_dir "/Applications/Zed.app"; then
			print_success "Zed editor"
			check_dir "$HOME/Library/Application Support/Zed/extensions/installed/opencode" && print_success "  └─ OpenCode extension" || print_warning "  └─ OpenCode extension - not installed"
		else print_warning "Zed editor - not installed"; fi
	else
		check_cmd tabby && print_success "Tabby terminal" || print_warning "Tabby terminal - not installed"
		if check_cmd zed; then
			print_success "Zed editor"
			check_dir "$HOME/.local/share/zed/extensions/installed/opencode" && print_success "  └─ OpenCode extension" || print_warning "  └─ OpenCode extension - not installed"
		else print_warning "Zed editor - not installed"; fi
	fi
	echo ""
	return 0
}

_status_pulse_schedulers() {
	[[ "$(uname -s)" == "Linux" ]] || return 0
	command -v crontab >/dev/null 2>&1 || return 0
	command -v systemctl >/dev/null 2>&1 || return 0
	local current_cron=""
	local routine=""
	local cron_pattern=""
	current_cron=$(crontab -l 2>/dev/null) || return 0
	for routine in supervisor-pulse pulse-merge; do
		cron_pattern="#[[:space:]]*aidevops: ${routine}([[:space:]]|$)"
		if [[ "$routine" == "pulse-merge" ]]; then
			cron_pattern='#[[:space:]]*aidevops: pulse-merge(-routine)?([[:space:]]|$)'
		fi
		if grep -qE "$cron_pattern" <<<"$current_cron" &&
			{ systemctl --user is-enabled "aidevops-${routine}.timer" >/dev/null 2>&1 ||
				systemctl --user is-active "aidevops-${routine}.timer" >/dev/null 2>&1; }; then
			print_warning "Dual scheduler detected for ${routine}: cron and systemd timer; run: aidevops update"
		fi
	done
	return 0
}

_status_opencode_v2_upgrade_deferral() {
	local upgrade_lib="${SCRIPT_DIR%/aidevops-cli}/opencode-v2-runtime-upgrade-lib.sh"
	if [[ ! -f "$upgrade_lib" ]]; then
		upgrade_lib="${AGENTS_DIR:-${HOME:-}/.aidevops/agents}/scripts/opencode-v2-runtime-upgrade-lib.sh"
	fi
	[[ -f "$upgrade_lib" ]] || return 0
	local pending_msg="" bundle_msg=""
	# shellcheck disable=SC1090
	pending_msg=$(source "$upgrade_lib" 2>/dev/null && opencode_v2_upgrade_deferral_summary 2>/dev/null || true)
	if [[ -n "$pending_msg" ]]; then
		print_warning "$pending_msg"
	fi
	# shellcheck disable=SC1090
	bundle_msg=$(source "$upgrade_lib" 2>/dev/null && opencode_v2_bundle_deferral_summary 2>/dev/null || true)
	if [[ -n "$bundle_msg" ]]; then
		print_warning "$bundle_msg"
	fi
	local freshness_lib="${SCRIPT_DIR%/aidevops-cli}/auto-update-freshness-lib.sh"
	if [[ ! -f "$freshness_lib" ]]; then
		freshness_lib="${AGENTS_DIR:-${HOME:-}/.aidevops/agents}/scripts/auto-update-freshness-lib.sh"
	fi
	if [[ -f "$freshness_lib" ]]; then
		local archive_msg=""
		# shellcheck disable=SC1090
		archive_msg=$(source "$freshness_lib" 2>/dev/null && opencode_v2_archive_sync_deferral_summary 2>/dev/null || true)
		if [[ -n "$archive_msg" ]]; then
			print_warning "$archive_msg"
		fi
	fi
	return 0
}

_status_ai_tools() {
	print_header "AI Tools & MCPs"
	check_cmd opencode && print_success "OpenCode CLI" || print_warning "OpenCode CLI - not installed"
	_status_opencode_v2_upgrade_deferral
	echo ""
	return 0
}

_status_ai_configs() {
	print_header "AI Assistant Configurations"
	local ai_configs=("$HOME/.config/opencode/opencode.json:OpenCode" "$HOME/.claude/commands:Claude Code CLI" "$HOME/CLAUDE.md:Claude Code memory")
	for config in "${ai_configs[@]}"; do
		local path="${config%%:*}" name="${config##*:}"
		[[ -e "$path" ]] && print_success "$name" || print_warning "$name - not configured"
	done
	echo ""
	return 0
}

_status_runtime_config_parity() {
	local generator="${AGENTS_DIR:-${HOME:-}/.aidevops/agents}/scripts/generate-runtime-config.sh"

	print_header "Runtime Configuration"
	if [[ ! -f "$generator" ]]; then
		print_info "Runtime configuration verifier unavailable"
		echo ""
		return 0
	fi
	if ! check_cmd opencode; then
		print_info "OpenCode is not installed; runtime command parity not checked"
		echo ""
		return 0
	fi
	if bash "$generator" verify --runtime opencode >/dev/null 2>&1; then
		print_success "OpenCode runtime configuration matches installed aidevops sources"
	else
		print_warning "OpenCode runtime configuration is stale or incomplete"
		print_info "Run: aidevops setup --scope runtime-config"
	fi
	echo ""
	return 0
}

_status_credentials_file_has_allowlist() {
	local file="$1"
	[[ -f "$file" ]] || return 1
	grep -Eq '^[[:space:]]*(export[[:space:]]+)?AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST=' "$file" 2>/dev/null
	return $?
}

_status_resolve_tenant_credentials_file() {
	local credentials_file="$1"
	local config_dir="${credentials_file%/*}"
	local tenant_re='^[A-Za-z0-9][A-Za-z0-9_-]*$'
	local assign_re='^[[:space:]]*(export[[:space:]]+)?AIDEVOPS_ACTIVE_TENANT=([^#]*)$'
	local source_re='^[[:space:]]*(source|\.)[[:space:]]+"?([^"[:space:];&|<>$`]+/credentials\.sh)"?[[:space:]]*$'
	local line="" tenant="" raw="" sourced_path="" has_tenant_marker=false

	[[ -f "$credentials_file" ]] || return 1
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ $assign_re ]]; then
			has_tenant_marker=true
			raw="${BASH_REMATCH[2]}"
			raw="${raw#"${raw%%[![:space:]]*}"}"
			raw="${raw%"${raw##*[![:space:]]}"}"
			raw="${raw#\"}"
			raw="${raw%\"}"
			raw="${raw#\'}"
			raw="${raw%\'}"
			if [[ "$raw" =~ $tenant_re ]]; then
				tenant="$raw"
			fi
		elif [[ -z "$sourced_path" && "$line" =~ $source_re ]]; then
			sourced_path="${BASH_REMATCH[2]}"
		fi
	done <"$credentials_file"

	if [[ "$has_tenant_marker" == "true" ]]; then
		if [[ -z "$tenant" && -f "${config_dir}/active-tenant" ]]; then
			raw=$(tr -d '[:space:]' <"${config_dir}/active-tenant" 2>/dev/null || true)
			if [[ "$raw" =~ $tenant_re ]]; then
				tenant="$raw"
			fi
		fi
		[[ -n "$tenant" ]] || tenant="default"
		local tenant_file="${config_dir}/tenants/${tenant}/credentials.sh"
		if [[ -f "$tenant_file" ]]; then
			printf '%s\t%s\n' "$tenant" "$tenant_file"
			return 0
		fi
	fi

	if [[ -n "$sourced_path" && "$sourced_path" != "$credentials_file" && -f "$sourced_path" ]]; then
		printf '\t%s\n' "$sourced_path"
		return 0
	fi
	return 1
}

_status_headless_runtime_config() {
	print_header "Headless Runtime Configuration"
	local allowlist_set=false
	local credentials_file="${AIDEVOPS_CREDENTIALS_FILE:-${CONFIG_DIR:-$HOME/.config/aidevops}/credentials.sh}"
	local credentials_has_allowlist=false
	local active_tenant=""
	local tenant_info=""
	local tenant_credentials_file=""

	if [[ -n "${AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST:-}" ]]; then
		allowlist_set=true
	fi
	if _status_credentials_file_has_allowlist "$credentials_file"; then
		credentials_has_allowlist=true
	elif tenant_info=$(_status_resolve_tenant_credentials_file "$credentials_file"); then
		active_tenant="${tenant_info%%$'\t'*}"
		tenant_credentials_file="${tenant_info#*$'\t'}"
		if _status_credentials_file_has_allowlist "$tenant_credentials_file"; then
			credentials_has_allowlist=true
		fi
	fi

	if [[ "$credentials_has_allowlist" == "true" ]]; then
		if [[ -n "$active_tenant" ]]; then
			print_success "Headless provider allowlist is configured in credentials.sh (tenant: ${active_tenant})"
		else
			print_success "Headless provider allowlist is configured in credentials.sh"
		fi
	elif [[ "$allowlist_set" == "true" ]]; then
		print_warning "Headless provider allowlist is only set in this shell; pulse/systemd/cron may not see shell rc files"
		print_info "Add the export to ~/.config/aidevops/credentials.sh for daemon-visible headless routing"
	else
		print_info "No headless provider allowlist configured"
	fi
	_status_headless_tier_coverage "$credentials_file"
	echo ""
	return 0
}

# GH#40140: warn when structural exclusions (provider allowlist, missing auth,
# ChatGPT OAuth denylist) leave a worker tier with one provider or none, so a
# single pool exhaustion halts that tier's dispatch. Evaluates the daemon view
# by sourcing credentials.sh in a child process; prints no credential values.
_status_headless_tier_coverage() {
	local credentials_file="$1"
	local helper="$AGENTS_DIR/scripts/headless-runtime-helper.sh"
	local coverage=""
	[[ -x "$helper" ]] || return 0
	coverage=$(bash -c '[[ -f "$1" ]] && . "$1" >/dev/null 2>&1; exec "$2" tier-coverage --tier standard --tier thinking' \
		_ "$credentials_file" "$helper" 2>/dev/null) || return 0
	[[ -n "$coverage" ]] || return 0
	local tier="" _cov_tier="" model="" reason="" provider="" providers="" excluded="" structural=""
	for tier in standard thinking; do
		providers=""
		excluded=""
		structural=""
		while IFS=$'\t' read -r _cov_tier model reason; do
			[[ "$_cov_tier" == "$tier" && -n "$model" ]] || continue
			provider="${model%%/*}"
			case "$reason" in
			selectable | oauth_pool_exhausted | backed_off)
				case ",${providers}," in
				*",${provider},"*) ;;
				*) providers+="${providers:+,}${provider}" ;;
				esac
				;;
			excluded_by_provider_allowlist)
				excluded+="${excluded:+, }${model}"
				structural+="${structural:+, }${model}=${reason}"
				;;
			*) structural+="${structural:+, }${model}=${reason}" ;;
			esac
		done <<<"$coverage"
		if [[ -z "$providers" ]]; then
			print_warning "Worker ${tier} tier has no usable model candidate (${structural:-no candidates})"
		elif [[ "$providers" != *,* && -n "$structural" ]]; then
			print_warning "Worker ${tier} tier depends on one provider (${providers}); when its pool is exhausted, ${tier} dispatch stops"
			if [[ -n "$excluded" ]]; then
				print_info "AIDEVOPS_HEADLESS_PROVIDER_ALLOWLIST excludes configured fallback(s): ${excluded}"
			else
				print_info "Excluded candidates: ${structural}"
			fi
		fi
	done
	return 0
}

_status_capability_readiness() {
	local helper="$AGENTS_DIR/scripts/capability-readiness-helper.py"
	local runtime="${AIDEVOPS_RUNTIME:-unknown}"
	local report=""

	[[ -f "$helper" ]] || return 0
	print_header "Capability Readiness"
	report=$(python3 "$helper" query 2>/dev/null) || report=""
	if [[ -n "$report" ]] && command -v jq >/dev/null 2>&1; then
		printf '  Runtime: %s\n' "$runtime"
		printf '  Catalogued: %s\n' "$(printf '%s' "$report" | jq '.capabilities | length')"
		printf '  Route-ready: %s\n' "$(printf '%s' "$report" | jq '[.capabilities[] | select(.route_ready == true)] | length')"
		printf '  Unknown/blocked: %s\n' "$(printf '%s' "$report" | jq '[.capabilities[] | select(.route_ready != true)] | length')"
		print_info "Use capability-readiness-helper.py query for independent readiness dimensions"
	else
		print_warning "Capability readiness report unavailable"
	fi
	echo ""
	return 0
}

_status_storage_inventory() {
	local helper="${AGENTS_DIR:-${HOME:-}/.aidevops/agents}/scripts/storage-inventory-helper.sh"
	local report=""

	[[ -f "$helper" ]] || return 0
	report=$(AIDEVOPS_STORAGE_SIZE_TIMEOUT_TENTHS="${AIDEVOPS_STATUS_STORAGE_TIMEOUT_TENTHS:-3}" \
		AIDEVOPS_NPM_CACHE_SIZE_TIMEOUT_TENTHS="${AIDEVOPS_STATUS_NPM_CACHE_TIMEOUT_TENTHS:-100}" \
		bash "$helper" status 2>/dev/null) || report=""
	if [[ -n "$report" ]]; then
		printf '%s\n\n' "$report"
	else
		print_warning "Storage inventory unavailable; no cleanup decision was made"
		echo ""
	fi
	return 0
}

_status_bundle_manifest_value() {
	local manifest_file="$1"
	local key="$2"
	local value=""
	value=$(grep -m 1 "^${key}=" "$manifest_file" 2>/dev/null) || return 1
	printf '%s' "${value#*=}"
	return 0
}

_status_active_bundle_version() {
	local active_version="${HOME:+$HOME/.aidevops/agents/VERSION}"
	if [[ -n "$active_version" && -r "$active_version" ]]; then
		tr -d '[:space:]' <"$active_version"
		return 0
	fi
	get_version
	return 0
}

_status_runtime_bundle_integrity() {
	local active_link="${HOME:+$HOME/.aidevops/agents}"
	local active_root=""
	local bundles_dir="${HOME:+$HOME/.aidevops/runtime-bundles}"
	local bundles_root=""
	local manifest_file=""
	local active_version=""
	local manifest_status=""
	local manifest_version=""
	local manifest_sha=""
	local deployed_sha_file="${HOME:+$HOME/.aidevops/.deployed-sha}"
	local deployed_sha=""

	if [[ -z "$active_link" ]]; then
		print_warning "Active runtime bundle mismatch: HOME is not set"
		return 0
	fi

	if [[ ! -L "$active_link" ]]; then
		print_warning "Active runtime bundle mismatch: agents path is not an activation symlink"
		return 0
	fi
	active_root=$(cd "$active_link" 2>/dev/null && pwd -P) || active_root=""
	bundles_root=$(cd "$bundles_dir" 2>/dev/null && pwd -P) || bundles_root=""
	manifest_file="$active_root/.bundle-manifest"
	[[ -r "$active_root/VERSION" ]] && active_version=$(tr -d '[:space:]' <"$active_root/VERSION" 2>/dev/null) || active_version=""
	[[ -r "$manifest_file" ]] && manifest_status=$(_status_bundle_manifest_value "$manifest_file" status) || manifest_status=""
	[[ -r "$manifest_file" ]] && manifest_version=$(_status_bundle_manifest_value "$manifest_file" framework_version) || manifest_version=""
	[[ -r "$manifest_file" ]] && manifest_sha=$(_status_bundle_manifest_value "$manifest_file" git_sha) || manifest_sha=""
	[[ -n "$deployed_sha_file" && -r "$deployed_sha_file" ]] && deployed_sha=$(tr -d '[:space:]' <"$deployed_sha_file" 2>/dev/null) || deployed_sha=""

	if [[ -z "$bundles_root" || "$active_root" != "$bundles_root/"*/agents || "$manifest_status" != "validated" ||
		-z "$active_version" || -z "$manifest_version" || -z "$manifest_sha" || -z "$deployed_sha" ||
		"$active_version" != "$manifest_version" || "$manifest_sha" != "$deployed_sha" ]]; then
		print_warning "Active runtime bundle mismatch: target=${active_root:-missing}, status=${manifest_status:-missing}, VERSION=${active_version:-missing}, manifest version=${manifest_version:-missing}, manifest SHA=${manifest_sha:-missing}, deployed SHA=${deployed_sha:-missing}"
		return 0
	fi
	print_success "Active runtime bundle metadata is coherent"
	return 0
}

# Status command
_status_quick() {
	local current_version
	current_version=$(_status_active_bundle_version)
	print_header "AI DevOps Framework Status (quick)"
	echo "  Installed: $current_version"
	echo "  Latest:    not checked (quick mode); run 'aidevops status' for the update check"
	_status_runtime_bundle_integrity
	echo ""
	print_header "Required Dependencies"
	local cmd
	for cmd in git curl jq ssh; do check_cmd "$cmd" && print_success "$cmd" || print_error "$cmd - not installed"; done
	echo ""
	print_info "Full report (storage inventory, pulse stats, network update check): aidevops status --full"
	return 0
}

# Status command. Flags: --quick/--brief (offline, seconds), --full (default).
cmd_status() {
	local arg
	for arg in "$@"; do
		case "$arg" in
		--quick | --brief | -q)
			_status_quick
			return 0
			;;
		--full) ;;
		*)
			print_error "Unknown status option: $arg (use --quick or --full)"
			return 1
			;;
		esac
	done
	print_header "AI DevOps Framework Status"
	echo "=========================="
	echo ""
	local current_version
	current_version=$(_status_active_bundle_version)
	local remote_version
	remote_version=$(get_remote_version)
	print_header "Version"
	echo "  Installed: $current_version"
	echo "  Latest:    $remote_version"
	if [[ "$current_version" != "$remote_version" && "$remote_version" != "unknown" ]]; then
		print_warning "Update available! Run: aidevops update"
	elif [[ "$current_version" == "$remote_version" ]]; then print_success "Up to date"; fi
	_status_runtime_bundle_integrity
	echo ""
	print_header "Installation"
	check_dir "$INSTALL_DIR" && print_success "Repository: $INSTALL_DIR" || print_error "Repository: Not found at $INSTALL_DIR"
	if check_dir "$AGENTS_DIR"; then
		local agent_count
		agent_count=$(find "$AGENTS_DIR" -name "*.md" -type f 2>/dev/null | wc -l | tr -d ' ')
		print_success "Agents: $AGENTS_DIR ($agent_count files)"
	else print_error "Agents: Not deployed"; fi
	echo ""
	print_header "Required Dependencies"
	for cmd in git curl jq ssh; do check_cmd "$cmd" && print_success "$cmd" || print_error "$cmd - not installed"; done
	_status_file_discovery_readiness
	echo ""
	print_header "Optional Dependencies"
	check_cmd sshpass && print_success "sshpass" || print_warning "sshpass - not installed (needed for password SSH)"
	_status_rtk_readiness
	echo ""
	_status_recommended_tools
	print_header "Git CLI Tools"
	if ! check_cmd gh; then
		print_warning "GitHub CLI (gh) - not installed"
	elif declare -F aidevops_gh_slurp_supported >/dev/null 2>&1 && aidevops_gh_slurp_supported; then
		print_success "$(aidevops_gh_slurp_status_message)"
	elif declare -F aidevops_gh_slurp_status_message >/dev/null 2>&1; then
		print_warning "$(aidevops_gh_slurp_status_message)"
	else
		print_success "GitHub CLI (gh)"
	fi
	check_cmd glab && print_success "GitLab CLI (glab)" || print_warning "GitLab CLI (glab) - not installed"
	check_cmd tea && print_success "Gitea CLI (tea)" || print_warning "Gitea CLI (tea) - not installed"
	echo ""
	_status_ai_tools
	_status_ai_configs
	_status_runtime_config_parity
	_status_headless_runtime_config
	_status_pulse_schedulers
	_status_capability_readiness
	_status_storage_inventory
	local orphan_state_helper="${SCRIPT_DIR%/aidevops-cli}/orphan-cleanup-state.py"
	if [[ -f "$orphan_state_helper" ]] && check_cmd python3; then
		print_header "Orphan Cleanup Holds"
		python3 "$orphan_state_helper" report || print_warning "Orphan cleanup ledger unavailable"
		echo ""
	fi
	print_header "SSH Configuration"
	check_file "$HOME/.ssh/id_ed25519" && print_success "Ed25519 SSH key" || print_warning "Ed25519 SSH key - not found"
	echo ""
	print_header "Commit Signing"
	local signing_format signing_key signing_enabled
	signing_format=$(git config --global --get gpg.format 2>/dev/null || echo "")
	signing_key=$(git config --global --get user.signingkey 2>/dev/null || echo "")
	signing_enabled=$(git config --global --get commit.gpgsign 2>/dev/null || echo "")
	if [[ "$signing_format" == "ssh" && -n "$signing_key" && "$signing_enabled" == "true" ]]; then
		print_success "SSH commit signing enabled"
		if check_file "$HOME/.ssh/allowed_signers"; then
			print_success "Allowed signers file configured"
		else
			print_warning "No allowed_signers file — run: aidevops signing setup"
		fi
	else
		print_warning "Commit signing not configured — run: aidevops signing setup"
	fi
	echo ""
	# t2424/GH#20030: Pulse operational counters (pre-dispatch aborts, etc.)
	local stats_helper="$AGENTS_DIR/scripts/pulse-stats-helper.sh"
	if [[ -x "$stats_helper" ]]; then
		print_header "Pulse Stats"
		"$stats_helper" status 2>/dev/null || print_info "  (no stats recorded yet)"
		echo ""
	fi
}
