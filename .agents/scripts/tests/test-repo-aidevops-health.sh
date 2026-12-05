#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression coverage for the r914 project-config health keeper.

set -euo pipefail

# Resolve native Git once from the system default PATH (portable to non-FHS
# hosts such as NixOS); fixtures must bypass the aidevops git wrapper.
TEST_NATIVE_GIT=$(command -p -v git) || {
	printf '%s\n' 'Native Git is unavailable on the system PATH' >&2
	exit 1
}
export TEST_NATIVE_GIT

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
HELPER="$REPO_ROOT/.agents/scripts/repo-aidevops-health-helper.sh"
TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

RED=$'\033[0;31m'
GREEN=$'\033[0;32m'
NC=$'\033[0m'
PASS=0
FAIL=0

pass() {
	local desc="$1"
	printf '%sPASS%s %s\n' "$GREEN" "$NC" "$desc"
	PASS=$((PASS + 1))
	return 0
}

fail() {
	local desc="$1"
	local detail="$2"
	printf '%sFAIL%s %s — %s\n' "$RED" "$NC" "$desc" "$detail" >&2
	FAIL=$((FAIL + 1))
	return 0
}

assert_equal() {
	local desc="$1"
	local actual="$2"
	local expected="$3"
	if [[ "$actual" == "$expected" ]]; then
		pass "$desc"
	else
		fail "$desc" "expected='$expected' actual='$actual'"
	fi
	return 0
}

assert_contains() {
	local desc="$1"
	local haystack="$2"
	local needle="$3"
	if [[ "$haystack" == *"$needle"* ]]; then
		pass "$desc"
	else
		fail "$desc" "missing '$needle'"
	fi
	return 0
}

file_mode() {
	local path="$1"
	if stat -f '%Lp' "$path" >/dev/null 2>&1; then
		stat -f '%Lp' "$path"
	else
		stat -c '%a' "$path"
	fi
	return 0
}

count_migration_plans() {
	local plan_dir="$HOME/.aidevops/.agent-workspace/work"
	local plans=()
	shopt -s nullglob
	plans=("$plan_dir"/project-config-migration-*.json)
	shopt -u nullglob
	printf '%s\n' "${#plans[@]}"
	return 0
}

init_fixture_repo() {
	local repo="$1"
	"$TEST_NATIVE_GIT" -C "$repo" init -q -b fixture
	"$TEST_NATIVE_GIT" -C "$repo" config user.email test@example.invalid
	"$TEST_NATIVE_GIT" -C "$repo" config user.name Test
	"$TEST_NATIVE_GIT" -C "$repo" config commit.gpgsign false
	printf '%s\n' '.aidevops.json' >"$repo/.gitignore"
	"$TEST_NATIVE_GIT" -C "$repo" add .gitignore
	"$TEST_NATIVE_GIT" -C "$repo" commit -qm fixture
	return 0
}

if [[ -x "$HELPER" ]]; then
	pass "helper is executable"
else
	fail "helper is executable" "$HELPER is not executable"
	exit 1
fi

HELP_OUT="$($HELPER help 2>&1 || true)"
assert_contains "help lists enable" "$HELP_OUT" "enable"
assert_contains "help lists disable" "$HELP_OUT" "disable"
assert_contains "help lists check" "$HELP_OUT" "check"
assert_contains "help describes local metadata safety" "$HELP_OUT" "Never commits, branches, pushes, or opens PRs"

export HOME="$TEST_ROOT/home"
CONFIG_DIR="$HOME/.config/aidevops"
mkdir -p "$CONFIG_DIR" "$HOME/.aidevops/agents"
ln -s "$REPO_ROOT/.agents/configs" "$HOME/.aidevops/agents/configs"
export AIDEVOPS_TEMP_DIR="$HOME/.aidevops/.agent-workspace/work"
mkdir -p "$AIDEVOPS_TEMP_DIR"
printf '%s\n' '9.9.9' >"$HOME/.aidevops/agents/VERSION"

STALE_REPO="$TEST_ROOT/stale-repo"
CURRENT_REPO="$TEST_ROOT/current-repo"
TRACKED_REPO="$TEST_ROOT/tracked-repo"
REGISTERED_MISSING_REPO="$TEST_ROOT/registered-missing-repo"
UNREGISTERED_REPO="$TEST_ROOT/unregistered-repo"
mkdir -p "$STALE_REPO" "$CURRENT_REPO" "$TRACKED_REPO" "$REGISTERED_MISSING_REPO" "$UNREGISTERED_REPO"

