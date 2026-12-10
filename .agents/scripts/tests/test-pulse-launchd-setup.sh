#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#31668: source-backed Pulse installer/launchd regression tests. No live jobs.
set -euo pipefail

TEST_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEST_REPO_ROOT="$(cd "$TEST_SCRIPT_DIR/../../.." && pwd)"
TESTS_RUN=0
TESTS_FAILED=0

setup_fixture() {
	HOME=$(mktemp -d)
	export HOME
	trap 'rm -rf "$HOME"' EXIT
	mkdir -p "$HOME/.aidevops/agents/scripts" "$HOME/.aidevops/logs" "$HOME/Library/LaunchAgents"
	touch "$HOME/.aidevops/agents/scripts/pulse-wrapper.sh"
	# shellcheck source=../setup/_scheduler_runtime.sh
	source "$TEST_REPO_ROOT/.agents/scripts/setup/_scheduler_runtime.sh"
	# shellcheck source=../setup/modules/schedulers-pulse.sh
	source "$TEST_REPO_ROOT/.agents/scripts/setup/modules/schedulers-pulse.sh"
	# shellcheck source=../pulse-lifecycle-helper.sh
	source "$TEST_REPO_ROOT/.agents/scripts/pulse-lifecycle-helper.sh"
	NON_INTERACTIVE=true
	# GH#41204: the stubbed launchctl has no domain-level `print`; force the
	# GUI-domain probe so tests exercise registration, not domain detection.
	export AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE=1
	AIDEVOPS_PULSE_OS_NAME=Darwin
	TEST_LABEL=com.aidevops.aidevops-supervisor-pulse
	TEST_CONSENT=true
	TEST_DISABLED=true
	TEST_LOADED=false
	TEST_FAIL_ENABLE=false
	TEST_FAIL_BOOTSTRAP=false
	TEST_BOOTSTRAP_NOOP=false
	TEST_LOAD_NOOP=false
	TEST_EVENTS="$HOME/events"
	: >"$TEST_EVENTS"
	# GH#41252: daemon-twin fixtures. The daemon dir override is set per test
	# so existing GUI-domain tests keep their exact behaviour.
	TEST_DAEMON_LOADED=false
	TEST_DAEMON_LOADED_TARGETS=""
	TEST_DAEMON_BOOTSTRAP_FAIL=false
	TEST_DAEMON_BOOTOUT_FAIL=false
	TEST_SUDO_CACHED=true
	TEST_DAEMON_DIR="$HOME/LaunchDaemons"
	mkdir -p "$TEST_DAEMON_DIR"
	: >"$HOME/sudo.log"
	: >"$HOME/daemon-events"
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	export AIDEVOPS_LAUNCHD_DAEMON_USER=tester
	TEST_DAEMON_LABEL="${TEST_LABEL}.tester"
	TEST_PLIST="$HOME/Library/LaunchAgents/$TEST_LABEL.plist"
	printf 'fixture plist\n' >"$TEST_PLIST"
	print_info() {
		printf '%s\n' "$*"
		return 0
	}
	print_warning() {
		printf '%s\n' "$*"
		return 0
	}
	print_error() {
		printf '%s\n' "$*"
		return 0
	}
	_resolve_pulse_consent() {
		printf '%s' "$TEST_CONSENT"
		return 0
	}
	_schedulers_record_template_hash() { return 0; }
	_resolve_pulse_runtime_binary() { return 0; }
	_pulse_runtime_pin_preserves_scheduler() { return 1; }
	_is_pulse_installed() { [[ "$TEST_LOADED" == true ]]; }
	_generate_pulse_plist_content() {
		printf 'fixture plist'
		return 0
	}
	_read_pulse_interval_seconds() {
		printf '120'
		return 0
	}
	_log_plist_env_overrides() { return 0; }
	_uninstall_pulse() {
		printf 'uninstall\n' >>"$TEST_EVENTS"
		return 0
	}
	return 0
}

