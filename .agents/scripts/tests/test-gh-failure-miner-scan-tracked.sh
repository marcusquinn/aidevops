#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Scan-only scheduled failures already tracked on a `scan` issue (GH#41490).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"

# shellcheck disable=SC1090
source <(sed -n '/^failed_jobs_scan_only()/,/^}/p;/^run_tracked_on_open_scan_issue()/,/^}/p' "$HELPER")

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
gh() {
	case "$*" in
	*"/comments"*)
		[[ "$TRACKER_MODE" == "comment" ]] && printf 'run https://github.com/o/r/actions/runs/123456\n'
		;;
	*"issues?labels=scan"*)
		printf '[{"number":7,"body":"The scheduled scan failed"}]\n'
		;;
	esac
	return 0
}

run_tracked_on_open_scan_issue o/r 123456 && ok "run in tracker comment" || bad "run in tracker comment"
run_tracked_on_open_scan_issue o/r 1234 && bad "id prefix must not match" || ok "id prefix must not match"
TRACKER_MODE="none"
run_tracked_on_open_scan_issue o/r 123456 && bad "untracked run files" || ok "untracked run files"

exit "$fail"