printf '%s\n' '{"version":"0.0.1","features":{"planning":true}}' >"$STALE_REPO/.aidevops.json"
chmod 600 "$STALE_REPO/.aidevops.json"
printf '%s\n' '{"version":"9.9.9","features":{"planning":false}}' >"$CURRENT_REPO/.aidevops.json"
printf '%s\n' '{"version":"0.0.1","features":{"planning":true}}' >"$TRACKED_REPO/.aidevops.json"

for fixture_repo in "$STALE_REPO" "$CURRENT_REPO" "$TRACKED_REPO" "$REGISTERED_MISSING_REPO" "$UNREGISTERED_REPO"; do
	init_fixture_repo "$fixture_repo"
done
"$TEST_NATIVE_GIT" -C "$TRACKED_REPO" add -f .aidevops.json
"$TEST_NATIVE_GIT" -C "$TRACKED_REPO" commit -qm tracked-config

jq -n \
	--arg stale "$STALE_REPO" \
	--arg current "$CURRENT_REPO" \
	--arg tracked "$TRACKED_REPO" \
	--arg registered_missing "$REGISTERED_MISSING_REPO" \
	--arg missing_folder "$TEST_ROOT/does-not-exist" \
	--arg disabled "$TEST_ROOT/disabled-existing" \
	--arg parent "$TEST_ROOT" \
	'{
		initialized_repos: [
			{slug:"test/stale",path:$stale},
			{slug:"test/current",path:$current},
			{slug:"test/tracked",path:$tracked},
			{slug:"test/registered-missing",path:$registered_missing},
			{slug:"test/missing-folder",path:$missing_folder},
			{slug:"test/disabled",path:$disabled,maintenance:false}
		],
		git_parent_dirs: [$parent]
	}' >"$CONFIG_DIR/repos.json"
mkdir -p "$TEST_ROOT/disabled-existing"

TRACKED_BEFORE=$(cksum <"$TRACKED_REPO/.aidevops.json")
CURRENT_BEFORE=$(cksum <"$CURRENT_REPO/.aidevops.json")
STALE_MODE_BEFORE=$(file_mode "$STALE_REPO/.aidevops.json")
STALE_HEAD_BEFORE=$("$TEST_NATIVE_GIT" -C "$STALE_REPO" rev-parse HEAD)
EXPECTED_FIRST_SUMMARY="1 bumped, 2 bump-skipped, 0 bump-failed, 1 registered-config-missing, 1 missing-folder, 1 no-init"
HEALTH_LOG="$HOME/.aidevops/logs/repo-aidevops-health.log"

AIDEVOPS_REPO_HEALTH_DRY_RUN=1 "$HELPER" check >/dev/null 2>&1
assert_contains "dry run distinguishes every drift class" "$(<"$HEALTH_LOG")" "$EXPECTED_FIRST_SUMMARY"
assert_equal "dry run preserves stale version" "$(jq -r '.version' "$STALE_REPO/.aidevops.json")" "0.0.1"
assert_equal "dry run does not write tracked migration plan" "$(count_migration_plans)" "0"