# GH#41252: stubbed sudo. Records every call, then performs the privileged
# operations the daemon-twin code uses against the fixture directory.
sudo() {
	printf 'sudo %s\n' "$*" >>"$HOME/sudo.log"
	[[ "${1:-}" != -n ]] || shift
	case "${1:-}" in
	true) [[ "$TEST_SUDO_CACHED" == true ]] ;;
	install) cp "${@: -2:1}" "${@: -1}" ;;
	launchctl)
		shift
		launchctl "$@"
		;;
	rm) command rm "${@:2}" ;;
	*) return 1 ;;
	esac
}

launchctl() {
	# GH#41252: system-domain (LaunchDaemon twin) calls keep separate per-target state.
	if [[ "${2:-}" == system || "${2:-}" == system/* || "${3:-}" == system/* ]]; then
		printf 'launchctl %s\n' "$*" >>"$HOME/daemon-events"
		local target="${2:-}"
		if [[ "$1" == kickstart && "${2:-}" == -k ]]; then
			target="${3:-}"
		fi
		case "$1" in
		print)
			if [[ -n "$TEST_DAEMON_LOADED_TARGETS" ]]; then
				[[ " ${TEST_DAEMON_LOADED_TARGETS} " == *" ${target} "* ]] || return 1
			else
				[[ "$TEST_DAEMON_LOADED" == true ]] || return 1
			fi
			;;
		bootstrap)
			[[ "$TEST_DAEMON_BOOTSTRAP_FAIL" == false ]] || return 1
			local plist_file="${3:-}"
			local boot_label=""
			boot_label=$(basename "$plist_file" .plist)
			TEST_DAEMON_LOADED=true
			if [[ " ${TEST_DAEMON_LOADED_TARGETS} " != *" system/${boot_label} "* ]]; then
				TEST_DAEMON_LOADED_TARGETS="${TEST_DAEMON_LOADED_TARGETS} system/${boot_label}"
			fi
			;;
		bootout)
			[[ "$TEST_DAEMON_BOOTOUT_FAIL" == false ]] || return 1
			TEST_DAEMON_LOADED_TARGETS=" ${TEST_DAEMON_LOADED_TARGETS} "
			TEST_DAEMON_LOADED_TARGETS="${TEST_DAEMON_LOADED_TARGETS// ${target} / }"
			TEST_DAEMON_LOADED_TARGETS="${TEST_DAEMON_LOADED_TARGETS# }"
			TEST_DAEMON_LOADED_TARGETS="${TEST_DAEMON_LOADED_TARGETS% }"
			[[ -n "$TEST_DAEMON_LOADED_TARGETS" ]] || TEST_DAEMON_LOADED=false
			;;
		kickstart)
			[[ "$TEST_DAEMON_LOADED" == true ]] || return 1
			;;
		esac
		return 0
	fi
	printf '%s\n' "$1" >>"$TEST_EVENTS"
	case "$1" in
	enable)
		[[ "$TEST_FAIL_ENABLE" == false ]] || return 1
		TEST_DISABLED=false
		;;
	list)
		[[ "$TEST_LOADED" == false ]] || printf '%s\n' "$TEST_LABEL"
		;;
	print)
		[[ "$TEST_LOADED" == true ]] || return 1
		printf 'state = waiting\n'
		;;
	print-disabled) printf '"%s" => %s\n' "$TEST_LABEL" "$TEST_DISABLED" ;;
	load)
		# Legacy load may succeed without registering a disabled service.
		if [[ "$TEST_DISABLED" == false && "$TEST_LOAD_NOOP" == false ]]; then
			TEST_LOADED=true
		fi
		;;
	bootstrap)
		[[ "$TEST_DISABLED" == false && "$TEST_FAIL_BOOTSTRAP" == false ]] || return 1
		[[ "$TEST_BOOTSTRAP_NOOP" == true ]] || TEST_LOADED=true
		;;
	unload | bootout) TEST_LOADED=false ;;
	*) return 1 ;;
	esac
	return 0
}

test_disabled_converges() {
	setup_supervisor_pulse Darwin || return 1
	[[ "$TEST_DISABLED" == false && "$TEST_LOADED" == true && "$PULSE_ENABLED" == true ]] || return 1
	local first_mutation
	first_mutation=$(awk '/^(enable|load|bootstrap)$/ {print; exit}' "$TEST_EVENTS")
	[[ "$first_mutation" == enable ]]
}

test_disabled_loaded_preserves_timing() {
	TEST_LOADED=true
	setup_supervisor_pulse Darwin || return 1
	[[ "$TEST_DISABLED" == false && "$PULSE_ENABLED" == true ]] || return 1
	! grep -Eq '^(unload|bootout|bootstrap|load|kickstart)$' "$TEST_EVENTS"
}

test_repeat_preserves_timing() {
	test_disabled_converges || return 1
	: >"$TEST_EVENTS"
	setup_supervisor_pulse Darwin || return 1
	! grep -Eq '^(unload|bootout|bootstrap|load|kickstart)$' "$TEST_EVENTS"
}

test_load_noop_bootstraps() {
	TEST_LOAD_NOOP=true
	test_disabled_converges || return 1
	grep -q '^bootstrap$' "$TEST_EVENTS"
}

test_enable_failure() {
	TEST_FAIL_ENABLE=true
	PULSE_ENABLED=true
	if setup_supervisor_pulse Darwin; then return 1; fi
	[[ "$PULSE_ENABLED" == false && "$TEST_DISABLED" == true ]] || return 1
	! grep -Eq '^(load|bootstrap)$' "$TEST_EVENTS"
}

test_bootstrap_failure_retry() {
	TEST_LOAD_NOOP=true
	TEST_FAIL_BOOTSTRAP=true
	if setup_supervisor_pulse Darwin; then return 1; fi
	[[ "$PULSE_ENABLED" == false && "$TEST_LOADED" == false ]] || return 1
	TEST_FAIL_BOOTSTRAP=false
	test_disabled_converges
}

test_bootstrap_noop_fails() {
	TEST_LOAD_NOOP=true
	TEST_BOOTSTRAP_NOOP=true
	if setup_supervisor_pulse Darwin; then return 1; fi
	[[ "$PULSE_ENABLED" == false && "$TEST_LOADED" == false ]]
}

test_consent_false() {
	TEST_CONSENT=false
	setup_supervisor_pulse Darwin || return 1
	[[ "$PULSE_ENABLED" == false && "$TEST_DISABLED" == true ]] || return 1
	! grep -Eq '^(enable|load|bootstrap)$' "$TEST_EVENTS"
}

test_consent_false_cleanup() {
	TEST_LOADED=true
	test_consent_false || return 1
	grep -q '^uninstall$' "$TEST_EVENTS"
}

test_stop_wins() {
	touch "$HOME/.aidevops/logs/pulse-session.stop"
	setup_supervisor_pulse Darwin || return 1
	[[ "$PULSE_ENABLED" == false && "$TEST_DISABLED" == true ]] || return 1
	[[ -f "$HOME/.aidevops/logs/pulse-session.stop" ]] || return 1
	! grep -Eq '^(enable|load|bootstrap)$' "$TEST_EVENTS"
}

test_disabled_parser() {
	local state
	for state in true disabled; do
		TEST_DISABLED="$state"
		_pulse_launchd_supervisor_disabled || return 1
	done
	for state in false enabled; do
		TEST_DISABLED="$state"
		if _pulse_launchd_supervisor_disabled; then return 1; fi
	done
	TEST_DISABLED=disabled
	TEST_LABEL=com.aidevops.aidevops-supervisor-pulse-watchdog
	if _pulse_launchd_supervisor_disabled; then return 1; fi
	return 0
}

test_failure_does_not_report_enabled() {
	TEST_LOAD_NOOP=true
	TEST_FAIL_BOOTSTRAP=true
	if setup_supervisor_pulse Darwin >"$HOME/setup-output" 2>&1; then return 1; fi
	grep -q 'retry aidevops setup --scope pulse' "$HOME/setup-output" || return 1
	! grep -Eq 'Supervisor pulse (enabled|updated)' "$HOME/setup-output"
}

# GH#41204: headless Mac (no gui/<uid> domain) must fail loudly, never mutate
# launchd state, and never report the pulse as enabled.
test_no_gui_domain_fails_loud() {
	AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE=0
	TEST_DISABLED=false
	if setup_supervisor_pulse Darwin >"$HOME/setup-output" 2>&1; then return 1; fi
	[[ "$PULSE_ENABLED" == false && "$TEST_LOADED" == false ]] || return 1
	grep -q 'no launchd GUI domain for uid' "$HOME/setup-output" || return 1
	grep -q 'has no GUI (Aqua) login session' "$HOME/setup-output" || return 1
	! grep -Eq '^(enable|load|bootstrap)$' "$TEST_EVENTS"
}

# GH#41204: a legacy load that exits 0 without registering the job must not be
# reported as success; the bootstrap error is surfaced instead.
test_shared_loader_verifies_registration() {
	TEST_DISABLED=false
	TEST_LOAD_NOOP=true
	TEST_BOOTSTRAP_NOOP=true
	AIDEVOPS_LAUNCHD_LOAD_RETRY_SECONDS=0
	if _launchd_load_agent "$TEST_LABEL" "$TEST_PLIST" >"$HOME/load-output" 2>&1; then return 1; fi
	grep -q "is not registered in gui/" "$HOME/load-output" || return 1
	TEST_BOOTSTRAP_NOOP=false
	_launchd_load_agent "$TEST_LABEL" "$TEST_PLIST" >"$HOME/load-output" 2>&1 || return 1
	[[ "$TEST_LOADED" == true ]]
}

test_reconcile_respects_stop() {
	touch "$HOME/.aidevops/logs/pulse-session.stop"
	_PULSE_AGENTS_DIR="$TEST_REPO_ROOT/.agents"
	AIDEVOPS_RUNTIME_TRANSITION_LOCK_DIR="$HOME/runtime-lock"
	AIDEVOPS_PULSE_MANAGED_ENABLED=true
	TEST_DISABLED=false
	_pulse_refresh_active_runtime() { return 0; }
	_stop_reconciliation_processes() {
		printf 'stop\n' >>"$TEST_EVENTS"
		return 0
	}
	_pulse_reconciliation_pids_raw() { return 0; }
	_pulse_start_managed() {
		printf 'start\n' >>"$TEST_EVENTS"
		return 1
	}
	_reconcile_managed || return 1
	grep -q '^stop$' "$TEST_EVENTS" || return 1
	[[ ! -d "$AIDEVOPS_RUNTIME_TRANSITION_LOCK_DIR" ]] || return 1
	! grep -q '^start$' "$TEST_EVENTS"
}

# GH#37888: runtime-env.sh renders every service PATH, so editing it must
# change the scheduler template hash that drives installed-unit drift repair.
test_template_hash_covers_runtime_env() {
	local scripts="$HOME/hash-fixture/.agents/scripts" before="" after=""
	mkdir -p "$scripts/setup/modules" || return 1
	cp "$TEST_REPO_ROOT/.agents/scripts/setup/modules/"schedulers*.sh "$scripts/setup/modules/" || return 1
	cp "$TEST_REPO_ROOT/.agents/scripts/setup/_scheduler_runtime.sh" "$scripts/setup/" || return 1
	cp "$TEST_REPO_ROOT/.agents/scripts/runtime-env.sh" "$scripts/" || return 1
	# shellcheck source=../setup/modules/schedulers-template-hash.sh
	source "$scripts/setup/modules/schedulers-template-hash.sh" || return 1
	before=$(scheduler_template_hash "$scripts/setup/modules") || return 1
	printf '# path order change\n' >>"$scripts/runtime-env.sh"
	after=$(scheduler_template_hash "$scripts/setup/modules") || return 1
	[[ -n "$before" && "$before" != "$after" ]]
}

# --- GH#41252: opt-in headless system LaunchDaemon twins ---------------------

# Minimal LaunchAgent plist shaped like the real scheduler templates.
_twin_plist_fixture() {
	cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>${TEST_LABEL}</string>
	<key>ProgramArguments</key>
	<array>
		<string>/bin/bash</string>
	</array>
	<key>EnvironmentVariables</key>
	<dict>
		<key>PATH</key>
		<string>/usr/bin:/bin</string>
		<key>HOME</key>
		<string>${HOME}</string>
	</dict>
</dict>
</plist>
PLIST
	return 0
}

_twin_enable_headless() {
	export AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE=0
	export AIDEVOPS_LAUNCHD_DAEMON_DIR="$TEST_DAEMON_DIR"
	TEST_DISABLED=false
	return 0
}

_twin_sudo_calls() {
	grep -c . "$HOME/sudo.log" || true
	return 0
}

test_daemon_twin_installs_after_optin() {
	_twin_enable_headless
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	local content daemon_plist="$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist"
	content=$(_twin_plist_fixture)
	_launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1 || return 1
	[[ -f "$daemon_plist" ]] || return 1
	grep -q "<key>UserName</key>" "$daemon_plist" || return 1
	grep -q "<string>tester</string>" "$daemon_plist" || return 1
	grep -q "<string>${TEST_DAEMON_LABEL}</string>" "$daemon_plist" || return 1
	[[ "$TEST_DAEMON_LOADED" == true ]] || return 1
	grep -q "^launchctl bootstrap system $daemon_plist\$" "$HOME/daemon-events" || return 1
	grep -q "install -o root -g wheel -m 644" "$HOME/sudo.log" || return 1
	# The LaunchAgent copy must be gone and the GUI domain untouched.
	[[ ! -e "$TEST_PLIST" ]] || return 1
	! grep -Eq '^(load|bootstrap|enable)$' "$TEST_EVENTS" || return 1
	[[ "$(launchd_daemon_status_text "$TEST_LABEL")" == "running (system LaunchDaemon as tester)" ]]
}

test_daemon_twin_skips_agent_and_needs_no_sudo_when_unchanged() {
	test_daemon_twin_installs_after_optin || return 1
	local content calls
	content=$(_twin_plist_fixture)
	calls=$(_twin_sudo_calls)
	# A GUI login appears later and the opt-in flag is gone: the twin still
	# owns the job, the LaunchAgent is not recreated and sudo is not called.
	export AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE=1
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	_launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1 || return 1
	[[ ! -e "$TEST_PLIST" ]] || return 1
	[[ "$(_twin_sudo_calls)" == "$calls" ]] || return 1
	! grep -Eq '^(load|bootstrap)$' "$TEST_EVENTS"
}

test_daemon_twin_stale_without_optin_never_sudos() {
	test_daemon_twin_installs_after_optin || return 1
	local content calls
	content="$(_twin_plist_fixture)
<!-- changed -->"
	calls=$(_twin_sudo_calls)
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	if _launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1; then return 1; fi
	[[ "$(_twin_sudo_calls)" == "$calls" ]] || return 1
	grep -q 'AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1' "$HOME/out"
}

test_daemon_twin_requires_optin() {
	_twin_enable_headless
	local content
	content=$(_twin_plist_fixture)
	# NON_INTERACTIVE=true and no flag: no prompt, no sudo, loud failure.
	if _launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1; then return 1; fi
	[[ ! -s "$HOME/sudo.log" ]] || return 1
	[[ ! -e "$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist" ]] || return 1
	grep -q 'has no GUI (Aqua) login session' "$HOME/out" || return 1
	grep -q 'AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1' "$HOME/out" || return 1
	# An explicit refusal behaves the same.
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=0
	if _launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1; then return 1; fi
	[[ ! -s "$HOME/sudo.log" ]]
}

test_desktop_account_never_sudos() {
	export AIDEVOPS_LAUNCHD_DAEMON_DIR="$TEST_DAEMON_DIR"
	TEST_DISABLED=false
	local content
	content=$(_twin_plist_fixture)
	# Even with the opt-in flag set, a GUI domain keeps the LaunchAgent path.
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	_launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1 || return 1
	[[ ! -s "$HOME/sudo.log" ]] || return 1
	[[ ! -e "$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist" ]] || return 1
	[[ "$TEST_LOADED" == true && -f "$TEST_PLIST" ]]
}

test_daemon_twin_refuses_root_user() {
	_twin_enable_headless
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	export AIDEVOPS_LAUNCHD_DAEMON_USER=root
	local content
	content=$(_twin_plist_fixture)
	if _launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1; then return 1; fi
	[[ ! -s "$HOME/sudo.log" ]] || return 1
	grep -q "refusing a daemon twin that runs as 'root'" "$HOME/out"
}

test_daemon_twin_remove_on_disable() {
	test_daemon_twin_installs_after_optin || return 1
	local daemon_plist="$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist"
	# Without sudo permission the twin stays and the manual command is shown.
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	if _launchd_remove_daemon_twin "$TEST_LABEL" >"$HOME/out" 2>&1; then return 1; fi
	[[ -f "$daemon_plist" ]] || return 1
	grep -q "sudo launchctl bootout system/${TEST_DAEMON_LABEL}" "$HOME/out" || return 1
	# With permission both the registration and the plist are removed.
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	_launchd_remove_daemon_twin "$TEST_LABEL" >"$HOME/out" 2>&1 || return 1
	[[ ! -e "$daemon_plist" && "$TEST_DAEMON_LOADED" == false ]] || return 1
	grep -q "^launchctl bootout system/${TEST_DAEMON_LABEL}\$" "$HOME/daemon-events"
}

test_daemon_twin_pulse_install() {
	_twin_enable_headless
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	_generate_pulse_plist_content() {
		_twin_plist_fixture
		return 0
	}
	setup_supervisor_pulse Darwin >"$HOME/out" 2>&1 || return 1
	[[ "$PULSE_ENABLED" == true && "$TEST_DAEMON_LOADED" == true ]] || return 1
	[[ -f "$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist" ]] || return 1
	! grep -Eq '^(enable|load|bootstrap)$' "$TEST_EVENTS"
}

test_daemon_twin_account_isolation() {
	_twin_enable_headless
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	export AIDEVOPS_LAUNCHD_DAEMON_USER=alice
	local content alice_plist="$TEST_DAEMON_DIR/${TEST_LABEL}.alice.plist"
	content=$(_twin_plist_fixture)
	_launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1 || return 1
	[[ -f "$alice_plist" ]] || return 1
	# Switch to a desktop account bob: alice's daemon must not affect bob's
	# detection, target selection, or GUI LaunchAgent setup.
	export AIDEVOPS_LAUNCHD_DAEMON_USER=bob
	export AIDEVOPS_LAUNCHD_DOMAIN_AVAILABLE=1
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	if launchd_daemon_twin_installed "$TEST_LABEL"; then return 1; fi
	if launchd_daemon_registered "$TEST_LABEL"; then return 1; fi
	if launchd_daemon_mode "$TEST_LABEL"; then return 1; fi
	[[ "$(_pulse_launchd_target "$TEST_LABEL")" == "$(launchd_domain)/${TEST_LABEL}" ]] || return 1
	local calls
	calls=$(_twin_sudo_calls)
	_launchd_install_if_changed "$TEST_LABEL" "$TEST_PLIST" "$content" >"$HOME/out" 2>&1 || return 1
	[[ "$(_twin_sudo_calls)" == "$calls" && -f "$alice_plist" && "$TEST_LOADED" == true ]] || return 1
	# Defence in depth: refuse overwriting or removing a plist owned by another UserName.
	cp "$alice_plist" "$TEST_DAEMON_DIR/${TEST_LABEL}.bob.plist"
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	if launchd_daemon_install "$TEST_LABEL" "$TEST_PLIST"; then return 1; fi
	grep -q "owned by 'alice'" <<<"$LAUNCHD_DAEMON_LAST_ERROR" || return 1
	if launchd_daemon_remove "$TEST_LABEL"; then return 1; fi
	grep -q "owned by 'alice'" <<<"$LAUNCHD_DAEMON_LAST_ERROR" || return 1
	[[ -f "$TEST_DAEMON_DIR/${TEST_LABEL}.bob.plist" ]]
}

test_daemon_twin_bootout_failure_retains_plist() {
	test_daemon_twin_installs_after_optin || return 1
	local daemon_plist="$TEST_DAEMON_DIR/$TEST_DAEMON_LABEL.plist"
	TEST_DAEMON_BOOTOUT_FAIL=true
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	if launchd_daemon_remove "$TEST_LABEL"; then return 1; fi
	[[ -f "$daemon_plist" && "$TEST_DAEMON_LOADED" == true ]] || return 1
	grep -q "remains registered" <<<"$LAUNCHD_DAEMON_LAST_ERROR"
}

test_pulse_unregistered_daemon_plist_diagnosed() {
	test_daemon_twin_installs_after_optin || return 1
	TEST_DAEMON_LOADED=false
	TEST_DAEMON_LOADED_TARGETS=""
	[[ "$(_pulse_launchd_target "$TEST_LABEL")" == "system/${TEST_DAEMON_LABEL}" ]] || return 1
	_start_activated_runtime() {
		printf 'unmanaged\n' >>"$TEST_EVENTS"
		return 0
	}
	if _pulse_start_managed >"$HOME/out" 2>&1; then return 1; fi
	grep -q "not registered" "$HOME/out" || return 1
	! grep -q '^unmanaged$' "$TEST_EVENTS" || return 1
	! grep -q '^kickstart$' "$TEST_EVENTS"
}

test_pulse_reconcile_defers_daemon_without_sudo() {
	test_daemon_twin_installs_after_optin || return 1
	_PULSE_AGENTS_DIR="$TEST_REPO_ROOT/.agents"
	AIDEVOPS_RUNTIME_TRANSITION_LOCK_DIR="$HOME/runtime-lock"
	AIDEVOPS_PULSE_MANAGED_ENABLED=true
	_pulse_refresh_active_runtime() { return 0; }
	_pulse_runtime_bundle_id() {
		printf 'bundle-test\n'
		return 0
	}
	_pulse_pids() { return 0; }
	_pulse_async_housekeeping_pid() { return 1; }
	_stop_reconciliation_processes() {
		printf 'stop:%s\n' "${1:-all}" >>"$TEST_EVENTS"
		return 0
	}
	_start_activated_runtime() {
		printf 'unmanaged\n' >>"$TEST_EVENTS"
		return 1
	}
	# Case 1: no opt-in flag — reconcile defers before stopping Pulse, zero sudo.
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	local calls
	calls=$(_twin_sudo_calls)
	_reconcile_managed >"$HOME/out" 2>&1 || return 1
	[[ "$(_twin_sudo_calls)" == "$calls" ]] || return 1
	grep -q "Deferring Pulse activation to registered system LaunchDaemon system/${TEST_DAEMON_LABEL}" "$HOME/out" || return 1
	grep -q '^stop:standalone-merge$' "$TEST_EVENTS" || return 1
	! grep -q '^stop:all$' "$TEST_EVENTS" || return 1
	! grep -q '^unmanaged$' "$TEST_EVENTS" || return 1
	# Case 2: explicit opt-in but uncached non-interactive sudo — still defers cleanly.
	export AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS=1
	TEST_SUDO_CACHED=false
	: >"$TEST_EVENTS"
	_reconcile_managed >"$HOME/out" 2>&1 || return 1
	grep -q '^stop:standalone-merge$' "$TEST_EVENTS" || return 1
	! grep -q '^stop:all$' "$TEST_EVENTS" || return 1
	! grep -q "launchctl kickstart" "$HOME/daemon-events"
}

test_uninstall_retains_daemon_without_gui_false_success() {
	test_daemon_twin_installs_after_optin || return 1
	# shellcheck source=../setup/modules/schedulers-linux.sh
	source "$TEST_REPO_ROOT/.agents/scripts/setup/modules/schedulers-linux.sh"
	unset AIDEVOPS_LAUNCHD_HEADLESS_DAEMONS
	: >"$TEST_EVENTS"
	_uninstall_pulse Darwin "$TEST_LABEL" >"$HOME/out" 2>&1 || return 1
	grep -q "remains installed" "$HOME/out" || return 1
	! grep -q "launchd agent removed" "$HOME/out" || return 1
	! grep -q '^unload$' "$TEST_EVENTS"
}

test_daemon_render_adds_user_path_home() {
	local src="$HOME/bare.plist" out="$HOME/rendered.plist" path_dirs
	printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<plist version="1.0"><dict>' \
		'<key>Label</key><string>x.y</string>' '</dict></plist>' >"$src"
	if ! declare -F aidevops_service_path >/dev/null 2>&1; then
		# shellcheck source=../runtime-env.sh
		source "$TEST_REPO_ROOT/.agents/scripts/runtime-env.sh" || return 1
	fi
	path_dirs=$(aidevops_service_path "/usr/bin:/bin")
	launchd_daemon_render_plist "$src" tester "$HOME" "$path_dirs" >"$out" || return 1
	grep -q '<key>UserName</key><string>tester</string>' "$out" || return 1
	grep -q '<key>EnvironmentVariables</key>' "$out" || return 1
	grep -q "<key>HOME</key>" "$out" || return 1
	grep -q '<string>x.y</string>' "$out" || return 1
	launchd_daemon_render_plist "$src" tester "$HOME" "$path_dirs" "x.y.tester" >"$out" || return 1
	grep -q '<key>Label</key><string>x.y.tester</string>' "$out" || return 1
	# The rendered PATH is the full service PATH, verbatim.
	grep -qF "<string>${path_dirs}</string>" "$out" || return 1
	# GH#41204 residual: setup symlinks the keg-only setsid into the Homebrew
	# bin dir, and the daemon PATH fallback (appended on macOS, where the dir
	# exists) must keep that dir.
	[[ "$AIDEVOPS_DAEMON_PATH_FALLBACK" == */opt/homebrew/bin* ]] || return 1
	# An EnvironmentVariables block missing PATH/HOME gains both.
	printf '%s\n' '<plist version="1.0">' '<dict>' '	<key>EnvironmentVariables</key>' '	<dict>' \
		'		<key>FOO</key>' '		<string>1</string>' '	</dict>' '</dict>' '</plist>' >"$src"
	launchd_daemon_render_plist "$src" tester "$HOME" "$path_dirs" >"$out" || return 1
	grep -q '<key>PATH</key>' "$out" && grep -q '<key>HOME</key>' "$out" && grep -q '<key>FOO</key>' "$out" || return 1
	# Content with no top-level dict cannot be rendered.
	printf 'fixture plist\n' >"$src"
	if launchd_daemon_render_plist "$src" tester "$HOME" "$path_dirs" >"$out"; then return 1; fi
	return 0
}

