#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
ROOT_DIR="$(cd "${SCRIPT_DIR}/../../.." && pwd)" || exit 1
HELPER="${ROOT_DIR}/.agents/scripts/optimise-indexing-backups-helper.sh"

fail() {
    local message="$1"
    printf 'FAIL: %s\n' "$message" >&2
    return 1
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    case "$haystack" in
        *"$needle"*) return 0 ;;
        *) fail "expected output to contain: $needle" ;;
    esac
    return 0
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    case "$haystack" in
        *"$needle"*) fail "expected output not to contain: $needle" ;;
        *) return 0 ;;
    esac
    return 0
}

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

export HOME="$tmpdir/home"
export AIDEVOPS_STATE_DIR="$tmpdir/state"
export AIDEVOPS_LOG_DIR="$tmpdir/logs"
export AIDEVOPS_CONFIG_DIR="$tmpdir/configs"
export AIDEVOPS_HEADLESS=true
mkdir -p "$HOME"

json_output="$($HELPER macos scan --dry-run --json)"
printf '%s\n' "$json_output" | jq -e '.platform == "macos" and .mode == "dry-run" and (.project_patterns | index("<repo-root>/**/node_modules/"))' >/dev/null
assert_contains "$json_output" "<repo-root>/**/.turbo/"
assert_not_contains "$json_output" "/Users/"

linux_output="$($HELPER linux apply --json)"
printf '%s\n' "$linux_output" | jq -e '.platform == "linux" and .mode == "apply"' >/dev/null
[[ -f "$AIDEVOPS_CONFIG_DIR/optimise-indexing-backups-excludes.txt" ]] || fail "linux apply did not create exclude file"
assert_contains "$(<"$AIDEVOPS_CONFIG_DIR/optimise-indexing-backups-excludes.txt")" "<repo-root>/**/.venv/"

windows_json_output="$($HELPER windows scan --dry-run --json)"
printf '%s\n' "$windows_json_output" | jq -e '.platform == "windows" and .mode == "dry-run" and (.candidate_paths | index("%LOCALAPPDATA%\\Temp\\")) and (.project_patterns | index("<repo-root>\\**\\node_modules\\")) and (.support_posture | contains("limited experimental"))' >/dev/null
windows_paths="$(printf '%s\n' "$windows_json_output" | jq -r '.candidate_paths[], .project_patterns[]')"
assert_contains "$windows_paths" "%LOCALAPPDATA%\\Temp\\"
assert_contains "$windows_paths" "<repo-root>\\**\\.turbo\\"
assert_not_contains "$windows_paths" "/Users/"

windows_apply_output="$($HELPER windows apply --json)"
printf '%s\n' "$windows_apply_output" | jq -e '.platform == "windows" and .mode == "apply"' >/dev/null
windows_exclude_file="$AIDEVOPS_CONFIG_DIR/optimise-indexing-backups-windows-excludes.txt"
[[ -f "$windows_exclude_file" ]] || fail "windows apply did not create recommendation file"
windows_excludes="$(<"$windows_exclude_file")"
assert_contains "$windows_excludes" "Safe apply scope: this file only"
assert_contains "$windows_excludes" "%LOCALAPPDATA%\\Temp\\"
assert_contains "$windows_excludes" "<repo-root>\\**\\.next\\"
assert_not_contains "$windows_excludes" "/Users/"

windows_alias_status="$($HELPER windows-native status --json)"
printf '%s\n' "$windows_alias_status" | jq -e '.platform == "windows"' >/dev/null

export AIDEVOPS_OPTIMISE_NOW=2000000000
stale_output="$($HELPER linux reminder --format=toast --no-notify)"
assert_contains "$stale_output" "[WARN] Linux indexing/backup optimisation is stale"
windows_stale_output="$($HELPER windows reminder --format=toast --no-notify)"
assert_contains "$windows_stale_output" "[WARN] Windows indexing/backup optimisation is stale — run /optimise-windows-indexing-backups"

$HELPER linux scan --dry-run >/dev/null
fresh_output="$($HELPER linux reminder --format=toast --no-notify)"
[[ -z "$fresh_output" ]] || fail "fresh state should suppress reminder"

$HELPER linux scan --dry-run --path >/dev/null
$HELPER linux reminder --format >/dev/null

printf '[]\n' >"$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json"
$HELPER linux scan --dry-run >/dev/null
printf '%s\n' "$(<"$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json")" | jq -e '.linux.last_applied_count == 0 and .linux.last_warning_count == 0' >/dev/null