"$HELPER" check >/dev/null 2>&1
assert_contains "real run distinguishes every drift class" "$(<"$HEALTH_LOG")" "$EXPECTED_FIRST_SUMMARY"
assert_equal "stale local config advances canonical version" "$(jq -r '.version' "$STALE_REPO/.aidevops.json")" "9.9.9"
assert_equal "local config does not gain legacy version key" "$(jq -r 'has("aidevops_version")' "$STALE_REPO/.aidevops.json")" "false"
assert_equal "local config preserves feature choices" "$(jq -r '.features.planning' "$STALE_REPO/.aidevops.json")" "true"
assert_equal "local config preserves file mode" "$(file_mode "$STALE_REPO/.aidevops.json")" "$STALE_MODE_BEFORE"
assert_equal "current local config remains byte-identical" "$(cksum <"$CURRENT_REPO/.aidevops.json")" "$CURRENT_BEFORE"
assert_equal "local config update does not create a commit" "$("$TEST_NATIVE_GIT" -C "$STALE_REPO" rev-parse HEAD)" "$STALE_HEAD_BEFORE"
assert_equal "ignored local config keeps repository clean" "$("$TEST_NATIVE_GIT" -C "$STALE_REPO" status --porcelain)" ""
assert_equal "tracked config remains byte-identical" "$(cksum <"$TRACKED_REPO/.aidevops.json")" "$TRACKED_BEFORE"
assert_contains "tracked config without origin reports migration blocker" "$(<"$HEALTH_LOG")" "no GitHub origin is available"
assert_equal "tracked config without origin does not write obsolete local plan" "$(count_migration_plans)" "0"
assert_equal "registered missing config is not created" "$(test -e "$REGISTERED_MISSING_REPO/.aidevops.json" && printf yes || printf no)" "no"
assert_contains "missing config guidance uses config-only recovery" "$(<"$HEALTH_LOG")" "aidevops project-config restore 'test/registered-missing'"

STATUS_OUT=$("$HELPER" status 2>&1)
assert_contains "status reports bump counters" "$STATUS_OUT" "1 bumped, 2 bump-skipped, 0 bump-failed"
assert_contains "status reports drift counters" "$STATUS_OUT" "1 registered-config-missing, 1 missing-folder, 1 no-init"

# Persistent sync observations and missing loaded launchd script are diagnostics
# only; health status must not unload or rewrite scheduler entries.
mkdir -p "$HOME/.aidevops/cache" "$HOME/Library/LaunchAgents" "$TEST_ROOT/bin"
jq -n --arg failed "$STALE_REPO" --arg stale "$CURRENT_REPO" '{repo_observations:{
	($failed):{last_result:"FAIL",fail_runs:3,stale_since:null},
	($stale):{last_result:"STALE",fail_runs:0,stale_since:"2020-01-01T00:00:00Z"}
}}' >"$HOME/.aidevops/cache/repo-sync-state.json"
printf '%s\n' '<plist><dict><key>ProgramArguments</key></dict></plist>' >"$HOME/Library/LaunchAgents/sh.aidevops.mirror-sync.plist"
cat >"$TEST_ROOT/bin/launchctl" <<'FAKE_LAUNCHCTL'
#!/usr/bin/env bash
if [[ "${1:-}" == list ]]; then
	printf '%s\t%s\t%s\n' '-' '127' 'sh.aidevops.mirror-sync'
fi
FAKE_LAUNCHCTL
cat >"$TEST_ROOT/bin/plutil" <<'FAKE_PLUTIL'
#!/usr/bin/env bash
case "${2:-}" in
ProgramArguments.0) printf '%s\n' "$HOME/.aidevops/agents/custom/scripts/mirror-sync-helper.sh" ;;
ProgramArguments.1) printf 'check\n' ;;
esac
FAKE_PLUTIL
chmod +x "$TEST_ROOT/bin/launchctl" "$TEST_ROOT/bin/plutil"
STATUS_OUT=$(PATH="$TEST_ROOT/bin:$PATH" AIDEVOPS_SCHEDULER=launchd "$HELPER" status 2>&1)
assert_contains "three sync failures are visible" "$STATUS_OUT" "Repo sync: FAIL $STALE_REPO (3 consecutive runs)"
assert_contains "stale over 24h is visible" "$STATUS_OUT" "Repo sync: STALE $CURRENT_REPO"
assert_contains "missing launchd program is reported" "$STATUS_OUT" "sh.aidevops.mirror-sync missing program/script"
assert_contains "missing launchd job includes explicit removal" "$STATUS_OUT" "launchctl bootout gui/"

