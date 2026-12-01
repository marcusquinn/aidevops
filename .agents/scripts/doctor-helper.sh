#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# doctor-helper.sh — Detect and consolidate duplicate aidevops/opencode installs
#
# Finds all install locations for both `aidevops` and `opencode` binaries,
# identifies the install method for each, flags conflicts (PATH shadowing,
# version mismatches), and recommends consolidation.
#
# Usage:
#   doctor-helper.sh              # Full diagnostic report
#   doctor-helper.sh --fix        # Interactive consolidation (with confirmation)
#   doctor-helper.sh --json       # Machine-readable JSON output
#   doctor-helper.sh --quiet      # Exit code only (0=clean, 1=conflicts found)

set -euo pipefail

# Colors — sourced from shared-constants.sh (Pattern A, t2053.3)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# shellcheck source=shared-constants.sh
[[ -f "${SCRIPT_DIR}/shared-constants.sh" ]] && source "${SCRIPT_DIR}/shared-constants.sh"
# BOLD and DIM are not in shared-constants.sh — Pattern B fallback
[[ -z "${BOLD+x}" ]] && BOLD='\033[1m'
[[ -z "${DIM+x}" ]] && DIM='\033[2m'

# Globals
CONFLICTS_FOUND=0
FIX_MODE=false
JSON_MODE=false
QUIET_MODE=false

# --- Utility functions ---

print_info() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "${BLUE}[INFO]${NC} $1"
	return 0
}
print_success() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "${GREEN}[OK]${NC} $1"
	return 0
}
print_warning() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "${YELLOW}[WARN]${NC} $1"
	return 0
}
print_error() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "${RED}[ERROR]${NC} $1"
	return 0
}
print_header() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "\n${BOLD}${CYAN}$1${NC}"
	return 0
}
print_detail() {
	[[ "$QUIET_MODE" == "true" ]] && return 0
	echo -e "$1"
	return 0
}

# Resolve symlinks to find the real path (portable, bash 3.2 compatible)
resolve_path() {
	local path="$1"
	local resolved="$path"

	# Follow symlinks iteratively (bash 3.2 compatible — no readlink -f on macOS)
	while [[ -L "$resolved" ]]; do
		local dir
		dir="$(cd "$(dirname "$resolved")" && pwd)"
		resolved="$(readlink "$resolved")"
		# Handle relative symlinks
		if [[ "$resolved" != /* ]]; then
			resolved="$dir/$resolved"
		fi
	done

	# Normalise the path
	if [[ -e "$resolved" ]]; then
		(cd "$(dirname "$resolved")" && echo "$(pwd)/$(basename "$resolved")")
	else
		echo "$resolved"
	fi
	return 0
}

# GH#40986: setup writes these regular-file artefacts itself. Path patterns
# cannot recognise them, so doctor identifies them by their generated markers.
AIDEVOPS_SHIM_MARKER="# aidevops:terminal-title-owner"
AIDEVOPS_LAUNCHER_MARKER="# AI DevOps Framework CLI wrapper"

# Return 0 when the first bytes of a regular file contain the given marker.
file_has_marker() {
	local file_path="$1"
	local marker="$2"
	local header=""

	[[ -f "$file_path" && ! -L "$file_path" ]] || return 1
	# C locale: native binaries are not valid text in UTF-8 locales.
	header=$(head -c 1024 "$file_path" 2>/dev/null | LC_ALL=C tr -d '\0') || return 1
	[[ "$header" == *"$marker"* ]] && return 0
	return 1
}

# Return 0 for the launcher targets owned by aidevops-cli-converge-helper.sh.
# Targets are normalised like the candidate path so equivalent spellings match.
is_setup_launcher_path() {
	local path="$1"
	local global_target="${AIDEVOPS_CLI_GLOBAL_TARGET:-/usr/local/bin/aidevops}"
	local user_target="${AIDEVOPS_CLI_USER_TARGET:-${HOME:+$HOME/.local/bin/aidevops}}"
	local target=""
	local home_norm=""

	for target in "$global_target" "$user_target"; do
		[[ -n "$target" && -e "$target" ]] || continue
		[[ "$path" == "$(resolve_path "$target")" ]] && return 0
	done
	if [[ -n "${HOME:-}" && -d "$HOME" ]]; then
		home_norm=$(cd "$HOME" && pwd)
		[[ "$path" == "$home_norm"/.nvm/versions/node/*/bin/aidevops ]] && return 0
	fi
	return 1
}

