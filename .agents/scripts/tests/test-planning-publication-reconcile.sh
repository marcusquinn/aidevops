#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RECONCILER="${SCRIPT_DIR}/../planning-publication-reconcile.sh"
WORKFLOW="${SCRIPT_DIR}/../../../.github/workflows/issue-sync-reusable.yml"
# Literal source snippets: dollar-prefixed names must not expand in this test.
# shellcheck disable=SC2016
REMOVE_PATTERN='--remove-label "$PUBLICATION_PENDING_LABEL"'
# shellcheck disable=SC2016
WORKFLOW_PATTERN='--repo "$PUBLICATION_REPO" --sha "$PUBLICATION_SHA"'
# shellcheck disable=SC2016
VERIFY_PATTERN='_publication_issue_has_labels "$issue_json" "$desired_labels"'
# shellcheck disable=SC2016
SAFE_EDIT_PATTERN='gh_issue_edit_safe "$issue_num" --repo "$repo"'

# shellcheck source=../planning-publication-reconcile.sh
source "$RECONCILER"

task_line='- [ ] t9000 Reconcile publication #auto-dispatch #bug ~1h ref:GH#77 logged:2026-08-11'
desired_labels=$(_publication_desired_labels "$task_line")
[[ ",${desired_labels}," == *",auto-dispatch,"* ]]
[[ ",${desired_labels}," == *",bug,"* ]]
issue_json='{"labels":[{"name":"publication:pending"}]}'
[[ "$(_publication_status_label "$desired_labels" 0 "$issue_json")" == "status:available" ]]
issue_json='{"labels":[{"name":"auto-dispatch"},{"name":"bug"},{"name":"status:available"}]}'
_publication_issue_has_labels "$issue_json" 'auto-dispatch,bug,status:available'
[[ -z "$(_publication_desired_labels '- [ ] t9001 Manual task ~1h ref:GH#78 logged:2026-08-11')" ]]
held_task_line='- [ ] t9003 Held foundation #no-auto-dispatch #bug ~1h ref:GH#80 logged:2026-08-11'
held_labels=$(_publication_desired_labels "$held_task_line")
[[ ",${held_labels}," == *",no-auto-dispatch,"* ]]
[[ "$(_publication_status_label "$held_labels" 0 '{"labels":[{"name":"publication:pending"}]}')" == "status:available" ]]
blocked_task_line='- [ ] t9002 Blocked publication #auto-dispatch #bug ~1h blocked-by:t9000 ref:GH#79 logged:2026-08-11'
_publication_task_has_dependency "$blocked_task_line"
[[ "$(_publication_status_label "$desired_labels" 1 '{"labels":[{"name":"publication:pending"}]}')" == "status:blocked" ]]
[[ -z "$(_publication_status_label "$desired_labels" 1 '{"labels":[{"name":"status:in-progress"}]}')" ]]
printf 'PASS production helpers project and verify intended labels\n'

# GH#33921: native blockedBy edges (no TODO marker) block; lookup failure fails closed.
(
	plain_line='- [ ] t9004 Native blocker #auto-dispatch ~1h ref:GH#81 logged:2026-08-11'
	gh() { printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"state":"OPEN"}],"pageInfo":{"hasNextPage":false}}}}}}\n'; }
	_publication_task_has_dependency "$plain_line" '{"labels":[]}' example/repo 81
	gh() { printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"state":"CLOSED"}],"pageInfo":{"hasNextPage":false}}}}}}\n'; }
	if _publication_task_has_dependency "$plain_line" '{"labels":[]}' example/repo 81; then exit 1; fi
	gh() { return 1; }
	_publication_task_has_dependency "$plain_line" '{"labels":[]}' example/repo 81
	gh() { printf 'garbage\n'; }
	_publication_task_has_dependency "$plain_line" '{"labels":[]}' example/repo 81
)
printf 'PASS native blockedBy projects blocked and fails closed\n'

# GH#32904: readiness gates only auto-dispatch projection, before any mutation.
(
	_publication_brief_ready() { return 1; }
	_publication_dispatch_ready t9003 "$held_labels"
	_publication_dispatch_ready t9001 ''
	if _publication_dispatch_ready t9000 "$desired_labels"; then exit 1; fi
	_publication_brief_ready() { return 0; }
	_publication_dispatch_ready t9000 "$desired_labels"
)
reconcile_body=$(sed -n '/^_publication_reconcile_one()/,/^}/p' "$RECONCILER")
readiness_line=$(grep -n -m1 '_publication_dispatch_ready ' <<<"$reconcile_body" | cut -d: -f1)
first_edit_line=$(grep -n -m1 'gh_issue_edit_safe ' <<<"$reconcile_body" | cut -d: -f1)
[[ -n "$readiness_line" && -n "$first_edit_line" && "$readiness_line" -lt "$first_edit_line" ]]
if grep -Fq 'check-readiness' < <(sed -n '/^_publication_validate_mapping()/,/^}/p' "$RECONCILER"); then
	exit 1