printf 'ExecStart=/bin/bash %s\n' "$HOME/.aidevops/agents/custom/scripts/mirror-sync-helper.sh" >"$TEST_ROOT/broken.service"
cat >"$TEST_ROOT/bin/systemctl" <<'FAKE_SYSTEMCTL'
#!/usr/bin/env bash
case "${2:-}" in
list-unit-files) printf 'aidevops-broken.service enabled\n' ;;
show) printf '%s\n' "$BROKEN_UNIT_FILE" ;;
is-active) printf 'active\n' ;;
is-enabled) printf 'enabled\n' ;;
esac
FAKE_SYSTEMCTL
chmod +x "$TEST_ROOT/bin/systemctl"
STATUS_OUT=$(BROKEN_UNIT_FILE="$TEST_ROOT/broken.service" PATH="$TEST_ROOT/bin:$PATH" AIDEVOPS_SCHEDULER=systemd "$HELPER" status 2>&1)
assert_contains "missing systemd script is reported" "$STATUS_OUT" "aidevops-broken.service missing program/script"
assert_contains "systemd removal is report-only" "$STATUS_OUT" "systemctl --user disable --now aidevops-broken.service"
# GH#41510: systemd hosts report the timer, not the cron fallback.
assert_contains "systemd status names the timer scheduler" "$STATUS_OUT" "Scheduler: systemd user timer"
assert_contains "systemd status reports enabled timer state" "$STATUS_OUT" "(enabled)"

"$HELPER" check >/dev/null 2>&1
assert_contains "rerun is idempotent" "$(<"$HEALTH_LOG")" "0 bumped, 3 bump-skipped, 0 bump-failed, 1 registered-config-missing, 1 missing-folder, 1 no-init"
assert_equal "rerun preserves tracked config bytes" "$(cksum <"$TRACKED_REPO/.aidevops.json")" "$TRACKED_BEFORE"
assert_equal "rerun creates no obsolete local plans" "$(count_migration_plans)" "0"

set +e
UNKNOWN_OUT=$("$HELPER" bogus-subcommand 2>&1)
UNKNOWN_RC=$?
set -e
if [[ "$UNKNOWN_RC" -ne 0 ]]; then
	pass "unknown subcommand returns non-zero"
else
	fail "unknown subcommand returns non-zero" "exit=$UNKNOWN_RC"
fi
assert_contains "unknown subcommand prints help" "$UNKNOWN_OUT" "Unknown command"

AIDEVOPS_REPO_HEALTH_HELPER_SOURCE_ONLY=1
# shellcheck source=/dev/null
source "$HELPER"
PLIST_OUT=$(_generate_plist "/tmp/aidevops-health" "/usr/bin:/bin")
PLIST_PATH=${PLIST_OUT#*<key>PATH</key>}
PLIST_PATH=${PLIST_PATH#*<string>}
PLIST_PATH=${PLIST_PATH%%</string>*}
PATH_OK=1
SEEN_PATH=":"
IFS=: read -r -a PATH_ENTRIES <<<"${PLIST_PATH}:sentinel"
unset 'PATH_ENTRIES[${#PATH_ENTRIES[@]}-1]'
for entry in "${PATH_ENTRIES[@]}"; do
	if [[ "$SEEN_PATH" == *":$entry:"* ]]; then PATH_OK=0; fi
	SEEN_PATH="${SEEN_PATH}${entry}:"
done
for entry in /usr/local/bin /usr/bin /bin /usr/sbin /sbin; do
	if [[ -d "$entry" && "$SEEN_PATH" != *":$entry:"* ]]; then PATH_OK=0; fi
done
assert_equal "plist legacy call keeps unique environment and fallback paths" "$PATH_OK" "1"
assert_contains "plist generation uses calendar schedule" "$PLIST_OUT" "<key>StartCalendarInterval</key>"
assert_equal "shared accessor reads canonical version" "$(_project_config_read_version "$STALE_REPO/.aidevops.json")" "9.9.9"

# Exercise the actual audit with deterministic GitHub responses and isolated HOME.
gh() {
	local action="$1"
	shift
	if [[ "$action" == issue ]]; then
		if [[ "$*" == *'org/blocked'* ]]; then printf '[{"number":1}]\n'; else printf '[]\n'; fi
	elif [[ "$*" == *'org/unknown'* ]]; then
		printf 'HTTP 500\n' >&2; return 1
	elif [[ "$*" == *'org/clean'* ]]; then
		printf '{}\n'
	else
		printf 'HTTP 404\n' >&2; return 1
	fi
	return 0
}
mkdir -p "$TEST_ROOT/onboard" "$HOME/.aidevops/advisories"
printf '{}\n' >"$TEST_ROOT/onboard/.aidevops.json"
jq -n --arg path "$TEST_ROOT/onboard" --arg recent "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
	'{initialized_repos: [
	 {slug:"org/recent",path:$path,initialized:$recent,pulse:false},
	 {slug:"org/old",path:$path,initialized:"2000-01-01T00:00:00Z",pulse:false},
	 {slug:"org/blocked",path:$path,pulse:false},
	 {slug:"org/blocked-elsewhere",path:$path,pulse:false,pulse_elsewhere:true},
	 {slug:"org/recent-elsewhere",path:$path,initialized:$recent,pulse:false,pulse_elsewhere:true},
	 {slug:"org/clean",path:$path,initialized:$recent,pulse:true},
	 {slug:"org/clean-routines",path:$path,initialized:$recent,pulse:true,purpose:"routines"},
	 {slug:"org/clean-profile",path:$path,initialized:$recent,pulse:true,priority:"profile"},
	 {slug:"org/clean-init",path:$path,initialized:$recent,pulse:true,features:["planning"]},
	 {slug:"org/clean-saved",path:$path,initialized:$recent,pulse:true,features:["planning"]},
	 {slug:"org/unknown",path:$path,initialized:$recent,pulse:true}]}' >"$CONFIG_FILE"
