#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test for t2898: auto-update-helper.sh `health-check` subcommand
# and `enable --idempotent` flag.
#
# What this test asserts:
#   1. `health-check` exits 2 when daemon is NOT INSTALLED.
#   2. `health-check` exits 0 when daemon is loaded with no state file
#      (fresh install).
#   3. `health-check` exits 0 when state file `last_timestamp` is fresh.
#   4. `health-check` exits 1 when state file `last_timestamp` is stale
#      (>2× interval).
#   5. `health-check` exits 1 when state file is unparseable.
#   6. `health-check --quiet` produces no stderr output regardless of state.
#   7. `enable --idempotent` exits 0 when daemon is already loaded (cron:
#      no-op; launchd: refresh only on plist drift, GH#40815).
#   8. `enable --idempotent` proceeds with install when daemon is not loaded.
#   9. The dispatch case in main() routes `health-check` correctly.
#  10. Help text mentions `health-check` and `--idempotent`.
#
# Test strategy: structural checks against the real helper file plus
# behaviour tests that stub `_get_scheduler_backend` and `_launchd_is_loaded`
# via PATH manipulation and HOME redirection. We do NOT touch the user's
# real launchd / systemd / cron state — every test runs against an
# isolated $HOME with a fake `launchctl` shim on PATH.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
AGENT_SCRIPT_DIR="${SCRIPT_DIR}/.."
HELPER="${AGENT_SCRIPT_DIR}/auto-update-helper.sh"
SCHEDULER_LIBRARY="${AGENT_SCRIPT_DIR}/auto-update-helper-scheduler.sh"
CHECK_LIBRARY="${AGENT_SCRIPT_DIR}/auto-update-helper-check.sh"
CONFIG_DEFAULTS_SOURCE="${SCRIPT_DIR}/../../configs/aidevops.defaults.jsonc"
CONFIG_SCHEMA_SOURCE="${SCRIPT_DIR}/../../configs/aidevops-config.schema.json"

# Test runtime constants.
readonly TEST_RED='\033[0;31m'
readonly TEST_GREEN='\033[0;32m'
readonly TEST_YELLOW='\033[0;33m'
readonly TEST_RESET='\033[0m'

TESTS_RUN=0
TESTS_FAILED=0
SANDBOX=""

cleanup() {
	[[ -n "$SANDBOX" && -d "$SANDBOX" ]] && rm -rf "$SANDBOX" 2>/dev/null || true
	return 0
}
trap cleanup EXIT

print_result() {
	local test_name="$1"
	local outcome="$2"
	local detail="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$outcome" == "PASS" ]]; then
		printf '  %b%s%b: %s\n' "$TEST_GREEN" "$outcome" "$TEST_RESET" "$test_name"
	else
		TESTS_FAILED=$((TESTS_FAILED + 1))
		printf '  %b%s%b: %s%s\n' "$TEST_RED" "$outcome" "$TEST_RESET" "$test_name" \
			"${detail:+ — $detail}"
	fi
	return 0
}