main() {
	local test_name output
	for test_name in test_disabled_converges test_disabled_loaded_preserves_timing \
		test_repeat_preserves_timing test_load_noop_bootstraps test_enable_failure \
		test_bootstrap_failure_retry test_bootstrap_noop_fails test_consent_false \
		test_consent_false_cleanup test_stop_wins test_disabled_parser \
		test_failure_does_not_report_enabled test_no_gui_domain_fails_loud \
		test_shared_loader_verifies_registration test_reconcile_respects_stop \
		test_template_hash_covers_runtime_env \
		test_daemon_twin_installs_after_optin \
		test_daemon_twin_skips_agent_and_needs_no_sudo_when_unchanged \
		test_daemon_twin_stale_without_optin_never_sudos test_daemon_twin_requires_optin \
		test_desktop_account_never_sudos test_daemon_twin_refuses_root_user \
		test_daemon_twin_remove_on_disable test_daemon_twin_pulse_install \
		test_daemon_twin_account_isolation test_daemon_twin_bootout_failure_retains_plist \
		test_pulse_unregistered_daemon_plist_diagnosed \
		test_pulse_reconcile_defers_daemon_without_sudo \
		test_uninstall_retains_daemon_without_gui_false_success \
		test_daemon_render_adds_user_path_home; do
		TESTS_RUN=$((TESTS_RUN + 1))
		if output=$(setup_fixture && "$test_name"); then
			printf 'PASS %s\n' "$test_name"
		else
			TESTS_FAILED=$((TESTS_FAILED + 1))
			printf 'FAIL %s\n%s\n' "$test_name" "$output"
		fi
	done
	printf '\nRan %s tests, %s failed\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
}

main "$@"
