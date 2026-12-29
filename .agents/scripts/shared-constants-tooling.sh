#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2089,SC2090
# =============================================================================
# shared-constants-tooling.sh -- Tool version pins, OpenCode ownership, gh slurp guidance
# =============================================================================
# Extracted verbatim from shared-constants.sh (GH#20018); sourced by it.
# Part of aidevops framework: https://aidevops.sh

[[ -n "${_SHARED_CONSTANTS_TOOLING_LOADED:-}" ]] && return 0
_SHARED_CONSTANTS_TOOLING_LOADED=1

# =============================================================================
# Tool Version Pins
# =============================================================================
# Pin a tool to a specific version to prevent auto-upgrade to a broken release.
# Set to "latest" to resume tracking upstream. Grep for the variable name to
# find all consumers that need updating when unpinning.

# GH#28766: OpenCode 1.18.7 stalled Linux headless workers while bootstrapping
# location services with an isolated XDG_DATA_HOME. GH#28892 advanced the pin
# after 1.18.9 passed the isolated Linux-headless canary; GH#29964 promoted
# 1.18.16 after a credential-free same-revision baseline comparison; GH#30393
# promoted 1.18.18 after making that comparison self-contained; GH#30695
# promoted 1.18.23 after the isolated baseline and candidate probes passed;
# GH#30957 promoted 1.18.25, GH#31588 promoted 1.18.29, GH#31909 promoted
# 1.18.31, GH#32210 promoted 1.18.32, GH#32761 promoted 1.18.33, and GH#33788
# promoted 1.18.34, GH#34542 promoted 1.19.0, GH#35180 promoted 1.19.3,
# GH#36563 promoted 1.19.5, and GH#38815 promoted 1.19.6 after the same isolated comparison passed with
# required plugin tools and an empty native-tool diff; plugin packages unchanged.
# Keep the compatibility decision machine-readable;
# general installs track latest because the observed failure scope is Linux
# headless.
readonly OPENCODE_PINNED_VERSION="1.19.6"
readonly OPENCODE_PIN_REASON="GH#28766 Linux headless bootstrap stalled with isolated XDG_DATA_HOME"
readonly OPENCODE_PIN_PLATFORM="Linux"
readonly OPENCODE_PIN_RUNTIME_MODE="headless"
readonly OPENCODE_PIN_INTRODUCED_DATE="2026-07-30"
readonly OPENCODE_PIN_LAST_CANARY_DATE="2026-11-17"
readonly OPENCODE_PIN_LAST_CANARY_RESULT="pass:1.19.6"
readonly OPENCODE_PIN_REVIEW_DEADLINE="2026-11-24"
readonly OPENCODE_PLUGIN_TESTED_VERSION="1.19.6"
# Workers use the managed V2 binary, including an operator rollback. The
# last canary is a comparison baseline, not an installation ceiling.
readonly OPENCODE_V2_PINNED_VERSION="latest"
readonly OPENCODE_V2_PLUGIN_TESTED_VERSION="2.7.0"

_aidevops_opencode_profile_helper() {
	local sibling_dir="${BASH_SOURCE[0]%/*}"
	[[ "$sibling_dir" == "${BASH_SOURCE[0]}" ]] && sibling_dir="."
	if [[ -n "${AIDEVOPS_AGENTS_DIR:-}" && -f "${AIDEVOPS_AGENTS_DIR}/scripts/opencode-runtime-profile.py" ]]; then
		printf '%s\n' "${AIDEVOPS_AGENTS_DIR}/scripts/opencode-runtime-profile.py"
		return 0
	fi
	if [[ -f "${sibling_dir}/opencode-runtime-profile.py" ]]; then
		printf '%s\n' "${sibling_dir}/opencode-runtime-profile.py"
		return 0
	fi
	local deployed="${HOME}/.aidevops/agents/scripts/opencode-runtime-profile.py"
	if [[ -f "$deployed" ]]; then
		printf '%s\n' "$deployed"
		return 0
	fi
	return 1
}

