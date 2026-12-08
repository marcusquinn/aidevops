#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
#
# Regression tests for GH#42183: needs-secret:<NAME> is a runner-capability
# declaration, not a workflow hold or blocked-companion label.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
SCRIPTS_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)" || exit 1

TESTS_RUN=0
TESTS_FAILED=0

assert_eq() {
	local name="$1" expected="$2" actual="$3"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS %s\n' "$name"
		return 0
	fi
	printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$name" "$expected" "$actual" >&2
	TESTS_FAILED=$((TESTS_FAILED + 1))
	return 0
}

test_candidate_filter_keeps_needs_secret_and_blocks_holds() {
	local out="" numbers=""
	out=$(
		SCRIPT_DIR="$SCRIPTS_ROOT"
		# shellcheck source=../pulse-repo-meta.sh
		source "${SCRIPTS_ROOT}/pulse-repo-meta.sh"
		infrastructure_advisory_jq_definition() {
			printf 'def aidevops_infrastructure_advisory: false;\n'
			return 0
		}
		local fixture='[
			{"number":101,"title":"ok secret","url":"https://github.com/o/r/issues/101","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-secret:FOO"}],"assignees":[]},
			{"number":102,"title":"multi secret","url":"https://github.com/o/r/issues/102","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-secret:FOO"},{"name":"needs-secret:BAR"}],"assignees":[]},
			{"number":103,"title":"nmr hold","url":"https://github.com/o/r/issues/103","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-maintainer-review"}],"assignees":[]},
			{"number":104,"title":"secret plus nmr","url":"https://github.com/o/r/issues/104","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-secret:FOO"},{"name":"needs-maintainer-review"}],"assignees":[]},
			{"number":105,"title":"dep hold","url":"https://github.com/o/r/issues/105","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-dependency"}],"assignees":[]},
			{"number":106,"title":"creds hold","url":"https://github.com/o/r/issues/106","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-credentials"}],"assignees":[]},
			{"number":107,"title":"bare needs-secret","url":"https://github.com/o/r/issues/107","createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","labels":[{"name":"auto-dispatch"},{"name":"status:available"},{"name":"needs-secret"}],"assignees":[]}
		]'
		_filter_dispatchable_issue_candidates_json "$fixture"
	)
	numbers=$(printf '%s' "$out" | jq -r '[.[].number] | join(",")')
	assert_eq "candidate filter allows needs-secret:* and excludes all other needs-* holds" "101,102" "$numbers"
	return 0
}

test_blocked_companion_ignores_needs_secret() {
	local out_secret="" out_creds="" out_live_secret="" out_live_dep=""
	out_secret=$(
		# shellcheck source=../shared-gh-wrappers-status.sh
		source "${SCRIPTS_ROOT}/shared-gh-wrappers-status.sh"
		if _blocked_flags_add_needs_label --add-label "needs-secret:FOO" >/dev/null; then
			printf 'matched'
		else
			printf 'none'
		fi
	)
	assert_eq "_blocked_flags_add_needs_label ignores needs-secret:*" "none" "$out_secret"

	out_creds=$(
		# shellcheck source=../shared-gh-wrappers-status.sh
		source "${SCRIPTS_ROOT}/shared-gh-wrappers-status.sh"
		_blocked_flags_add_needs_label --add-label "needs-secret:FOO,needs-credentials"
	)
	assert_eq "_blocked_flags_add_needs_label matches real needs-credentials companion" "needs-credentials" "$out_creds"

	out_live_secret=$(
		# shellcheck source=../shared-gh-wrappers-status.sh
		source "${SCRIPTS_ROOT}/shared-gh-wrappers-status.sh"
		print_warning() { return 0; }
		_rest_api_call() { printf '{"labels":[{"name":"needs-secret:FOO"}]}'; return 0; }
		_blocked_status_companion_label 1 o/r
	)
	assert_eq "_blocked_status_companion_label does not treat live needs-secret:* as hold reason" "needs-ai-recovery" "$out_live_secret"

	out_live_dep=$(
		# shellcheck source=../shared-gh-wrappers-status.sh
		source "${SCRIPTS_ROOT}/shared-gh-wrappers-status.sh"
		print_warning() { return 0; }
		_rest_api_call() { printf '{"labels":[{"name":"needs-dependency"}]}'; return 0; }
		_blocked_status_companion_label 1 o/r
	)
	assert_eq "_blocked_status_companion_label keeps live needs-dependency as hold reason" "" "$out_live_dep"
	return 0
}

test_sibling_reconcile_and_continuation_filters() {
	local norm_out="" conc_out=""
	norm_out=$(
		SCRIPT_DIR="$SCRIPTS_ROOT"
		# shellcheck source=../pulse-issue-reconcile-normalize.sh
		source "${SCRIPTS_ROOT}/pulse-issue-reconcile-normalize.sh"
		PULSE_QUEUED_SCAN_LIMIT=10
		_normalize_repo_listing() {
			printf '%s' '[
				{"number":201,"createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","assignees":[],"labels":[{"name":"status:blocked"},{"name":"needs-secret:FOO"}]},
				{"number":202,"createdAt":"2026-12-08T00:00:00Z","updatedAt":"2026-12-08T00:00:00Z","assignees":[],"labels":[{"name":"status:blocked"},{"name":"needs-credentials"}]}
			]'
			return 0
		}
		_fetch_label_invariant_rows o/r | awk -F'|' '{print $1 ":" $12}' | paste -sd ',' -
	)
	assert_eq "normalize has_needs is false for needs-secret:* and true for needs-credentials" "201:false,202:true" "$norm_out"

	conc_out=$(
		SCRIPT_DIR="$SCRIPTS_ROOT"
		# shellcheck source=../pulse-merge-partial-continuation.sh
		source "${SCRIPTS_ROOT}/pulse-merge-partial-continuation.sh"
		_pmpc_gh_read() {
			local ep="$2"
			if [[ "$ep" == *"/301" ]]; then
				printf '{"state":"open","pull_request":null,"assignees":[],"body":"_Supersedes #1 — this issue is the consolidated spec._","labels":[{"name":"consolidated"},{"name":"status:available"},{"name":"needs-secret:FOO"}]}'
			else
				printf '{"state":"open","pull_request":null,"assignees":[],"body":"_Supersedes #1 — this issue is the consolidated spec._","labels":[{"name":"consolidated"},{"name":"status:available"},{"name":"needs-maintainer-review"}]}'
			fi
			return 0
		}
		printf '%s,%s' "$(_pmpc_checkpoint_spec_state o/r 301 || true)" "$(_pmpc_checkpoint_spec_state o/r 302 || true)"
	)
	assert_eq "checkpoint spec restorable ignores needs-secret:* and blocks needs-maintainer-review" "restorable," "$conc_out"
	return 0
}

main() {
	test_candidate_filter_keeps_needs_secret_and_blocks_holds
	test_blocked_companion_ignores_needs_secret
	test_sibling_reconcile_and_continuation_filters
	printf '\nRan %s tests, %s failed.\n' "$TESTS_RUN" "$TESTS_FAILED"
	[[ "$TESTS_FAILED" -eq 0 ]]
}

main "$@"