rm "$TEST_ROOT/onboard/.aidevops.json"
mkdir -p "$HOME/.config/aidevops/project-config-backups"
printf '{}\n' >"$HOME/.config/aidevops/project-config-backups/org--clean-saved.json"
printf 'previous\n' >"$HOME/.aidevops/advisories/repo-onboarding-org-unknown.advisory"
_check_onboarding_gaps 1
assert_equal "onboarding dry run writes nothing" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-recent.advisory" && printf yes || printf no)" "no"
_check_onboarding_gaps 0
assert_contains "recent repository records pulse gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-recent.advisory")" "Pulse off"
assert_contains "recent repository records config gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-recent.advisory")" "Missing config"
assert_contains "recent repository records label gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-recent.advisory")" "Missing label"
assert_equal "old unblocked repository has no advisory" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-old.advisory" && printf yes || printf no)" "no"
assert_equal "old blocked repository has advisory" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-blocked.advisory" && printf yes || printf no)" "yes"
# GH#41193: another runner dispatches pulse_elsewhere repos.
assert_equal "blocked repository dispatched elsewhere omits pulse gap" "$(grep -c 'Pulse off' "$HOME/.aidevops/advisories/repo-onboarding-org-blocked-elsewhere.advisory")" "0"
assert_contains "blocked repository dispatched elsewhere keeps config gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-blocked-elsewhere.advisory")" "Missing config"
assert_contains "blocked repository dispatched elsewhere keeps label gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-blocked-elsewhere.advisory")" "Missing label"
assert_equal "recent repository dispatched elsewhere omits pulse gap" "$(grep -c 'Pulse off' "$HOME/.aidevops/advisories/repo-onboarding-org-recent-elsewhere.advisory")" "0"
assert_contains "recent repository dispatched elsewhere keeps config gap" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-recent-elsewhere.advisory")" "Missing config"
assert_equal "unknown GitHub state preserves advisory" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-unknown.advisory")" "previous"
assert_equal "routines repository without config is clean" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-clean-routines.advisory" && printf yes || printf no)" "no"
assert_equal "profile repository without config is clean" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-clean-profile.advisory" && printf yes || printf no)" "no"
assert_equal "ordinary repository without config is flagged" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-clean.advisory" && printf yes || printf no)" "yes"
assert_contains "initialized repository without config names restore, not init" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-clean-init.advisory")" "aidevops project-config restore org/clean-init"
assert_contains "repository with a saved init copy names the pending restore" "$(<"$HOME/.aidevops/advisories/repo-onboarding-org-clean-saved.advisory")" "aidevops update then restores the saved copy"
printf '{}\n' >"$TEST_ROOT/onboard/.aidevops.json"
printf 'stale\n' >"$HOME/.aidevops/advisories/repo-onboarding-org-clean.advisory"
_check_onboarding_gaps 0
assert_equal "clean advisory removed" "$(test -e "$HOME/.aidevops/advisories/repo-onboarding-org-clean.advisory" && printf yes || printf no)" "no"
assert_contains "all report includes old candidates" "$(cmd_onboarding --all)" "org/old"

printf '\nRan %d tests, %d failed.\n' "$((PASS + FAIL))" "$FAIL"
[[ "$FAIL" -eq 0 ]]
