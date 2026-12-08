#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# GH#42063: regression coverage for automated-PTY sudo deferral, Worktrunk
# homebrew-core migration, bounded parallel category checks, and skipping
# task-id-normalize advisory checks on uninitialized repos.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
TOOL_VERSION_CHECK="$REPO_ROOT/.agents/scripts/tool-version-check.sh"
UPDATE_LIB="$REPO_ROOT/.agents/scripts/aidevops-cli/aidevops-update-lib.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gh42063-test.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0

check() {
	local name="$1"
	local rc="$2"
	if [[ "$rc" -eq 0 ]]; then
		PASS=$((PASS + 1))
		printf 'PASS: %s\n' "$name"
	else
		FAIL=$((FAIL + 1))
		printf 'FAIL: %s\n' "$name" >&2
	fi
	return 0
}

extract_funcs() {
	local source_file="$1"
	local output_file="$2"
	shift 2
	local fn=""
	: >"$output_file"
	for fn in "$@"; do
		awk -v fn="$fn" '
			$0 ~ "^" fn "\\(\\)[[:space:]]*\\{" { capturing = 1 }
			capturing {
				print
				if ($0 == "}") { capturing = 0; exit }
			}
		' "$source_file" >>"$output_file"
	done
	[[ -s "$output_file" ]]
	return 0
}

# =============================================================================
# 1. Automated-PTY sudo deferral in _run_outdated_tool_updates
# =============================================================================
extract_funcs "$TOOL_VERSION_CHECK" "$TMP/sudo-funcs.sh" \
	_tool_check_automated_session \
	_tool_selected_sudo_command \
	_run_outdated_tool_updates

cat >"$TMP/sudo-driver.sh" <<'EOF'
set -euo pipefail
[[ -z "${BLUE+x}" ]] && BLUE=""
[[ -z "${YELLOW+x}" ]] && YELLOW=""
[[ -z "${GREEN+x}" ]] && GREEN=""
[[ -z "${RED+x}" ]] && RED=""
[[ -z "${NC+x}" ]] && NC=""
SUDO_SKIP_COUNT=0
UPDATE_FAILURE_COUNT=0
UPDATE_NOOP_COUNT=0
OUTDATED_PACKAGES=("sudo apt-get install --only-upgrade -y jq")
OUTDATED_TOOL_SPECS=("brew|jq|--version|jq|1.7.1|1.8.2")
sudo() {
	local arg="${1:-}"
	if [[ "$arg" == "-n" ]]; then
		return 1
	fi
	if [[ "$arg" == "-v" ]]; then
		printf 'SUDO_V_CALLED\n'
		return 1
	fi
	printf 'SUDO_EXEC_CALLED\n'
	return 1
}
# shellcheck source=/dev/null
source "$FUNCS_FILE"
_run_outdated_tool_updates
printf 'SUDO_SKIP_COUNT=%s\n' "$SUDO_SKIP_COUNT"
EOF

run_sudo_pty_case() {
	local env_assign="$1"
	local -a clean_env=(
		env
		-u AIDEVOPS_NON_INTERACTIVE
		-u CI
		-u AIDEVOPS_HEADLESS
		-u OPENCODE
		-u CLAUDECODE
		-u CODEX_SANDBOX
		-u ANTIGRAVITY_AGENT
		-u CURSOR_AGENT
		-u GEMINI_CLI
		"FUNCS_FILE=$TMP/sudo-funcs.sh"
	)
	if [[ -n "$env_assign" ]]; then
		clean_env+=("$env_assign")
	fi
	if command -v script >/dev/null 2>&1; then
		if [[ "$(uname -s)" == "Darwin" ]]; then
			"${clean_env[@]}" script -q /dev/null "$BASH" "$TMP/sudo-driver.sh"
		else
			"${clean_env[@]}" script -qec "$BASH $TMP/sudo-driver.sh" /dev/null
		fi
	else
		"${clean_env[@]}" "$BASH" "$TMP/sudo-driver.sh"
	fi
	return 0
}