fi
printf 'PASS held and untagged tasks publish without worker readiness; auto-dispatch stays gated\n'

grep -Fq '_publication_exact_default_snapshot' "$RECONCILER"
grep -Fq '_publication_validate_mapping' "$RECONCILER"
grep -Fq 'issue_sync_prepare_ci_context || return 1' "$RECONCILER"
grep -Fq 'verify-brief-helper.sh" check-readiness' "$RECONCILER"
grep -Fq -- "$REMOVE_PATTERN" "$RECONCILER"
grep -Fq -- "$SAFE_EDIT_PATTERN" "$RECONCILER"
if grep -Fq 'gh-write-helper.sh" issue edit' "$RECONCILER"; then
	exit 1
fi
grep -Fq 'Reconcile pending planning publication' "$WORKFLOW"
grep -Fq -- "$WORKFLOW_PATTERN" "$WORKFLOW"

remove_line=$(grep -n -- "$REMOVE_PATTERN" "$RECONCILER" | cut -d: -f1 | tail -1)
verify_line=$(grep -n -m1 -- "$VERIFY_PATTERN" "$RECONCILER" | cut -d: -f1)
[[ "$remove_line" -gt "$verify_line" ]]

awk '
	/name: Reconcile pending planning publication/ { publication_line = NR }
	/name: Reconcile issue relationships/ { relationship_line = NR }
	/name: Enrich plan-linked issues/ { enrichment_line = NR }
	END {
		exit !(publication_line > 0 && publication_line < relationship_line && publication_line < enrichment_line)
	}
' "$WORKFLOW"

grep -Fq 'continue-on-error: true' "$WORKFLOW"
grep -Fq "if: always() && steps.check-author.outputs.skip != 'true'" "$WORKFLOW"
awk '
	/name: Reconcile pending planning publication/ { publication_line = NR }
	/name: Reconcile issue relationships/ { relationship_line = NR }
	/name: Report planning publication failure/ { failure_line = NR }
	END { exit !(publication_line < relationship_line && relationship_line < failure_line) }
' "$WORKFLOW"

mutation_log=$(mktemp)
cleanup() {
	rm -f "$mutation_log"
	return 0
}
trap cleanup EXIT

_publication_validate_mapping() {
	local task_id="$1"
	local issue_num="$2"
	printf -- '- [ ] %s Partial batch #auto-dispatch #bug blocked-by:t9000 ref:GH#%s\n' "$task_id" "$issue_num"
	return 0
}

_publication_brief_ready() {
	return 0
}

gh_issue_edit_safe() {
	local issue_num="$1"
	shift
	printf '%s %s\n' "$issue_num" "$*" >>"$mutation_log"
	if [[ "$issue_num" == "78" && "$*" == *"--add-label"* ]]; then
		return 1
	fi
	if [[ "$issue_num" == "80" && "$*" == *"--remove-label status:available,status:blocked"* ]] && \
		grep -q '^80 .*--remove-label publication:pending' "$mutation_log"; then
		return 1
	fi
	return 0
}

gh() {
	local command="$1"
	local subcommand="$2"
	local issue_num="$3"
	local labels='[{"name":"publication:pending"}]'
	: "$command" "$subcommand"
	if grep -q "^${issue_num} .*--add-label" "$mutation_log"; then
		labels='[{"name":"publication:pending"},{"name":"auto-dispatch"},{"name":"bug"},{"name":"status:blocked"}]'
	fi
	if [[ "$issue_num" == "79" && "$labels" == *"status:blocked"* ]]; then
		labels='[{"name":"publication:pending"},{"name":"auto-dispatch"},{"name":"bug"},{"name":"status:blocked"},{"name":"status:in-progress"}]'
	fi
	if [[ "$issue_num" == "80" ]] && grep -q '^80 .*--remove-label publication:pending' "$mutation_log"; then
		labels='[{"name":"auto-dispatch"},{"name":"bug"},{"name":"status:blocked"},{"name":"status:in-progress"}]'
	fi
	if grep -q "^${issue_num} .*--remove-label status:available,status:blocked" "$mutation_log"; then
		labels='[{"name":"publication:pending"},{"name":"auto-dispatch"},{"name":"bug"},{"name":"status:in-progress"}]'
	fi
	if grep -q "^${issue_num} .*--remove-label publication:pending" "$mutation_log"; then
		labels="${labels//\{\"name\":\"publication:pending\"\},/}"
	fi
	printf '{"number":%s,"title":"t%s: Partial batch","state":"OPEN","labels":%s}\n' \
		"$issue_num" "$((8923 + issue_num))" "$labels"
	return 0
}

