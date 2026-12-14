#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# gh-checks-wait-helper.sh - Delta-aware required-check polling for AI sessions

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"

LOG_PREFIX="GH-CHECKS-WAIT"
_GCW_DEFAULT_TIMEOUT="${AIDEVOPS_GH_CHECKS_TIMEOUT_SECONDS:-1800}"
# t19045: a headless worker that omits --timeout must stay inside the 600s
# shell-tool and activity-watchdog stall windows; match the worker contract's
# 200s wait-checks chunk (headless-runtime-contract.sh Mandatory behavior 8).
_GCW_DEFAULT_HEADLESS_TIMEOUT="${AIDEVOPS_GH_CHECKS_HEADLESS_TIMEOUT_SECONDS:-200}"
_GCW_DEFAULT_INITIAL_INTERVAL="${AIDEVOPS_GH_CHECKS_INITIAL_INTERVAL_SECONDS:-15}"
_GCW_DEFAULT_MAX_INTERVAL="${AIDEVOPS_GH_CHECKS_MAX_INTERVAL_SECONDS:-120}"
_GCW_DEFAULT_HEARTBEAT_INTERVAL="${AIDEVOPS_GH_CHECKS_HEARTBEAT_SECONDS:-120}"
readonly _GCW_BUCKET_PASS="pass" _GCW_BUCKET_PENDING="pending" _GCW_BUCKET_SKIPPING="skipping" _GCW_BUCKET_CANCEL="cancel"
_GCW_ACTIVE_DEFERRAL=""
_GCW_API_ERROR_VISIBLE=0
_GCW_NEXT_INTERVAL=""
_GCW_EMPTY_REQUIRED_SETTLE_SECONDS="${AIDEVOPS_GH_CHECKS_EMPTY_SETTLE_SECONDS:-90}"
# GH#35830: a concurrency-cancelled run (e.g. after `gh pr ready`) is superseded
# by a newer run that may not be visible yet. Treat cancel-only failures as
# pending for this grace window before calling them terminal.
_GCW_CANCEL_GRACE_SECONDS="${AIDEVOPS_GH_CHECKS_CANCEL_GRACE_SECONDS-180}"
_GCW_CANCEL_FIRST_EPOCH=""
_GCW_GRACED_CLASSIFICATION=""
_GCW_CONFIGURED_CACHED=0
_GCW_CONFIGURED_RC=1
_GCW_CONFIGURED_CONTEXTS=""
# GH#40059: active-workflow evidence for empty --all reads (""=unread).
readonly _GCW_WORKFLOWS_NONE="none" _GCW_WORKFLOWS_PRESENT="present"
_GCW_WORKFLOWS_STATE=""

usage() {
	cat <<'EOF'
Usage:
  gh-checks-wait-helper.sh wait PR_NUMBER [options]
  gh-checks-wait-helper.sh quota-report [WINDOW_SECONDS] [CI_JSONL]
      Emit quota-unattributed JSON evidence from response-owned local log samples
      (default: last 3600 seconds; no network calls). Remainders are upper bounds,
      not proof of bypass or attributed CI spend. Save stdout in the audit log.
  gh-checks-wait-helper.sh qlty-skips PR_NUMBER [--repo OWNER/REPO]
      Print "name<TAB>link" for each qlty check skipped as out of credits
      under ci-gate-policy rule 14 (nothing when none; exit 2 if unobservable).

Options:
  --repo OWNER/REPO          Repository (auto-detected when omitted)
  --all                      Include optional checks (default: required only)
  --timeout SECONDS          Overall timeout (default: 1800; 200 in headless
                             workers, AIDEVOPS_GH_CHECKS_HEADLESS_TIMEOUT_SECONDS)
  --initial-interval SECONDS First and post-transition poll interval (default: 15)
  --max-interval SECONDS     Maximum unchanged-state interval (default: 120)
  --heartbeat SECONDS        Sparse unchanged-state message interval (default: 120)

The initial state is printed once. Later polls emit only state transitions,
sparse heartbeats, and the terminal result. Pending timeouts return exit 8,
terminal failures return exit 1, and indeterminate API failures return exit 2.
Draft PRs with unchanged missing or skipped required checks return exit 9.
Required checks missing past the settle window on a PR that conflicts with its
base (GitHub starts no pull_request workflows) return exit 10 with a rebase step.
Required checks missing past the settle window when the head commit message
holds a CI-skip directive (GitHub starts no workflows) return exit 11.
EOF
	return 0
}

validate_nonnegative_integer() {
	local value="$1"
	[[ "$value" =~ ^[0-9]+$ ]]
	return $?
}

validate_positive_integer() {
	local value="$1"
	[[ "$value" =~ ^[1-9][0-9]*$ ]]
	return $?
}

# t19045: true inside a dispatched headless worker. Mirrors the dispatch
# markers listed for detect_session_origin (shared-gh-wrappers-session.sh).
_gcw_is_headless_worker() {
	local marker
	for marker in "${FULL_LOOP_HEADLESS:-}" "${AIDEVOPS_HEADLESS:-}" "${OPENCODE_HEADLESS:-}"; do
		case "$marker" in
		true | 1) return 0 ;;
		esac
	done
	return 1
}

resolve_repo() {
	local repo="$1"
	if [[ -n "$repo" ]]; then
		printf '%s\n' "$repo"
		return 0
	fi
	gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null
	return $?
}

fixture_for_poll() {
	local fixture_dir="$1"
	local poll_number="$2"
	local requested="${fixture_dir}/poll-${poll_number}.json"
	if [[ -f "$requested" ]]; then
		printf '%s\n' "$requested"
		return 0
	fi
	local candidate=""
	local path=""
	for path in "${fixture_dir}"/poll-*.json; do
		[[ -f "$path" ]] || continue
		candidate="$path"
	done
	[[ -n "$candidate" ]] || return 1
	printf '%s\n' "$candidate"
	return 0
}