for marker in \
	ANTIGRAVITY_AGENT=1 \
	CI=true \
	OPENCODE=1 \
	AIDEVOPS_NON_INTERACTIVE=true \
	AIDEVOPS_HEADLESS=1 \
	CLAUDECODE=1 \
	CODEX_SANDBOX=1 \
	CURSOR_AGENT=1 \
	GEMINI_CLI=1; do
	out="$(run_sudo_pty_case "$marker" 2>&1)"
	rc=0
	if [[ "$out" != *"Deferred: privilege confirmation requires an interactive human terminal"* ]] ||
		[[ "$out" != *"SUDO_SKIP_COUNT=1"* ]] ||
		[[ "$out" == *"SUDO_V_CALLED"* ]]; then
		rc=1
	fi
	check "automated PTY defers sudo -v ($marker)" "$rc"
done

# Negative case: plain human session is not classified as automated.
neg_rc=0
# shellcheck disable=SC2016  # Intentional: FUNCS_FILE expands inside child bash -c
if env -u AIDEVOPS_NON_INTERACTIVE -u CI -u AIDEVOPS_HEADLESS \
	-u OPENCODE -u CLAUDECODE -u CODEX_SANDBOX -u ANTIGRAVITY_AGENT -u CURSOR_AGENT -u GEMINI_CLI \
	FUNCS_FILE="$TMP/sudo-funcs.sh" \
	"$BASH" -c 'source "$FUNCS_FILE"; _tool_check_automated_session'; then
	neg_rc=1
fi
check "plain human session is not classified as automated" "$neg_rc"

if command -v script >/dev/null 2>&1; then
	human_out="$(run_sudo_pty_case "" 2>&1)"
	human_rc=0
	if [[ "$human_out" != *"SUDO_V_CALLED"* ]] ||
		[[ "$human_out" != *"Blocked: privilege confirmation failed"* ]] ||
		[[ "$human_out" != *"SUDO_SKIP_COUNT=1"* ]]; then
		human_rc=1
	fi
	check "human PTY session reaches sudo -v confirmation" "$human_rc"
fi

# =============================================================================
# 2. Worktrunk official homebrew-core formula and legacy tap migration
# =============================================================================
brew_tools_block="$(awk '/^BREW_TOOLS=\(/,/^\)/' "$TOOL_VERSION_CHECK")"
wt_spec_rc=0
if [[ "$brew_tools_block" != *'"brew|Worktrunk|wt|--version|worktrunk|'* ]] ||
	[[ "$brew_tools_block" == *"max-sixty/worktrunk/wt"* ]]; then
	wt_spec_rc=1
fi
check "BREW_TOOLS uses homebrew-core worktrunk without untrusted tap" "$wt_spec_rc"

extract_funcs "$TOOL_VERSION_CHECK" "$TMP/wt-funcs.sh" _worktrunk_brew_upgrade_cmd

run_wt_upgrade_case() {
	local case_name="$1"
	local has_legacy="$2"
	local has_core="$3"
	local fail_install="$4"
	local case_dir="$TMP/wt-$case_name"
	mkdir -p "$case_dir/bin"
	: >"$case_dir/calls.log"

	cat >"$case_dir/bin/brew" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$case_dir/calls.log"
case "\${1:-}" in
list)
	if [[ "\${2:-}" == "--formula" && "\${3:-}" == "--full-name" ]]; then
		[[ "$has_legacy" == "yes" ]] && printf 'max-sixty/worktrunk/wt\n'
		[[ "$has_core" == "yes" ]] && printf 'worktrunk\n'
		exit 0
	fi
	if [[ "\${2:-}" == "--formula" && "\${3:-}" == "worktrunk" ]]; then
		[[ "$has_core" == "yes" ]] && exit 0
		exit 1
	fi
	exit 1
	;;
install)
	[[ "$fail_install" == "yes" ]] && exit 1
	exit 0
	;;
upgrade | unlink | link | uninstall)
	exit 0
	;;
esac
exit 1
EOF
	chmod +x "$case_dir/bin/brew"

	local cmd=""
	# shellcheck disable=SC2016  # Intentional: FUNCS_FILE expands inside child bash -c
	cmd="$(FUNCS_FILE="$TMP/wt-funcs.sh" "$BASH" -c 'source "$FUNCS_FILE"; _worktrunk_brew_upgrade_cmd')"
	local rc=0
	PATH="$case_dir/bin:$PATH" "$BASH" -c "$cmd" >/dev/null 2>&1 || rc=$?
	printf '%s\n' "$rc" >"$case_dir/rc"
	return 0
}