aidevops_opencode_profile_id() {
	local requested="${AIDEVOPS_OPENCODE_PROFILE:-}"
	local helper=""
	helper=$(_aidevops_opencode_profile_helper 2>/dev/null || true)
	if [[ -z "$requested" ]] && [[ -n "$helper" ]] && command -v python3 >/dev/null 2>&1; then
		requested=$(python3 "$helper" default 2>/dev/null || true)
	fi
	case "$requested" in
		v2) printf 'v2\n' ;;
		*) printf 'v1\n' ;;
	esac
	return 0
}

aidevops_opencode_profile_value() {
	local field="$1"
	local profile="${2:-$(aidevops_opencode_profile_id)}"
	local helper=""
	helper=$(_aidevops_opencode_profile_helper 2>/dev/null || true)
	if [[ -n "$helper" ]] && command -v python3 >/dev/null 2>&1; then
		python3 "$helper" get "$profile" "$field" 2>/dev/null && return 0
	fi
	case "$profile:$field" in
		v2:package) printf '@opencode/cli\n' ;;
		v2:binary) printf 'opencode2\n' ;;
		v2:pluginEntry) printf 'v2.mjs\n' ;;
		v2:pluginConfigTarget) printf 'v2-plugin\n' ;;
		v2:headlessPin) printf '%s\n' "$OPENCODE_V2_PINNED_VERSION" ;;
		v2:testedVersion) printf '%s\n' "$OPENCODE_V2_PLUGIN_TESTED_VERSION" ;;
		v2:introducedDate) printf '2026-09-15\n' ;;
		v2:pinReason) printf 'Initial OpenCode V2 compatibility qualification\n' ;;
		v2:pinPlatform) printf 'Linux\n' ;;
		v2:pinRuntimeMode) printf 'headless\n' ;;
		v2:lastCanaryDate) printf '2026-12-29\n' ;;
		v2:lastCanaryResult) printf 'pass:%s\n' "$OPENCODE_V2_PLUGIN_TESTED_VERSION" ;;
		v2:reviewDeadline) printf '2027-01-05\n' ;;
		v1:package) printf 'opencode-ai\n' ;;
		v1:binary) printf 'opencode\n' ;;
		v1:pluginEntry) printf 'index.mjs\n' ;;
		v1:pluginConfigTarget) printf 'index.mjs\n' ;;
		v1:headlessPin | v1:testedVersion) printf '%s\n' "$OPENCODE_PINNED_VERSION" ;;
		v1:introducedDate) printf '%s\n' "$OPENCODE_PIN_INTRODUCED_DATE" ;;
		v1:pinReason) printf '%s\n' "$OPENCODE_PIN_REASON" ;;
		v1:pinPlatform) printf '%s\n' "$OPENCODE_PIN_PLATFORM" ;;
		v1:pinRuntimeMode) printf '%s\n' "$OPENCODE_PIN_RUNTIME_MODE" ;;
		v1:lastCanaryDate) printf '%s\n' "$OPENCODE_PIN_LAST_CANARY_DATE" ;;
		v1:lastCanaryResult) printf '%s\n' "$OPENCODE_PIN_LAST_CANARY_RESULT" ;;
		v1:reviewDeadline) printf '%s\n' "$OPENCODE_PIN_REVIEW_DEADLINE" ;;
		*) return 1 ;;
	esac
	return 0
}

aidevops_opencode_pin_applies() {
	local platform="${1:-$(uname -s 2>/dev/null || printf 'unknown')}"
	local runtime_mode="${2:-interactive}"
	[[ "$platform" == "$OPENCODE_PIN_PLATFORM" && "$runtime_mode" == "$OPENCODE_PIN_RUNTIME_MODE" ]]
}

