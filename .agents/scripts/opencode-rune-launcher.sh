#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Launch OpenCode (Rune) attached to the isolated aidevops opencode2 service.
# Rune runs in explicit-server client mode (OPENCODE_SERVER_URL +
# OPENCODE_SERVER_PASSWORD), so it never spawns, version-replaces or stops the
# opencode2 daemon and never touches V1 ~/.local/share/opencode/.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1

# shellcheck disable=SC1091
if [[ -f "${SCRIPT_DIR}/shared-constants.sh" ]]; then
	source "${SCRIPT_DIR}/shared-constants.sh"
fi

[[ -z "${GREEN+x}" ]] && GREEN=$'\033[0;32m'
[[ -z "${YELLOW+x}" ]] && YELLOW=$'\033[1;33m'
[[ -z "${RED+x}" ]] && RED=$'\033[0;31m'
[[ -z "${NC+x}" ]] && NC=$'\033[0m'

print_info() { local msg="$*"; printf '%b[INFO]%b %s\n' "${YELLOW}" "${NC}" "${msg}"; return 0; }
print_success() { local msg="$*"; printf '%b[OK]%b %s\n' "${GREEN}" "${NC}" "${msg}"; return 0; }
print_error() { local msg="$*"; printf '%b[ERROR]%b %s\n' "${RED}" "${NC}" "${msg}" >&2; return 0; }

# GH#34125 / GH#42625: AIDEVOPS_RUNTIME_POLICY binding vocabulary (vault_runtime_policy_bound).
# shellcheck source=vault-data-policy-helper.sh
if [[ -f "${SCRIPT_DIR}/vault-data-policy-helper.sh" ]]; then
	source "${SCRIPT_DIR}/vault-data-policy-helper.sh"
fi

RUNE_APP_NAME="OpenCode Rune AIDevOps"
RUNE_BUNDLE_ID="sh.aidevops.opencode.rune"
RUNE_EXEC_NAME="opencode-rune-aidevops"

# Endpoint globals populated by read_v2_service_endpoint (password never printed).
RUNE_URL=""
RUNE_PASSWORD=""
RUNE_PID=""
RUNE_VERSION=""

rune_usage() {
	cat <<'EOF'
Usage: aidevops opencode-rune [launch] [options] [-- rune args...]
       aidevops opencode-rune status
       aidevops opencode-rune install-shortcut [--app-dir PATH] [--name NAME] [--dry-run]

Launch OpenCode (Rune) attached to the isolated opencode2 background service.
Reads the live loopback url/password from <v2_root>/state/opencode/service.json
and passes them to Rune via OPENCODE_SERVER_URL / OPENCODE_SERVER_PASSWORD.

Launch options:
  --dir PATH             Working directory (default: current dir)
  --source-binary PATH   Explicit Rune executable
  --native-service-file  Desktop 2: read local credentials natively, not via env
  --no-start             Fail instead of starting opencode2 when not running
  --from-app             Launched from a .app shortcut (default dir: $HOME)
  --dry-run              Print the redacted launch command without executing
  --help, -h             Show this help

Environment:
  AIDEVOPS_OPENCODE_RUNE_BINARY / OPENCODE_RUNE_BINARY  Rune executable
  AIDEVOPS_OPENCODE_V2_ROOT, AIDEVOPS_OPENCODE_V2_STATE_HOME  V2 locations
  AIDEVOPS_OPENCODE_RUNE_START_TIMEOUT  Seconds to wait for service.json (15)
EOF
	return 0
}

rune_is_macos() {
	local os="${AIDEVOPS_OPENCODE_RUNE_UNAME:-$(uname -s)}"
	[[ "$os" == "Darwin" ]]
	return $?
}