# Resolve a PATH entry to the install it runs: follow symlinks, then follow a
# managed aidevops shim through its literal exec target (GH#34181 contract),
# so the shim and the install it wraps deduplicate as one install.
resolve_install_path() {
	local path="$1"
	local resolved=""
	local target=""

	resolved=$(resolve_path "$path")
	if file_has_marker "$resolved" "$AIDEVOPS_SHIM_MARKER" &&
		declare -F aidevops_managed_shim_target >/dev/null 2>&1; then
		target=$(aidevops_managed_shim_target "$resolved" 2>/dev/null) || target=""
		if [[ -n "$target" && "$target" != "$resolved" ]]; then
			resolved=$(resolve_path "$target")
		fi
	fi
	echo "$resolved"
	return 0
}

# Identify install method from a resolved binary path
identify_method() {
	local resolved_path="$1"

	case "$resolved_path" in
	*/node_modules/*)
		echo "npm"
		;;
	*/.bun/*)
		echo "bun"
		;;
	# GH#40986: only Cellar/Caskroom-owned files are brew installs. A regular
	# file elsewhere in the brew prefix survives `brew uninstall`; not brew's.
	*/Cellar/* | */Caskroom/* | */usr/local/Homebrew/*)
		echo "brew"
		;;
	*/Git/aidevops/*)
		echo "git-repo"
		;;
	*/Git/opencode/*)
		echo "git-repo"
		;;
	*/.cargo/*)
		echo "cargo"
		;;
	*/go/bin/* | */gopath/*)
		echo "go"
		;;
	*)
		if file_has_marker "$resolved_path" "$AIDEVOPS_SHIM_MARKER"; then
			echo "aidevops-shim"
		elif file_has_marker "$resolved_path" "$AIDEVOPS_LAUNCHER_MARKER"; then
			if is_setup_launcher_path "$resolved_path"; then
				echo "setup-launcher"
			else
				echo "launcher-copy"
			fi
		else
			echo "unknown"
		fi
		;;
	esac
	return 0
}

# Return 0 for methods doctor must never recommend removing: setup-managed
# launchers/shims and a deliberate development checkout on PATH.
is_managed_method() {
	local method="$1"

	case "$method" in
	setup-launcher | aidevops-shim | git-repo) return 0 ;;
	esac
	return 1
}

# Get version from a binary
get_binary_version() {
	local binary_path="$1"
	local version=""

	# Try --version first, then -v, then version subcommand
	version=$("$binary_path" --version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) || true
	if [[ -z "$version" ]]; then
		version=$("$binary_path" -v 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) || true
	fi
	if [[ -z "$version" ]]; then
		version=$("$binary_path" version 2>/dev/null | head -1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1) || true
	fi

	echo "${version:-unknown}"
	return 0
}

# Find all locations of a binary on PATH using `which -a` or `type -a`
find_all_locations() {
	local binary_name="$1"
	local locations=""

	# which -a is available on macOS and most Linux
	if locations=$(which -a "$binary_name" 2>/dev/null); then
		echo "$locations"
	elif locations=$(type -aP "$binary_name" 2>/dev/null); then
		echo "$locations"
	fi
	return 0
}

# Return the preferred install method for a binary
# Outputs: method name to stdout
get_preferred_method() {
	local binary_name="$1"

	# GH#40986: setup converges the CLI to a copied launcher; a git checkout is
	# never placed on PATH by the supported install.
	if [[ "$binary_name" == "aidevops" ]]; then
		echo "setup-launcher"
	else
		echo "npm"
	fi
	return 0
}

# Print the 1-based indices (one per line) of installs to keep: the preferred
# method and every managed method. If none qualifies, keep the active (first)
# install so a recommendation never removes every copy of a tool.
select_kept_indices() {
	local binary_name="$1"
	local methods="$2"
	local preferred_method=""
	local kept=""
	local idx=0
	local method=""

	preferred_method=$(get_preferred_method "$binary_name")
	while IFS= read -r method; do
		[[ -z "$method" ]] && continue
		idx=$((idx + 1))
		if [[ "$method" == "$preferred_method" ]] || is_managed_method "$method"; then
			kept="${kept}${idx}"$'\n'
		fi
	done <<<"$methods"
	[[ -z "$kept" ]] && kept="1"$'\n'
	printf '%s' "$kept"
	return 0
}

# Return 0 when an index appears in a newline-delimited index list.
index_in_list() {
	local idx="$1"
	local list="$2"
	local entry=""

	while IFS= read -r entry; do
		[[ "$entry" == "$idx" ]] && return 0
	done <<<"$list"
	return 1
}

# Build the remove command for a given install method and path
# Outputs: remove command string to stdout
build_remove_cmd() {
	local method="$1"
	local binary_name="$2"
	local path="$3"

	case "$method" in
	npm) echo "npm uninstall -g $binary_name" ;;
	bun) echo "bun remove -g $binary_name" ;;
	# GH#40986: brew autoremove would also drop jq/curl that aidevops needs.
	brew) echo "HOMEBREW_NO_AUTOREMOVE=1 brew uninstall $binary_name" ;;
	cargo) echo "cargo uninstall $binary_name" ;;
	go) echo "rm $path" ;;
	*) echo "rm $path" ;;
	esac
	return 0
}

# Collect unique (deduplicated) install locations for a binary.
# Outputs four newline-delimited variables to stdout as a block:
#   UNIQUE_PATHS, UNIQUE_RESOLVED, UNIQUE_METHODS, UNIQUE_VERSIONS
# Each block is separated by a sentinel line "---".
# Callers parse with: read_collect_output <var> <block_index>
collect_unique_installs() {
	local binary_name="$1"
	local locations_raw="$2"

	local seen_resolved=""
	local unique_paths=""
	local unique_resolved=""
	local unique_methods=""
	local unique_versions=""

	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		local resolved
		resolved=$(resolve_install_path "$loc")
		local method
		method=$(identify_method "$resolved")

		# Skip already-seen resolved paths
		local already_seen=false
		while IFS= read -r seen; do
			[[ -z "$seen" ]] && continue
			if [[ "$seen" == "$resolved" ]]; then
				already_seen=true
				break
			fi
		done <<<"$seen_resolved"

		[[ "$already_seen" == "true" ]] && continue
		seen_resolved="${seen_resolved}${resolved}"$'\n'

		local version
		version=$(get_binary_version "$loc")

		unique_paths="${unique_paths}${loc}"$'\n'
		unique_resolved="${unique_resolved}${resolved}"$'\n'
		unique_methods="${unique_methods}${method}"$'\n'
		unique_versions="${unique_versions}${version}"$'\n'
	done <<<"$locations_raw"

	# Output as four blocks separated by sentinel
	printf '%s' "$unique_paths"
	printf '%s\n' "---"
	printf '%s' "$unique_resolved"
	printf '%s\n' "---"
	printf '%s' "$unique_methods"
	printf '%s\n' "---"
	printf '%s' "$unique_versions"
	return 0
}

# --- Core diagnostic functions ---

# Report a single clean install
report_single_install() {
	local binary_name="$1"
	local active_path="$2"
	local active_method="$3"
	local active_version="$4"

	local resolved
	resolved=$(resolve_install_path "$active_path")
	print_success "$binary_name: 1 install found"
	print_detail "  ${DIM}Path:${NC}    $active_path"
	if [[ "$active_path" != "$resolved" ]]; then
		print_detail "  ${DIM}Target:${NC}  $resolved"
	fi
	print_detail "  ${DIM}Method:${NC}  $active_method"
	print_detail "  ${DIM}Version:${NC} $active_version"
	return 0
}

# Report conflict installs and check for version mismatches
report_conflict_installs() {
	local binary_name="$1"
	local location_count="$2"
	local unique_paths="$3"
	local unique_resolved="$4"
	local unique_methods="$5"
	local unique_versions="$6"

	CONFLICTS_FOUND=1
	print_warning "$binary_name: $location_count installs found (conflict!)"
	print_detail ""

	local idx=0
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		idx=$((idx + 1))

		local resolved=""
		local method=""
		local version=""

		resolved=$(echo "$unique_resolved" | sed -n "${idx}p")
		method=$(echo "$unique_methods" | sed -n "${idx}p")
		version=$(echo "$unique_versions" | sed -n "${idx}p")

		if [[ $idx -eq 1 ]]; then
			print_detail "  ${GREEN}#$idx (active on PATH)${NC}"
		else
			print_detail "  ${YELLOW}#$idx (shadowed)${NC}"
		fi
		print_detail "    ${DIM}Path:${NC}    $loc"
		if [[ "$loc" != "$resolved" ]]; then
			print_detail "    ${DIM}Target:${NC}  $resolved"
		fi
		print_detail "    ${DIM}Method:${NC}  $method"
		print_detail "    ${DIM}Version:${NC} $version"
		print_detail ""
	done <<<"$unique_paths"

	# Check for version mismatches
	local first_version=""
	local version_mismatch=false
	while IFS= read -r ver; do
		[[ -z "$ver" ]] && continue
		[[ "$ver" == "unknown" ]] && continue
		if [[ -z "$first_version" ]]; then
			first_version="$ver"
		elif [[ "$ver" != "$first_version" ]]; then
			version_mismatch=true
			break
		fi
	done <<<"$unique_versions"

	if [[ "$version_mismatch" == "true" ]]; then
		print_error "Version mismatch detected across installs!"
		print_detail "  This means \`$binary_name update\` may update one copy while the"
		print_detail "  stale copy continues to run from PATH."
	fi

	return 0
}

#######################################
# Report whether a custom model-routing table is usable or partially ignored.
#######################################
diagnose_model_routing_table() {
	local routing_table=""
	local framework_table=""
	local findings=""

	if ! declare -F model_routing_table_path >/dev/null 2>&1 || ! declare -F model_routing_framework_table_path >/dev/null 2>&1; then
		print_warning "Model routing override: validator unavailable"
		CONFLICTS_FOUND=1
		return 0
	fi

	routing_table=$(model_routing_table_path 2>/dev/null) || routing_table=""
	framework_table=$(model_routing_framework_table_path 2>/dev/null) || framework_table=""
	if [[ -z "$routing_table" || "$routing_table" == "$framework_table" ]]; then
		print_info "Model routing override: not found; framework defaults active"
		return 0
	fi

	findings=$(model_routing_custom_table_validation_findings "$routing_table" "$framework_table") || findings="document: validation failed"
	if [[ -n "$findings" ]]; then
		print_warning "Model routing override: found and parsed, but invalid tiers are ignored: ${findings//$'\n'/; }"
		CONFLICTS_FOUND=1
		return 0
	fi

	if declare -F model_routing_custom_table_interactive_only_findings >/dev/null 2>&1; then
		findings=$(model_routing_custom_table_interactive_only_findings "$routing_table" "$framework_table") || findings=""
		if [[ -n "$findings" ]]; then
			print_warning "Model routing override: interactive-only providers listed (headless workers skip them): ${findings//$'\n'/; }"
			CONFLICTS_FOUND=1
			return 0
		fi
	fi

	print_success "Model routing override: found and parsed; configured tiers are active"
	return 0
}

# Diagnose a single binary (aidevops or opencode)
diagnose_binary() {
	local binary_name="$1"
	local locations_raw=""

	print_header "Checking: $binary_name"

	locations_raw=$(find_all_locations "$binary_name")

	if [[ -z "$locations_raw" ]]; then
		print_info "$binary_name is not installed"
		return 0
	fi

	# Collect unique installs — parse the four blocks from stdout
	local collected
	collected=$(collect_unique_installs "$binary_name" "$locations_raw")

	local unique_paths unique_resolved unique_methods unique_versions
	unique_paths=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==0{print}')
	unique_resolved=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==1{print}')
	unique_methods=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==2{print}')
	unique_versions=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==3{print}')

	local location_count=0
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		location_count=$((location_count + 1))
	done <<<"$unique_paths"

	if [[ $location_count -eq 0 ]]; then
		print_info "$binary_name is not installed"
		return 0
	fi

	local active_path active_method active_version
	active_path=$(echo "$unique_paths" | sed -n '1p')
	active_method=$(echo "$unique_methods" | sed -n '1p')
	active_version=$(echo "$unique_versions" | sed -n '1p')

	if [[ $location_count -eq 1 ]]; then
		report_single_install "$binary_name" "$active_path" "$active_method" "$active_version"
		return 0
	fi

	report_conflict_installs "$binary_name" "$location_count" \
		"$unique_paths" "$unique_resolved" "$unique_methods" "$unique_versions"

	recommend_consolidation "$binary_name" "$unique_paths" "$unique_methods" "$active_path" "$active_method"

	return 0
}

# Recommend which install to keep and which to remove
recommend_consolidation() {
	local binary_name="$1"
	local paths="$2"
	local methods="$3"
	local active_path="$4"
	local active_method="$5"

	local preferred_method
	preferred_method=$(get_preferred_method "$binary_name")

	print_header "Recommendation for $binary_name"

	local kept_indices
	kept_indices=$(select_kept_indices "$binary_name" "$methods")

	if [[ "$active_method" == "$preferred_method" ]]; then
		print_success "Active install uses the recommended method ($preferred_method)"
	elif is_managed_method "$active_method"; then
		print_success "Active install is aidevops-managed ($active_method)"
	else
		print_warning "Active install uses $active_method, but $preferred_method is recommended"
	fi

	print_detail ""

	local idx=0
	local remove_count=0
	while IFS= read -r method; do
		[[ -z "$method" ]] && continue
		idx=$((idx + 1))
		local path
		path=$(echo "$paths" | sed -n "${idx}p")

		if index_in_list "$idx" "$kept_indices"; then
			print_detail "  ${GREEN}KEEP${NC}   [$method] $path"
		else
			remove_count=$((remove_count + 1))
			local remove_cmd
			remove_cmd=$(build_remove_cmd "$method" "$binary_name" "$path")
			print_detail "  ${RED}REMOVE${NC} [$method] $path"
			print_detail "         ${DIM}Run: $remove_cmd${NC}"
		fi
	done <<<"$methods"

	print_detail ""
	if [[ $remove_count -eq 0 ]]; then
		# GH#40986: duplicate managed copies are converged by setup, not rm.
		print_detail "  Run ${BOLD}aidevops update${NC} to refresh the aidevops-managed copies."
		print_detail ""
	fi
	return 0
}

# Execute removal of a single install interactively
execute_removal() {
	local binary_name="$1"
	local method="$2"
	local path="$3"

	local remove_cmd
	remove_cmd=$(build_remove_cmd "$method" "$binary_name" "$path")

	echo ""
	echo -e "${YELLOW}Remove $binary_name [$method] at $path?${NC}"
	echo -e "  Command: $remove_cmd"
	echo -n "  Proceed? [y/N] "
	read -r confirm
	if [[ "$confirm" =~ ^[Yy]$ ]]; then
		echo -e "  ${BLUE}Running:${NC} $remove_cmd"
		local success=false
		case "$method" in
		npm)
			if npm uninstall -g "$binary_name" 2>&1; then success=true; fi
			;;
		bun)
			if bun remove -g "$binary_name" 2>&1; then success=true; fi
			;;
		brew)
			if HOMEBREW_NO_AUTOREMOVE=1 brew uninstall "$binary_name" 2>&1; then success=true; fi
			;;
		cargo)
			if cargo uninstall "$binary_name" 2>&1; then success=true; fi
			;;
		*)
			if rm "$path" 2>&1; then success=true; fi
			;;
		esac
		if $success; then
			print_success "Removed $binary_name [$method]"
		else
			print_error "Failed to remove $binary_name [$method]"
		fi
	else
		print_info "Skipped $binary_name [$method]"
	fi
	return 0
}

# Interactive fix mode — remove duplicates with user confirmation
run_fix() {
	local binary_name="$1"

	local locations_raw=""
	locations_raw=$(find_all_locations "$binary_name")
	[[ -z "$locations_raw" ]] && return 0

	# Collect unique installs
	local collected
	collected=$(collect_unique_installs "$binary_name" "$locations_raw")

	local unique_paths unique_methods
	unique_paths=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==0{print}')
	unique_methods=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==2{print}')

	local count=0
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		count=$((count + 1))
	done <<<"$unique_paths"

	[[ $count -le 1 ]] && return 0

	local kept_indices
	kept_indices=$(select_kept_indices "$binary_name" "$unique_methods")

	local idx=0
	while IFS= read -r method; do
		[[ -z "$method" ]] && continue
		idx=$((idx + 1))

		index_in_list "$idx" "$kept_indices" && continue

		local path
		path=$(echo "$unique_paths" | sed -n "${idx}p")
		execute_removal "$binary_name" "$method" "$path"
	done <<<"$unique_methods"

	return 0
}

# --- JSON output ---

json_diagnose_binary() {
	local binary_name="$1"
	local locations_raw=""
	locations_raw=$(find_all_locations "$binary_name")

	if [[ -z "$locations_raw" ]]; then
		echo "  \"$binary_name\": { \"installed\": false, \"locations\": [] }"
		return 0
	fi

	local entries=""
	local seen_resolved=""
	local count=0
	local first_entry=true

	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		local resolved
		resolved=$(resolve_install_path "$loc")

		local already_seen=false
		while IFS= read -r seen; do
			[[ -z "$seen" ]] && continue
			if [[ "$seen" == "$resolved" ]]; then
				already_seen=true
				break
			fi
		done <<<"$seen_resolved"

		[[ "$already_seen" == "true" ]] && continue
		seen_resolved="${seen_resolved}${resolved}"$'\n'

		local method
		method=$(identify_method "$resolved")
		local version
		version=$(get_binary_version "$loc")
		count=$((count + 1))

		local is_active="false"
		[[ $count -eq 1 ]] && is_active="true"

		if [[ "$first_entry" == "true" ]]; then
			first_entry=false
		else
			entries="${entries},"
		fi

		local current_entry
		current_entry=$(jq -n \
			--arg path "$loc" \
			--arg resolved "$resolved" \
			--arg method "$method" \
			--arg version "$version" \
			--argjson active "$is_active" \
			'{path: $path, resolved: $resolved, method: $method, version: $version, active: $active}')
		entries="${entries}
      ${current_entry}"
	done <<<"$locations_raw"

	local has_conflicts="false"
	[[ $count -gt 1 ]] && has_conflicts="true"

	echo "  \"$binary_name\": {
    \"installed\": true,
    \"conflict\": $has_conflicts,
    \"location_count\": $count,
    \"locations\": [$entries
    ]
  }"
	return 0
}

# --- Main ---

main() {
	# Parse arguments
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--fix)
			FIX_MODE=true
			shift
			;;
		--json)
			JSON_MODE=true
			shift
			;;
		--quiet | -q)
			QUIET_MODE=true
			shift
			;;
		--help | -h)
			echo "Usage: doctor-helper.sh [--fix] [--json] [--quiet]"
			echo ""
			echo "Detect and consolidate duplicate aidevops/opencode installs."
			echo ""
			echo "Options:"
			echo "  --fix     Interactive removal of duplicate installs"
			echo "  --json    Machine-readable JSON output"
			echo "  --quiet   Exit code only (0=clean, 1=conflicts)"
			echo "  --help    Show this help"
			return 0
			;;
		*)
			echo "Unknown option: $1" >&2
			return 1
			;;
		esac
	done

	if [[ "$JSON_MODE" == "true" ]]; then
		echo "{"
		json_diagnose_binary "aidevops"
		echo ","
		json_diagnose_binary "opencode"
		echo ""
		echo "}"
		return 0
	fi

	if [[ "$FIX_MODE" == "true" ]]; then
		print_header "AI DevOps Doctor — Fix Mode"
		echo "This will interactively remove duplicate installs."
		echo ""
		run_fix "aidevops"
		run_fix "opencode"
		echo ""
		print_info "Re-running diagnostics..."
		echo ""
		diagnose_binary "aidevops"
		diagnose_binary "opencode"
		return 0
	fi

	if [[ "$QUIET_MODE" != "true" ]]; then
		print_header "AI DevOps Doctor"
		echo -e "${DIM}Checking for duplicate or conflicting installs...${NC}"
	fi

	diagnose_binary "aidevops"
	diagnose_binary "opencode"
	diagnose_model_routing_table

	if [[ "$QUIET_MODE" != "true" ]]; then
		echo ""
		if [[ $CONFLICTS_FOUND -eq 0 ]]; then
			print_success "No conflicts detected. All clean!"
		else
			print_warning "Conflicts detected. Run 'aidevops doctor --fix' to resolve interactively."
		fi
	fi

	return $CONFLICTS_FOUND
}

main "$@"
