#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Draft PR check failures are not mined as systemic sources (GH#40902).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
HELPER="${SCRIPT_DIR}/../gh-failure-miner-helper.sh"

# shellcheck disable=SC1090
source <(sed -n '/^parse_commit_sha_from_subject_url()/,/^}/p' "$HELPER")
# shellcheck disable=SC1090
source <(sed -n '/^resolve_source_from_subject()/,/^}/p' "$HELPER")

PR_FIXTURE=""
# Stub: the helper fetches repos/<slug>/pulls/<n>; return the current fixture.
gh() {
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

exit "$fail"