failed=0
_publication_reconcile_one example/repo t9000 77 || failed=$((failed + 1))
_publication_reconcile_one example/repo t9002 79 || failed=$((failed + 1))
_publication_reconcile_one example/repo t9003 80 || failed=$((failed + 1))
_publication_reconcile_one example/repo t9001 78 || failed=$((failed + 1))
[[ "$failed" -eq 2 ]]
grep -q '^77 .*--add-label auto-dispatch,bug,status:blocked' "$mutation_log"
grep -q '^77 .*--remove-label status:available' "$mutation_log"
grep -q '^77 .*--remove-label publication:pending' "$mutation_log"
grep -q '^79 .*--remove-label status:available,status:blocked' "$mutation_log"
grep -q '^79 .*--remove-label publication:pending' "$mutation_log"
grep -q '^80 .*--add-label publication:pending' "$mutation_log"
grep -q '^80 .*--remove-label status:available,status:blocked' "$mutation_log"
if grep -q '^78 .*--remove-label publication:pending' "$mutation_log"; then
	exit 1
fi

printf 'PASS exact-SHA mapping validation precedes blocker removal\n'
printf 'PASS default-branch workflow reconciles publication before maintenance\n'
printf 'PASS partial batches leave earlier dependencies blocked and later failures pending\n'

# Exercise the real mapping gate and batch classification without GitHub edits.
(
	# shellcheck source=../planning-publication-reconcile.sh
	source "$RECONCILER"
	issue_sync_prepare_ci_context() { return 0; }
	_publication_exact_default_snapshot() { return 0; }
	gh_issue_edit_safe() { printf 'unexpected label edit\n' >&2; return 1; }
	gh() {
		if [[ "$1" == repo ]]; then
			printf 'main\n'
		else
			printf '[{"number":77,"title":"t9000: unpublished","createdAt":"%s"}]\n' "$fixture_created_at"
		fi
		return 0
	}
	_publication_task_line() { return 1; }
	fixture_created_at=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
	output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789)
	[[ "$output" == *'PUBLICATION_RECONCILE_SUMMARY reconciled=0 deferred=1 stale=0 failed=0'* ]]
	fixture_created_at='2020-01-01T00:00:00Z'
	if output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789); then exit 1; fi
	[[ "$output" == *'PUBLICATION_RECONCILE_SUMMARY reconciled=0 deferred=0 stale=1 failed=0'* ]]
	fixture_created_at='invalid'
	if output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789); then exit 1; fi
	[[ "$output" == *'PUBLICATION_RECONCILE_SUMMARY reconciled=0 deferred=0 stale=1 failed=0'* ]]
	_publication_task_line() { printf '%s\n' '- [ ] t9000 unpublished ref:GH#77'; return 0; }
	fixture_created_at=$(date -u +'%Y-%m-%dT%H:%M:%SZ')
	if output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789); then exit 1; fi
	[[ "$output" == *'PUBLICATION_RECONCILE_SUMMARY reconciled=0 deferred=0 stale=0 failed=1'* ]]
)
printf 'PASS young absent tasks defer; stale, malformed timestamp and missing brief fail without edits\n'