run_wt_upgrade_case migrate-success yes no no
wt_mig_rc=0
if [[ "$(cat "$TMP/wt-migrate-success/rc")" -ne 0 ]] ||
	! grep -qx 'unlink max-sixty/worktrunk/wt' "$TMP/wt-migrate-success/calls.log" ||
	! grep -qx 'install worktrunk' "$TMP/wt-migrate-success/calls.log" ||
	! grep -qx 'uninstall max-sixty/worktrunk/wt' "$TMP/wt-migrate-success/calls.log"; then
	wt_mig_rc=1
fi
check "worktrunk upgrade migrates legacy tap formula to core formula" "$wt_mig_rc"

run_wt_upgrade_case migrate-rollback yes no yes
wt_rb_rc=0
if [[ "$(cat "$TMP/wt-migrate-rollback/rc")" -eq 0 ]] ||
	! grep -qx 'unlink max-sixty/worktrunk/wt' "$TMP/wt-migrate-rollback/calls.log" ||
	! grep -qx 'link max-sixty/worktrunk/wt' "$TMP/wt-migrate-rollback/calls.log" ||
	grep -qx 'uninstall max-sixty/worktrunk/wt' "$TMP/wt-migrate-rollback/calls.log"; then
	wt_rb_rc=1
fi
check "worktrunk upgrade restores legacy link if core install fails" "$wt_rb_rc"

run_wt_upgrade_case core-upgrade no yes no
wt_up_rc=0
if [[ "$(cat "$TMP/wt-core-upgrade/rc")" -ne 0 ]] ||
	! grep -qx 'upgrade worktrunk' "$TMP/wt-core-upgrade/calls.log"; then
	wt_up_rc=1
fi
check "worktrunk upgrade runs brew upgrade when core formula installed" "$wt_up_rc"

# Verify get_installed_version parses stderr version on exit 0 (e.g. wt --version)
# without misparsing error output when the command exits non-zero.
extract_funcs "$TOOL_VERSION_CHECK" "$TMP/ver-funcs.sh" get_installed_version
mkdir -p "$TMP/ver-bin"
cat >"$TMP/ver-bin/wt-stderr" <<'EOF'
#!/usr/bin/env bash
printf 'wt v0.23.1\n' >&2
exit 0
EOF
cat >"$TMP/ver-bin/wt-fail" <<'EOF'
#!/usr/bin/env bash
printf 'error: runtime 9.9.9 crashed\n' >&2
exit 1
EOF
chmod +x "$TMP/ver-bin/wt-stderr" "$TMP/ver-bin/wt-fail"

# shellcheck disable=SC2016  # Intentional: FUNCS_FILE expands inside child bash -c
ver_stderr_out="$(FUNCS_FILE="$TMP/ver-funcs.sh" PATH="$TMP/ver-bin:$PATH" "$BASH" -c '
	set -euo pipefail
	VERSION_TIMEOUT=5
	_NPM_SEMVER_PATTERN="[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z.-]+)?"
	timeout_sec() { shift; "$@"; }
	source "$FUNCS_FILE"
	printf "%s|%s\n" "$(get_installed_version wt-stderr --version)" "$(get_installed_version wt-fail --version)"
')"
ver_stderr_rc=0
[[ "$ver_stderr_out" == "0.23.1|unknown" ]] || ver_stderr_rc=1
check "get_installed_version parses stderr version on exit 0 and ignores non-zero stderr" "$ver_stderr_rc"

# =============================================================================
# 3. Parallel prefetch in check_category preserves deterministic order & totals
# =============================================================================
extract_funcs "$TOOL_VERSION_CHECK" "$TMP/parallel-funcs.sh" \
	_tool_package_supported_on_platform \
	_tool_normalize_version \
	_classify_tool_status \
	_append_tool_json_result \
	_print_tool_status \
	_opencode_hold_major \
	check_tool \
	_prefetch_tool_probe \
	_prefetch_category_versions \
	_load_prefetched_tool_probe \
	check_category

cat >"$TMP/parallel-driver.sh" <<'EOF'
set -euo pipefail
funcs_file="$FUNCS_FILE"
state_dir="$STATE_DIR"