# True when the exact reader's rc=1 diagnostic reports a valid empty selection
# for this mode: required-only and --all each accept only their own wording, so
# a required-mode message can never satisfy an --all wait or vice versa.
is_empty_selection_diagnostic() {
	local required_only="$1"
	local diagnostic="$2"
	if [[ "$required_only" -eq 1 ]]; then
		[[ "$diagnostic" =~ ^no\ required\ checks\ reported\ on\ the\ \'[^\']+\'\ branch$ ]]
		return $?
	fi
	[[ "$diagnostic" =~ ^no\ checks\ reported\ on\ the\ \'[^\']+\'\ branch$ ]]
	return $?
}

fetch_checks() {
	local pr_number="$1"
	local repo="$2"
	local required_only="$3"
	local poll_number="$4"
	local expected_head_sha="$5"
	local fixture_dir="${AIDEVOPS_GH_CHECKS_FIXTURE_DIR:-}"
	if [[ -n "$fixture_dir" ]]; then
		local fixture=""
		fixture=$(fixture_for_poll "$fixture_dir" "$poll_number") || return 1
		python3 - "$fixture" <<'PY'
import sys
with open(sys.argv[1], encoding="utf-8") as source:
    sys.stdout.write(source.read())
PY
		return 0
	fi
	local selection_mode="all"
	if [[ "$required_only" -eq 1 ]]; then
		selection_mode="required"
	fi
	local rc=0
	local checks=""
	local checks_stderr=""
	local checks_stderr_file=""
	checks_stderr_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-gh-checks-wait.XXXXXX") || return 1
	if declare -F gh_pr_checks_observed_json >/dev/null 2>&1; then
		checks=$(gh_pr_checks_observed_json "$repo" "$pr_number" "$selection_mode" "$expected_head_sha" \
			2>"$checks_stderr_file") || rc=$?
	else
		checks=$(gh_pr_checks_exact_json "$repo" "$pr_number" "$selection_mode" "$expected_head_sha" \
			2>"$checks_stderr_file") || rc=$?
	fi
	checks_stderr=$(<"$checks_stderr_file")
	rm -f "$checks_stderr_file"
	if [[ "$rc" -eq 1 && -z "$checks" ]] && is_empty_selection_diagnostic "$required_only" "$checks_stderr"; then
		printf '[]\n'
		return 0
	fi
	if [[ -n "$checks_stderr" ]]; then
		printf '%s\n' "$checks_stderr" >&2
		return "$rc"
	fi
	if [[ "$rc" -eq 0 || "$rc" -eq 1 || "$rc" -eq 8 ]]; then
		printf '%s' "$checks"
		return 0
	fi
	return "$rc"
}

current_epoch() {
	if [[ "${AIDEVOPS_GH_CHECKS_TEST_NOW_EPOCH:-}" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$AIDEVOPS_GH_CHECKS_TEST_NOW_EPOCH"
		return 0
	fi
	date +%s
	return $?
}

classify_fetch_diagnostic() {
	local diagnostic="$1"
	local deadline="unknown"
	if [[ "$diagnostic" == *"error_kind=github-api-read-deferred attempted=false deferred_by=local_admission "* ]]; then
		[[ ! "$diagnostic" =~ retry_at=([0-9]+([.][0-9]+)?) ]] || deadline="${BASH_REMATCH[1]}"
		printf 'local-admission\t%s\n' "$deadline"
		return 0
	fi
	if [[ "$diagnostic" == *"error_kind=github-api-cooldown"* ]]; then
		[[ ! "$diagnostic" =~ expires_at=([0-9]+([.][0-9]+)?) ]] || deadline="${BASH_REMATCH[1]}"
		printf 'cooldown\t%s\n' "$deadline"
		return 0
	fi
	if [[ "$diagnostic" == *"malformed"* || "$diagnostic" == *"partial"* ||
		"$diagnostic" == *"incomplete"* || "$diagnostic" == *"aggregation failed"* ]]; then
		printf 'malformed\tunknown\n'
		return 0
	fi
	if [[ "$diagnostic" == *"attempted=true"* ]]; then
		printf 'api-failure\tunknown\n'
		return 0
	fi
	printf 'unavailable\tunknown\n'
	return 0
}

deferral_delay() {
	local deadline="$1" now_epoch="$2" remaining="$3"
	local jitter="${AIDEVOPS_GH_CHECKS_DEFERRAL_JITTER_SECONDS:-$((RANDOM % 3))}"
	[[ "$jitter" =~ ^[0-5]$ ]] || jitter=0
	python3 - "$deadline" "$now_epoch" "$remaining" "$jitter" <<'PY'
import math
import sys

try:
    deadline = float(sys.argv[1])
    now = int(sys.argv[2])
    remaining = int(sys.argv[3])
    jitter = int(sys.argv[4])
except (ValueError, IndexError):
    raise SystemExit(2)

if not math.isfinite(deadline):
    raise SystemExit(2)
delay = max(0, math.ceil(deadline - now)) + jitter
if delay >= remaining:
    raise SystemExit(2)
print(delay)
PY
	return $?
}

handle_unavailable_fetch() {
	local diagnostic="$1" elapsed="$2" timeout="$3" now_epoch="$4"
	local interval="$5" max_interval="$6"
	local fetch_kind="" fetch_deadline="unknown" classification="" delay="" remaining=0 deferral_key=""
	classification=$(classify_fetch_diagnostic "$diagnostic")
	IFS=$'\t' read -r fetch_kind fetch_deadline <<<"$classification"
	if [[ ("$fetch_kind" == "local-admission" || "$fetch_kind" == "cooldown") && "$fetch_deadline" != "unknown" ]]; then
		remaining=$((timeout - elapsed))
		delay=$(deferral_delay "$fetch_deadline" "$now_epoch" "$remaining" 2>/dev/null || true)
		if [[ -z "$delay" ]]; then
			printf 'INDETERMINATE: GitHub check observation deferred until %s beyond the remaining %ss timeout\n' "$fetch_deadline" "$remaining" >&2
			return 2
		fi
		deferral_key="${fetch_kind}:${fetch_deadline}"
		if [[ "$_GCW_ACTIVE_DEFERRAL" != "$deferral_key" ]]; then
			printf 'GitHub check observation deferred by %s until epoch %s; pausing without intermediate calls\n' "$fetch_kind" "$fetch_deadline" >&2
			_GCW_ACTIVE_DEFERRAL="$deferral_key"
		fi
		poll_sleep "$delay"
		_GCW_NEXT_INTERVAL="$interval"
		return 0
	fi
	if [[ "$_GCW_API_ERROR_VISIBLE" -eq 0 ]]; then
		case "$fetch_kind" in
		malformed) printf 'WARN: required-check evidence was malformed; retaining the last verified state and retrying\n' >&2 ;;
		api-failure) printf 'WARN: attempted GitHub/API read failed; retaining the last verified state and retrying\n' >&2 ;;
		*) printf 'WARN: required-check state unavailable; retaining the last verified state and retrying\n' >&2 ;;
		esac
		_GCW_API_ERROR_VISIBLE=1
	fi
	if [[ "$elapsed" -ge "$timeout" ]]; then
		printf 'INDETERMINATE: required-check state unavailable after %ss\n' "$elapsed" >&2
		return 2
	fi
	poll_sleep "$interval"
	_GCW_NEXT_INTERVAL=$(next_interval "$interval" "$max_interval")
	return 0
}

canonicalize_checks() {
	local raw="$1"
	printf '%s' "$raw" | jq -c '
		if type != "array" then error("checks result is not an array") else . end
		| map({name:(.name // "unnamed"), workflow:(.workflow // ""), state:(.state // "unknown"), bucket:(.bucket // "unknown"), link:(.link // ""), description:(.description // "")})
		| sort_by(.workflow, .name, .link)
	' 2>/dev/null
	return $?
}

# Keep this separate from Actions billing-annotation signatures: qlty reports a
# commit status description. Exact naming excludes the Qlty Regression Gate job.
# GH#42895: also treat non-required never-terminal "qlty usage" pending statuses
# as skipping so --all waits do not stall when monthly minutes reach 80-90%+.
apply_qlty_billing_policy() {
	local checks="$1" policy="$2" required_only="${3:-0}"
	printf '%s' "$checks" | jq -c --arg policy "$policy" --arg pending "$_GCW_BUCKET_PENDING" \
		--arg skipping "$_GCW_BUCKET_SKIPPING" --argjson required_only "$required_only" '
		map(if $required_only == 0 and (.name | test("^qlty usage$"; "i")) and .bucket == $pending and (.workflow // "") == ""
		then . + {bucket: $skipping, qlty_usage: true}
		elif (.name | test("^qlty check$"; "i")) and .bucket == "fail"
			and (.description | test("out of ((analysis )?minutes|credits)"; "i"))
		then . + {qlty_billing: true}
			| if $policy == "limited" then .bucket = $skipping else . end
		else . end)
	'
	return $?
}

# GH#42895: Qlty enforces account-wide monthly analysis minutes on personal
# accounts (including public repos) as well as private and organisation repos.
# Keep strict metadata validation so unavailable/malformed reads fail closed.
read_qlty_credit_policy() {
	local repo="$1" metadata="" policy=""
	metadata=$(gh api "repos/${repo}" 2>/dev/null) || {
		printf 'unknown\n'
		return 0
	}
	policy=$(printf '%s' "$metadata" | jq -er '
		if (.private | type) != "boolean" or (.owner.type != "User" and .owner.type != "Organization") then
			error("invalid repository billing metadata")
		else "limited" end
	' 2>/dev/null) || policy="unknown"
	printf '%s\n' "$policy"
	return 0
}

emit_qlty_billing_notes() {
	local checks="$1" previous="$2" policy="$3"
	printf '%s' "$checks" | jq -r --argjson previous "${previous:-[]}" --arg policy "$policy" '
		.[] | select(.qlty_billing == true) | . as $check
		| select(any($previous[]; .qlty_billing == true and .name == $check.name
			and .workflow == $check.workflow and .link == $check.link and .bucket == $check.bucket) | not)
		| if .bucket == "skipping" then "SKIPPED (qlty out of credits): \(.name)\(if .link == "" then "" else " " + .link end)"
		else "NOTE: repository credit policy unavailable; retaining qlty billing failure: \(.name)" end
	'
	return 0
}

# GH#38385: a failing Codacy check whose head commit has no new issues and whose
# PR-level issue lines are gone from the head is stale PR aggregation. Evidence
# comes from codacy-stale-check-helper.sh (fails closed). The verdict is cached
# per wait in _GCW_CODACY_VERDICT ("" = unchecked, "stale:<evidence>", "real").
_GCW_CODACY_VERDICT=""
_GCW_CODACY_CHECKS=""

# Result is returned in _GCW_CODACY_CHECKS (not stdout) so the verdict cache
# survives across polls. Only the issue-aggregation check is suppressed; Codacy
# coverage checks keep their own failures.
apply_codacy_stale_policy() {
	local checks="$1" pr_number="$2" repo="$3"
	local has_fail="" evidence="" rc=0
	has_fail=$(printf '%s' "$checks" | jq -r 'any(.[]; (.name | test("^codacy static code analysis"; "i")) and (.bucket | . == "fail"))')
	if [[ "$has_fail" != "true" ]]; then
		_GCW_CODACY_CHECKS="$checks"
		return 0
	fi
	if [[ -z "$_GCW_CODACY_VERDICT" ]]; then
		evidence=$("${SCRIPT_DIR}/codacy-stale-check-helper.sh" classify "$pr_number" --repo "$repo" 2>/dev/null) || rc=$?
		if [[ "$rc" -eq 0 && "$evidence" == STALE* ]]; then
			_GCW_CODACY_VERDICT="stale:${evidence}"
		else
			_GCW_CODACY_VERDICT="real"
		fi
	fi
	if [[ "$_GCW_CODACY_VERDICT" != stale:* ]]; then
		_GCW_CODACY_CHECKS="$checks"
		return 0
	fi
	_GCW_CODACY_CHECKS=$(printf '%s' "$checks" | jq -c --arg ev "${_GCW_CODACY_VERDICT#stale:}" '
		map(if (.name | test("^codacy static code analysis"; "i")) and (.bucket | . == "fail")
		then . + {codacy_stale: $ev, bucket: "skipping"} else . end)')
	return 0
}

emit_codacy_stale_notes() {
	local checks="$1" previous="$2"
	printf '%s' "$checks" | jq -r --argjson previous "${previous:-[]}" '
		.[] | select(.codacy_stale != null) | . as $check
		| select(any($previous[]; .codacy_stale != null and .name == $check.name and .link == $check.link) | not)
		| "\(.codacy_stale): \(.name) \(.link)"
	'
	return 0
}

state_counts() {
	local checks="$1"
	local missing_contexts="${2:-}"
	printf '%s' "$checks" | jq -r --arg missing "$missing_contexts" '
		group_by(.bucket)
		| map("\(.[0].bucket)=\(length)")
		| if length == 0 then "none=0" else join(" ") end
		| . + (if $missing == "" then "" else " missing=" + $missing end)
	'
	return 0
}

emit_initial_state() {
	local checks="$1"
	local missing_contexts="${2:-}"
	printf 'CI wait started: %s\n' "$(state_counts "$checks" "$missing_contexts")"
	printf '%s' "$checks" | jq -r '.[] | "  \(.name): \(.bucket)"'
	return 0
}

emit_transitions() {
	local previous="$1"
	local current="$2"
	jq -nr --argjson previous "$previous" --argjson current "$current" '
		def keyed:
			map(. + {key: ((.workflow // "") + "|" + .name + "|" + (.link // ""))})
			| map({key:.key, value:.}) | from_entries;
		($previous | keyed) as $before
		| ($current | keyed) as $after
		| (($before | keys) + ($after | keys) | unique[]) as $key
		| ($before[$key] // null) as $old
		| ($after[$key] // null) as $new
		| if $old == null then "+ \($new.name): added as \($new.bucket)"
		  elif $new == null then "- \($old.name): removed"
		  elif $old.bucket != $new.bucket or $old.state != $new.state then
			"+ \($new.name): \($old.bucket) -> \($new.bucket)"
		  else empty end
	'
	return 0
}

# GH#40626: the protection endpoint needs admin rights, so write-access
# sessions cannot read it. The branch endpoint exposes the same classic
# required contexts to read access. Prints a required_status_checks object
# ({} when the branch is unprotected); fails when the policy is not visible.
branch_required_status_checks() {
	local repo="$1"
	local base_branch="$2"
	# Non-object input, a non-boolean .protected, or hidden protection details
	# yield an error or no output, so jq -e fails and the policy stays unknown.
	gh api "repos/${repo}/branches/${base_branch}" 2>/dev/null | jq -ce '
		if (.protected | type) != "boolean" then error("invalid branch")
		elif .protected == false then {}
		else .protection.required_status_checks | objects end
	' 2>/dev/null
	return $?
}

configured_required_contexts() {
	local pr_number="$1"
	local repo="$2"
	local base_branch="" protection_json="" rules_json=""
	if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_REQUIRED_CONTEXTS+x}" ]]; then
		printf '%s\n' "$AIDEVOPS_GH_CHECKS_TEST_REQUIRED_CONTEXTS"
		return 0
	fi
	base_branch=$(gh api "repos/${repo}/pulls/${pr_number}" --jq '.base.ref // empty' 2>/dev/null) || return 1
	[[ -n "$base_branch" ]] || return 1
	local protection_rc=0
	protection_json=$(gh api "repos/${repo}/branches/${base_branch}/protection/required_status_checks" 2>&1) || protection_rc=$?
	if [[ "$protection_rc" -ne 0 ]]; then
		# GitHub answers 404 with these exact messages when the branch has no
		# required status checks (or no classic protection). That is verified
		# absence from the protection API; any other failure stays unknown.
		if grep -qE 'Required status checks not enabled|Branch not protected' <<<"$protection_json"; then
			protection_json='{}'
		elif ! protection_json=$(branch_required_status_checks "$repo" "$base_branch"); then
			return 1
		fi
	fi
	rules_json=$(gh api "repos/${repo}/rules/branches/${base_branch}" 2>/dev/null) || return 1
	printf '%s\n%s\n' "$protection_json" "$rules_json" | jq -sr '
		if length != 2 or (.[0] | type) != "object" or (.[1] | type) != "array" then
			error("invalid required-check policy")
		else
			(.[0] | (.contexts // [])[], (.checks // [])[].context? // empty),
			(.[1][] | select(.type == "required_status_checks") | (.parameters.required_status_checks // [])[] | (.context // .name // empty))
		end
	' | sort -u || return 1
	return 0
}

configured_context_missing_from_checks() {
	local configured_contexts="$1"
	local checks="$2"
	local context="" separator=""
	local missing_contexts=""
	while IFS= read -r context; do
		[[ -z "$context" ]] && continue
		if ! printf '%s' "$checks" | jq -e --arg context "$context" 'any(.[]; .name == $context)' >/dev/null; then
			missing_contexts+="${separator}${context}"
			separator=", "
		fi
	done <<<"$configured_contexts"
	if [[ -n "$missing_contexts" ]]; then
		printf '%s\n' "$missing_contexts"
		return 0
	fi
	return 1
}

# Print "<workflow name> (run <id>)" for each latest-per-workflow run at the
# exact head that ended failure/startup_failure with zero jobs. Such a run
# creates no check run, so its required context is simply absent. Read-only.
# Fixture mode reads ${AIDEVOPS_GH_CHECKS_FIXTURE_DIR}/runs.json (entries carry
# total_jobs); live mode reads the runs list and then jobs.total_count.
zero_job_runs() {
	local repo="$1"
	local head="$2"
	local fixture_dir="${AIDEVOPS_GH_CHECKS_FIXTURE_DIR:-}"
	local runs_json="" candidates="" run_id="" run_name="" total="" separator="" output=""
	if [[ -n "$fixture_dir" ]]; then
		[[ -f "${fixture_dir}/runs.json" ]] || return 1
		runs_json=$(<"${fixture_dir}/runs.json")
	else
		[[ -n "$head" ]] || return 1
		runs_json=$(gh api -X GET "repos/${repo}/actions/runs" -f head_sha="$head" -f per_page=100 2>/dev/null) || return 1
	fi
	candidates=$(printf '%s' "$runs_json" | jq -r --arg head "$head" '
		(.workflow_runs // [])
		| map(select(.head_sha == $head or .head_sha == null))
		| group_by(.workflow_id // .name)
		| map(max_by(.run_number // 0))
		| .[]
		| select(.status == "completed" and (.conclusion == "failure" or .conclusion == "startup_failure"))
		| [.id, .name, (.total_jobs // "")] | @tsv') || return 1
	while IFS=$'\t' read -r run_id run_name total; do
		[[ "$run_id" =~ ^[0-9]+$ ]] || continue
		if [[ -z "$total" ]]; then
			total=$(gh api -X GET "repos/${repo}/actions/runs/${run_id}/jobs" -f per_page=1 --jq '.total_count' 2>/dev/null) || continue
		fi
		[[ "$total" == "0" ]] || continue
		output+="${separator}${run_name} (run ${run_id})"
		separator=", "
	done <<<"$candidates"
	[[ -n "$output" ]] || return 1
	printf '%s\n' "$output"
	return 0
}

# GH#40059: decide once per wait whether an empty --all read may be final.
# Sets _GCW_WORKFLOWS_STATE to "none" only on verified evidence of zero active
# workflows; an unreadable or malformed response stays unresolved (treated as
# present, so the settle window applies) and is retried on the next empty poll.
# Fixture mode reads ${AIDEVOPS_GH_CHECKS_FIXTURE_DIR}/workflows.json; an absent
# fixture file means the fixture repository has no workflows.
resolve_active_workflows_once() {
	local repo="$1"
	local fixture_dir="${AIDEVOPS_GH_CHECKS_FIXTURE_DIR:-}"
	local workflows_json="" active=""
	[[ -z "$_GCW_WORKFLOWS_STATE" ]] || return 0
	if [[ -n "$fixture_dir" ]]; then
		if [[ ! -f "${fixture_dir}/workflows.json" ]]; then
			_GCW_WORKFLOWS_STATE="$_GCW_WORKFLOWS_NONE"
			return 0
		fi
		workflows_json=$(<"${fixture_dir}/workflows.json")
	else
		workflows_json=$(gh api -X GET "repos/${repo}/actions/workflows" -f per_page=100 2>/dev/null) || return 0
	fi
	active=$(printf '%s' "$workflows_json" | jq -er '
		if ([.workflows | arrays] | length) == 0 or ([.total_count | numbers] | length) == 0
			or .total_count != (.total_count | floor) or .total_count < (.workflows | length)
			or ([.workflows[] | .state | strings] | length) != (.workflows | length) then error("malformed")
		elif .total_count > (.workflows | length) then 1
		else [.workflows[] | select(.state == "active")] | length end
	' 2>/dev/null) || return 0
	if [[ "$active" == "0" ]]; then
		_GCW_WORKFLOWS_STATE="$_GCW_WORKFLOWS_NONE"
	else
		_GCW_WORKFLOWS_STATE="$_GCW_WORKFLOWS_PRESENT"
	fi
	return 0
}

classify_state() {
	local checks="$1"
	local required_only="$2"
	local pr_number="$3"
	local repo="$4"
	local elapsed="$5"
	local head="${6:-}"
	# t19014: wait_for_checks resolves the contexts once per wait and passes
	# the read exit code and contexts. This function runs in a command
	# substitution, so it cannot memoize them itself.
	local passed_rc="${7:-}"
	local passed_contexts="${8:-}"
	local workflows_state="${9:-}"
	local count=""
	count=$(printf '%s' "$checks" | jq 'length')
	# Absent configured required contexts are never success, in required-only
	# and --all mode alike.
	local configured_contexts="" configured_rc=0
	local missing_contexts="" zero_runs=""
	if [[ "$passed_rc" =~ ^[0-9]+$ ]]; then
		configured_rc="$passed_rc"
		configured_contexts="$passed_contexts"
	else
		configured_contexts=$(configured_required_contexts "$pr_number" "$repo") || configured_rc=$?
	fi
	# A cancel with a same-workflow, same-name pass on this head is superseded.
	checks=$(drop_superseded_cancels "$checks")
	local has_failure=0
	if printf '%s' "$checks" | jq -e --arg pass "$_GCW_BUCKET_PASS" --arg pending "$_GCW_BUCKET_PENDING" --arg skipping "$_GCW_BUCKET_SKIPPING" \
		'any(.[]; .bucket != $pass and .bucket != $pending and .bucket != $skipping)' >/dev/null; then
		has_failure=1
	fi
	# GH#40626: a reported failure is terminal even while other required
	# contexts are unregistered. A cancel-only set keeps the missing-context
	# wait: its superseding run may be what registers them.
	if [[ "$has_failure" -eq 1 ]] && ! only_cancelled_failures "$checks"; then
		printf 'failure\n'
		return 0
	fi
	if [[ "$configured_rc" -eq 0 && -n "$configured_contexts" ]] &&
		missing_contexts=$(configured_context_missing_from_checks "$configured_contexts" "$checks"); then
		if [[ "$elapsed" -ge "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]] &&
			zero_runs=$(zero_job_runs "$repo" "$head"); then
			printf 'zero-job\t%s\t%s\n' "$missing_contexts" "$zero_runs"
			return 0
		fi
		printf 'pending\t%s\n' "$missing_contexts"
		return 0
	fi
	if [[ "$required_only" -eq 1 ]]; then
		if [[ "$count" -eq 0 && "$configured_rc" -ne 0 && "$elapsed" -lt "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]]; then
			printf 'pending\n'
			return 0
		fi
	elif [[ "$count" -eq 0 && "$workflows_state" != "$_GCW_WORKFLOWS_NONE" && "$elapsed" -lt "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]]; then
		# GH#40059: an empty --all read can precede workflow registration on
		# a fresh head; only a repo verified to have no active workflows skips
		# the settle window.
		printf 'pending\n'
		return 0
	fi
	if [[ "$count" -eq 0 ]]; then
		if [[ "$required_only" -eq 1 ]]; then
			printf 'no-required\n'
		else
			printf 'no-checks\n'
		fi
		return 0
	fi
	if [[ "$has_failure" -eq 1 ]]; then
		printf 'failure\n'
		return 0
	fi
	if printf '%s' "$checks" | jq -e --arg pass "$_GCW_BUCKET_PASS" --arg skipping "$_GCW_BUCKET_SKIPPING" \
		'all(.[]; .bucket == $pass or .bucket == $skipping)' >/dev/null; then
		# GH#40626: with the policy unreadable, an early read can hold only the
		# first-registered contexts; settle before calling that set complete.
		if [[ "$configured_rc" -ne 0 && "$elapsed" -lt "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]]; then
			printf 'pending\n'
			return 0
		fi
		printf 'success\n'
		return 0
	fi
	printf 'pending\n'
	return 0
}

# Drops cancel entries whose (workflow, name) pair also has a pass entry in the
# same read. The successor run of a cancelled review-event run can attach to the
# default-branch SHA, so only the earlier pass is visible on the PR head.
drop_superseded_cancels() {
	local checks="$1"
	printf '%s' "$checks" | jq -c --arg pass "$_GCW_BUCKET_PASS" --arg cancel "$_GCW_BUCKET_CANCEL" \
		'. as $all | [.[] | . as $c | select(($c.bucket != $cancel) or (any($all[]; .bucket == $pass and .workflow == $c.workflow and .name == $c.name) | not))]'
	return 0
}

# True when every failing check is a bare cancellation (no real failure).
only_cancelled_failures() {
	local checks="$1"
	printf '%s' "$checks" | jq -e --arg pass "$_GCW_BUCKET_PASS" --arg pending "$_GCW_BUCKET_PENDING" --arg skipping "$_GCW_BUCKET_SKIPPING" --arg cancel "$_GCW_BUCKET_CANCEL" \
		'[.[] | select(.bucket != $pass and .bucket != $pending and .bucket != $skipping)] | length > 0 and all(.[]; .bucket == $cancel)' >/dev/null
	return $?
}

# Sets _GCW_GRACED_CLASSIFICATION: a cancel-only failure stays pending until the
# grace window since it was first seen elapses (GH#35830).
apply_cancel_grace() {
	local classification="$1" checks="$2" now_epoch="$3"
	local attempt_checks="${4:-$checks}"
	local cancelled_set=""
	_GCW_GRACED_CLASSIFICATION="$classification"
	checks=$(drop_superseded_cancels "$checks")
	attempt_checks=$(drop_superseded_cancels "$attempt_checks")
	if [[ "$classification" == "failure" ]] && only_cancelled_failures "$checks"; then
		# GH#38537: while other checks are pending (often queued behind runner
		# capacity), the superseding run may not be visible yet. Hold the
		# cancellation and start its grace window only once nothing else is pending.
		if printf '%s' "$checks" | jq -e --arg pending "$_GCW_BUCKET_PENDING" 'any(.[]; .bucket == $pending)' >/dev/null; then
			_GCW_CANCEL_FIRST_EPOCH=""
			_GCW_CANCEL_SET=""
			_GCW_GRACED_CLASSIFICATION="$_GCW_BUCKET_PENDING"
			return 0
		fi
		# Include run links and timestamps so a different cancelled attempt of the same check
		# gets its own window; sort to ignore API ordering changes. Use raw attempt
		# metadata without changing the canonical transition/heartbeat comparison.
		cancelled_set=$(printf '%s' "$attempt_checks" | jq -c --arg cancel "$_GCW_BUCKET_CANCEL" '[.[] | select(.bucket == $cancel) | {workflow, name, link, startedAt, completedAt}] | sort_by(.workflow, .name, .link, .startedAt, .completedAt)')
		if [[ -z "$_GCW_CANCEL_FIRST_EPOCH" || "$cancelled_set" != "${_GCW_CANCEL_SET:-}" ]]; then
			_GCW_CANCEL_FIRST_EPOCH="$now_epoch"
		fi
		_GCW_CANCEL_SET="$cancelled_set"
		if [[ $((now_epoch - _GCW_CANCEL_FIRST_EPOCH)) -lt "$_GCW_CANCEL_GRACE_SECONDS" ]]; then
			_GCW_GRACED_CLASSIFICATION="pending"
		fi
	else
		_GCW_CANCEL_FIRST_EPOCH=""
		_GCW_CANCEL_SET=""
	fi
	return 0
}

emit_failure_details() {
	local checks="$1"
	printf 'FAIL: required checks reached a terminal failure\n'
	printf '%s' "$checks" | jq -r --arg pass "$_GCW_BUCKET_PASS" --arg pending "$_GCW_BUCKET_PENDING" --arg skipping "$_GCW_BUCKET_SKIPPING" \
		'.[] | select(.bucket != $pass and .bucket != $pending and .bucket != $skipping) | "  \(.name): \(.bucket)\(if .link == "" then "" else " " + .link end)"'
	return 0
}

emit_terminal_failure() {
	local classification="$1" checks="$2" runs="$3" missing="$4" repo="$5"
	if [[ "$classification" != "zero-job" ]]; then
		emit_failure_details "$checks"
		return 0
	fi
	printf 'FAIL: required contexts absent because workflow runs ended with zero jobs: %s\n' "$runs"
	printf '  missing: %s\n' "$missing"
	printf '  hint: gh run rerun <id> --repo %s (run IDs above; this helper does not rerun)\n' "$repo"
	return 0
}

emit_success_details() {
	local classification="$1"
	local required_only="$2"
	local elapsed="$3"
	local checks="$4"
	case "$classification" in
	no-required)
		printf 'PASS: verified no required checks; optional checks were not evaluated (use --all to wait for all checks) in %ss (%s)\n' "$elapsed" "$(state_counts "$checks")"
		;;
	no-checks)
		printf 'PASS: verified no checks reported in %ss (%s)\n' "$elapsed" "$(state_counts "$checks")"
		;;
	success)
		if [[ "$required_only" -eq 1 ]]; then
			printf 'PASS: required checks completed in %ss (%s)\n' "$elapsed" "$(state_counts "$checks")"
		else
			printf 'PASS: all checks completed in %ss (%s)\n' "$elapsed" "$(state_counts "$checks")"
		fi
		;;
	esac
	return 0
}

read_head_sha() {
	local pr_number="$1"
	local repo="$2"
	if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_HEAD+x}" ]]; then
		printf '%s\n' "$AIDEVOPS_GH_CHECKS_TEST_HEAD"
		return 0
	fi
	# GH#42366: `gh pr view` may serve a REST-first cached headRefOid that lags a
	# push by minutes. Read the live head from the pulls endpoint first.
	local live_head=""
	live_head=$(gh api -X GET "repos/${repo}/pulls/${pr_number}" --jq '.head.sha // empty' 2>/dev/null || true)
	if [[ "$live_head" =~ ^([0-9A-Fa-f]{40}|[0-9A-Fa-f]{64})$ ]]; then
		printf '%s\n' "$live_head"
		return 0
	fi
	gh pr view "$pr_number" --repo "$repo" --json headRefOid --jq '.headRefOid // empty' 2>/dev/null
	return $?
}

verified_head_sha() {
	local pr_number="$1" repo="$2" phase="$3" head=""
	head=$(read_head_sha "$pr_number" "$repo" 2>/dev/null || true)
	if [[ -z "$head" ]]; then
		printf 'INDETERMINATE: PR head could not be verified %s\n' "$phase" >&2
		return 2
	fi
	printf '%s\n' "$head"
	return 0
}

read_draft_state() {
	local pr_number="$1"
	local repo="$2"
	if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_DRAFT+x}" ]]; then
		printf '%s\n' "$AIDEVOPS_GH_CHECKS_TEST_DRAFT"
		return 0
	fi
	gh pr view "$pr_number" --repo "$repo" --json isDraft --jq '.isDraft' 2>/dev/null
	return $?
}

# Prints "STATE<TAB>mergedAt" (e.g. "MERGED\t2026-...Z"); empty on read failure.
read_pr_lifecycle() {
	local pr_number="$1"
	local repo="$2"
	if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_PR_STATE+x}" ]]; then
		printf '%s\n' "$AIDEVOPS_GH_CHECKS_TEST_PR_STATE"
		return 0
	fi
	gh pr view "$pr_number" --repo "$repo" --json state,mergedAt --jq '[.state // "", .mergedAt // ""] | @tsv' 2>/dev/null
	return $?
}

# Returns 0 (merged, exit 0 for caller), 1 (closed unmerged), 3 (open/unknown: keep polling).
# Native auto-merge can merge while optional contexts are still non-terminal.
check_pr_still_open() {
	local pr_number="$1"
	local repo="$2"
	local lifecycle="" pr_state="" merged_at=""
	lifecycle=$(read_pr_lifecycle "$pr_number" "$repo" 2>/dev/null || true)
	IFS=$'\t' read -r pr_state merged_at <<<"$lifecycle"
	case "$pr_state" in
	MERGED)
		printf 'MERGED: PR #%s merged at %s; check wait not required\n' "$pr_number" "${merged_at:-unknown time}"
		return 0
		;;
	CLOSED)
		printf 'CLOSED: PR #%s was closed without merging; check wait stopped\n' "$pr_number" >&2
		return 1
		;;
	esac
	return 3
}

note_if_draft() {
	local pr_number="$1"
	local repo="$2"
	local is_draft=""
	is_draft=$(read_draft_state "$pr_number" "$repo" 2>/dev/null || true)
	if [[ "$is_draft" == "true" ]]; then
		printf 'NOTE: PR is draft; review bots (e.g. CodeRabbit) may skip drafts and still report pass. Run gh pr ready, then wait again for review evidence.\n'
	fi
	return 0
}

write_runtime_heartbeat() {
	local heartbeat_file="${AIDEVOPS_FULL_LOOP_HEARTBEAT_FILE:-}"
	[[ -n "$heartbeat_file" ]] || return 0
	local run_id="${AIDEVOPS_FULL_LOOP_RUN_ID:-gh-checks-wait}"
	local timestamp=""
	timestamp=$(date -u '+%Y-%m-%dT%H:%M:%SZ')
	printf '%s %s\n' "$run_id" "$timestamp" >"${heartbeat_file}.tmp.$$" 2>/dev/null || return 0
	mv "${heartbeat_file}.tmp.$$" "$heartbeat_file" 2>/dev/null || true
	return 0
}

poll_sleep() {
	local seconds="$1"
	if [[ "${AIDEVOPS_GH_CHECKS_TEST_NO_SLEEP:-0}" == "1" ]]; then
		if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_SLEEP_LOG:-}" ]]; then
			printf '%s\n' "$seconds" >>"$AIDEVOPS_GH_CHECKS_TEST_SLEEP_LOG"
		fi
		return 0
	fi
	sleep "$seconds"
	return 0
}

next_interval() {
	local current="$1"
	local maximum="$2"
	local next=$((current * 2))
	[[ "$next" -le "$maximum" ]] || next="$maximum"
	printf '%s\n' "$next"
	return 0
}

# Next poll sleep: reset after a state change, otherwise back off; never sleep
# past the draft-stall window or the remaining wall-clock --timeout (t19011:
# callers run under a quiet-output watchdog; an uncapped sleep overshot 220s to 248s).
poll_interval_after() {
	local interval="$1" changed="$2" initial_interval="$3" max_interval="$4"
	local draft_remaining="$5" timeout_remaining="$6"
	if [[ "$changed" -eq 1 ]]; then
		interval="$initial_interval"
	else
		interval=$(next_interval "$interval" "$max_interval")
	fi
	if [[ -n "$draft_remaining" && "$interval" -gt "$draft_remaining" ]]; then
		interval="$draft_remaining"
	fi
	[[ "$interval" -le "$timeout_remaining" ]] || interval="$timeout_remaining"
	printf '%s\n' "$interval"
	return 0
}

emit_recovered_state() {
	local state_summary="$1"
	if [[ -n "$_GCW_ACTIVE_DEFERRAL" ]]; then
		printf 'GitHub check observation recovered: %s\n' "$state_summary"
		_GCW_ACTIVE_DEFERRAL=""
	fi
	if [[ "$_GCW_API_ERROR_VISIBLE" -eq 1 ]]; then
		printf 'API state recovered: %s\n' "$state_summary"
		_GCW_API_ERROR_VISIBLE=0
	fi
	return 0
}

# Uses the waiter's dynamically scoped observation and stability state.
classify_draft_stall() {
	if [[ "$required_only" -eq 1 && ( "$classification" == pending || "$classification" == success ) ]] &&
		[[ -n "$missing_contexts" || "$current" == *'"bucket":"skipping"'* ]] &&
		printf '%s' "$current" | jq -e 'all(.[]; .bucket == "pass" or .bucket == "skipping")' >/dev/null &&
		[[ "$(read_draft_state "$pr_number" "$repo" 2>/dev/null || true)" == true ]]; then
		if [[ -z "$draft_since" || "$draft_snapshot" != "$current|$missing_contexts" ]]; then
			draft_since="$now_epoch"
			draft_snapshot="$current|$missing_contexts"
		fi
		if [[ $((now_epoch - draft_since)) -ge "$draft_window" ]]; then
			final_head=$(verified_head_sha "$pr_number" "$repo" 'before draft check result') || return 2
			if [[ "$final_head" != "$initial_head" ]]; then
				restart_head_observation "$final_head"
				previous="" draft_since=""
				return 3
			fi
			printf 'WAIT_CHECKS=draft-required-missing: run gh pr ready %s --repo %s, then wait again\n' "$pr_number" "$repo"
			return 9
		fi
		classification=pending
	else
		draft_since=""
	fi
	return 0
}

# Starts observing a new PR head (uses the waiter's dynamically scoped state).
# Workflow evidence is cleared so the new head's empty polls re-read it and
# keep their settle window instead of reusing the previous head's "none".
restart_head_observation() {
	local new_head="$1"
	initial_head="$new_head"
	head_epoch="$now_epoch"
	_GCW_WORKFLOWS_STATE=""
	return 0
}

# Prints "MERGEABLE<TAB>baseRefName"; empty on read failure.
read_mergeable_state() {
	local pr_number="$1"
	local repo="$2"
	if [[ -n "${AIDEVOPS_GH_CHECKS_TEST_MERGEABLE+x}" ]]; then
		printf '%s\t%s\n' "$AIDEVOPS_GH_CHECKS_TEST_MERGEABLE" "${AIDEVOPS_GH_CHECKS_TEST_BASE:-main}"
		return 0
	fi
	gh pr view "$pr_number" --repo "$repo" --json mergeable,baseRefName --jq '[.mergeable // "", .baseRefName // ""] | @tsv' 2>/dev/null
	return $?
}

# GitHub starts no pull_request workflows for a PR whose merge ref cannot be
# built, so required contexts stay missing forever. Uses the waiter's
# dynamically scoped state; reads PR mergeability at most once per heartbeat.
# Returns 0 (keep waiting), 3 (head changed, restart), 10 (conflict).
classify_conflict_stall() {
	[[ "$required_only" -eq 1 && -n "$missing_contexts" && "$classification" == pending ]] || return 0
	[[ "$elapsed" -ge "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]] || return 0
	local gap="$heartbeat_interval"
	[[ "$gap" -gt 0 ]] || gap=120
	if [[ -n "$conflict_checked_at" && $((now_epoch - conflict_checked_at)) -lt "$gap" ]]; then
		return 0
	fi
	conflict_checked_at="$now_epoch"
	local merge_state="" mergeable="" base_ref=""
	merge_state=$(read_mergeable_state "$pr_number" "$repo" 2>/dev/null || true)
	IFS=$'\t' read -r mergeable base_ref <<<"$merge_state"
	[[ "$mergeable" == "CONFLICTING" ]] || return 0
	final_head=$(verified_head_sha "$pr_number" "$repo" 'before conflict check result') || return 2
	if [[ "$final_head" != "$initial_head" ]]; then
		restart_head_observation "$final_head"
		previous="" conflict_checked_at=""
		return 3
	fi
	printf 'WAIT_CHECKS=conflict-required-missing: PR %s conflicts with %s; rebase onto origin/%s, push, then wait again\n' \
		"$pr_number" "${base_ref:-its base}" "${base_ref:-<base>}"
	return 10
}

# GH#42966: GitHub starts no workflows for a head whose commit message holds a
# CI-skip directive, so required contexts stay missing forever. Uses the
# waiter's dynamically scoped state. Returns 0 (keep waiting), 11 (directive).
classify_skip_directive_stall() {
	[[ "$required_only" -eq 1 && -n "$missing_contexts" && "$classification" == pending ]] || return 0
	[[ $((now_epoch - head_epoch)) -ge "$_GCW_EMPTY_REQUIRED_SETTLE_SECONDS" ]] || return 0
	[[ -n "$initial_head" ]] || return 0
	# shellcheck source=./ci-skip-directive-lib.sh
	source "${SCRIPT_DIR}/ci-skip-directive-lib.sh"
	ci_skip_directive_in_sha "$repo" "$initial_head" || return 0
	final_head=$(verified_head_sha "$pr_number" "$repo" 'before skip-directive check result') || return 2
	if [[ "$final_head" != "$initial_head" ]]; then
		restart_head_observation "$final_head"
		previous="" conflict_checked_at=""
		return 3
	fi
	printf 'WAIT_CHECKS=skip-directive-required-missing: head %s of PR %s has a CI-skip directive in its commit message; add a new commit with a clean message and push normally (do not rewrite the published head; amend only an unpublished head), then wait again\n' \
		"${initial_head:0:12}" "$pr_number"
	return 11
}

# Draft, conflict, then skip-directive stall checks; same return codes (0 continue, 3 restart).
classify_missing_stalls() {
	local stall_rc=0
	classify_draft_stall || stall_rc=$?
	[[ "$stall_rc" -eq 0 ]] || return "$stall_rc"
	classify_conflict_stall || stall_rc=$?
	[[ "$stall_rc" -eq 0 ]] || return "$stall_rc"
	classify_skip_directive_stall || stall_rc=$?
	return "$stall_rc"
}

emit_wait_transition() {
	if [[ -z "$previous" ]]; then
		emit_initial_state "$current" "$missing_contexts"
		changed=1
	elif [[ "$current" != "$previous" ]]; then
		emit_transitions "$previous" "$current"
		changed=1
	elif [[ "$heartbeat_interval" -gt 0 && "$now_epoch" -ge "$next_heartbeat" ]]; then
		printf 'heartbeat: required checks unchanged for %ss (%s)\n' "$elapsed" "$state_summary"
		next_heartbeat=$((now_epoch + heartbeat_interval))
	fi
	if [[ "$changed" -eq 1 ]]; then
		next_heartbeat=$((now_epoch + heartbeat_interval))
	fi
	return 0
}

# t19014: the base branch's required contexts (3 REST reads) do not change
# during one wait, so read them once instead of on every poll. Only a
# successful read is kept; a failed read is retried on the next poll.
# Branch protection still decides at merge time, so reuse cannot bypass a gate.
# Sets _GCW_CONFIGURED_RC and _GCW_CONFIGURED_CONTEXTS.
resolve_configured_contexts_once() {
	local pr_number="$1" repo="$2"
	[[ "${_GCW_CONFIGURED_CACHED:-0}" -eq 1 ]] && return 0
	_GCW_CONFIGURED_RC=0
	_GCW_CONFIGURED_CONTEXTS=$(configured_required_contexts "$pr_number" "$repo") || _GCW_CONFIGURED_RC=$?
	[[ "$_GCW_CONFIGURED_RC" -eq 0 ]] && _GCW_CONFIGURED_CACHED=1
	return 0
}

# Clear evidence that is valid for one wait only.
reset_wait_caches() {
	_GCW_CANCEL_FIRST_EPOCH=""
	_GCW_CANCEL_SET=""
	_GCW_CODACY_VERDICT=""
	_GCW_CONFIGURED_CACHED=0
	_GCW_WORKFLOWS_STATE=""
	return 0
}

# Resolve the once-per-wait evidence classify_state needs. Active workflows
# are read only for an empty --all observation (GH#40059).
resolve_classification_evidence() {
	local pr_number="$1" repo="$2" required_only="$3" checks="$4"
	resolve_configured_contexts_once "$pr_number" "$repo"
	if [[ "$required_only" -eq 0 ]] && printf '%s' "$checks" | jq -e 'length == 0' >/dev/null 2>&1; then
		resolve_active_workflows_once "$repo"
	fi
	return 0
}

# GH#42366: the expected head was stale (or the PR was re-pushed). Re-read the
# live head and restart observation; returns 0 when the head was refreshed.
# Mutates initial_head/head_epoch of the caller via restart_head_observation.
refresh_stale_expected_head() {
	local pr_number="$1" repo="$2" current_head="$3" diagnostic="$4" refreshed_head=""
	[[ "$diagnostic" == *"operation=pull-request-head-changed"* ]] || return 1
	refreshed_head=$(read_head_sha "$pr_number" "$repo" 2>/dev/null || true)
	if [[ -z "$refreshed_head" || "$refreshed_head" == "$current_head" ]]; then
		return 1
	fi
	printf '+ PR head changed while waiting; restarting required-check observation\n'
	restart_head_observation "$refreshed_head"
	_GCW_CODACY_VERDICT=""
	previous=""
	return 0
}

wait_for_checks() {
	local pr_number="$1" repo="$2" required_only="$3" timeout="$4"
	local initial_interval="$5" max_interval="$6" heartbeat_interval="$7"
	local start_epoch="" poll_number=0 valid_state_seen=0
	start_epoch=$(current_epoch)
	# head_epoch: settle baseline for the current head; start_epoch bounds --timeout.
	local next_heartbeat=$((start_epoch + heartbeat_interval)) head_epoch="$start_epoch"
	local interval="$initial_interval" previous="" initial_head="" qlty_credit_policy=""
	local draft_since="" draft_snapshot="" draft_window="$heartbeat_interval" conflict_checked_at=""
	[[ "$draft_window" -gt 0 && "$draft_window" -le 120 ]] || draft_window=120
	reset_wait_caches
	initial_head=$(verified_head_sha "$pr_number" "$repo" 'before required-check observation') || return 2
	note_if_draft "$pr_number" "$repo"
	_GCW_ACTIVE_DEFERRAL=""
	_GCW_API_ERROR_VISIBLE=0
	_GCW_NEXT_INTERVAL="$interval"
	while true; do
		poll_number=$((poll_number + 1))
		write_runtime_heartbeat
		local lifecycle_rc=0
		check_pr_still_open "$pr_number" "$repo" || lifecycle_rc=$?
		[[ "$lifecycle_rc" -eq 3 ]] || return "$lifecycle_rc"
		local raw="" fetch_rc=0 fetch_diagnostic="" fetch_diagnostic_file="" current="" now_epoch="" elapsed=0 changed=0 classification="" final_head="" state_summary=""
		local missing_contexts="" zero_job_detail=""
		fetch_diagnostic_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-gh-checks-wait-fetch.XXXXXX") || return 2
		raw=$(fetch_checks "$pr_number" "$repo" "$required_only" "$poll_number" "$initial_head" 2>"$fetch_diagnostic_file") || fetch_rc=$?
		fetch_diagnostic=$(<"$fetch_diagnostic_file")
		rm -f "$fetch_diagnostic_file"
		if [[ "$fetch_rc" -eq 0 ]]; then
			current=$(canonicalize_checks "$raw" 2>/dev/null || true)
			if [[ -z "$current" ]]; then
				fetch_diagnostic="error_kind=github-api-malformed attempted=true operation=waiter-check-evidence"
			fi
		fi
		now_epoch=$(current_epoch)
		elapsed=$((now_epoch - start_epoch))
		[[ -n "$current" ]] || ! refresh_stale_expected_head "$pr_number" "$repo" "$initial_head" "$fetch_diagnostic" || continue
		if [[ -z "$current" ]]; then
			handle_unavailable_fetch "$fetch_diagnostic" "$elapsed" "$timeout" "$now_epoch" "$interval" "$max_interval" || return $?
			interval="$_GCW_NEXT_INTERVAL"
			continue
		fi
		current=$(apply_qlty_billing_policy "$current" "${qlty_credit_policy:-unknown}" "$required_only")
		if [[ -z "$qlty_credit_policy" ]] && printf '%s' "$current" | jq -e 'any(.[]; .qlty_billing == true)' >/dev/null; then
			# Read once per wait, including failures; unknown metadata never permits skipping.
			qlty_credit_policy=$(read_qlty_credit_policy "$repo")
			current=$(apply_qlty_billing_policy "$current" "$qlty_credit_policy" "$required_only")
		fi
		emit_qlty_billing_notes "$current" "$previous" "$qlty_credit_policy"
		apply_codacy_stale_policy "$current" "$pr_number" "$repo"
		current="$_GCW_CODACY_CHECKS"
		emit_codacy_stale_notes "$current" "$previous"
		resolve_classification_evidence "$pr_number" "$repo" "$required_only" "$current"
		IFS=$'\t' read -r classification missing_contexts zero_job_detail <<<"$(classify_state "$current" "$required_only" "$pr_number" "$repo" "$((now_epoch - head_epoch))" "$initial_head" "$_GCW_CONFIGURED_RC" "$_GCW_CONFIGURED_CONTEXTS" "$_GCW_WORKFLOWS_STATE")"
		apply_cancel_grace "$classification" "$current" "$now_epoch" "$raw"
		classification="$_GCW_GRACED_CLASSIFICATION"
		state_summary=$(state_counts "$current" "$missing_contexts")
		emit_recovered_state "$state_summary"
		valid_state_seen=1
		local draft_rc=0
		classify_missing_stalls || draft_rc=$?
		[[ "$draft_rc" -ne 3 ]] || continue
		[[ "$draft_rc" -eq 0 ]] || return "$draft_rc"
		emit_wait_transition

		case "$classification" in
		failure | zero-job)
			emit_terminal_failure "$classification" "$current" "$zero_job_detail" "$missing_contexts" "$repo"
			return 1
			;;
		success | no-required | no-checks)
			final_head=$(verified_head_sha "$pr_number" "$repo" 'after required checks completed') || return 2
			if [[ -n "$initial_head" && -n "$final_head" && "$initial_head" != "$final_head" ]]; then
				printf '+ PR head changed while waiting; restarting required-check observation\n'
				restart_head_observation "$final_head"
				_GCW_CODACY_VERDICT=""
				previous=""
				interval="$initial_interval"
				poll_sleep "$interval"
				continue
			fi
			emit_success_details "$classification" "$required_only" "$elapsed" "$current"
			return 0
			;;
		pending | indeterminate) ;;
		esac
		if [[ "$elapsed" -ge "$timeout" ]]; then
			if [[ "$valid_state_seen" -eq 1 ]]; then
				printf 'TIMEOUT: required checks remain non-terminal after %ss (%s)\n' "$elapsed" "$state_summary" >&2
				return 8
			fi
			return 2
		fi
		previous="$current"
		local draft_remaining=""
		[[ -z "$draft_since" ]] || draft_remaining=$((draft_window - (now_epoch - draft_since)))
		interval=$(poll_interval_after "$interval" "$changed" "$initial_interval" "$max_interval" "$draft_remaining" $((timeout - elapsed)))
		poll_sleep "$interval"
	done
}

cmd_wait() {
	local pr_number="${1:-}"
	[[ "$pr_number" =~ ^[0-9]+$ ]] || {
		log_error "wait requires a numeric PR number"
		return 1
	}
	shift
	local repo=""
	local required_only=1
	local timeout="$_GCW_DEFAULT_TIMEOUT"
	local initial_interval="$_GCW_DEFAULT_INITIAL_INTERVAL"
	local max_interval="$_GCW_DEFAULT_MAX_INTERVAL"
	local heartbeat_interval="$_GCW_DEFAULT_HEARTBEAT_INTERVAL"
	local timeout_explicit=0
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		case "$opt" in
		--repo) local repo_value="$2"; repo="$repo_value"; shift 2 ;;
		--all) required_only=0; shift ;;
		--timeout) local timeout_value="$2"; timeout="$timeout_value"; timeout_explicit=1; shift 2 ;;
		--initial-interval) local initial_value="$2"; initial_interval="$initial_value"; shift 2 ;;
		--max-interval) local max_value="$2"; max_interval="$max_value"; shift 2 ;;
		--heartbeat) local heartbeat_value="$2"; heartbeat_interval="$heartbeat_value"; shift 2 ;;
		*) log_error "Unknown wait option: $opt"; return 1 ;;
		esac
	done
	# t19045: an omitted --timeout in a headless worker must not outlast the
	# watchdog stall window (the 1800s default did, ending in a cap kill).
	if [[ "$timeout_explicit" -eq 0 && -z "${AIDEVOPS_GH_CHECKS_TIMEOUT_SECONDS:-}" ]] && _gcw_is_headless_worker; then
		timeout="$_GCW_DEFAULT_HEADLESS_TIMEOUT"
		printf 'NOTE: headless worker default --timeout %ss; call wait-checks again if checks are still pending.\n' "$timeout"
	fi
	if ! validate_nonnegative_integer "$timeout" || ! validate_nonnegative_integer "$heartbeat_interval" || \
		! validate_positive_integer "$initial_interval" || ! validate_positive_integer "$max_interval"; then
		log_error "timeout/heartbeat must be non-negative and poll intervals must be positive integers"
		return 1
	fi
	if [[ "$initial_interval" -gt "$max_interval" ]]; then
		log_error "initial interval cannot exceed maximum interval"
		return 1
	fi
	# Canonical decimal only: reject octal-looking values and bound the length
	# before arithmetic to avoid overflow or expression evaluation from config.
	if [[ ! "$_GCW_CANCEL_GRACE_SECONDS" =~ ^(0|[1-9][0-9]{0,4})$ ]]; then
		log_error "AIDEVOPS_GH_CHECKS_CANCEL_GRACE_SECONDS must be a decimal integer from 0 to 86400 (no leading zeros)"
		return 1
	fi
	_GCW_CANCEL_GRACE_SECONDS=$((10#${_GCW_CANCEL_GRACE_SECONDS}))
	if [[ "$_GCW_CANCEL_GRACE_SECONDS" -gt 86400 ]]; then
		log_error "AIDEVOPS_GH_CHECKS_CANCEL_GRACE_SECONDS must be a decimal integer from 0 to 86400 (no leading zeros)"
		return 1
	fi
	repo=$(resolve_repo "$repo") || {
		log_error "Cannot resolve repository; pass --repo OWNER/REPO"
		return 2
	}
	# shellcheck source=repo-actions-capability-lib.sh
	source "${SCRIPT_DIR}/repo-actions-capability-lib.sh"
	if repo_actions_unavailable "$repo"; then
		# An admin fallback must still use GitHub's required checks. Local
		# evidence is never permission to bypass native branch protection.
		if [[ "${AIDEVOPS_ACTIONS_NATIVE_CHECKS_ONLY:-0}" != "1" ]]; then
			repo_actions_verify_local "$repo" "$pr_number"
			return $?
		fi
	fi
	wait_for_checks "$pr_number" "$repo" "$required_only" "$timeout" "$initial_interval" "$max_interval" "$heartbeat_interval"
	return $?
}

# GH#34790: one observation of every check at the current PR head. Prints a
# "name<TAB>link" line for each qlty status the repository credit policy turns
# into an out-of-credits skip; prints nothing when there is none. Exit 2 when
# the checks or head cannot be observed, so callers never infer a skip.
cmd_qlty_skips() {
	local pr_number="${1:-}"
	[[ "$pr_number" =~ ^[0-9]+$ ]] || {
		log_error "qlty-skips requires a numeric PR number"
		return 1
	}
	shift
	local repo=""
	while [[ $# -gt 0 ]]; do
		local opt="$1"
		case "$opt" in
		--repo) local repo_value="${2:-}"; repo="$repo_value"; shift 2 ;;
		*) log_error "Unknown qlty-skips option: $opt"; return 1 ;;
		esac
	done
	repo=$(resolve_repo "$repo") || {
		log_error "Cannot resolve repository; pass --repo OWNER/REPO"
		return 2
	}
	local head="" raw="" current="" policy=""
	head=$(verified_head_sha "$pr_number" "$repo" 'before qlty credit classification') || return 2
	raw=$(fetch_checks "$pr_number" "$repo" 0 1 "$head") || return 2
	current=$(canonicalize_checks "$raw") || return 2
	current=$(apply_qlty_billing_policy "$current" unknown) || return 2
	printf '%s' "$current" | jq -e 'any(.[]; .qlty_billing == true)' >/dev/null || return 0
	policy=$(read_qlty_credit_policy "$repo")
	current=$(apply_qlty_billing_policy "$current" "$policy") || return 2
	printf '%s' "$current" | jq -r '.[] | select(.qlty_billing == true and .bucket == "skipping") | [.name, .link] | @tsv'
	return 0
}

# Compare cumulative used counters only inside one credential/reset series.
# Reuse production TSV metadata without extra rate_limit requests or identity
# probes. Unknown costs and unobserved CI spend are never invented as coverage.
cmd_quota_report() {
	local window="${1:-3600}"
	# Optional saved quota-ci-sample JSONL from audit job output. Never fetch CI
	# logs here: reporting must not spend any more of the quota being measured.
	local ci_log="${2:-${AIDEVOPS_GH_CI_QUOTA_LOG:-}}"
	if ! validate_positive_integer "$window"; then
		log_error "quota-report WINDOW_SECONDS must be a positive integer"
		return 2
	fi
	python3 "${SCRIPT_DIR}/gh-quota-report.py" \
		"${AIDEVOPS_GH_API_LOG:-${HOME}/.aidevops/logs/gh-api-calls.log}" "$window" "$ci_log"
	return $?
}

main() {
	local command="${1:-help}"
	shift || true
	case "$command" in
	wait) cmd_wait "$@" ;;
	quota-report) cmd_quota_report "$@" ;;
	qlty-skips) cmd_qlty_skips "$@" ;;
	help | --help | -h) usage ;;
	*) log_error "Unknown command: $command"; usage; return 1 ;;
	esac
	return $?
}

main "$@"
