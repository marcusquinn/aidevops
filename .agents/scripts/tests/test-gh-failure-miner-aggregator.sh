#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Replay fixtures for aggregator-job failures (GH#40812).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"
EVENTS_LIB="${SCRIPT_DIR}/../gh-failure-miner-events.sh"
SIGNATURE_LIB="${SCRIPT_DIR}/../gh-failure-miner-signature.sh"

# shellcheck disable=SC1090
source <(sed -n '/^is_aggregator_symptom_failure()/,/^}/p' "$EVENTS_LIB")

GENERIC='##[error]Process completed with exit code 1.'
TWO='[{"name":"ci / check (python)","details_url":"https://github.com/o/r/actions/runs/100/job/1"},{"name":"ci / gate","details_url":"https://github.com/o/r/actions/runs/100/job/2"}]'
ALONE='[{"name":"ci / gate","details_url":"https://github.com/o/r/actions/runs/100/job/2"}]'
OTHERRUN='[{"name":"other","details_url":"https://github.com/o/r/actions/runs/1000/job/1"},{"name":"ci / gate","details_url":"https://github.com/o/r/actions/runs/100/job/2"}]'

fail=0
expect() {
	local label="$1" want="$2"
	shift 2
	local got=0
	"$@" || got=1
	if [[ "$got" == "$want" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s\n' "$label"
		fail=1
	fi
	return 0
}

expect "aggregator with upstream failure dropped" 0 is_aggregator_symptom_failure "$TWO" 100 "ci / gate" "$GENERIC"
expect "aggregator failing alone kept" 1 is_aggregator_symptom_failure "$ALONE" 100 "ci / gate" "$GENERIC"
expect "other failure in a different run kept" 1 is_aggregator_symptom_failure "$OTHERRUN" 100 "ci / gate" "$GENERIC"
expect "specific signature kept" 1 is_aggregator_symptom_failure "$TWO" 100 "ci / gate" "##[error]lint failed"

exit "$fail"