export AIDEVOPS_OPTIMISE_NOW=2000000000
$HELPER linux apply >/dev/null
applied_before="$(jq -r '.linux.last_applied_count' "$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json")"
warnings_before="$(jq -r '.linux.last_warning_count' "$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json")"
export AIDEVOPS_OPTIMISE_NOW=3000000000
$HELPER linux reminder --format=toast --no-notify >/dev/null
applied_after="$(jq -r '.linux.last_applied_count' "$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json")"
warnings_after="$(jq -r '.linux.last_warning_count' "$AIDEVOPS_STATE_DIR/optimise-indexing-backups.json")"
[[ "$applied_after" == "$applied_before" ]] || fail "reminder should preserve last applied count"
[[ "$warnings_after" == "$warnings_before" ]] || fail "reminder should preserve last warning count"

bz="$tmpdir/bzpkg/bzdata"
export AIDEVOPS_BACKBLAZE_BZDATA="$bz"
export AIDEVOPS_OPTIMISE_NOW=1800000000
assert_contains "$($HELPER macos health)" "backblaze_health=not-installed"
assert_not_contains "$($HELPER macos reminder --format=toast --no-notify)" "Backblaze"
mkdir -p "$tmpdir/bzpkg"
assert_contains "$($HELPER macos health)" "backblaze_health=unknown"
assert_contains "$($HELPER macos reminder --format=toast --no-notify)" "could not be read"
mkdir -p "$bz/bzreports_lastfilestransmitted" "$bz/bzlogs/bztransmit"
assert_contains "$($HELPER macos health)" "backblaze_health=unknown"
printf '<x gmt_millis="%s000"/>\n' "$((1800000000 + 7200))" >"$bz/bzreports_lastfilestransmitted/bzstat_lastfile_transmitted.xml"
assert_contains "$($HELPER macos health)" "backblaze_health=unknown"
printf '<x acct="SECRET-ID" gmt_millis="%s000"/>\n' "$((1800000000 - 3600))" >"$bz/bzreports_lastfilestransmitted/bzstat_lastfile_transmitted.xml"
assert_contains "$($HELPER macos health)" "backblaze_health=ok"
printf '<x acct="SECRET-ID" gmt_millis="%s000"/>\n' "$((1800000000 - 72 * 3600))" >"$bz/bzreports_lastfilestransmitted/bzstat_lastfile_transmitted.xml"
assert_contains "$($HELPER macos health)" "backblaze_health=stale:72"
printf 'ERROR client is safety_frozen with hint: bzcf_missing_on_client\n' >"$bz/bzlogs/bztransmit/bztransmit20261108.log"
assert_contains "$($HELPER macos health)" "backblaze_health=safety_frozen:bzcf_missing_on_client"
bz_reminder="$($HELPER macos reminder --format=toast --no-notify)"
assert_contains "$bz_reminder" "[WARN] Backblaze backup frozen since"
assert_contains "$bz_reminder" "private encryption key"
assert_not_contains "$bz_reminder" "SECRET-ID"
# Current clients keep upload reports under bzdata/bzlogs/.
rm -f "$bz/bzlogs/bztransmit/bztransmit20261108.log"
mkdir -p "$bz/bzlogs/bzreports_lastfilestransmitted"
mv "$bz/bzreports_lastfilestransmitted/bzstat_lastfile_transmitted.xml" "$bz/bzlogs/bzreports_lastfilestransmitted/"
assert_contains "$($HELPER macos health)" "backblaze_health=stale:72"
# churn collapses rotating snapshot names and drills into dominant directories.
upload_log="$bz/bzlogs/bzreports_lastfilestransmitted/29.log"
for snapshot in 20261128_160613 20261128_170601; do
    printf '2026-11-29 01:17:34 -  small  - throttle x - dedup - 0 bytes - %s/.aidevops/agents-backups/%s/agents/a - b.sh\n' "$HOME" "$snapshot" >>"$upload_log"