[[ -z "${GREEN+x}" ]] && GREEN=""
[[ -z "${RED+x}" ]] && RED=""
[[ -z "${YELLOW+x}" ]] && YELLOW=""
[[ -z "${CYAN+x}" ]] && CYAN=""
[[ -z "${BOLD+x}" ]] && BOLD=""
[[ -z "${NC+x}" ]] && NC=""
AIDEVOPS_GH_MIN_SLURP_VERSION="2.67.0"
JSON_OUTPUT=true
QUIET=false
AUTO_UPDATE=false
INSTALLED_COUNT=0
OUTDATED_COUNT=0
NOT_INSTALLED_COUNT=0
TIMEOUT_COUNT=0
UNKNOWN_COUNT=0
EXTERNALLY_MANAGED_COUNT=0
HELD_MAJOR_COUNT=0
OUTDATED_PACKAGES=()
OUTDATED_TOOL_SPECS=()
JSON_RESULTS=()
readonly _TOOL_CHECK_MAX_JOBS=4
_PREFETCHED_INSTALLED_SET=0
_PREFETCHED_INSTALLED=""
_PREFETCHED_LATEST_SET=0
_PREFETCHED_LATEST=""
_PW_PREFETCHED_UPSTREAM=""

version_lt() {
	local left="$1"
	local right="$2"
	local sorted=""
	sorted="$(printf '%s\n%s\n' "$left" "$right" | sort -V)"
	[[ "$left" != "$right" && "${sorted%%$'\n'*}" == "$left" ]]
	return $?
}
aidevops_gh_slurp_supported() { return 0; }
get_npm_pkg_version() { return 1; }
_tool_is_nix_managed() {
	local cmd="$1"
	[[ "$cmd" == "nixtool" ]]
	return $?
}
_record_overlap() {
	local pkg="$1"
	local active_dir="$state_dir/active"
	mkdir -p "$active_dir"
	: >"$active_dir/$pkg"
	local count=0
	local entry=""
	for entry in "$active_dir"/*; do
		[[ -e "$entry" ]] && count=$((count + 1))
	done
	printf '%s\n' "$count" >>"$state_dir/concurrency.log"
	return 0
}
_tool_installed_version() {
	local category="$1"
	local cmd="$2"
	local ver_flag="$3"
	local pkg="$4"
	: "$category" "$cmd" "$ver_flag"
	case "$pkg" in
	alpha) printf '1.0.0\n' ;;
	beta) printf '1.0.0\n' ;;
	gamma) printf 'not installed\n' ;;
	delta) printf '2.0.0\n' ;;
	epsilon) printf '3.0.0\n' ;;
	esac
	return 0
}
_tool_latest_version() {
	local category="$1"
	local pkg="$2"
	local installed="$3"
	: "$category" "$installed"
	if [[ "$pkg" == "epsilon" ]]; then
		printf 'NIX_LATEST_CALLED\n' >>"$state_dir/errors.log"
		return 1
	fi
	_record_overlap "$pkg"
	case "$pkg" in
	alpha) sleep 0.35; printf '1.0.0\n' ;;
	beta) sleep 0.25; printf '2.0.0\n' ;;
	gamma) sleep 0.15; printf '1.5.0\n' ;;
	delta) sleep 0.05; printf '\n' ;;
	esac
	rm -f "$state_dir/active/$pkg"
	return 0
}

# shellcheck source=/dev/null
source "$funcs_file"

TOOL_CHECK_MAX_JOBS=4 check_category "Test" \
	"brew|Alpha|alpha|--version|alpha|upgrade alpha" \
	"brew|Beta|beta|--version|beta|upgrade beta" \
	"brew|Gamma|gamma|--version|gamma|upgrade gamma" \
	"brew|Delta|delta|--version|delta|upgrade delta" \
	"brew|Epsilon|nixtool|--version|epsilon|upgrade epsilon"

printf 'COUNTS:%s:%s:%s:%s:%s\n' \
	"$INSTALLED_COUNT" "$OUTDATED_COUNT" "$NOT_INSTALLED_COUNT" "$UNKNOWN_COUNT" "$EXTERNALLY_MANAGED_COUNT"
printf 'PREFETCH_RESET:%s:%s\n' "$_PREFETCHED_INSTALLED_SET" "$_PREFETCHED_LATEST_SET"
printf 'OUTDATED_PKGS:%s\n' "${OUTDATED_PACKAGES[*]}"
printf 'ORDER:'
for item in "${JSON_RESULTS[@]}"; do
	printf '%s|' "$(printf '%s\n' "$item" | sed -E 's/.*"name": "([^"]+)".*"status": "([^"]+)".*/\1=\2/')"
done
printf '\n'
EOF

mkdir -p "$TMP/parallel-state"
par_out="$(FUNCS_FILE="$TMP/parallel-funcs.sh" STATE_DIR="$TMP/parallel-state" "$BASH" "$TMP/parallel-driver.sh" 2>&1)"
max_conc="$(awk 'BEGIN { m = 0 } $1 + 0 > m { m = $1 + 0 } END { print m }' "$TMP/parallel-state/concurrency.log")"
par_order_rc=0
if [[ "$par_out" != *"ORDER:Alpha=up_to_date|Beta=outdated|Gamma=not_installed|Delta=unknown|Epsilon=externally_managed|"* ]] ||
	[[ "$par_out" != *"COUNTS:1:1:1:1:1"* ]] ||
	[[ "$par_out" != *"PREFETCH_RESET:0:0"* ]] ||
	[[ "$par_out" != *"OUTDATED_PKGS:upgrade beta"* ]] ||
	[[ -s "$TMP/parallel-state/errors.log" ]]; then
	par_order_rc=1
fi
check "parallel check_category preserves deterministic order, counters, and Nix guard" "$par_order_rc"

par_conc_rc=0
if [[ -z "$max_conc" || "$max_conc" -lt 2 || "$max_conc" -gt 4 ]]; then
	par_conc_rc=1
fi
check "parallel check_category runs bounded concurrent probes (max observed: ${max_conc:-0})" "$par_conc_rc"

# =============================================================================
# 4. _update_sync_projects skips task-id-normalize on uninitialized repos
# =============================================================================
extract_funcs "$UPDATE_LIB" "$TMP/sync-funcs.sh" _update_sync_projects

mkdir -p "$TMP/sync/agents/scripts" "$TMP/sync/repos/initialized-repo" "$TMP/sync/repos/uninitialized-repo"
printf '{"version":"1.0.0"}\n' >"$TMP/sync/repos/initialized-repo/.aidevops.json"
: >"$TMP/sync/normalize-calls.log"

cat >"$TMP/sync/agents/scripts/task-id-normalize-helper.sh" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/sync/normalize-calls.log"
exit 0
EOF
chmod +x "$TMP/sync/agents/scripts/task-id-normalize-helper.sh"

cat >"$TMP/sync-driver.sh" <<'EOF'
set -euo pipefail
funcs_file="$FUNCS_FILE"
sync_root="$SYNC_ROOT"
_AIDEVOPS_UPDATE_TRUE=true
AGENTS_DIR="$sync_root/agents"
REPOS_FILE="$sync_root/repos.json"
print_header() { return 0; }
print_info() { return 0; }
print_success() { return 0; }
print_warning() { return 0; }
_project_config_materialise_init_backups() { return 0; }
_update_sync_agent_source_repos() { return 0; }
check_repo_needs_upgrade() { return 1; }
get_registered_repos() {
	printf '%s\n' "$sync_root/repos/initialized-repo"
	printf '%s\n' "$sync_root/repos/uninitialized-repo"
	return 0
}
# shellcheck source=/dev/null
source "$funcs_file"
_update_sync_projects false "1.0.0"
EOF

FUNCS_FILE="$TMP/sync-funcs.sh" SYNC_ROOT="$TMP/sync" "$BASH" "$TMP/sync-driver.sh" >/dev/null
sync_rc=0
if ! grep -Fq -- "--repo $TMP/sync/repos/initialized-repo --advisory" "$TMP/sync/normalize-calls.log" ||
	grep -Fq -- "uninitialized-repo" "$TMP/sync/normalize-calls.log"; then
	sync_rc=1
fi
check "_update_sync_projects runs task-id-normalize only on initialized repos" "$sync_rc"

printf 'Passed: %s Failed: %s\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
