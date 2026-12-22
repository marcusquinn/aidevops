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

# Resolve a path physically (following symlink ancestors via pwd -P; bash 3.2 safe).
resolve_physical_path() {
	local target="$1"
	local resolved="$target"
	local dir=""
	local depth=0

	while [[ -L "$resolved" && "$depth" -lt 40 ]]; do
		depth=$((depth + 1))
		dir=$(cd "$(dirname "$resolved")" 2>/dev/null && pwd -P) || return 1
		resolved=$(readlink "$resolved") || return 1
		if [[ "$resolved" != /* ]]; then
			resolved="${dir}/${resolved}"
		fi
	done
	[[ ! -L "$resolved" ]] || return 1
	if [[ -d "$resolved" ]]; then
		(cd "$resolved" 2>/dev/null && pwd -P) || return 1
		return 0
	fi
	[[ -e "$resolved" ]] || return 1
	dir=$(cd "$(dirname "$resolved")" 2>/dev/null && pwd -P) || return 1
	printf '%s/%s\n' "$dir" "$(basename "$resolved")"
	return 0
}

# Validate managed OpenCode V2 package metadata using a JSON parser (jq or python3).
_verify_managed_v2_pkg_metadata() {
	local root_pkg="$1"
	local cli_pkg="$2"
	local pkg_name="$3"

	if command -v jq >/dev/null 2>&1; then
		if jq -e --arg pkg "$pkg_name" '.dependencies[$pkg] | type == "string" and length > 0' "$root_pkg" >/dev/null 2>&1 &&
			jq -e --arg pkg "$pkg_name" '.name == $pkg' "$cli_pkg" >/dev/null 2>&1; then
			return 0
		fi
		return 1
	fi
	if command -v python3 >/dev/null 2>&1; then
		if python3 - "$root_pkg" "$cli_pkg" "$pkg_name" >/dev/null 2>&1 <<'PYEOF'
import json, sys
try:
    with open(sys.argv[1], encoding="utf-8") as fh:
        root = json.load(fh)
    with open(sys.argv[2], encoding="utf-8") as fh:
        cli = json.load(fh)
except (OSError, ValueError):
    sys.exit(1)
pkg = sys.argv[3]
deps = root.get("dependencies") if isinstance(root, dict) else None
dep_val = deps.get(pkg) if isinstance(deps, dict) else None
ok = isinstance(dep_val, str) and len(dep_val) > 0 and isinstance(cli, dict) and cli.get("name") == pkg
sys.exit(0 if ok else 1)
PYEOF
		then
			return 0
		fi
		return 1
	fi
	return 1
}

# Return 0 when resolved_path belongs to an aidevops-managed OpenCode V2 runtime
# verified by runtime metadata (package.json + @opencode/cli + opencode2 bin),
# not by directory name alone (GH#43489).
is_verified_managed_opencode_v2_path() {
	local resolved_path="$1"
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME:-}/.aidevops/runtimes/opencode-v2}"
	local pkg_name="@opencode/cli"
	local v2_runtime="" v2_runtime_real="" pkg_prefix="" resolved_real=""
	local root_pkg="" cli_pkg="" v2_bin="" root_pkg_real="" cli_pkg_real="" v2_bin_real=""

	[[ -n "$resolved_path" && -n "$v2_root" && -d "$v2_root" && ! -L "$v2_root" ]] || return 1
	v2_runtime="${v2_root}/runtime"
	[[ -d "$v2_runtime" && ! -L "$v2_runtime" ]] || return 1
	v2_runtime_real=$(resolve_physical_path "$v2_runtime") || return 1
	pkg_prefix="${v2_runtime_real}/node_modules/${pkg_name}/"

	resolved_real=$(resolve_physical_path "$resolved_path") || return 1
	[[ "$resolved_real" == "${pkg_prefix}"* ]] || return 1

	root_pkg="${v2_runtime}/package.json"
	cli_pkg="${v2_runtime}/node_modules/${pkg_name}/package.json"
	v2_bin="${v2_runtime}/node_modules/.bin/opencode2"
	[[ -f "$root_pkg" && ! -L "$root_pkg" && -f "$cli_pkg" && ! -L "$cli_pkg" && -e "$v2_bin" ]] || return 1

	root_pkg_real=$(resolve_physical_path "$root_pkg") || return 1
	cli_pkg_real=$(resolve_physical_path "$cli_pkg") || return 1
	v2_bin_real=$(resolve_physical_path "$v2_bin") || return 1
	[[ "$root_pkg_real" == "${v2_runtime_real}/package.json" ]] || return 1
	[[ "$cli_pkg_real" == "${pkg_prefix}package.json" ]] || return 1
	[[ "$v2_bin_real" == "${pkg_prefix}"* ]] || return 1

	if _verify_managed_v2_pkg_metadata "$root_pkg_real" "$cli_pkg_real" "$pkg_name"; then
		return 0
	fi
	return 1
}

# Detect the OpenCode major profile (v1, v2, or empty) for an opencode binary.
get_opencode_profile() {
	local binary_path="$1"
	local version="${2:-}"
	local profile=""
	local profile_helper="${SCRIPT_DIR}/opencode-runtime-profile.py"

	if [[ -f "$profile_helper" ]] && command -v python3 >/dev/null 2>&1; then
		if profile=$(python3 "$profile_helper" installed "$binary_path" 2>/dev/null); then
			printf '%s\n' "$profile"
			return 0
		fi
		profile=""
	fi
	if [[ -z "$profile" && "$version" =~ ^([0-9]+)\. ]]; then
		local major="${BASH_REMATCH[1]}"
		if [[ "$major" -ge 2 ]]; then
			profile="v2"
		elif [[ "$major" -eq 1 ]]; then
			profile="v1"
		fi
	fi
	printf '%s\n' "$profile"
	return 0
}

# Return 0 when opencode has exactly two installs forming an intentional
# managed V2 runtime (active on PATH) + V1 rollback fallback pair (GH#43489).
is_managed_opencode_v2_v1_pair() {
	local binary_name="$1"
	local location_count="$2"
	local unique_paths="$3"
	local unique_resolved="$4"
	local unique_versions="$5"

	[[ "$binary_name" == "opencode" && "$location_count" -eq 2 ]] || return 1
	local p1="" p2="" r1="" r2="" v1="" v2="" prof1="" prof2=""
	p1=$(echo "$unique_paths" | sed -n '1p')
	p2=$(echo "$unique_paths" | sed -n '2p')
	r1=$(echo "$unique_resolved" | sed -n '1p')
	r2=$(echo "$unique_resolved" | sed -n '2p')
	v1=$(echo "$unique_versions" | sed -n '1p')
	v2=$(echo "$unique_versions" | sed -n '2p')

	is_verified_managed_opencode_v2_path "$r1" || return 1
	is_verified_managed_opencode_v2_path "$r2" && return 1
	prof1=$(get_opencode_profile "$p1" "$v1")
	prof2=$(get_opencode_profile "$p2" "$v2")
	[[ "$prof1" == "v2" && "$prof2" == "v1" ]]
	return $?
}

# Identify install method from a resolved binary path
identify_method() {
	local resolved_path="$1"

	if is_verified_managed_opencode_v2_path "$resolved_path"; then
		echo "managed-v2"
		return 0
	fi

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
	setup-launcher | aidevops-shim | git-repo | managed-v2) return 0 ;;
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
# method, every managed method, and every install a managed shim wraps
# (shim_flags line = 1; removing it would leave the shim exec'ing a deleted
# binary). If none qualifies, keep the active (first) install so a
# recommendation never removes every copy of a tool.
select_kept_indices() {
	local binary_name="$1"
	local methods="$2"
	local shim_flags="$3"
	local preferred_method=""
	local kept=""
	local idx=0
	local method=""

	preferred_method=$(get_preferred_method "$binary_name")
	while IFS= read -r method; do
		[[ -z "$method" ]] && continue
		idx=$((idx + 1))
		if [[ "$method" == "$preferred_method" ]] || is_managed_method "$method" ||
			[[ "$(echo "$shim_flags" | sed -n "${idx}p")" == "1" ]]; then
			kept="${kept}${idx}"$'\n'
		fi
	done <<<"$methods"
	[[ -z "$kept" ]] && kept="1"$'\n'
	printf '%s' "$kept"
	return 0
}

# Return 0 when a line appears in a newline-delimited list.
line_in_list() {
	local needle="$1"
	local list="$2"
	local entry=""

	while IFS= read -r entry; do
		[[ "$entry" == "$needle" ]] && return 0
	done <<<"$list"
	return 1
}

# Print "<prefix><TAB><package>" for an npm global install, derived from its
# resolved path (<prefix>/lib/node_modules/<package>/...). Return 1 otherwise.
# GH#40986: scoping the uninstall to the row's own prefix and package keeps
# `npm uninstall -g` from hitting another prefix (or the wrong package name,
# e.g. opencode is published as opencode-ai).
npm_install_identity() {
	local resolved="$1"
	local prefix=""
	local rest=""
	local package=""

	[[ "$resolved" == */lib/node_modules/* ]] || return 1
	prefix="${resolved%%/lib/node_modules/*}"
	rest="${resolved#*/lib/node_modules/}"
	package="${rest%%/*}"
	if [[ "$package" == @* ]]; then
		rest="${rest#*/}"
		package="${package}/${rest%%/*}"
	fi
	[[ -n "$prefix" && -n "$package" ]] || return 1
	printf '%s\t%s\n' "$prefix" "$package"
	return 0
}

# Build the remove command for a given install method and path
# Outputs: remove command string to stdout
build_remove_cmd() {
	local method="$1"
	local binary_name="$2"
	local path="$3"
	local resolved="${4:-$3}"
	local identity=""
	local tab=$'\t'

	case "$method" in
	npm)
		if identity=$(npm_install_identity "$resolved"); then
			echo "npm uninstall -g --prefix '${identity%%"$tab"*}' ${identity#*"$tab"}"
		else
			echo "npm uninstall -g $binary_name"
		fi
		;;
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
# Outputs five newline-delimited variables to stdout as a block:
#   UNIQUE_PATHS, UNIQUE_RESOLVED, UNIQUE_METHODS, UNIQUE_VERSIONS,
#   UNIQUE_SHIM_WRAPPED (1 when any PATH location is a managed shim for it)
# Each block is separated by a sentinel line "---".
# Callers parse with: read_collect_output <var> <block_index>
collect_unique_installs() {
	local binary_name="$1"
	local locations_raw="$2"

	local seen_resolved=""
	local shim_targets=""
	local unique_paths=""
	local unique_resolved=""
	local unique_methods=""
	local unique_versions=""
	local unique_shim_wrapped=""

	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		local resolved
		resolved=$(resolve_install_path "$loc")
		local method
		method=$(identify_method "$resolved")

		# resolve_install_path only diverges from a plain symlink walk when it
		# followed a managed shim; record that target before deduplication.
		if [[ "$resolved" != "$(resolve_path "$loc")" ]]; then
			shim_targets="${shim_targets}${resolved}"$'\n'
		fi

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

	local entry=""
	while IFS= read -r entry; do
		[[ -z "$entry" ]] && continue
		if line_in_list "$entry" "$shim_targets"; then
			unique_shim_wrapped="${unique_shim_wrapped}1"$'\n'
		else
			unique_shim_wrapped="${unique_shim_wrapped}0"$'\n'
		fi
	done <<<"$unique_resolved"

	# Output as five blocks separated by sentinel
	printf '%s' "$unique_paths"
	printf '%s\n' "---"
	printf '%s' "$unique_resolved"
	printf '%s\n' "---"
	printf '%s' "$unique_methods"
	printf '%s\n' "---"
	printf '%s' "$unique_versions"
	printf '%s\n' "---"
	printf '%s' "$unique_shim_wrapped"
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

# Report an intentional managed OpenCode V2 + V1 fallback pair (GH#43489)
report_managed_opencode_pair() {
	local unique_paths="$1"
	local unique_resolved="$2"
	local unique_methods="$3"
	local unique_versions="$4"

	print_success "opencode: managed V2 runtime + V1 fallback pair (intentional)"
	print_detail ""

	local idx=0 loc="" resolved="" method="" version="" opencode2_path=""
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		idx=$((idx + 1))
		resolved=$(echo "$unique_resolved" | sed -n "${idx}p")
		method=$(echo "$unique_methods" | sed -n "${idx}p")
		version=$(echo "$unique_versions" | sed -n "${idx}p")
		if [[ $idx -eq 1 ]]; then
			print_detail "  ${GREEN}#1 (active on PATH — managed V2 runtime)${NC}"
			print_detail "    ${DIM}Command:${NC} opencode (inside managed V2 shell) / opencode2"
		else
			print_detail "  ${BLUE}#2 (V1 rollback fallback)${NC}"
			print_detail "    ${DIM}Command:${NC} opencode (default shell / rollback)"
		fi
		print_detail "    ${DIM}Path:${NC}    $loc"
		if [[ "$loc" != "$resolved" ]]; then
			print_detail "    ${DIM}Target:${NC}  $resolved"
		fi
		print_detail "    ${DIM}Method:${NC}  $method"
		print_detail "    ${DIM}Version:${NC} $version"
		print_detail ""
	done <<<"$unique_paths"

	local opencode2_resolved=""
	opencode2_path=$(command -v opencode2 2>/dev/null || true)
	if [[ -z "$opencode2_path" && -x "${HOME:-}/.local/bin/opencode2" ]]; then
		opencode2_path="${HOME}/.local/bin/opencode2"
	fi
	if [[ -n "$opencode2_path" ]]; then
		opencode2_resolved=$(resolve_install_path "$opencode2_path")
		if is_verified_managed_opencode_v2_path "$opencode2_resolved"; then
			print_info "Managed V2 launcher: opencode2 -> $opencode2_path"
		fi
	fi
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
	local unique_shim_wrapped
	unique_shim_wrapped=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==4{print}')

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

	if is_managed_opencode_v2_v1_pair "$binary_name" "$location_count" \
		"$unique_paths" "$unique_resolved" "$unique_versions"; then
		report_managed_opencode_pair "$unique_paths" "$unique_resolved" "$unique_methods" "$unique_versions"
		return 0
	fi

	report_conflict_installs "$binary_name" "$location_count" \
		"$unique_paths" "$unique_resolved" "$unique_methods" "$unique_versions"

	recommend_consolidation "$binary_name" "$unique_paths" "$unique_methods" "$active_path" "$active_method" \
		"$unique_resolved" "$unique_shim_wrapped"

	return 0
}

# Recommend which install to keep and which to remove
recommend_consolidation() {
	local binary_name="$1"
	local paths="$2"
	local methods="$3"
	local active_path="$4"
	local active_method="$5"
	local resolved_list="$6"
	local shim_flags="$7"

	local preferred_method
	preferred_method=$(get_preferred_method "$binary_name")

	print_header "Recommendation for $binary_name"

	local kept_indices
	kept_indices=$(select_kept_indices "$binary_name" "$methods" "$shim_flags")

	if [[ "$active_method" == "$preferred_method" ]]; then
		print_success "Active install uses the recommended method ($preferred_method)"
	elif is_managed_method "$active_method"; then
		print_success "Active install is aidevops-managed ($active_method)"
	elif [[ "$(echo "$shim_flags" | sed -n '1p')" == "1" ]]; then
		print_success "Active install is the target of the aidevops-managed shim ($active_method)"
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
		local resolved
		resolved=$(echo "$resolved_list" | sed -n "${idx}p")

		if line_in_list "$idx" "$kept_indices"; then
			print_detail "  ${GREEN}KEEP${NC}   [$method] $path"
		else
			remove_count=$((remove_count + 1))
			local remove_cmd
			remove_cmd=$(build_remove_cmd "$method" "$binary_name" "$path" "$resolved")
			print_detail "  ${RED}REMOVE${NC} [$method] $path"
			print_detail "         ${DIM}Run: $remove_cmd${NC}"
		fi
	done <<<"$methods"

	print_detail ""
	if [[ $remove_count -eq 0 ]]; then
		# GH#40986: managed copies and shim targets are converged by setup, not rm.
		print_detail "  No safe removal: each copy is preferred, aidevops-managed, or a managed shim's target."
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
	local resolved="${4:-$3}"
	local identity=""
	local tab=$'\t'

	local remove_cmd
	remove_cmd=$(build_remove_cmd "$method" "$binary_name" "$path" "$resolved")

	echo ""
	echo -e "${YELLOW}Remove $binary_name [$method] at $path?${NC}"
	echo -e "  Command: $remove_cmd"
	echo -n "  Proceed? [y/N] "
	local confirm=""
	# EOF/no terminal answer means "No", never an errexit abort mid-fix.
	read -r confirm || confirm=""
	if [[ "$confirm" =~ ^[Yy]$ ]]; then
		echo -e "  ${BLUE}Running:${NC} $remove_cmd"
		local success=false
		case "$method" in
		npm)
			# Same prefix/package as the displayed command (build_remove_cmd).
			if identity=$(npm_install_identity "$resolved"); then
				if npm uninstall -g --prefix "${identity%%"$tab"*}" "${identity#*"$tab"}" 2>&1; then success=true; fi
			elif npm uninstall -g "$binary_name" 2>&1; then
				success=true
			fi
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

	local unique_paths unique_resolved unique_methods unique_versions unique_shim_wrapped
	unique_paths=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==0{print}')
	unique_resolved=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==1{print}')
	unique_methods=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==2{print}')
	unique_versions=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==3{print}')
	unique_shim_wrapped=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==4{print}')

	local count=0
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		count=$((count + 1))
	done <<<"$unique_paths"

	[[ $count -le 1 ]] && return 0

	if is_managed_opencode_v2_v1_pair "$binary_name" "$count" \
		"$unique_paths" "$unique_resolved" "$unique_versions"; then
		return 0
	fi

	local kept_indices
	kept_indices=$(select_kept_indices "$binary_name" "$unique_methods" "$unique_shim_wrapped")

	# GH#40986: iterate on fd 3 so execute_removal's confirmation reads the
	# user's terminal, not the next line of this method list.
	local idx=0
	while IFS= read -r method <&3; do
		[[ -z "$method" ]] && continue
		idx=$((idx + 1))

		line_in_list "$idx" "$kept_indices" && continue

		local path resolved
		path=$(echo "$unique_paths" | sed -n "${idx}p")
		resolved=$(echo "$unique_resolved" | sed -n "${idx}p")
		execute_removal "$binary_name" "$method" "$path" "$resolved"
	done 3<<<"$unique_methods"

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

	local collected=""
	collected=$(collect_unique_installs "$binary_name" "$locations_raw")
	local unique_paths unique_resolved unique_methods unique_versions
	unique_paths=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==0{print}')
	unique_resolved=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==1{print}')
	unique_methods=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==2{print}')
	unique_versions=$(echo "$collected" | awk 'BEGIN{b=0} /^---$/{b++;next} b==3{print}')

	local count=0 loc=""
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		count=$((count + 1))
	done <<<"$unique_paths"

	local json_false="false"
	local managed_pair="$json_false"
	local has_conflicts="$json_false"
	if is_managed_opencode_v2_v1_pair "$binary_name" "$count" \
		"$unique_paths" "$unique_resolved" "$unique_versions"; then
		managed_pair="true"
	elif [[ $count -gt 1 ]]; then
		has_conflicts="true"
	fi

	local entries="" idx=0 resolved="" method="" version="" is_active="" role="" current_entry=""
	while IFS= read -r loc; do
		[[ -z "$loc" ]] && continue
		idx=$((idx + 1))
		resolved=$(echo "$unique_resolved" | sed -n "${idx}p")
		method=$(echo "$unique_methods" | sed -n "${idx}p")
		version=$(echo "$unique_versions" | sed -n "${idx}p")
		is_active="$json_false"
		[[ $idx -eq 1 ]] && is_active="true"
		role=""
		if [[ "$managed_pair" == "true" ]]; then
			if [[ $idx -eq 1 ]]; then
				role="managed-v2"
			else
				role="v1-fallback"
			fi
		fi
		[[ $idx -gt 1 ]] && entries="${entries},"
		if [[ -n "$role" ]]; then
			current_entry=$(jq -n \
				--arg path "$loc" --arg resolved "$resolved" \
				--arg method "$method" --arg version "$version" \
				--arg role "$role" --argjson active "$is_active" \
				'{path: $path, resolved: $resolved, method: $method, version: $version, role: $role, active: $active}')
		else
			current_entry=$(jq -n \
				--arg path "$loc" --arg resolved "$resolved" \
				--arg method "$method" --arg version "$version" \
				--argjson active "$is_active" \
				'{path: $path, resolved: $resolved, method: $method, version: $version, active: $active}')
		fi
		entries="${entries}
      ${current_entry}"
	done <<<"$unique_paths"

	echo "  \"$binary_name\": {
    \"installed\": true,
    \"conflict\": $has_conflicts,
    \"managed_pair\": $managed_pair,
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