# GH#43206: return 0 when OpenCode V1 retirement opt-in is enabled via
# AIDEVOPS_OPENCODE_V1=retired or ~/.config/aidevops/settings.json
# (`{"opencode": {"v1": "retired"}}`). Any explicit non-retired value in
# AIDEVOPS_OPENCODE_V1 disables the opt-in even if settings.json sets it.
aidevops_opencode_v1_is_retired() {
	if [[ -n "${AIDEVOPS_OPENCODE_V1+x}" && -n "${AIDEVOPS_OPENCODE_V1}" ]]; then
		case "${AIDEVOPS_OPENCODE_V1}" in
		retired | RETIRED) return 0 ;;
		*) return 1 ;;
		esac
	fi
	local settings_file="${AIDEVOPS_SETTINGS_FILE:-${HOME}/.config/aidevops/settings.json}"
	[[ -f "$settings_file" && ! -L "$settings_file" ]] || return 1
	local value=""
	if command -v jq >/dev/null 2>&1; then
		value=$(jq -r '.opencode.v1 // empty' "$settings_file" 2>/dev/null || true)
	elif command -v python3 >/dev/null 2>&1; then
		value=$(python3 -c 'import json, sys
try:
    d = json.load(open(sys.argv[1], encoding="utf-8"))
    v = d.get("opencode", {}).get("v1", "") if isinstance(d, dict) and isinstance(d.get("opencode"), dict) else ""
    if isinstance(v, str):
        print(v)
except Exception:
    pass' "$settings_file" 2>/dev/null || true)
	fi
	[[ "$value" == "retired" ]]
	return $?
}

# Build the package-manager-aware OpenCode repair command used by both routine
# tool updates and the fail-closed headless version guard. The optional
# AIDEVOPS_OPENCODE_BIN environment variable lets callers preserve an already
# resolved binary path that is not present on PATH.
#
# GH#34181: the aidevops daemon-safe shim (~/.local/bin/opencode) is a regular
# script, so readlink cannot see the real install owner behind it. The payload
# follows only recognised managed shims (terminal-title-owner marker) through
# their literal `exec "<absolute path>" "$@"` line, mirroring
# _setup_opencode_target_is_safe: never executed or sourced, depth-bounded, and
# a cyclic/unresolvable chain keeps the original path. The payload stays on one
# line for the tool-spec reader.
#
# GH#34252: the ownership decision is a separate payload prefix that sets
# r_owner=brew|bun|npm|none, so tool-version-check.sh can classify the release
# channel with the exact probe that later selects the upgrade route.
aidevops_opencode_owner_payload() {
	local profile="${1:-$(aidevops_opencode_profile_id)}"
	local binary
	binary=$(aidevops_opencode_profile_value binary "$profile") || return 1

	# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
	printf '%s' \
		'r="${AIDEVOPS_OPENCODE_BIN:-}"; [[ -n "$r" ]] || r=$(command -v '"${binary}"' 2>/dev/null || printf ""); ' \
		'r_orig="$r"; r_depth=0; r_seen=(); r_pat=' "'" '^exec[[:space:]]+"([^"\\]*)"[[:space:]]+"\$@"$' "'" '; ' \
		'while [[ -n "$r" && -f "$r" && "$r_depth" -lt 16 ]] && grep -Eq "# (aidevops:terminal-title-owner|aidevops-opencode-v1-retired-shim)" "$r" 2>/dev/null; do ' \
		'r_cycle=0; for r_prev in ${r_seen[@]+"${r_seen[@]}"}; do [[ "$r" -ef "$r_prev" ]] && r_cycle=1; done; ' \
		'if [[ "$r_cycle" -eq 1 ]]; then r="$r_orig"; break; fi; r_seen+=("$r"); ' \
		'r_next=""; while IFS= read -r r_line || [[ -n "$r_line" ]]; do [[ "$r_line" =~ $r_pat ]] && r_next="${BASH_REMATCH[1]}"; done <"$r"; ' \
		'if [[ "$r_next" == /* && -f "$r_next" && -x "$r_next" && ! "$r_next" -ef "$r" ]]; then r="$r_next"; r_depth=$((r_depth + 1)); else r="$r_orig"; break; fi; ' \
		'done; ' \
		'if [[ "$r_depth" -ge 16 ]] && grep -Eq "# (aidevops:terminal-title-owner|aidevops-opencode-v1-retired-shim)" "$r" 2>/dev/null; then r="$r_orig"; fi; ' \
		'r_owner=none; if [[ -n "$r" ]]; then ' \
		'r_owner=npm; if [[ "$r" == *bun* ]]; then r_owner=bun; fi; ' \
		'if [[ '"${profile}"' == v1 ]] && command -v brew >/dev/null 2>&1; then ' \
		'r_dir=$(cd "$(dirname "$r")" 2>/dev/null && pwd -P || printf ""); ' \
		'r_link=$(readlink "$r" 2>/dev/null || printf ""); r_real="$r"; ' \
		'if [[ -n "$r_link" ]]; then case "$r_link" in /*) r_real="$r_link" ;; *) r_real="$r_dir/$r_link" ;; esac; fi; ' \
		'r_real_dir=$(cd "$(dirname "$r_real")" 2>/dev/null && pwd -P || printf ""); ' \
		'brew_formula_real=""; ' \
		'if brew list --versions opencode >/dev/null 2>&1; then ' \
		'brew_formula=$(brew --prefix opencode 2>/dev/null || printf ""); ' \
		'[[ -d "$brew_formula" ]] && brew_formula_real=$(cd "$brew_formula" && pwd -P || printf ""); ' \
		'fi; ' \
		'if [[ -n "$brew_formula_real" ]] && { [[ "$r_dir" == "$brew_formula_real"/* ]] || [[ "$r_real_dir" == "$brew_formula_real"/* ]]; }; then ' \
		'r_owner=brew; ' \
		'fi; fi; fi; '
	return 0
}

