#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Scan-only scheduled failures already tracked on a `scan` issue (GH#41490).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"

# shellcheck disable=SC1090
source <(sed -n '/^failed_jobs_scan_only()/,/^}/p;/^run_tracked_on_open_scan_issue()/,/^}/p;/^gate_job_only_aggregates_scans()/,/^}/p' "$HELPER")

fail=0
ok() {
	printf 'PASS %s\n' "$1"
	return 0
}
bad() {
	printf 'FAIL %s\n' "$1"
	fail=1
	return 0
}

failed_jobs_scan_only '["scan-daily","gate"]' && ok "scan+gate is scan-only" || bad "scan+gate is scan-only"
failed_jobs_scan_only '["scan-daily","build"]' && bad "build job not scan-only" || ok "build job not scan-only"
failed_jobs_scan_only '["gate"]' && bad "gate alone not scan-only" || ok "gate alone not scan-only"
failed_jobs_scan_only '[]' && bad "empty not scan-only" || ok "empty not scan-only"

TRACKER_MODE="comment"
GATE_NEEDS="scan-daily"
gh() {
	case "$*" in
	*"/comments"*)
		[[ "$TRACKER_MODE" == "comment" ]] && printf 'run https://github.com/o/r/actions/runs/123456\n'
		[[ "$TRACKER_MODE" == "plain" ]] && printf 'Run ID: 123456\n'
		;;
	*"issues?labels=scan"*)
		printf '{"number":7,"body":"The scheduled scan failed"}\n'
		;;
	*"/contents/"*)
		printf 'jobs:\n  scan-daily:\n    runs-on: x\n  gate:\n    needs: [%s]\n    runs-on: x\n' "$GATE_NEEDS"
		;;
	esac
	return 0
}

gate_job_only_aggregates_scans o/r .github/workflows/s.yml abcdef1 && ok "gate needs scan only" || bad "gate needs scan only"
GATE_NEEDS='"scan-daily"'
gate_job_only_aggregates_scans o/r .github/workflows/s.yml abcdef1 && ok "quoted gate needs" || bad "quoted gate needs"
GATE_NEEDS="scan-daily, build"
gate_job_only_aggregates_scans o/r .github/workflows/s.yml abcdef1 && bad "gate needs build files" || ok "gate needs build files"

run_tracked_on_open_scan_issue o/r 123456 && ok "run in tracker comment" || bad "run in tracker comment"
TRACKER_MODE="plain"
run_tracked_on_open_scan_issue o/r 123456 && ok "plain run id matches" || bad "plain run id matches"
TRACKER_MODE="comment"
run_tracked_on_open_scan_issue o/r 1234 && bad "id prefix must not match" || ok "id prefix must not match"
TRACKER_MODE="none"
run_tracked_on_open_scan_issue o/r 123456 && bad "untracked run files" || ok "untracked run files"

exit "$fail"