# Run the helper inside a sandboxed HOME with a stubbed scheduler.
# Args:
#   $1 = scheduler state ("loaded" | "unloaded")
#   $2 = state file content ("none", "empty", "fresh", "stale", "garbage")
#   $3 = subcommand + args (e.g. "health-check" or "health-check --quiet")
# Returns the helper's exit code; stderr captured to /tmp/last-stderr.
_run_in_sandbox() {
	local sched_state="$1"
	local state_kind="$2"
	shift 2

	SANDBOX=$(mktemp -d -t aidevops-t2898-XXXXXX)
	export HOME="$SANDBOX"
	# shared-constants.sh resolves the log directory from the deployed JSONC
	# defaults at source time, before health-check can parse --quiet. Seed the
	# sandbox like setup.sh does so quiet-mode assertions only cover health-check.
	local config_dir="$HOME/.aidevops/agents/configs"
	mkdir -p "$HOME/.aidevops/cache" "$HOME/.aidevops/logs" \
		"$HOME/.aidevops/agents/scripts" "$config_dir"
	# Deployed-script location, so `enable` resolves its script path.
	ln -s "$HELPER" "$HOME/.aidevops/agents/scripts/auto-update-helper.sh"
	cp "$CONFIG_DEFAULTS_SOURCE" "$config_dir/aidevops.defaults.jsonc"
	if [[ -r "$CONFIG_SCHEMA_SOURCE" ]]; then
		cp "$CONFIG_SCHEMA_SOURCE" "$config_dir/aidevops-config.schema.json"
	fi

	# Build a fake `launchctl` on PATH so _launchd_is_loaded responds
	# deterministically. macOS-only path; Linux paths use a different stub.
	local stub_dir="$SANDBOX/.bin"
	mkdir -p "$stub_dir"
	if [[ "$sched_state" == "loaded" ]]; then
		cat >"$stub_dir/launchctl" <<'EOF'
#!/usr/bin/env bash
# Stub: emit a launchctl-list-shaped line containing the aidevops label.
echo "12345  0   com.aidevops.aidevops-auto-update"
exit 0
EOF
	else
		cat >"$stub_dir/launchctl" <<'EOF'
#!/usr/bin/env bash
# Stub: empty list (no aidevops label). GH#41204 / GH#41252: health checks verify
# registration with `launchctl print gui/<uid>/<label>` and `launchctl print system/<label>`,
# which real launchd answers with 113 when the service is absent.
if [[ "$1" == "print" && "$2" == */* ]]; then
	exit 113
fi
exit 0
EOF
	fi
	chmod +x "$stub_dir/launchctl"

	# Compose state file based on kind.
	local state_file="$HOME/.aidevops/cache/auto-update-state.json"
	case "$state_kind" in
	none) ;; # No state file
	empty)
		# State file exists but no last_timestamp.
		echo '{"enabled":true}' >"$state_file"
		;;
	fresh)
		# last_timestamp 60s ago (well within 2× 10min interval).
		local fresh_ts
		fresh_ts=$(date -u -v-1M '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u -d '-1 minute' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u '+%Y-%m-%dT%H:%M:%SZ')
		printf '{"last_timestamp":"%s"}' "$fresh_ts" >"$state_file"
		;;
	stale)
		# last_timestamp 2 hours ago (well past 2× 10min = 20min threshold).
		local stale_ts
		stale_ts=$(date -u -v-2H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u -d '-2 hours' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| echo '2020-01-01T00:00:00Z')
		printf '{"last_timestamp":"%s"}' "$stale_ts" >"$state_file"
		;;
	garbage)
		printf '{"last_timestamp":"not-a-date"}' >"$state_file"
		;;
	stale_with_fresh_tick)
		local stale_ts fresh_ts tick_file
		stale_ts=$(date -u -v-2H '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u -d '-2 hours' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| echo '2020-01-01T00:00:00Z')
		fresh_ts=$(date -u -v-1M '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u -d '-1 minute' '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null \
			|| date -u '+%Y-%m-%dT%H:%M:%SZ')
		printf '{"last_timestamp":"%s"}' "$stale_ts" >"$state_file"
		tick_file="${state_file%.json}-scheduler-tick.json"
		printf '{"last_scheduler_tick":"%s","last_skip_reason":"concurrent_update_running"}' "$fresh_ts" >"$tick_file"
		;;
	esac

	# PATH order: stubs first, then real binaries.
	PATH="$stub_dir:$PATH" bash "$HELPER" "$@" 2>"/tmp/aidevops-t2898-stderr-$$" >/dev/null
	local rc=$?
	# Promote captured stderr to a stable path for assertion convenience.
	mv "/tmp/aidevops-t2898-stderr-$$" /tmp/last-stderr 2>/dev/null || true
	rm -rf "$SANDBOX"
	SANDBOX=""
	return "$rc"
}

# ---------------------------------------------------------------------------
# Structural checks against the real helper file — do not require runtime.
# ---------------------------------------------------------------------------
# GH#40150: exercise the updater with a real setup subprocess and isolated state.
test_deploy_refusal_fallback() (
	local implementation="$1"
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local INSTALL_DIR="$fixture" LOG_FILE="$fixture/update.log" STATE_FILE="$fixture/state.json"
	export SETUP_CALLS="$fixture/calls" INCREMENTAL_RC=78 FULL_RC=0
	# shellcheck source=../auto-update-helper-check.sh
	source "$CHECK_LIBRARY"
	if [[ "$implementation" == orchestrator ]]; then
		# Existing function-extraction pattern below avoids main and host setup.
		eval "$(sed -n '/^update_state() {/,/^}/p; /^_run_setup_ai_session_with_fallback() {/,/^}/p; /^_cmd_check_perform_update() {/,/^}/p; /^_auto_update_runtime_bundle_root() {/,/^}/p' "$HELPER")"
	fi
	log_warn() { local message="$1"; printf '%s\n' "$message" >>"$LOG_FILE"; return 0; }
	log_info() { local message="$1"; : "$message"; return 0; }
	log_error() { local message="$1"; : "$message"; return 0; }
	cat >"$fixture/setup.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SETUP_CALLS"
if [[ "$1" == --stage ]]; then
	if [[ "$INCREMENTAL_RC" -eq 78 ]]; then
		printf '\033[0;31mRefusing incompatible source-access runtime deployment: fixture mismatch\033[0m\n'
	fi
	exit "$INCREMENTAL_RC"
fi
exit "$FULL_RC"
EOF
	local rc=0
	_run_setup_ai_session_with_fallback '1.2.3' || rc=$?
	[[ "$rc" -eq 78 && "$(wc -l <"$SETUP_CALLS")" -eq 1 ]] || return 1
	jq -e '.last_status == "deploy_refused" and .last_version == "1.2.3" and .last_reason == "Refusing incompatible source-access runtime deployment: fixture mismatch"' "$STATE_FILE" >/dev/null || return 1
	# Repeated refusals exercise updating an existing state rather than creating it.
	_run_setup_ai_session_with_fallback '1.2.4' || rc=$?
	jq -e '.last_status == "deploy_refused" and .last_version == "1.2.4"' "$STATE_FILE" >/dev/null || return 1
	# Verify the production update caller does not overwrite deploy_refused.
	mkdir "$fixture/.git"
	_cmd_check_git_update() { return 0; }
	rc=0
	_cmd_check_perform_update '1.2.3' '1.2.5' || rc=$?
	[[ "$rc" -eq 1 ]] || return 1
	jq -e '.last_status == "deploy_refused" and .last_version == "1.2.5"' "$STATE_FILE" >/dev/null || return 1
	# No current refusal line must not reuse an old refusal from the shared log.
	INCREMENTAL_RC=1 FULL_RC=78 rc=0
	_run_setup_ai_session_with_fallback '1.2.6' || rc=$?
	[[ "$rc" -eq 78 ]] || return 1
	jq -e '.last_status == "deploy_refused" and (.last_reason | startswith("Setup refused deployment (exit 78)"))' "$STATE_FILE" >/dev/null || return 1
	INCREMENTAL_RC=1 FULL_RC=0 rc=0
	_run_setup_ai_session_with_fallback '1.2.7' || rc=$?
	[[ "$rc" -eq 0 && "$(tail -n 1 "$SETUP_CALLS")" == --non-interactive ]] || return 1
	INCREMENTAL_RC=0 rc=0
	local before
	before=$(wc -l <"$SETUP_CALLS")
	_run_setup_ai_session_with_fallback '1.2.7' || rc=$?
	[[ "$rc" -eq 0 && "$(wc -l <"$SETUP_CALLS")" -eq $((before + 1)) ]] || return 1
	# Status must surface the reason, and successful state must clear it.
	# shellcheck source=../auto-update-helper-status.sh
	source "$AGENT_SCRIPT_DIR/auto-update-helper-status.sh"
	if [[ "$implementation" == orchestrator ]]; then
		eval "$(sed -n '/^_cmd_status_state() {/,/^}/p' "$HELPER")"
	fi
	get_user_idle_seconds() { printf '0'; return 0; }
	get_feature_toggle() { printf '1'; return 0; }
	local DEFAULT_TOOL_IDLE_HOURS=1 GREEN='' YELLOW='' NC=''
	local output
	output=$(_cmd_status_state)
	[[ "$output" == *'Deploy refusal:'* && "$output" == *'Setup refused deployment (exit 78)'* ]] || return 1
	update_state update '1.2.7' success
	jq -e '.last_status == "success" and .last_reason == "" and .last_update_version == "1.2.7"' "$STATE_FILE" >/dev/null || return 1
	return 0
)

for implementation in library orchestrator; do
	if test_deploy_refusal_fallback "$implementation"; then
		print_result "$implementation: refusal skips retry, persists reason, and transient failure still falls back" "PASS"
	else
		print_result "$implementation: refusal skips retry, persists reason, and transient failure still falls back" "FAIL"
	fi
done

# The scoped stage runner has its own fallback, independently of auto-update.
test_scoped_refusal_fallback() (
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local HOME="$fixture"
	local AIDEVOPS_ADVISORIES_DIR=""
	# shellcheck source=../setup/modules/setup-execution.sh
	source "$AGENT_SCRIPT_DIR/setup/modules/setup-execution.sh"
	local SETUP_STAGE=ai-session SETUP_STAGE_AI_SESSION=ai-session INSTALL_DIR="$AGENT_SCRIPT_DIR"
	local SETUP_STAGE_OPENCODE=opencode SETUP_STAGE_AGENTS=agents SETUP_STAGE_RUNTIME_CONFIG=config
	local SETUP_STAGE_SOURCE_ACCESS=source-access SETUP_STAGE_HOOKS=hooks SETUP_STAGE_TABBY=tabby
	local SETUP_STAGE_PULSE=pulse SETUP_STAGE_GUI_DESKTOP=gui
	local SETUP_STAGE_OPENCODE_PLUGINS=plugins
	local fixture_incremental_rc=78 full_calls=0 rc=0
	_setup_canonical_stage() { local stage="$1"; printf '%s' "$stage"; return 0; }
	_setup_init_stage_timing_log() { return 0; }
	print_info() { local message="$1"; : "$message"; return 0; }
	print_warning() { local message="$1"; : "$message"; return 0; }
	_setup_run_ai_session_incremental() { return "$fixture_incremental_rc"; }
	_setup_run_non_interactive() { full_calls=$((full_calls + 1)); return 0; }
	_setup_post_setup_steps() { return 0; }
	_setup_ai_session_verify_deploy() { return 0; }
	_setup_run_scoped_stage Linux || rc=$?
	[[ "$rc" -eq 78 && "$full_calls" -eq 0 ]] || return 1
	[[ -f "$HOME/.aidevops/advisories/deploy-refused.advisory" ]] || return 1
	fixture_incremental_rc=1 rc=0
	_setup_run_scoped_stage Linux || rc=$?
	[[ "$rc" -eq 0 && "$full_calls" -eq 1 ]] || return 1
	# When incremental support is unavailable, the internal full setup must
	# also stop at the refusal, even in a caller that suppresses errexit.
	eval "$(sed -n '/^_setup_run_non_interactive() {/,/^}/p' "$AGENT_SCRIPT_DIR/setup/modules/setup-execution.sh")"
	_setup_run_noninteractive_migrations() { return 0; }
	_time_step() {
		local stage="$1"
		[[ "$stage" != "$SETUP_STAGE_AGENTS" ]] || return 78
		[[ "$stage" != "$SETUP_STAGE_OPENCODE_PLUGINS" ]] || full_calls=$((full_calls + 1))
		return 0
	}
	rc=0
	_setup_run_scoped_stage Linux || rc=$?
	[[ "$rc" -eq 78 && "$full_calls" -eq 1 ]] || return 1
	return 0
)

if test_scoped_refusal_fallback; then
	print_result "scoped ai-session runner propagates refusal but retains transient fallback" "PASS"
else
	print_result "scoped ai-session runner propagates refusal but retains transient fallback" "FAIL"
fi

# Test (GH#43134): exit-78 broker mismatch latches across ticks and unrelated
# version bumps, writes a [WARN] advisory, and clears once the broker reconciles.
test_deploy_refusal_latch_lifecycle() (
	local implementation="$1"
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local HOME="$fixture/home"
	local INSTALL_DIR="$fixture/repo"
	local AIDEVOPS_SOURCE_ACCESS_BROKER_DIR="$fixture/broker"
	local AIDEVOPS_ADVISORIES_DIR=""
	local LOG_FILE="$HOME/.aidevops/logs/auto-update.log"
	local STATE_FILE="$HOME/.aidevops/cache/auto-update-state.json"
	export HOME INSTALL_DIR AIDEVOPS_SOURCE_ACCESS_BROKER_DIR AIDEVOPS_ADVISORIES_DIR
	export SETUP_CALLS="$fixture/setup-calls"
	mkdir -p "$HOME/.aidevops/logs" "$HOME/.aidevops/cache" \
		"$HOME/.aidevops/agents/scripts" \
		"$INSTALL_DIR/.agents/scripts" "$INSTALL_DIR/.git" \
		"$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR"
	printf '3.39.391\n' >"$HOME/.aidevops/agents/VERSION"
	printf '# old broker helper\n' >"$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR/source-access-helper.py"
	printf '# old broker helper\n' >"$HOME/.aidevops/agents/scripts/source-access-helper.py"
	printf '# new v3.39.425 helper\n' >"$INSTALL_DIR/.agents/scripts/source-access-helper.py"
	: >"$SETUP_CALLS"
	cat >"$INSTALL_DIR/setup.sh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$SETUP_CALLS"
if ! cmp -s "$INSTALL_DIR/.agents/scripts/source-access-helper.py" "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR/source-access-helper.py"; then
	printf 'Refusing incompatible source-access runtime deployment: source-access-helper.py in release v3.39.425 differs from the installed broker\n'
	exit 78
fi
printf '3.39.426\n' >"$HOME/.aidevops/agents/VERSION"
cp "$INSTALL_DIR/.agents/scripts/source-access-helper.py" "$HOME/.aidevops/agents/scripts/source-access-helper.py"
exit 0
EOF
	# shellcheck source=../auto-update-helper-check.sh
	source "$CHECK_LIBRARY"
	if [[ "$implementation" == orchestrator ]]; then
		eval "$(sed -n '/^update_state() {/,/^}/p; /^_run_setup_ai_session_with_fallback() {/,/^}/p; /^_cmd_check_stale_agent_redeploy() {/,/^}/p; /^_cmd_check_perform_update() {/,/^}/p; /^_auto_update_runtime_bundle_root() {/,/^}/p' "$HELPER")"
	fi
	log_info() { printf '[INFO] %s\n' "$*" >>"$LOG_FILE"; return 0; }
	log_warn() { printf '[WARN] %s\n' "$*" >>"$LOG_FILE"; return 0; }
	log_error() { printf '[ERROR] %s\n' "$*" >>"$LOG_FILE"; return 0; }
	_cmd_check_git_update() { return 0; }

	# Tick 1: invokes setup.sh once, latches broker fingerprint, writes advisory.
	_cmd_check_stale_agent_redeploy "3.39.425" || return 1
	[[ "$(wc -l <"$SETUP_CALLS" | tr -d '[:space:]')" -eq 1 ]] || return 1
	jq -e '.last_status == "deploy_refused" and (.deploy_refusal.fingerprint | startswith("broker:")) and .deploy_refusal.remediation == "aidevops setup --scope source-access"' "$STATE_FILE" >/dev/null || return 1
	local first_ts=""
	first_ts=$(jq -r '.deploy_refusal.first_timestamp' "$STATE_FILE")
	local advisory="$HOME/.aidevops/advisories/deploy-refused.advisory"
	[[ -f "$advisory" ]] && grep -q '^\[WARN\] Auto-update deployment refused (exit 78):' "$advisory" || return 1

	# Tick 2 (same mismatch): must skip setup.sh and log one awaiting-operator line.
	_cmd_check_stale_agent_redeploy "3.39.425" || return 1
	[[ "$(wc -l <"$SETUP_CALLS" | tr -d '[:space:]')" -eq 1 ]] || return 1
	grep -q 'awaiting operator: aidevops setup --scope source-access' "$LOG_FILE" || return 1
	jq -e --arg first "$first_ts" '.last_status == "deploy_refused" and .deploy_refusal.first_timestamp == $first' "$STATE_FILE" >/dev/null || return 1

	# Tick 3 (unrelated version bump with same broker files): stays latched.
	_cmd_check_perform_update "3.39.425" "3.39.426" || return 1
	[[ "$(wc -l <"$SETUP_CALLS" | tr -d '[:space:]')" -eq 1 ]] || return 1
	jq -e --arg first "$first_ts" '.last_status == "deploy_refused" and .deploy_refusal.first_timestamp == $first and .deploy_refusal.target_version == "3.39.426"' "$STATE_FILE" >/dev/null || return 1

	# Operator reconciles broker: latch clears, setup.sh runs and clears state + advisory.
	cp "$INSTALL_DIR/.agents/scripts/source-access-helper.py" "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR/source-access-helper.py"
	_cmd_check_stale_agent_redeploy "3.39.426" || return 1
	[[ "$(wc -l <"$SETUP_CALLS" | tr -d '[:space:]')" -eq 2 ]] || return 1
	jq -e '.last_status == "success" and (.deploy_refusal == null)' "$STATE_FILE" >/dev/null || return 1
	[[ ! -e "$advisory" ]] || return 1

	# Symlinked broker dir with identical bytes must latch with 'broker:symlink:...'
	# and unlatch once replaced with a real directory containing the same bytes.
	local real_broker="$fixture/broker-real"
	mv "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR" "$real_broker"
	ln -s "$real_broker" "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR"
	printf '3.39.425\n' >"$HOME/.aidevops/agents/VERSION"
	local symlink_fp=""
	symlink_fp=$(_deploy_refusal_fingerprint "broker" "3.39.426")
	[[ "$symlink_fp" == broker:symlink:* ]] || return 1
	update_state "update" "3.39.426" "deploy_refused" "Refusing incompatible source-access runtime deployment: symlinked broker" "$symlink_fp"
	_deploy_refusal_is_latched "3.39.426" || return 1
	rm "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR"
	mv "$real_broker" "$AIDEVOPS_SOURCE_ACCESS_BROKER_DIR"
	if _deploy_refusal_is_latched "3.39.426"; then
		return 1
	fi
	return 0
)
for implementation in library orchestrator; do
	if test_deploy_refusal_latch_lifecycle "$implementation"; then
		print_result "$implementation: exit-78 broker refusal latches across ticks and clears after reconcile" "PASS"
	else
		print_result "$implementation: exit-78 broker refusal latches across ticks and clears after reconcile" "FAIL"
	fi
done

# Test (GH#43134): _setup_run_non_interactive fails fast on broker preflight
# before running set_permissions, migrations, or setup_opencode_runtimes.
test_setup_preflight_stops_before_full_stages() (
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local HOME="$fixture/home"
	local AIDEVOPS_ADVISORIES_DIR=""
	local INSTALL_DIR="$fixture/repo"
	# Simulate Pulse-pinned AGENTS_DIR inside runtime-bundles/<id>/agents:
	# preflight must still check $HOME/.aidevops/agents and write to
	# $HOME/.aidevops/advisories/deploy-refused.advisory.
	local AGENTS_DIR="$HOME/.aidevops/runtime-bundles/pinned-bundle/agents"
	mkdir -p "$INSTALL_DIR/.agents" "$HOME/.aidevops/agents" "$AGENTS_DIR"
	# shellcheck source=../setup/modules/setup-execution.sh
	source "$AGENT_SCRIPT_DIR/setup/modules/setup-execution.sh"
	local SETUP_STAGE_OPENCODE=setup_opencode_cli SETUP_STAGE_AGENTS=deploy_aidevops_agents
	local heavy_calls=0 rc=0 checked_target=""
	local target_record="$fixture/checked-target"
	print_info() { : "$1"; return 0; }
	_setup_init_stage_timing_log() { return 0; }
	_runtime_bundle_check_source_access_broker() {
		printf '%s' "${3:-}" >"$target_record"
		printf '[ERROR] Refusing incompatible source-access runtime deployment: fixture broker mismatch\n'
		return 78
	}
	_setup_run_noninteractive_migrations() { heavy_calls=$((heavy_calls + 1)); return 0; }
	_time_step() {
		local step_name="$1"
		shift
		case "$step_name" in
		protect_current_setup_worktree | verify_location) return 0 ;;
		preflight_source_access_broker) "$@" ; return $? ;;
		*) heavy_calls=$((heavy_calls + 1)); return 0 ;;
		esac
	}
	_setup_run_non_interactive >/dev/null || rc=$?
	checked_target=$(cat "$target_record" 2>/dev/null || true)
	[[ "$rc" -eq 78 && "$heavy_calls" -eq 0 && "$checked_target" == "$HOME/.aidevops/agents" ]] || return 1
	local advisory="$HOME/.aidevops/advisories/deploy-refused.advisory"
	local pinned_advisory="$HOME/.aidevops/runtime-bundles/pinned-bundle/advisories/deploy-refused.advisory"
	[[ -f "$advisory" && ! -e "$pinned_advisory" ]] && grep -q '^\[WARN\] Auto-update deployment refused (exit 78): Refusing incompatible source-access' "$advisory" || return 1
	return 0
)
if test_setup_preflight_stops_before_full_stages; then
	print_result "non-interactive setup preflight refuses exit 78 before migrations/OpenCode and writes advisory" "PASS"
else
	print_result "non-interactive setup preflight refuses exit 78 before migrations/OpenCode and writes advisory" "FAIL"
fi

# Test (GH#43134): run_with_spinner omits carriage-return spinner frames on non-TTY stdout.
test_run_with_spinner_non_tty_clean() (
	local source_file="$1"
	local out="" err_out="" rc=0
	out=$(bash -c '
		set -euo pipefail
		BLUE="" GREEN="" RED="" YELLOW="" NC=""
		print_info() { printf "[INFO] %s\n" "$1"; }
		print_success() { printf "[SUCCESS] %s\n" "$1"; }
		print_error() { printf "[ERROR] %s\n" "$1"; }
		eval "$(sed -n "/^run_with_spinner() {/,/^}/p" "$1")"
		run_with_spinner "Installing fixture" sleep 0.25
	' _ "$source_file" </dev/null)
	# Must have zero carriage returns and zero braille spinner frames.
	if LC_ALL=C grep -q $'\r' <<<"$out"; then
		return 1
	fi
	if grep -q '[⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏]' <<<"$out"; then
		return 1
	fi
	[[ "$out" == *"[INFO] Installing fixture..."* && "$out" == *"[SUCCESS] Installing fixture done"* ]] || return 1
	err_out=$(bash -c '
		set -euo pipefail
		BLUE="" GREEN="" RED="" YELLOW="" NC=""
		print_info() { printf "[INFO] %s\n" "$1"; }
		print_success() { printf "[SUCCESS] %s\n" "$1"; }
		print_error() { printf "[ERROR] %s\n" "$1"; }
		eval "$(sed -n "/^run_with_spinner() {/,/^}/p" "$1")"
		run_with_spinner "Failing fixture" false
	' _ "$source_file" </dev/null) || rc=$?
	[[ "$rc" -ne 0 && "$err_out" == *"[ERROR] Failing fixture failed"* ]] || return 1
	return 0
)
for spinner_file in "$AGENT_SCRIPT_DIR/setup/_common.sh" "$AGENT_SCRIPT_DIR/setup/_runtime_helpers.sh"; do
	if test_run_with_spinner_non_tty_clean "$spinner_file"; then
		print_result "$(basename "$spinner_file"): run_with_spinner writes clean non-TTY status without spinner frames" "PASS"
	else
		print_result "$(basename "$spinner_file"): run_with_spinner writes clean non-TTY status without spinner frames" "FAIL"
	fi
done

# Test (GH#43134): aidevops-update-check.sh deduplicates deploy-refused.advisory
# when _check_auto_update_refusal is already active, and surfaces it when not.
test_update_check_advisory_dedupe() (
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	mkdir -p "$fixture/.aidevops/advisories"
	printf '[advisory:deploy-refused]\n[WARN] Auto-update deployment refused (exit 78): broker mismatch\n' \
		>"$fixture/.aidevops/advisories/deploy-refused.advisory"
	local uncovered="" covered=""
	uncovered=$(HOME="$fixture" bash -c '
		set -euo pipefail
		eval "$(sed -n "/^_advisory_summary() {/,/^}/p; /^_advisory_entry() {/,/^}/p; /^_advisory_top3() {/,/^}/p; /^_advisory_lines() {/,/^}/p" "$1")"
		_advisory_lines "$HOME/.aidevops/advisories" "$HOME/.aidevops/advisories/dismissed.txt" 0 0
	' _ "$AGENT_SCRIPT_DIR/aidevops-update-check.sh")
	covered=$(HOME="$fixture" bash -c '
		set -euo pipefail
		eval "$(sed -n "/^_advisory_summary() {/,/^}/p; /^_advisory_entry() {/,/^}/p; /^_advisory_top3() {/,/^}/p; /^_advisory_lines() {/,/^}/p" "$1")"
		_advisory_lines "$HOME/.aidevops/advisories" "$HOME/.aidevops/advisories/dismissed.txt" 0 1
	' _ "$AGENT_SCRIPT_DIR/aidevops-update-check.sh")
	[[ "$uncovered" == *"[WARN] Auto-update deployment refused (exit 78): broker mismatch"* && -z "$covered" ]] || return 1
	return 0
)
if test_update_check_advisory_dedupe; then
	print_result "aidevops-update-check.sh deduplicates deploy-refused advisory against state notice" "PASS"
else
	print_result "aidevops-update-check.sh deduplicates deploy-refused advisory against state notice" "FAIL"
fi

echo "Structural checks (HELPER=$HELPER):"

if [[ ! -x "$HELPER" ]]; then
	print_result "auto-update-helper.sh exists and executable" "FAIL" \
		"missing at $HELPER"
	exit 1
fi
print_result "auto-update-helper.sh exists and executable" "PASS"

for updater_source in "$HELPER" "$CHECK_LIBRARY"; do
	if grep -Fq -- "fast-forward-current --repo \"\$INSTALL_DIR\" --branch main" "$updater_source" &&
		grep -q -- '--reason aidevops-update --confirm FAST_FORWARD_CANONICAL_BRANCH' "$updater_source"; then
		print_result "$(basename "$updater_source") delegates canonical maintenance" "PASS"
	else
		print_result "$(basename "$updater_source") delegates canonical maintenance" "FAIL"
	fi

	if grep -Fq -- "git -C \"\$INSTALL_DIR\" fetch origin main" "$updater_source" ||
		grep -Fq -- "git -C \"\$INSTALL_DIR\" merge --ff-only" "$updater_source"; then
		print_result "$(basename "$updater_source") avoids direct canonical mutation" "FAIL"
	else
		print_result "$(basename "$updater_source") avoids direct canonical mutation" "PASS"
	fi
done

if grep -q '^cmd_health_check()' "$HELPER"; then
	print_result "cmd_health_check function defined" "PASS"
else
	print_result "cmd_health_check function defined" "FAIL"
fi

if grep -q '^_daemon_is_loaded()' "$SCHEDULER_LIBRARY"; then
	print_result "_daemon_is_loaded helper defined" "PASS"
else
	print_result "_daemon_is_loaded helper defined" "FAIL"
fi

if grep -Fxq "source \"\${SCRIPT_DIR}/auto-update-helper-scheduler.sh\"" "$HELPER"; then
	print_result "orchestrator sources scheduler library" "PASS"
else
	print_result "orchestrator sources scheduler library" "FAIL"
fi

while IFS= read -r scheduler_function; do
	scheduler_function="${scheduler_function%%(*}"
	if grep -Eq "^[[:space:]]*(${scheduler_function}[[:space:]]*\([[:space:]]*\)|function[[:space:]]+${scheduler_function}([[:space:]]|\())" "$HELPER"; then
		print_result "scheduler owns ${scheduler_function}" "FAIL" "duplicate in orchestrator"
	else
		print_result "scheduler owns ${scheduler_function}" "PASS"
	fi
done < <(grep -E '^[a-z_]+\(\) \{' "$SCHEDULER_LIBRARY")

if grep -qE 'health-check\) cmd_health_check' "$HELPER"; then
	print_result "main() dispatches health-check" "PASS"
else
	print_result "main() dispatches health-check" "FAIL"
fi

if grep -qE -- '--idempotent' "$SCHEDULER_LIBRARY"; then
	print_result "cmd_enable accepts --idempotent" "PASS"
else
	print_result "cmd_enable accepts --idempotent" "FAIL"
fi

if grep -q 'health-check' "$HELPER" && grep -q 'idempotent' "$HELPER"; then
	# Help text mentions both
	if grep -q 'health-check' <<<"$("$HELPER" help 2>&1)"; then
		print_result "help text mentions health-check" "PASS"
	else
		print_result "help text mentions health-check" "FAIL"
	fi
fi

# Test (GH#37751): _resolve_status_backend reports systemd when the timer is
# enabled even though detection fell back to cron. Platform-independent.
_resolve_body=$(sed -n '/^_resolve_status_backend() {/,/^}/p' "$HELPER")
_resolve_shim_dir=$(mktemp -d)
cat >"${_resolve_shim_dir}/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$2" in
is-enabled) printf '%s\n' "${FAKE_TIMER_STATE:-disabled}"; [[ "${FAKE_TIMER_STATE:-disabled}" == enabled ]] ;;
is-active) [[ "${3:-}" == --quiet ]] || printf '%s\n' "${FAKE_TIMER_ACTIVE:-inactive}"; [[ "${FAKE_TIMER_ACTIVE:-inactive}" == active ]] ;;
show) printf '%s\n' 'NextElapseUSecRealtime=tomorrow' ;;
esac
EOF
chmod +x "${_resolve_shim_dir}/systemctl"
_resolve_cron=$(PATH="${_resolve_shim_dir}:$PATH" AIDEVOPS_SCHEDULER='' FAKE_TIMER_STATE=enabled bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; ${_resolve_body}; _resolve_status_backend cron")
_resolve_off=$(PATH="${_resolve_shim_dir}:$PATH" AIDEVOPS_SCHEDULER='' FAKE_TIMER_STATE=disabled bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; ${_resolve_body}; _resolve_status_backend cron")
_resolve_active=$(PATH="${_resolve_shim_dir}:$PATH" AIDEVOPS_SCHEDULER='' FAKE_TIMER_ACTIVE=active bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; ${_resolve_body}; _resolve_status_backend cron")
_resolve_explicit=$(PATH="${_resolve_shim_dir}:$PATH" AIDEVOPS_SCHEDULER=cron FAKE_TIMER_STATE=enabled bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; ${_resolve_body}; _resolve_status_backend cron")
_resolve_launchd=$(PATH="${_resolve_shim_dir}:$PATH" AIDEVOPS_SCHEDULER='' FAKE_TIMER_STATE=enabled bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; ${_resolve_body}; _resolve_status_backend launchd")
_status_body=$(sed -n '/^_cmd_status_scheduler() {/,/^}/p' "$HELPER")
_status_output=$(PATH="${_resolve_shim_dir}:$PATH" FAKE_TIMER_ACTIVE=active bash -c "SYSTEMD_UNIT_NAME=aidevops-auto-update; SYSTEMD_SERVICE_DIR=/unused; CRON_MARKER=unused; GREEN=; YELLOW=; NC=; _print_linger_status() { return 0; }; ${_status_body}; _cmd_status_scheduler systemd")
rm -rf "$_resolve_shim_dir"
if [[ "$_resolve_cron" == "systemd" && "$_resolve_off" == "cron" && "$_resolve_active" == "systemd" && "$_resolve_explicit" == "cron" && "$_resolve_launchd" == "launchd" ]]; then
	print_result "status resolves systemd when timer enabled but detection says cron" "PASS"
else
	print_result "status resolves systemd when timer enabled but detection says cron" "FAIL" \
		"got '$_resolve_cron' / '$_resolve_off' / '$_resolve_active' / '$_resolve_explicit' / '$_resolve_launchd'"
fi
if [[ "$_status_output" == *'Status:    disabled'* && "$_status_output" == *'Active:    active'* && "$_status_output" == *'Next fire: tomorrow'* ]]; then
	print_result "systemd status distinguishes active from enabled and shows next fire" "PASS"
else
	print_result "systemd status distinguishes active from enabled and shows next fire" "FAIL" "$_status_output"
fi

# Test (GH#43395): concurrent-update skips record last_scheduler_tick without
# clobbering latched deploy_refused state, and cmd_check clears stale
# daemon-disabled.advisory only when the daemon is loaded (never following symlinks).
test_concurrent_skip_tick_and_advisory_self_heal() (
	local implementation="$1"
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local HOME="$fixture/home"
	local STATE_FILE="$HOME/.aidevops/cache/auto-update-state.json"
	local AIDEVOPS_ADVISORIES_DIR="$HOME/.aidevops/advisories"
	local INSTALL_DIR="$fixture/repo"
	mkdir -p "$HOME/.aidevops/cache" "$AIDEVOPS_ADVISORIES_DIR" "$INSTALL_DIR" "$HOME/.aidevops/agents"
	printf '3.39.450\n' >"$HOME/.aidevops/agents/VERSION"
	printf '{"last_status":"deploy_refused","last_timestamp":"2020-01-01T00:00:00Z","deploy_refusal":{"first_timestamp":"2020-01-01T00:00:00Z","count":2,"target_version":"3.39.453","reason":"broker mismatch","fingerprint":"broker:abc"}}\n' >"$STATE_FILE"
	printf '[WARN] auto-update daemon is not running normally\n' >"$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	# shellcheck source=../auto-update-helper-check.sh
	source "$CHECK_LIBRARY"
	if [[ "$implementation" == orchestrator ]]; then
		eval "$(sed -n '/^_cmd_check_acquire() {/,/^}/p; /^cmd_check() {/,/^}/p' "$HELPER")"
	fi
	log_info() { : "$1"; return 0; }
	log_warn() { : "$1"; return 0; }
	is_feature_enabled() { return 0; }
	is_update_running() { return 0; }
	_daemon_is_loaded() { return 0; }

	# 1. Concurrent skip records last_scheduler_tick in the dedicated tick file
	#    without touching STATE_FILE (never races with deploy_refused writes) and clears advisory.
	local rc=0
	local state_before=""
	state_before=$(<"$STATE_FILE")
	_cmd_check_acquire || rc=$?
	[[ "$rc" -eq 1 ]] || return 1
	[[ "$(<"$STATE_FILE")" == "$state_before" ]] || return 1
	local tick_file="${STATE_FILE%.json}-scheduler-tick.json"
	jq -e '(.last_scheduler_tick | length > 0) and .last_skip_reason == "concurrent_update_running"' "$tick_file" >/dev/null || return 1
	[[ ! -e "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory" ]] || return 1

	# 2. When daemon is NOT loaded, manual check must NOT clear daemon-disabled.advisory.
	printf '[WARN] daemon not installed\n' >"$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	_daemon_is_loaded() { return 1; }
	_auto_update_clear_daemon_disabled_advisory
	[[ -f "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory" ]] || return 1

	# 3. Symlinked daemon-disabled.advisory must never be followed/deleted.
	printf 'target\n' >"$fixture/victim"
	rm -f "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	ln -s "$fixture/victim" "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	_daemon_is_loaded() { return 0; }
	_auto_update_clear_daemon_disabled_advisory
	[[ -L "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory" && -f "$fixture/victim" ]] || return 1

	# 4. Healthy up_to_date cmd_check clears stale regular daemon-disabled.advisory.
	rm -f "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	printf '[WARN] stale advisory\n' >"$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory"
	printf '{"last_status":"up_to_date","last_timestamp":"2020-01-01T00:00:00Z"}\n' >"$STATE_FILE"
	is_update_running() { return 1; }
	acquire_lock() { return 0; }
	release_lock() { return 0; }
	ensure_dirs() { return 0; }
	get_local_version() { printf '3.39.453\n'; }
	get_remote_version() { printf '3.39.453\n'; }
	_cmd_check_git_update() { return 0; }
	_cmd_check_stale_agent_redeploy() { return 0; }
	run_freshness_checks() { return 0; }
	update_state() { _auto_update_write_state "$@"; }
	cmd_check || return 1
	[[ ! -e "$AIDEVOPS_ADVISORIES_DIR/daemon-disabled.advisory" ]] || return 1
	return 0
)
for implementation in library orchestrator; do
	if test_concurrent_skip_tick_and_advisory_self_heal "$implementation"; then
		print_result "$implementation: GH#43395 concurrent skip records scheduler tick without clobbering refusal and self-heals advisory" "PASS"
	else
		print_result "$implementation: GH#43395 concurrent skip records scheduler tick without clobbering refusal and self-heals advisory" "FAIL"
	fi
done

# Skip platform-specific runtime tests on non-macOS for now: the launchctl
# stub model is macOS-shaped. The structural checks above cover the
# correctness of the function definitions; runtime tests below only run
# on Darwin.
if [[ "$(uname -s)" != "Darwin" ]]; then
	echo ""
	echo "Skipping runtime tests (Darwin-only — launchctl stub path)."
	echo ""
	echo "Tests run: $TESTS_RUN, failed: $TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]] && exit 0 || exit 1
fi

# ---------------------------------------------------------------------------
# Runtime behaviour tests (Darwin only).
# ---------------------------------------------------------------------------
echo ""
echo "Runtime behaviour tests (Darwin):"

# Test 1: not installed → exit 2
rc=0
_run_in_sandbox unloaded none health-check --quiet || rc=$?
if [[ "$rc" -eq 2 ]]; then
	print_result "health-check exits 2 when daemon not installed" "PASS"
else
	print_result "health-check exits 2 when daemon not installed" "FAIL" \
		"got rc=$rc, expected 2"
fi

# Test 2: loaded, no state → exit 0 (fresh install path)
rc=0
_run_in_sandbox loaded none health-check --quiet || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "health-check exits 0 when loaded with no state file" "PASS"
else
	print_result "health-check exits 0 when loaded with no state file" "FAIL" \
		"got rc=$rc, expected 0"
fi

# Test 3: loaded, fresh state → exit 0
rc=0
_run_in_sandbox loaded fresh health-check --quiet || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "health-check exits 0 when state is fresh" "PASS"
else
	print_result "health-check exits 0 when state is fresh" "FAIL" \
		"got rc=$rc, expected 0"
fi

# Test 4: loaded, stale state → exit 1
rc=0
_run_in_sandbox loaded stale health-check --quiet || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "health-check exits 1 when state is stale" "PASS"
else
	print_result "health-check exits 1 when state is stale" "FAIL" \
		"got rc=$rc, expected 1"
fi

# Test 4b (GH#43395): loaded, stale last_timestamp but fresh last_scheduler_tick → exit 0
rc=0
_run_in_sandbox loaded stale_with_fresh_tick health-check --quiet || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "GH#43395 health-check exits 0 when last_scheduler_tick is fresh despite stale last_timestamp" "PASS"
else
	print_result "GH#43395 health-check exits 0 when last_scheduler_tick is fresh despite stale last_timestamp" "FAIL" \
		"got rc=$rc, expected 0"
fi

# Test 5: loaded, garbage state → exit 1
rc=0
_run_in_sandbox loaded garbage health-check --quiet || rc=$?
if [[ "$rc" -eq 1 ]]; then
	print_result "health-check exits 1 when state is garbage" "PASS"
else
	print_result "health-check exits 1 when state is garbage" "FAIL" \
		"got rc=$rc, expected 1"
fi

# Test 6: --quiet produces no stderr
rc=0
_run_in_sandbox unloaded none health-check --quiet || rc=$?
if [[ ! -s /tmp/last-stderr ]]; then
	print_result "health-check --quiet suppresses stderr" "PASS"
else
	print_result "health-check --quiet suppresses stderr" "FAIL" \
		"stderr was: $(cat /tmp/last-stderr)"
fi
rm -f /tmp/last-stderr

# Test 7: enable --idempotent succeeds when loaded
# The stubbed launchctl says loaded. On launchd the idempotent path compares
# the generated plist and refreshes only on drift (GH#40815); inside the
# sandbox that writes only under the sandbox HOME and exits 0.
rc=0
_run_in_sandbox loaded none enable --idempotent || rc=$?
if [[ "$rc" -eq 0 ]]; then
	print_result "enable --idempotent exits 0 when daemon already loaded" "PASS"
else
	print_result "enable --idempotent exits 0 when daemon already loaded" "FAIL" \
		"got rc=$rc"
fi

# Test 8 (GH#42570): deploy_refused stays preserved while deployed VERSION is stale
# and aidevops-update-check.sh surfaces AUTO_UPDATE_DEPLOY_REFUSED at session start.
test_deploy_refused_persists_and_surfaces() (
	local fixture
	fixture=$(mktemp -d)
	trap 'rm -rf "$fixture"' EXIT
	local HOME="$fixture"
	local STATE_FILE="$fixture/state.json"
	local INSTALL_DIR="$fixture/repo"
	mkdir -p "$HOME/.aidevops/agents" "$INSTALL_DIR"
	printf '3.39.390\n' >"$HOME/.aidevops/agents/VERSION"
	printf '{"last_status":"deploy_refused","last_reason":"Refusing incompatible source-access runtime deployment"}\n' >"$STATE_FILE"
	# shellcheck source=../auto-update-helper-check.sh
	source "$AGENT_SCRIPT_DIR/auto-update-helper-check.sh"
	_state_has_unresolved_deploy_refusal "3.39.393" || return 1
	printf '3.39.393\n' >"$HOME/.aidevops/agents/VERSION"
	if _state_has_unresolved_deploy_refusal "3.39.393"; then
		return 1
	fi
	local notice=""
	notice=$(AIDEVOPS_AUTO_UPDATE_STATE_FILE="$STATE_FILE" bash -c '
		set -euo pipefail
		eval "$(sed -n "/^_check_auto_update_refusal() {/,/^}/p" "'"${AGENT_SCRIPT_DIR}"'/aidevops-update-check.sh")"
		_check_auto_update_refusal
	')
	[[ "$notice" == "AUTO_UPDATE_DEPLOY_REFUSED: Refusing incompatible source-access runtime deployment" ]] || return 1
	return 0
)
if test_deploy_refused_persists_and_surfaces; then
	print_result "deploy_refused persists across stale checks and surfaces in aidevops-update-check.sh" "PASS"
else
	print_result "deploy_refused persists across stale checks and surfaces in aidevops-update-check.sh" "FAIL"
fi

echo ""
echo "Tests run: $TESTS_RUN, failed: $TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] && exit 0 || exit 1