# A not-worker-ready auto-dispatch brief is held (exit 0, one diagnostic), a ready
# task still reconciles, and a genuine failure still fails the run.
held_tmp=$(mktemp -d)
(
	# shellcheck source=../planning-publication-reconcile.sh
	source "$RECONCILER"
	issue_sync_prepare_ci_context() { return 0; }
	_publication_exact_default_snapshot() { return 0; }
	note_log="${held_tmp}/notes"
	: >"$note_log"
	_publication_note_brief_not_ready() { printf '%s|%s\n' "$2" "$4" >>"$note_log"; return 0; }
	_publication_validate_mapping() {
		printf -- '- [ ] %s Task #auto-dispatch ref:GH#%s\n' "$1" "$2"
		return 0
	}
	_publication_brief_ready() {
		if [[ "$1" == *t9200-brief.md ]]; then
			printf 'WORKER_READY=false SCHEMA=v2\nVALIDATION_ERRORS=missing write surface\n'
			return 1
		fi
		return 0
	}
	gh() {
		if [[ "$1" == repo ]]; then
			printf 'main\n'
		elif [[ "$1" == issue && "$2" == list ]]; then
			printf '[{"number":91,"title":"t9200: stale brief","createdAt":"2020-01-01T00:00:00Z"},{"number":92,"title":"t9201: ready","createdAt":"2020-01-01T00:00:00Z"}]\n'
		else
			printf '{"number":%s,"title":"t9201: ready","state":"OPEN","labels":[{"name":"publication:pending"}]}\n' "$3"
		fi
		return 0
	}
	# Held-only run: exit 0, held=1 failed=0, diagnostic names validator errors.
	gh_issue_edit_safe() { return 1; }
	output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789 --task t9200)
	[[ "$output" == *'failed=0 unmapped=0 held=1'* ]]
	grep -q 'VALIDATION_ERRORS=missing write surface' "$note_log"
	# Ready task whose label edit errors is a genuine failure (non-zero).
	if output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789 --task t9201); then exit 1; fi
	[[ "$output" == *'failed=1'* ]]
	# Mixed run: held does not mask the genuine failure, but alone never fails.
	if output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789); then exit 1; fi
	[[ "$output" == *'failed=1 unmapped=0 held=1'* ]]
)
rm -rf "$held_tmp"
printf 'PASS not-ready auto-dispatch brief is held without failing; genuine failures still fail\n'

# The diagnostic is idempotent via its marker.
(
	# shellcheck source=../planning-publication-reconcile.sh
	source "$RECONCILER"
	comment_log=$(mktemp)
	gh_issue_comment() { printf '%s\n' "$1" >>"$comment_log"; return 0; }
	gh() {
		if [[ "$2" == *"/issues/401/"* ]]; then printf '9001\n'; fi
		return 0
	}
	_publication_note_brief_not_ready example/repo 400 t9200 'VALIDATION_ERRORS=x'
	_publication_note_brief_not_ready example/repo 401 t9200 'VALIDATION_ERRORS=x'
	[[ "$(cat "$comment_log")" == "400" ]]
	rm -f "$comment_log"
)
printf 'PASS brief-not-ready diagnostic is posted once per issue\n'

# GH#33321: unmapped pending issues are a distinct, non-fatal class that cannot
# consume the reconcile budget; ref:GH#N maps issues without a tNNN title.
unmapped_tmp=$(mktemp -d)
(
	# shellcheck source=../planning-publication-reconcile.sh
	source "$RECONCILER"
	cd "$unmapped_tmp"
	printf '%s\n' '- [ ] t9100 Benchmark roadmap item #auto-dispatch ~1h ref:GH#55 logged:2026-10-01' >TODO.md
	[[ "$(_publication_task_id_for_ref 55)" == "t9100" ]]
	if _publication_task_id_for_ref 5 >/dev/null; then exit 1; fi
	if _publication_task_id_for_ref 56 >/dev/null; then exit 1; fi
	issue_sync_prepare_ci_context() { return 0; }
	_publication_exact_default_snapshot() { return 0; }
	attempt_log="${unmapped_tmp}/attempts"
	note_log="${unmapped_tmp}/notes"
	: >"$attempt_log"
	: >"$note_log"
	_publication_reconcile_one() { printf '%s %s %s\n' "$2" "$3" "${4:-1}" >>"$attempt_log"; return 0; }
	_publication_note_unmapped() { printf '%s\n' "$2" >>"$note_log"; return 0; }
	gh() {
		if [[ "$1" == repo ]]; then
			printf 'main\n'
			return 0
		fi
		# Newest first: twelve stale unmapped issues ahead of two mapped ones.
		jq -cn '[range(200; 212) | {number: ., title: "PF-D\(.): Benchmark", createdAt: "2020-01-01T00:00:00Z"}]
			+ [{number: 55, title: "PF-D03: Benchmark roadmap item", createdAt: "2020-01-01T00:00:00Z"},
			   {number: 77, title: "t9000: Valid task", createdAt: "2020-01-01T00:00:00Z"}]'
		return 0
	}
	PUBLICATION_LIMIT=10
	output=$(cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789)
	[[ "$output" == *'PUBLICATION_RECONCILE_SUMMARY reconciled=2 deferred=0 stale=0 failed=0 unmapped=12'* ]]
	grep -qx 't9100 55 0' "$attempt_log"
	grep -qx 't9000 77 1' "$attempt_log"
	[[ "$(grep -c . "$note_log")" -eq 10 ]]
)
printf 'PASS unmapped pending issues are reported distinctly, never starve mapped tasks, and ref:GH maps untitled tasks\n'

