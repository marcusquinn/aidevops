#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Draft PR check failures are not mined as systemic sources (GH#40902).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"
EVENTS_LIB="${SCRIPT_DIR}/../gh-failure-miner-events.sh"
SIGNATURE_LIB="${SCRIPT_DIR}/../gh-failure-miner-signature.sh"

# shellcheck disable=SC1090
source <(sed -n '/^parse_commit_sha_from_subject_url()/,/^}/p' "$SIGNATURE_LIB")
# shellcheck disable=SC1090
source <(sed -n '/^resolve_source_from_subject()/,/^}/p' "$SIGNATURE_LIB")
# shellcheck disable=SC1090
source <(sed -n '/^workflow_run_from_open_draft_pr()/,/^}/p' "$EVENTS_LIB")

PR_FIXTURE=""
DRAFT_COUNT_FIXTURE=""
GH_CALLS_FILE=$(mktemp)
trap 'rm -f "$GH_CALLS_FILE"' EXIT
# Stub: repos/<slug>/pulls/<n> returns the PR fixture; the open-PR head lookup
# (already reduced by --jq in production) returns the draft count fixture.
# Calls are recorded in a file because the helper runs gh in a subshell.
gh() {
	printf '%s\n' "$*" >>"$GH_CALLS_FILE"
	if [[ "$*" == *"pulls?state=open&head="* ]]; then
		[[ "$DRAFT_COUNT_FIXTURE" == "fail" ]] && return 1
		printf '%s\n' "$DRAFT_COUNT_FIXTURE"
		return 0
	fi
	printf '%s\n' "$PR_FIXTURE"
	return 0
}

fail=0
check_source() {
	local label="$1" fixture="$2" expected_rc="$3"
	local rc=0
	PR_FIXTURE="$fixture"
	resolve_source_from_subject "https://api.github.com/repos/o/r/pulls/7" "o/r" "false" >/dev/null || rc=$?
	if [[ "$rc" == "$expected_rc" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s: expected rc %s got %s\n' "$label" "$expected_rc" "$rc"
		fail=1
	fi
	return 0
}

check_source "open ready PR is mined" '{"state":"open","draft":false,"head":{"sha":"abc123"}}' 0
check_source "open draft PR is skipped" '{"state":"open","draft":true,"head":{"sha":"abc123"}}' 1
check_source "missing draft field is mined" '{"state":"open","head":{"sha":"abc123"}}' 0
check_source "closed PR stays skipped" '{"state":"closed","draft":false,"head":{"sha":"abc123"}}' 1

# Workflow-run path (pull_request_target runs mined from the Actions API).
check_run() {
	local label="$1" run_json="$2" draft_count="$3" expected_rc="$4"
	local rc=0
	DRAFT_COUNT_FIXTURE="$draft_count"
	: >"$GH_CALLS_FILE"
	workflow_run_from_open_draft_pr "o/r" "$run_json" || rc=$?
	GH_CALLS=$(<"$GH_CALLS_FILE")
	if [[ "$rc" == "$expected_rc" ]]; then
		printf 'PASS %s\n' "$label"
	else
		printf 'FAIL %s: expected rc %s got %s (gh: %s)\n' "$label" "$expected_rc" "$rc" "$GH_CALLS"
		fail=1
	fi
	return 0
}
GH_CALLS=""

PRT_RUN='{"event":"pull_request_target","head_branch":"feature/x","head_repository":{"owner":{"login":"fork-owner"}}}'
check_run "pull_request_target run from open draft PR is skipped" "$PRT_RUN" 1 0
check_run "pull_request_target run from ready PR is mined" "$PRT_RUN" 0 1
check_run "draft lookup failure keeps the run" "$PRT_RUN" fail 1
check_run "schedule run never looks up PRs" '{"event":"schedule","head_branch":"main","head_repository":{"owner":{"login":"o"}}}' 1 1
if [[ -n "$GH_CALLS" ]]; then
	printf 'FAIL schedule run made a PR lookup: %s\n' "$GH_CALLS"
	fail=1
fi
check_run "head owner and branch are URI-encoded into the lookup" "$PRT_RUN" 1 0
if [[ "$GH_CALLS" != *"head=fork-owner%3Afeature%2Fx"* ]]; then
	printf 'FAIL head lookup not encoded: %s\n' "$GH_CALLS"
	fail=1
fi

exit "$fail"
