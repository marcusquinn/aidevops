#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Scan-only scheduled failures already tracked on a `scan` issue (GH#41490).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"

# shellcheck disable=SC1090
source <(sed -n '/^_gfm_caller_prefix_re()/,/^}/p;/^_gfm_scan_job_re()/,/^}/p;/^_gfm_gate_job_name()/,/^}/p;/^failed_jobs_scan_only()/,/^}/p;/^failed_jobs_includes_gate()/,/^}/p;/^run_tracked_on_open_scan_issue()/,/^}/p;/^_gfm_extract_gate_needs()/,/^}/p;/^_gfm_extract_reusable_uses()/,/^}/p;/^_gfm_parse_reusable_uses_target()/,/^}/p;/^gate_job_only_aggregates_scans()/,/^}/p' "$HELPER")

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
# GH#42392: reusable-workflow caller prefixes
failed_jobs_scan_only '["ci / scan-daily","ci / gate"]' && ok "prefixed scan-daily+gate is scan-only" || bad "prefixed scan-daily+gate is scan-only"
failed_jobs_scan_only '["outer / ci / scan","outer / ci / gate"]' && ok "nested prefixed scan+gate is scan-only" || bad "nested prefixed scan+gate is scan-only"
failed_jobs_scan_only '["ci / scan-daily","ci / build"]' && bad "prefixed build job not scan-only" || ok "prefixed build job not scan-only"
failed_jobs_scan_only '["ci / gate"]' && bad "prefixed gate alone not scan-only" || ok "prefixed gate alone not scan-only"
failed_jobs_includes_gate '["ci / scan-daily","ci / gate"]' && ok "prefixed gate detected" || bad "prefixed gate detected"
failed_jobs_includes_gate '["ci / scan-daily"]' && bad "scan-daily alone has no gate" || ok "scan-daily alone has no gate"

TRACKER_MODE="comment"
GATE_NEEDS="scan-daily"
REUSABLE_GATE_NEEDS="checks, scan, scan-daily"
REUSABLE_USES="shared/workflows/.github/workflows/pr.yml@deadbeef1234"
gh() {
	case "$*" in
	*"/comments"*)
		[[ "$TRACKER_MODE" == "comment" ]] && printf 'run https://github.com/o/r/actions/runs/123456\n'
		[[ "$TRACKER_MODE" == "plain" ]] && printf 'Run ID: 123456\n'
		;;
	*"issues?labels=scan"*)
		printf '{"number":7,"body":"The scheduled scan failed"}\n'
		;;
	*"repos/o/r/contents/.github/workflows/caller.yml"*)
		printf 'jobs:\n  ci:\n    uses: %s\n' "$REUSABLE_USES"
		;;
	*"repos/o/r/contents/.github/workflows/local-pr.yml"*)
		printf 'jobs:\n  checks:\n    runs-on: x\n  scan-daily:\n    runs-on: x\n  gate:\n    needs: [%s]\n    runs-on: x\n' "$REUSABLE_GATE_NEEDS"
		;;
	*"repos/shared/workflows/contents/.github/workflows/pr.yml?ref=deadbeef1234"*)
		printf 'jobs:\n  checks:\n    runs-on: x\n  scan:\n    runs-on: x\n  scan-daily:\n    runs-on: x\n  gate:\n    needs: [%s]\n    runs-on: x\n' "$REUSABLE_GATE_NEEDS"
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
gate_job_only_aggregates_scans o/r .github/workflows/s.yml abcdef1 && bad "gate needs build files without proof" || ok "gate needs build files without proof"

# GH#42392: remote reusable workflow with gate needing [checks, scan, scan-daily]
JOBS_CHECKS_SKIPPED='[{"name":"ci / checks","conclusion":"skipped"},{"name":"ci / scan","conclusion":"skipped"},{"name":"ci / scan-daily","conclusion":"failure"},{"name":"ci / gate","conclusion":"failure"}]'
JOBS_CHECKS_PASSED='[{"name":"ci / checks","conclusion":"success"},{"name":"ci / scan","conclusion":"success"},{"name":"ci / scan-daily","conclusion":"failure"},{"name":"ci / gate","conclusion":"failure"}]'
JOBS_CHECKS_CANCELLED='[{"name":"ci / checks","conclusion":"cancelled"},{"name":"ci / scan-daily","conclusion":"failure"},{"name":"ci / gate","conclusion":"failure"}]'
JOBS_CHECKS_MISSING='[{"name":"ci / scan-daily","conclusion":"failure"},{"name":"ci / gate","conclusion":"failure"}]'

gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_SKIPPED" && ok "reusable workflow skips when non-scan need skipped" || bad "reusable workflow skips when non-scan need skipped"
gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_PASSED" && ok "reusable workflow skips when non-scan need succeeded" || bad "reusable workflow skips when non-scan need succeeded"
gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_CANCELLED" && bad "reusable workflow files when non-scan need cancelled" || ok "reusable workflow files when non-scan need cancelled"
gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_MISSING" && bad "reusable workflow files when non-scan need missing" || ok "reusable workflow files when non-scan need missing"

# Local reusable workflow (`uses: ./.github/workflows/local-pr.yml`)
REUSABLE_USES="./.github/workflows/local-pr.yml"
gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_SKIPPED" && ok "local reusable workflow resolved at head_sha" || bad "local reusable workflow resolved at head_sha"

# Invalid / traversal reusable workflow ref fails open (returns 1)
REUSABLE_USES="shared/workflows/.github/workflows/../../etc/passwd@main"
gate_job_only_aggregates_scans o/r .github/workflows/caller.yml abcdef1 "$JOBS_CHECKS_SKIPPED" && bad "path traversal uses fails open" || ok "path traversal uses fails open"

run_tracked_on_open_scan_issue o/r 123456 && ok "run in tracker comment" || bad "run in tracker comment"
TRACKER_MODE="plain"
run_tracked_on_open_scan_issue o/r 123456 && ok "plain run id matches" || bad "plain run id matches"
TRACKER_MODE="comment"
run_tracked_on_open_scan_issue o/r 1234 && bad "id prefix must not match" || ok "id prefix must not match"
TRACKER_MODE="none"
run_tracked_on_open_scan_issue o/r 123456 && bad "untracked run files" || ok "untracked run files"

exit "$fail"
