#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test: backfill-status-available must collapse multiple JSON
# documents from gh issue list before using jq length in arithmetic [[ ]].

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
BACKFILL_SCRIPT="${SCRIPT_DIR}/../backfill-status-available.sh"

TEST_ROOT=""

cleanup() {
	if [[ -n "$TEST_ROOT" && -d "$TEST_ROOT" ]]; then
		rm -rf "$TEST_ROOT"
	fi
	return 0
}

fail() {
	local message="$1"
	printf 'FAIL %s\n' "$message" >&2
	return 1
}

setup_test_env() {
	TEST_ROOT=$(mktemp -d)
	mkdir -p "${TEST_ROOT}/bin"
	export PATH="${TEST_ROOT}/bin:${PATH}"

	cat >"${TEST_ROOT}/bin/gh" <<'GHEOF'
#!/usr/bin/env bash
if [[ "${1:-}" == "issue" && "${2:-}" == "list" ]]; then
	printf '[{"number":1,"title":"ordinary candidate","author":{"login":"reporter"},"labels":[{"name":"auto-dispatch"}]},{"number":2,"title":"Dependency Dashboard","author":{"is_bot":true,"login":"app/renovate"},"labels":[{"name":"auto-dispatch"}]},{"number":3,"title":"chore(deps): update jq","author":{"is_bot":true,"login":"app/renovate"},"labels":[{"name":"auto-dispatch"}]},{"number":4,"title":"Dependency Dashboard help","author":{"login":"reporter"},"labels":[{"name":"auto-dispatch"}]}]\n[]\n'
	# Stale search hits must be rejected in both modes (GH#43627).
	jq -cn '[range(5;12) | {number:.,title:"stale hit",author:{login:"reporter"}}]'
	exit 0
fi

if [[ "${1:-}" == api && "${2:-}" == repos/owner/repo/issues/* ]]; then
	jq -cn --argjson n "${2##*/}" '
		{state:"open",assignees:[],labels:[{name:"auto-dispatch"}],
		 created_at:"2020-01-01T00:00:00Z",updated_at:"2020-01-01T00:00:00Z"}
		| if $n == 3 then .labels += [{name:"tier:high"}]
		  elif $n == 5 then .labels += [{name:"status:custom"}]
		  elif $n == 6 then .assignees = [{login:"worker"}]
		  elif $n == 7 then .updated_at = (now | todate)
		  elif $n == 8 then .state = "closed"
		  elif $n == 9 then .labels += [{name:"hold-for-review"}]
		  elif $n == 10 then .labels = []
		  elif $n == 11 then .created_at = (now | todate)
		  else . end'
	exit 0
fi

if [[ "$*" == "api --silent --method POST repos/owner/repo/issues/"* ]]; then
	case "$*" in
	*"/3/labels -f labels[]=status:available") exit 0 ;;
	*/[14]"/labels -f labels[]=status:available -f labels[]=tier:standard") exit 0 ;;
	*) exit 1 ;;
	esac
fi

exit 1
GHEOF
	chmod +x "${TEST_ROOT}/bin/gh"
	return 0
}

main() {
	trap cleanup EXIT
	setup_test_env

	local output
	output=$("$BACKFILL_SCRIPT" --dry-run --repo owner/repo 2>&1)

	if [[ "$output" == *"syntax error in expression"* ]]; then
		fail "arithmetic syntax error leaked for multi-document gh output"
	fi
	if [[ "$output" != *"Dry-run summary: 3 candidate(s) found"* ]]; then
		printf '%s\n' "$output" >&2
		fail "expected dashboard exclusion and three dispatchable candidates"
	fi
	if [[ "$output" == *"owner/repo#2"* ]]; then
		fail "expected Renovate Dependency Dashboard to be excluded"
	fi
	if [[ "$output" != *"owner/repo#1"* || "$output" != *"owner/repo#3"* || "$output" != *"owner/repo#4"* ]]; then
		printf '%s\n' "$output" >&2
		fail "expected ordinary, actionable Renovate, and non-bot dashboard-title issues"
	fi

	output=$("$BACKFILL_SCRIPT" --apply --repo owner/repo)
	[[ "$output" == *"found=3 applied=3 failed=0"* ]] || fail "unexpected live backfill: $output"

	printf 'PASS backfill-status-available normalizes gh output and verifies live candidates\n'
	return 0
}

main "$@"