# Print the package manager that owns the resolved OpenCode binary:
# brew, bun, npm, or none (binary not found).
aidevops_opencode_install_owner() {
	local profile="${1:-$(aidevops_opencode_profile_id)}"
	local payload
	payload=$(aidevops_opencode_owner_payload "$profile") || return 1
	# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
	bash -c "${payload}"'printf "%s\n" "$r_owner"'
	return $?
}

# GH#40986: print the install a managed OpenCode shim execs, using the same
# never-executed, depth-bounded GH#34181 resolution as the owner probe. Prints
# the original path when it is not a managed shim or the chain is unresolvable.
aidevops_managed_shim_target() {
	local shim_path="$1"
	local payload
	payload=$(aidevops_opencode_owner_payload) || return 1
	# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
	AIDEVOPS_OPENCODE_BIN="$shim_path" bash -c "${payload}"'printf "%s\n" "$r"'
	return $?
}

# GH#35942: print the owner of the resolved Claude Code CLI so routine tool
# maintenance checks and upgrades through one channel (GH#34252 pattern):
# brew-cask:<cask>, native (self-updating installer), npm, or none.
aidevops_claude_code_install_owner() {
	local path link dir home_real depth=0
	path=$(command -v claude 2>/dev/null || true)
	if [[ "$path" != /* ]]; then
		printf 'none\n'
		return 0
	fi
	while [[ -L "$path" && "$depth" -lt 16 ]]; do
		link=$(readlink "$path" 2>/dev/null) || break
		case "$link" in /*) path="$link" ;; *) path="$(dirname "$path")/$link" ;; esac
		depth=$((depth + 1))
	done
	dir=$(cd "$(dirname "$path")" 2>/dev/null && pwd -P) || dir=$(dirname "$path")
	path="${dir}/$(basename "$path")"
	home_real=$(cd "$HOME" 2>/dev/null && pwd -P) || home_real="$HOME"
	case "$path" in
	*/Caskroom/claude-code*/*)
		link="${path#*/Caskroom/}"
		printf 'brew-cask:%s\n' "${link%%/*}"
		;;
	"$home_real"/.local/share/claude/* | "$home_real"/.claude/local/*) printf 'native\n' ;;
	*) printf 'npm\n' ;;
	esac
	return 0
}

# GH#39271: Homebrew-core ships OpenCode 2; the aidevops v1 profile never
# follows it automatically. One migration line, shared by every reporter.
AIDEVOPS_OPENCODE_BREW_MIGRATION_CMD="command -v npm >/dev/null && brew uninstall opencode && npm install -g opencode-ai@latest"
AIDEVOPS_OPENCODE_BREW_HOLD_MESSAGE="Held: Homebrew now ships OpenCode 2 (preview in aidevops). To stay on stable OpenCode 1, run: ${AIDEVOPS_OPENCODE_BREW_MIGRATION_CMD}"

# Print the major version (digits) of a profile's tested OpenCode version.
aidevops_opencode_profile_major() {
	local profile="${1:-$(aidevops_opencode_profile_id)}"
	local tested="" semver=""
	tested=$(aidevops_opencode_profile_value testedVersion "$profile" 2>/dev/null) || tested=""
	semver=$(aidevops_parse_semver "$tested" 2>/dev/null) || semver=""
	if [[ -n "$semver" ]]; then
		printf '%s\n' "${semver%%.*}"
	elif [[ "$profile" == v2 ]]; then
		printf '2\n'
	else
		printf '1\n'
	fi
	return 0
}

# Print the self-contained repair payload: brew upgrade for a verified
# Homebrew-owned binary, otherwise bun/npm install of the requested version.
aidevops_opencode_upgrade_command() {
	local pkg_version="$1"
	local profile="${2:-$(aidevops_opencode_profile_id)}"
	local package owner_payload profile_major
	package=$(aidevops_opencode_profile_value package "$profile") || return 1
	owner_payload=$(aidevops_opencode_owner_payload "$profile") || return 1
	profile_major=$(aidevops_opencode_profile_major "$profile") || profile_major=""

	# GH#39271: a Homebrew upgrade must never cross the profile's major version.
	# Unknown formula versions (brew info failed) fall through to today's path.
	# shellcheck disable=SC2016  # Single quotes intentional: bash -c payload
	printf '%s' "$owner_payload" \
		'case "$r_owner" in ' \
		'brew) f_name=$(brew list --formula --full-name 2>/dev/null | grep -E "(^|/)opencode$" | sed -n 1p); [[ -n "$f_name" ]] || f_name=opencode; ' \
		'f_stable=$(brew info --json=v2 "$f_name" 2>/dev/null | jq -r ".formulae[0].versions.stable // empty" 2>/dev/null); f_major="${f_stable%%.*}"; ' \
		'if [[ -n "'"${profile_major}"'" && "$f_major" =~ ^[0-9]+$ && "$f_major" != "'"${profile_major}"'" ]]; then ' \
		'printf "%s\\n" "'"${AIDEVOPS_OPENCODE_BREW_HOLD_MESSAGE}"'" >&2; exit 1; fi; ' \
		'HOMEBREW_NO_AUTO_UPDATE=1 brew upgrade opencode || HOMEBREW_NO_AUTO_UPDATE=1 brew reinstall opencode; exit $? ;; ' \
		'bun) bun install -g '"${package}"'@'"${pkg_version}"' ;; ' \
		'npm) npm install -g '"${package}"'@'"${pkg_version}"' ;; ' \
		'*) printf "OpenCode binary not found for repair\\n" >&2; exit 1 ;; ' \
		'esac'
	return 0
}

# Minimum GitHub CLI version required for `gh api --paginate --slurp`.
# Older distro packages can parse `gh` as installed while dispatch paths fail
# closed with `unknown flag: --slurp`.
readonly AIDEVOPS_GH_MIN_SLURP_VERSION="2.51.0"

aidevops_parse_semver() {
	local input="$1"
	local parsed=""
	parsed=$(printf '%s\n' "$input" | grep -Eo '[0-9]+\.[0-9]+(\.[0-9]+)?' | sed -n '1p' || true)
	if [[ -z "$parsed" ]]; then
		return 1
	fi
	if [[ "$parsed" =~ ^[0-9]+\.[0-9]+$ ]]; then
		parsed="${parsed}.0"
	fi
	printf '%s\n' "$parsed"
	return 0
}

aidevops_version_at_least() {
	local current="$1"
	local minimum="$2"
	local current_major current_minor current_patch
	local minimum_major minimum_minor minimum_patch
	IFS='.' read -r current_major current_minor current_patch <<<"$current"
	IFS='.' read -r minimum_major minimum_minor minimum_patch <<<"$minimum"
	current_major="${current_major:-0}"
	current_minor="${current_minor:-0}"
	current_patch="${current_patch:-0}"
	minimum_major="${minimum_major:-0}"
	minimum_minor="${minimum_minor:-0}"
	minimum_patch="${minimum_patch:-0}"
	[[ "$current_major$current_minor$current_patch$minimum_major$minimum_minor$minimum_patch" =~ ^[0-9]+$ ]] || return 1
	if ((current_major > minimum_major)); then
		return 0
	fi
	if ((current_major < minimum_major)); then
		return 1
	fi
	if ((current_minor > minimum_minor)); then
		return 0
	fi
	if ((current_minor < minimum_minor)); then
		return 1
	fi
	if ((current_patch >= minimum_patch)); then
		return 0
	fi
	return 1
}

# GH#34415: the aidevops gh PATH shim satisfies `command -v gh` even when the
# native GitHub CLI is absent; the shim then exits 127 for every command. A
# successful `gh --version` proves a native binary is reachable through it.
aidevops_gh_native_available() {
	command -v gh >/dev/null 2>&1 || return 1
	gh --version >/dev/null 2>&1 || return 1
	return 0
}

aidevops_gh_installed_version() {
	local output=""
	if ! aidevops_gh_native_available; then
		return 1
	fi
	output=$(gh --version 2>/dev/null || true)
	aidevops_parse_semver "$output"
	return $?
}

aidevops_gh_slurp_supported() {
	local installed=""
	installed=$(aidevops_gh_installed_version) || return 1
	aidevops_version_at_least "$installed" "$AIDEVOPS_GH_MIN_SLURP_VERSION"
	return $?
}

aidevops_gh_slurp_status_message() {
	local installed=""
	if ! aidevops_gh_native_available; then
		printf 'GitHub CLI (gh) is not installed; gh api --paginate --slurp requires gh >= %s. %s' \
			"$AIDEVOPS_GH_MIN_SLURP_VERSION" "$(aidevops_gh_slurp_remediation_guidance)"
		return 0
	fi
	installed=$(aidevops_gh_installed_version) || installed='unknown'
	if [[ "$installed" == "unknown" ]]; then
		printf 'GitHub CLI (gh) version could not be parsed; gh api --paginate --slurp requires gh >= %s; gh --version output is malformed or empty. %s' \
			"$AIDEVOPS_GH_MIN_SLURP_VERSION" "$(aidevops_gh_slurp_remediation_guidance "$installed")"
		return 0
	fi
	if aidevops_version_at_least "$installed" "$AIDEVOPS_GH_MIN_SLURP_VERSION"; then
		printf 'GitHub CLI (gh) detected version %s supports gh api --paginate --slurp (minimum required %s)' \
			"$installed" "$AIDEVOPS_GH_MIN_SLURP_VERSION"
		return 0
	fi
	printf 'GitHub CLI (gh) detected version %s is too old; gh api --paginate --slurp requires gh >= %s. %s' \
		"$installed" "$AIDEVOPS_GH_MIN_SLURP_VERSION" "$(aidevops_gh_slurp_remediation_guidance "$installed")"
	return 0
}

aidevops_gh_slurp_remediation_guidance() {
	local installed="${1:-}"
	if [[ "$installed" == "unknown" ]]; then
		printf 'On Ubuntu/Debian, fix or upgrade the existing gh installation from the official GitHub CLI package repository rather than the Ubuntu universe package, then rerun aidevops status.'
	elif [[ -n "$installed" ]]; then
		printf 'On Ubuntu/Debian, avoid apt-pinned Ubuntu universe gh packages such as %s; install or upgrade from the official GitHub CLI package repository, then rerun aidevops status.' \
			"$installed"
	else
		printf 'On Ubuntu/Debian, use the official GitHub CLI package repository rather than the Ubuntu universe package, then rerun aidevops status.'
	fi
	return 0
}

aidevops_gh_slurp_remediation_hint() {
	local os_name=""
	os_name=$(uname -s 2>/dev/null || printf 'unknown')
	case "$os_name" in
	Linux)
		printf 'Run aidevops setup to upgrade gh, or install GitHub CLI from the official package source for your distribution.'
		;;
	Darwin)
		printf 'Run brew update && brew upgrade gh, then rerun aidevops status.'
		;;
	*)
		printf 'Upgrade gh to >= %s, then rerun aidevops status.' "$AIDEVOPS_GH_MIN_SLURP_VERSION"
		;;
	esac
	return 0
}

aidevops_gh_slurp_warning_line() {
	local status_message=""
	status_message=$(aidevops_gh_slurp_status_message)
	printf '[WARN] GitHub CLI prerequisite: %s' "$status_message"
	return 0
}