done
printf '2026-11-29 01:18:00 -  small  - throttle x - dedup - 0 bytes - %s/.aidevops/state/gh-transport/conditional/%s\n' "$HOME" "003d38b99455c146ca79598ee802f236" >>"$upload_log"
churn_json="$($HELPER macos churn --min-files 1 --json)"
printf '%s\n' "$churn_json" | jq -e --arg home "$HOME" '.total_uploads == 3 and (.hot_paths | map(.path) | index($home + "/.aidevops/agents-backups/*")) and (.hot_paths | map(.path) | index($home + "/.aidevops/state/gh-transport/conditional"))' >/dev/null || fail "churn did not rank collapsed hot paths"
assert_contains "$($HELPER macos churn --min-files 1)" "agents-backups/*"
# Isolate later checks from the host's real Backblaze install.
export AIDEVOPS_BACKBLAZE_BZDATA="$tmpdir/no-backblaze/bzdata"
export AIDEVOPS_BACKBLAZE_BZINFO="$tmpdir/no-backblaze/bzdata/bzinfo.xml"

# fseventsd runaway detection with controlled Darwin telemetry (read-only).
fakebin="$tmpdir/fakebin"
mkdir -p "$fakebin"
printf '#!/bin/sh\necho Darwin\n' >"$fakebin/uname"
printf '#!/bin/sh\necho 123\n' >"$fakebin/pgrep"
printf "#!/bin/sh\necho \"\${FAKE_PS_SAMPLE}\"\n" >"$fakebin/ps"
chmod +x "$fakebin/uname" "$fakebin/pgrep" "$fakebin/ps"
OLD_PATH="$PATH"
export PATH="$fakebin:$PATH"
assert_contains "$(FAKE_PS_SAMPLE="  524288  1.5" $HELPER macos health)" "fseventsd_health=ok"
assert_contains "$(FAKE_PS_SAMPLE="  8388608  95.0" $HELPER macos health)" "fseventsd_health=runaway:8.00"
assert_contains "$(FAKE_PS_SAMPLE="  8388608  95.0" AIDEVOPS_FSEVENTSD_RSS_GB=16 $HELPER macos health)" "fseventsd_health=ok"
assert_contains "$(FAKE_PS_SAMPLE="  8388608  95.0" AIDEVOPS_FSEVENTSD_RSS_GB=bad $HELPER macos health)" "fseventsd_health=unknown"
assert_contains "$(FAKE_PS_SAMPLE="garbage" $HELPER macos health)" "fseventsd_health=unknown"
assert_contains "$(FAKE_PS_SAMPLE="  8388608  95.0" $HELPER macos reminder --format=text --no-notify)" "OPENCODE_DISABLE_FILEWATCHER=1"
assert_contains "$(FAKE_PS_SAMPLE="  8388608  95.0" $HELPER macos reminder --format=text --no-notify)" "restarting the Mac clears runaway fseventsd memory"

# Failed desktop notifications remain retryable; only delivered ones throttle.
printf "#!/bin/sh\nprintf 'attempt\\\\n' >>\"\$FAKE_NOTIFY_ATTEMPTS\"\nexit \"\$FAKE_NOTIFY_EXIT\"\n" >"$fakebin/osascript"
chmod +x "$fakebin/osascript"
export FAKE_NOTIFY_ATTEMPTS="$tmpdir/notify-attempts"
export FAKE_PS_SAMPLE="  8388608  95.0"
export AIDEVOPS_HEADLESS=""
# Suppress the unrelated stale-optimisation notification.
$HELPER macos scan --dry-run >/dev/null
# Keep this notification check from emitting an actual capacity-loss report.
printf '%s\n' "$AIDEVOPS_OPTIMISE_NOW" >"$AIDEVOPS_STATE_DIR/fseventsd-runaway-reported"
FAKE_NOTIFY_EXIT=1 $HELPER macos reminder --format=toast >/dev/null
[[ ! -f "$AIDEVOPS_STATE_DIR/fseventsd-health-notified" ]] || fail "failed notification must not write marker"
FAKE_NOTIFY_EXIT=0 $HELPER macos reminder --format=toast >/dev/null
[[ "$(<"$AIDEVOPS_STATE_DIR/fseventsd-health-notified")" == "$AIDEVOPS_OPTIMISE_NOW" ]] || fail "successful notification must write marker"
attempts_before="$(<"$FAKE_NOTIFY_ATTEMPTS")"
[[ "$attempts_before" == $'attempt\nattempt' ]] || fail "failed notification should be retried"
FAKE_NOTIFY_EXIT=0 $HELPER macos reminder --format=toast >/dev/null
[[ "$(<"$FAKE_NOTIFY_ATTEMPTS")" == "$attempts_before" ]] || fail "successful notification must throttle later attempts"
export PATH="$OLD_PATH"

printf 'OK: optimise-indexing-backups-helper tests passed\n'