v2_service_json_path() {
	local v2_root="${AIDEVOPS_OPENCODE_V2_ROOT:-${HOME}/.aidevops/runtimes/opencode-v2}"
	local state_home="${AIDEVOPS_OPENCODE_V2_STATE_HOME:-${v2_root}/state}"
	printf '%s\n' "${state_home}/opencode/service.json"
	return 0
}

resolve_v2_bin() {
	local candidate=""
	if [[ -n "${OPENCODE_V2_BIN:-}" && -x "${OPENCODE_V2_BIN}" ]]; then
		printf '%s\n' "${OPENCODE_V2_BIN}"
		return 0
	fi
	if [[ -x "${HOME}/.local/bin/opencode2" ]]; then
		printf '%s\n' "${HOME}/.local/bin/opencode2"
		return 0
	fi
	candidate=$(command -v opencode2 2>/dev/null || true)
	if [[ -n "$candidate" ]]; then
		printf '%s\n' "$candidate"
		return 0
	fi
	return 1
}

_rune_first_executable() {
	local path=""
	for path in "$@"; do
		if [[ -f "$path" && -x "$path" ]]; then
			printf '%s\n' "$path"
			return 0
		fi
	done
	return 1
}

_rune_macos_bundle_binary() {
	local bundle="$1"
	local macos_dir="${bundle}/Contents/MacOS"
	local plist="${bundle}/Contents/Info.plist"
	local exe_name="" candidate=""
	[[ -d "$macos_dir" ]] || return 1
	if [[ -f "$plist" ]] && command -v plutil >/dev/null 2>&1; then
		exe_name=$(plutil -extract CFBundleExecutable raw -o - "$plist" 2>/dev/null || true)
		if [[ -n "$exe_name" && -x "${macos_dir}/${exe_name}" ]]; then
			printf '%s\n' "${macos_dir}/${exe_name}"
			return 0
		fi
	fi
	for candidate in "${macos_dir}"/*; do
		if [[ -f "$candidate" && -x "$candidate" ]]; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	return 1
}

detect_rune_binary() {
	local explicit="${1:-}"
	local env_bin="${AIDEVOPS_OPENCODE_RUNE_BINARY:-${OPENCODE_RUNE_BINARY:-}}"
	local found=""
	if [[ -n "$explicit" ]]; then
		[[ -f "$explicit" && -x "$explicit" ]] || return 1
		printf '%s\n' "$explicit"
		return 0
	fi
	if [[ -n "$env_bin" ]]; then
		[[ -f "$env_bin" && -x "$env_bin" ]] || return 1
		printf '%s\n' "$env_bin"
		return 0
	fi
	if rune_is_macos; then
		local base=""
		for base in "/Applications" "${HOME}/Applications"; do
			if found=$(_rune_macos_bundle_binary "${base}/OpenCode (Rune).app"); then
				printf '%s\n' "$found"
				return 0
			fi
		done
		return 1
	fi
	found=$(command -v opencode-rune 2>/dev/null || true)
	if [[ -n "$found" ]]; then
		printf '%s\n' "$found"
		return 0
	fi
	_rune_first_executable \
		/usr/bin/opencode-rune \
		/opt/opencode-rune/opencode-rune \
		"${HOME}/.local/bin/opencode-rune" \
		"${HOME}/.local/bin/OpenCode-Rune.AppImage" \
		"${HOME}/Applications/OpenCode-Rune.AppImage"
	return $?
}

# Extract one string/number field from service.json without printing others.
_service_json_field() {
	local file="$1"
	local key="$2"
	if command -v jq >/dev/null 2>&1; then
		jq -r --arg k "$key" '.[$k] // empty | tostring' "$file" 2>/dev/null
		return $?
	fi
	python3 - "$file" "$key" <<'PY' 2>/dev/null
import json, sys
try:
    value = json.load(open(sys.argv[1])).get(sys.argv[2])
except Exception:
    sys.exit(1)
if value is not None:
    print(value)
PY
	return $?
}

# #aidevops:trust-boundary — normalize wildcard bind addresses (0.0.0.0 / [::])
# to explicit loopback endpoints so OPENCODE_SERVER_PASSWORD never leaves loopback.
rune_normalize_loopback_url() {
	local url="$1"
	if [[ "$url" =~ ^http://0\.0\.0\.0:([0-9]+)(/.*)?$ ]]; then
		printf 'http://127.0.0.1:%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
		return 0
	fi
	if [[ "$url" =~ ^http://\[::\]:([0-9]+)(/.*)?$ ]]; then
		printf 'http://[::1]:%s%s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
		return 0
	fi
	printf '%s\n' "$url"
	return 0
}

# #aidevops:trust-boundary — the password is only ever handed to loopback URLs.
rune_url_is_loopback() {
	local url="$1"
	[[ "$url" =~ ^http://(127\.0\.0\.1|localhost|\[::1\]):[0-9]+(/.*)?$ ]]
	return $?
}

# Returns 0 live+valid, 1 absent/stale, 2 present but unsafe (non-loopback).
read_v2_service_endpoint() {
	local file="$1"
	local url="" password="" pid="" version=""
	RUNE_URL="" RUNE_PASSWORD="" RUNE_PID="" RUNE_VERSION=""
	# #aidevops:trust-boundary: refuse symlinked service.json files.
	[[ -f "$file" && ! -L "$file" ]] || return 1
	url=$(_service_json_field "$file" url || true)
	password=$(_service_json_field "$file" password || true)
	pid=$(_service_json_field "$file" pid || true)
	version=$(_service_json_field "$file" version || true)
	[[ -n "$url" && -n "$password" ]] || return 1
	url=$(rune_normalize_loopback_url "$url")
	if ! rune_url_is_loopback "$url"; then
		return 2
	fi
	[[ "$pid" =~ ^[0-9]+$ ]] || return 1
	if [[ "${AIDEVOPS_OPENCODE_RUNE_SKIP_PID_CHECK:-0}" != "1" ]]; then
		kill -0 "$pid" 2>/dev/null || return 1
	fi
	RUNE_URL="$url" RUNE_PASSWORD="$password" RUNE_PID="$pid" RUNE_VERSION="$version"
	return 0
}

ensure_v2_service_ready() {
	local no_start="$1"
	local dry_run="$2"
	local file="" rc=0 v2_bin="" timeout="" waited=0
	file=$(v2_service_json_path)
	read_v2_service_endpoint "$file" && return 0 || rc=$?
	if ((rc == 2)); then
		print_error "Refusing non-loopback url in ${file}; the service password is only sent to loopback servers (run 'opencode2 service unset hostname && opencode2 service start' to restore loopback)"
		return 1
	fi
	if [[ "$dry_run" == "1" ]]; then
		return 3
	fi
	if [[ "$no_start" == "1" ]]; then
		print_error "opencode2 service is not running (--no-start). Run: opencode2 service start"
		return 1
	fi
	v2_bin=$(resolve_v2_bin) || {
		print_error "opencode2 not found. Install the V2 runtime with: aidevops update"
		return 1
	}
	print_info "Starting opencode2 background service"
	if ! "$v2_bin" service start >/dev/null 2>&1; then
		print_error "opencode2 service start failed. Try: opencode2 service status; opencode2 service restart"
		return 1
	fi
	timeout="${AIDEVOPS_OPENCODE_RUNE_START_TIMEOUT:-15}"
	[[ "$timeout" =~ ^[0-9]+$ ]] || timeout=15
	local max_polls=$((timeout * 2))
	while ((waited <= max_polls)); do
		rc=0
		read_v2_service_endpoint "$file" && return 0 || rc=$?
		if ((rc == 2)); then
			print_error "Refusing non-loopback url in ${file}"
			return 1
		fi
		sleep 0.5
		waited=$((waited + 1))
	done
	print_error "Timed out after ${timeout}s waiting for ${file}. Try: opencode2 service status; opencode2 service restart"
	return 1
}

# #aidevops:trust-boundary — refuse endpoint-selecting passthrough args so
# OPENCODE_SERVER_PASSWORD is never sent to an unvalidated or remote server.
_rune_validate_passthrough_args() {
	local arg=""
	for arg in "$@"; do
		case "$arg" in
		--server | --server=* | --url | --url=* | --server-url | --server-url=* | --host | --host=* | --port | --port=*)
			print_error "Refusing passthrough option '${arg}': opencode-rune binds the loopback endpoint from service.json"
			return 1
			;;
		esac
	done
	return 0
}

_rune_abspath() {
	local path="$1"
	local dir="" base=""
	if [[ "$path" == /* ]]; then
		printf '%s\n' "$path"
		return 0
	fi
	dir=$(cd "$(dirname "$path")" && pwd) || return 1
	base=$(basename "$path")
	printf '%s/%s\n' "$dir" "$base"
	return 0
}

cmd_rune_launch() {
	local launch_dir="" source_binary="" no_start=0 from_app=0 dry_run=0 native_file=0
	local -a rune_args=()
	local val=""
	while (($# > 0)); do
		local opt="$1"
		val="${2:-}"
		case "$opt" in
		--dir)
			[[ $# -ge 2 ]] || { print_error "--dir requires a path"; return 1; }
			launch_dir="$val"
			shift 2
			;;
		--source-binary)
			[[ $# -ge 2 ]] || { print_error "--source-binary requires a path"; return 1; }
			source_binary="$val"
			shift 2
			;;
		--no-start) no_start=1; shift ;;
		--native-service-file) native_file=1; shift ;;
		--from-app) from_app=1; shift ;;
		--dry-run) dry_run=1; shift ;;
		--help | -h) rune_usage; return 0 ;;
		--) shift; rune_args=("$@"); break ;;
		*) print_error "Unknown launch option: ${opt}"; return 1 ;;
		esac
	done
	# #aidevops:trust-boundary — Rune attaches to the shared opencode2 daemon,
	# which does not carry a launch's local-only binding (GH#34125 / GH#42625).
	if declare -F vault_runtime_policy_bound >/dev/null 2>&1 && vault_runtime_policy_bound; then
		print_error "VAULT_POLICY_DENIED: AIDEVOPS_RUNTIME_POLICY binds this launch to local AI, but 'opencode-rune' would run in a process without that binding. Launch a direct session instead: AIDEVOPS_RUNTIME_POLICY=local-only aidevops opencode --direct"
		return 64
	fi
	if ((${#rune_args[@]} > 0)); then
		_rune_validate_passthrough_args "${rune_args[@]}" || return 1
	fi
	if [[ -z "$launch_dir" ]]; then
		if ((from_app == 1)); then launch_dir="$HOME"; else launch_dir="$PWD"; fi
	fi
	local rune_binary=""
	rune_binary=$(detect_rune_binary "$source_binary") || {
		print_error "OpenCode (Rune) not found. Install it from the anomalyco/opencode-rune releases, or set AIDEVOPS_OPENCODE_RUNE_BINARY / --source-binary"
		return 1
	}
	rune_binary=$(_rune_abspath "$rune_binary") || {
		print_error "Failed to resolve absolute path for Rune binary: ${rune_binary}"
		return 1
	}
	local rc=0
	ensure_v2_service_ready "$no_start" "$dry_run" || rc=$?
	if ((rc != 0 && rc != 3)); then
		return 1
	fi
	if ((native_file)); then
		# Desktop's Server::new only looks up the password for a matching
		# loopback port. Explicit URL prevents the bundled service taking over.
		local registration=""
		registration=$(v2_service_json_path)
		unset OPENCODE_SERVER_PASSWORD OPENCODE_SERVER_USERNAME OPENCODE_DESKTOP_SERVER_CHANNEL RUNE_PASSWORD
		export XDG_STATE_HOME="${registration%/opencode/service.json}"
		export OPENCODE_SERVER_URL="$RUNE_URL" AIDEVOPS_OPENCODE_PROFILE=v2
		if ((dry_run)); then
			printf 'Desktop 2: native local sign-in; XDG_STATE_HOME=%q OPENCODE_SERVER_URL=%q %q\n' \
				"$XDG_STATE_HOME" "${RUNE_URL:-pending}" "$rune_binary"
			return 0
		fi
		cd "$launch_dir" || return 1
		exec "$rune_binary" ${rune_args[@]+"${rune_args[@]}"}
		return 1
	fi
	if ((dry_run == 1)); then
		local shown_url="${RUNE_URL:-<pending: opencode2 service not running>}"
		printf 'cd %q && OPENCODE_SERVER_URL=%s OPENCODE_SERVER_PASSWORD=<redacted> OPENCODE_DISABLE_AUTOUPDATE=%s AIDEVOPS_OPENCODE_PROFILE=v2 %q' \
			"$launch_dir" "$shown_url" "${OPENCODE_DISABLE_AUTOUPDATE:-1}" "$rune_binary"
		if ((${#rune_args[@]} > 0)); then printf ' %q' "${rune_args[@]}"; fi
		printf '\n'
		return 0
	fi
	[[ -d "$launch_dir" ]] || { print_error "Directory not found: ${launch_dir}"; return 1; }
	cd "$launch_dir" || return 1
	export OPENCODE_SERVER_URL="$RUNE_URL"
	export OPENCODE_SERVER_PASSWORD="$RUNE_PASSWORD"
	export OPENCODE_DISABLE_AUTOUPDATE="${OPENCODE_DISABLE_AUTOUPDATE:-1}"
	export AIDEVOPS_OPENCODE_PROFILE=v2
	if ((${#rune_args[@]} > 0)); then
		exec "$rune_binary" "${rune_args[@]}"
	fi
	exec "$rune_binary"
}

rune_shortcut_path() {
	local app_name="$1"
	local app_dir="$2"
	printf '%s\n' "${app_dir}/${app_name}.app"
	return 0
}

cmd_rune_status() {
	local app_dir="${AIDEVOPS_OPENCODE_RUNE_APP_DIR:-${HOME}/Applications}"
	local rune_binary="" v2_bin="" file="" rc=0
	rune_binary=$(detect_rune_binary "") || rune_binary="not found"
	v2_bin=$(resolve_v2_bin) || v2_bin="not found"
	file=$(v2_service_json_path)
	printf 'rune_binary: %s\n' "$rune_binary"
	printf 'opencode2: %s\n' "$v2_bin"
	printf 'service_json: %s\n' "$file"
	read_v2_service_endpoint "$file" || rc=$?
	case "$rc" in
	0) printf 'service: live url=%s pid=%s version=%s\n' "$RUNE_URL" "$RUNE_PID" "${RUNE_VERSION:-unknown}" ;;
	2) printf 'service: unsafe (non-loopback url refused; run '\''opencode2 service unset hostname && opencode2 service start'\'' to restore loopback)\n' ;;
	*) printf 'service: not running (start with: aidevops opencode-rune)\n' ;;
	esac
	if rune_is_macos; then
		local app_path
		app_path=$(rune_shortcut_path "$RUNE_APP_NAME" "$app_dir")
		if [[ -d "$app_path" ]]; then
			printf 'shortcut: installed %s\n' "$app_path"
		else
			printf 'shortcut: not installed (aidevops opencode-rune install-shortcut)\n'
		fi
	fi
	return 0
}

rune_xml_escape() {
	local value="$1"
	(
		# Disable Bash 5.2+ patsub_replacement locally so '&' in replacements stays literal.
		shopt -u patsub_replacement 2>/dev/null || true
		value="${value//&/&amp;}"
		value="${value//</&lt;}"
		value="${value//>/&gt;}"
		printf '%s' "$value"
	)
	return 0
}

rune_plist_content() {
	local app_name="$1"
	cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleName</key>
  <string>$(rune_xml_escape "$app_name")</string>
  <key>CFBundleDisplayName</key>
  <string>$(rune_xml_escape "$app_name")</string>
  <key>CFBundleIdentifier</key>
  <string>${RUNE_BUNDLE_ID}</string>
  <key>CFBundleVersion</key>
  <string>1</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleExecutable</key>
  <string>${RUNE_EXEC_NAME}</string>
  <key>LSMinimumSystemVersion</key>
  <string>10.13</string>
</dict>
</plist>
EOF
	return 0
}

rune_wrapper_content() {
	local helper="$1"
	local quoted_helper=""
	printf -v quoted_helper '%q' "$helper"
	cat <<EOF
#!/usr/bin/env bash
helper=${quoted_helper}
if [[ ! -x "\${helper}" ]]; then
  osascript -e 'display alert "OpenCode Rune AIDevOps launcher is not installed" message "Run aidevops update, then open this app again."' >/dev/null 2>&1 || true
  exit 1
fi
exec "\${helper}" launch --from-app "\$@"
EOF
	return 0
}

_rune_write_if_changed() {
	local path="$1"
	local content="$2"
	if [[ -f "$path" ]] && [[ "$(cat "$path")" == "$content" ]]; then
		return 0
	fi
	printf '%s\n' "$content" >"$path"
	return $?
}

cmd_rune_install_shortcut() {
	local app_name="$RUNE_APP_NAME"
	local app_dir="${AIDEVOPS_OPENCODE_RUNE_APP_DIR:-${HOME}/Applications}"
	local dry_run=0
	local val=""
	while (($# > 0)); do
		local opt="$1"
		val="${2:-}"
		case "$opt" in
		--name) [[ $# -ge 2 ]] || { print_error "--name requires a value"; return 1; }; app_name="$val"; shift 2 ;;
		--app-dir) [[ $# -ge 2 ]] || { print_error "--app-dir requires a path"; return 1; }; app_dir="$val"; shift 2 ;;
		--dry-run) dry_run=1; shift ;;
		--help | -h) rune_usage; return 0 ;;
		*) print_error "Unknown install-shortcut option: ${opt}"; return 1 ;;
		esac
	done
	if ! rune_is_macos; then
		print_info "OpenCode Rune app shortcut install is macOS-only"
		return 0
	fi
	local app_path="" macos_dir="" helper="${SCRIPT_DIR}/opencode-rune-launcher.sh"
	app_path=$(rune_shortcut_path "$app_name" "$app_dir")
	macos_dir="${app_path}/Contents/MacOS"
	if ((dry_run == 1)); then
		printf '%s\n' "$app_path"
		return 0
	fi
	mkdir -p "$macos_dir" || return 1
	_rune_write_if_changed "${app_path}/Contents/Info.plist" "$(rune_plist_content "$app_name")" || return 1
	_rune_write_if_changed "${macos_dir}/${RUNE_EXEC_NAME}" "$(rune_wrapper_content "$helper")" || return 1
	chmod 755 "${macos_dir}/${RUNE_EXEC_NAME}" || return 1
	print_success "Installed ${app_name}.app at ${app_path}"
	return 0
}

main() {
	local sub="${1:-launch}"
	case "$sub" in
	launch) shift || true; cmd_rune_launch "$@" ;;
	status) shift; cmd_rune_status "$@" ;;
	install-shortcut | install) shift; cmd_rune_install_shortcut "$@" ;;
	help | --help | -h) rune_usage ;;
	-*) cmd_rune_launch "${@}" ;;
	*) print_error "Unknown command: ${sub}"; rune_usage >&2; return 1 ;;
	esac
	return $?
}

main "$@"
