#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#41260: setup must continue after a failed timer enable under strict mode.
set -Eeuo pipefail

TEST_SCRIPTS_DIR="$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)"
HOME=$(mktemp -d)
export HOME
trap 'rm -rf "$HOME"' EXIT

# Loading host-check functions must not run detection or clobber caller state.
AIDEVOPS_SCHEDULER=cron
AIDEVOPS_PLATFORM=sentinel
AIDEVOPS_CLIPBOARD_COPY=sentinel
# shellcheck source=../platform-detect.sh
AIDEVOPS_PLATFORM_LIBRARY_ONLY=1 source "$TEST_SCRIPTS_DIR/platform-detect.sh"
# shellcheck source=../setup/modules/schedulers-linux.sh
source "$TEST_SCRIPTS_DIR/setup/modules/schedulers-linux.sh"
# shellcheck source=../deferred-job-scheduler.sh
source "$TEST_SCRIPTS_DIR/deferred-job-scheduler.sh"
[[ "$AIDEVOPS_SCHEDULER" == cron && "$AIDEVOPS_PLATFORM" == sentinel && "$AIDEVOPS_CLIPBOARD_COPY" == sentinel ]]
printf 'PASS: shared host-gate libraries preserve caller platform state and overrides\n'

# Override only host identity and external tools, never the setup dispatcher.
# This also makes the regression executable on non-systemd hosts and macOS.
aidevops_systemd_host() { return 0; }
enable_calls=0
cron_writes="$HOME/cron-writes"
errors=""
systemctl() {
	local user_arg="$1"
	local action="$2"
	local option="${3:-}"
	local unit="${4:-}"
	[[ "$user_arg" == --user ]] || return 1
	if [[ "$action" == enable && "$option" == --now ]]; then
		enable_calls=$((enable_calls + 1))
		[[ "$unit" != first.timer ]] || return 1
	fi
	return 0
}
crontab() {
	local action="${1:-}"
	# Successful timer installs may read cron to reconcile old duplicates.
	# Record mutations on disk so pipeline subshells cannot hide a fallback.
	if [[ "$action" != -l ]]; then
		printf '%s\n' "$action" >>"$cron_writes"
	fi
	return 1
}
print_info() { return 0; }
print_error() {
	local message="$1"
	errors+="$message"$'\n'
	return 0
}
install_fixture() {
	local name="$1"
	_install_scheduler_linux "$name" "$name" '* * * * *' true 60 \
		"$HOME/$name.log" '' success "Failed $name" false false
	return 0
}

# Prove the forbidden-write observation survives a pipeline subshell.
printf 'fixture\n' | crontab - || true
[[ -s "$cron_writes" ]]
rm -f "$cron_writes"

# Bare calls deliberately retain errexit. A return 1 from the first dispatcher
# aborts this process before the second timer can be installed.
install_fixture first
install_fixture second
[[ "$enable_calls" -eq 2 && ! -e "$cron_writes" ]]
[[ "$errors" == *'Failed first — systemd enable failed for first'* ]]
[[ "$errors" == *'systemctl --user status first.timer'* ]]
[[ -f "$HOME/.config/systemd/user/second.timer" ]]
printf 'PASS: failed enable reports unit diagnosis, continues strict-mode setup and never installs cron\n'

_detect_linux_scheduler
[[ "$AIDEVOPS_SCHEDULER" == systemd ]]
_systemd_user_available
_dj_systemd_available
aidevops_systemd_host() { return 1; }
_detect_linux_scheduler
[[ "$AIDEVOPS_SCHEDULER" == cron ]]
if _systemd_user_available || _dj_systemd_available; then
	printf 'FAIL: scheduler consumers ignored the shared host gate\n' >&2
	exit 1
fi
printf 'PASS: detection, setup and deferred-job decisions follow the shared host gate\n'
