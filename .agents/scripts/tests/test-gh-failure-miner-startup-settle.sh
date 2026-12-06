#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Replay fixtures for the startup_failure settle window (GH#40695).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"
EVENTS_LIB="${SCRIPT_DIR}/../gh-failure-miner-events.sh"
SIGNATURE_LIB="${SCRIPT_DIR}/../gh-failure-miner-signature.sh"

# shellcheck disable=SC1090
source <(sed -n '/^select_current_workflow_failures_json()/,/^}/p' "$EVENTS_LIB")
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/../ci-infra-signature-lib.sh"

fail=0
export GH_FAILURE_MINER_STARTUP_SETTLE_SECS=1800
NOW=$(date -u -d '2026-11-29T04:00:00Z' +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' '2026-11-29T04:00:00Z' +%s)

check_count() {
	local label="$1" fixture="$2" expected="$3" got
	got=$(select_current_workflow_failures_json "$fixture" main "$NOW" | jq 'length')
	if [[ "$got" == "$expected" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s: expected %s got %s\n' "$label" "$expected" "$got"
		fail=1
	fi
	return 0
}

run() {
	printf '{"id":%s,"workflow_id":1,"event":"issues","status":"completed","conclusion":"%s","created_at":"%s","updated_at":"%s"}' "$1" "$2" "$3" "$3"
	return 0
}

fresh=$(run 1 startup_failure 2026-11-29T03:50:00Z)
old=$(run 2 startup_failure 2026-11-29T03:10:00Z)
ok=$(run 3 success 2026-11-29T03:55:00Z)

check_count "fresh startup_failure held back" "{\"workflow_runs\":[${fresh},${fresh}]}" 0
check_count "settled startup_failure kept" "{\"workflow_runs\":[${old}]}" 1
check_count "later success drops it" "{\"workflow_runs\":[${old},${ok}]}" 0
check_count "fresh plain failure still kept" "{\"workflow_runs\":[$(run 4 failure 2026-11-29T03:59:00Z)]}" 1

got=$(ci_classify_startup_failure_signature startup_failure no_failed_log_output)
[[ "$got" == "infra:startup_failure" ]] && printf 'PASS infra signature\n' || { printf 'FAIL infra signature: %s\n' "$got"; fail=1; }
got=$(ci_classify_startup_failure_signature failure no_failed_log_output)
[[ "$got" == "no_failed_log_output" ]] && printf 'PASS non-startup unchanged\n' || { printf 'FAIL non-startup: %s\n' "$got"; fail=1; }

exit "$fail"