(
	# shellcheck source=../planning-publication-reconcile.sh
	source "$RECONCILER"
	comment_log="${unmapped_tmp}/comments"
	: >"$comment_log"
	gh_issue_comment() { printf '%s\n' "$1" >>"$comment_log"; return 0; }
	gh() {
		if [[ "$2" == *"/issues/301/"* ]]; then printf '9001\n'; fi
		return 0
	}
	_publication_note_unmapped example/repo 300
	_publication_note_unmapped example/repo 301
	[[ "$(cat "$comment_log")" == "300" ]]
)
rm -rf "$unmapped_tmp"
printf 'PASS stale unmapped diagnostic is posted once per issue\n'

# A closed sweep must verify the live state and canonical mapping before editing.
(
	gh_publication_default_has_ref() { [[ "$2" != "92" ]]; return $?; }
	gh() {
		if [[ "$1" == "issue" && "$2" == "list" ]]; then
			printf '[{"number":90},{"number":91},{"number":92}]\n'
		elif [[ "$3" == "90" ]] && grep -q '^90 .*--remove-label publication:pending' "$mutation_log"; then
			printf '{"state":"CLOSED","labels":[]}\n'
		elif [[ "$3" == "90" ]]; then
			printf '{"state":"CLOSED","labels":[{"name":"publication:pending"}]}\n'
		else
			printf '{"state":"OPEN","labels":[{"name":"publication:pending"}]}\n'
		fi
		return 0
	}
	_publication_sweep_closed_one example/repo 90
	_publication_sweep_closed_one example/repo 90
	_publication_sweep_closed_one example/repo 91
	_publication_sweep_closed_one example/repo 92
)
grep -q '^90 .*--remove-label publication:pending' "$mutation_log"
[[ "$(grep -c '^90 .*--remove-label publication:pending' "$mutation_log")" -eq 1 ]]
if grep -Eq '^(91|92) .*--remove-label publication:pending' "$mutation_log"; then exit 1; fi
printf 'PASS closed sweep only removes a verified closed canonical issue label\n'

ci_tmp=$(mktemp -d)
if (
	export HOME="$ci_tmp/reconciler-home" RUNNER_TEMP="$ci_tmp/reconciler-runner"
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY=example/repo
	unset PRIVACY_REPOS_CONFIG AIDEVOPS_REPOS_JSON _ISSUE_SYNC_CI_CONTEXT_LOADED
	mkdir -p "$HOME" "$RUNNER_TEMP"
	# Production loads the wrappers before the step prepares context; the
	# privacy guard then assigns its absent home default at source time.
	# shellcheck source=../privacy-guard-helper.sh
	source "$(dirname "$RECONCILER")/privacy-guard-helper.sh"
	[[ "$PRIVACY_REPOS_CONFIG" == "$HOME/.config/aidevops/repos.json" ]]
	_publication_exact_default_snapshot() { return 0; }
	_publication_reconcile_one() {
		[[ "$PRIVACY_REPOS_CONFIG" == "$AIDEVOPS_REPOS_JSON" ]]
		jq -e '.initialized_repos == [{"slug":"example/repo","role":"maintainer"}]' \
			"$PRIVACY_REPOS_CONFIG" >/dev/null
	}
	gh() {
		if [[ "$1" == "repo" ]]; then
			printf 'main\n'
		else
			printf '[{"number":77,"title":"t9000: Reconcile publication"}]\n'
		fi
	}
	cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789
); then
	printf 'PASS reconciler establishes CI context in its own workflow step\n'
else
	printf 'FAIL reconciler did not establish CI context before wrapper operations\n' >&2
	exit 1
fi

if (
	export HOME="$ci_tmp/reconciler-bad-home" RUNNER_TEMP="$ci_tmp/reconciler-bad-runner"
	export GITHUB_ACTIONS=true GITHUB_REPOSITORY='not-a-slug'
	unset PRIVACY_REPOS_CONFIG AIDEVOPS_REPOS_JSON _ISSUE_SYNC_CI_CONTEXT_LOADED
	mkdir -p "$HOME" "$RUNNER_TEMP"
	_publication_exact_default_snapshot() { return 0; }
	_publication_reconcile_one() { exit 1; }
	! cmd_reconcile --repo example/repo --sha 0123456789012345678901234567890123456789
); then
	printf 'PASS malformed reconciler CI identity fails before reconciliation\n'
else
	printf 'FAIL malformed reconciler CI identity reached reconciliation\n' >&2
	exit 1
fi
