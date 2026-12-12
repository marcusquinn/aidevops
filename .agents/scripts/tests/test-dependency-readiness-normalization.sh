#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Regression coverage for t18100 dependency readiness normalization.

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
TMP_ROOT=$(mktemp -d)
trap 'rm -rf "$TMP_ROOT"' EXIT
LOGFILE="${TMP_ROOT}/test.log"
: >"$LOGFILE"

pass=0
fail=0

assert_eq() {
	local label="$1"
	local expected="$2"
	local actual="$3"
	if [[ "$expected" == "$actual" ]]; then
		printf 'PASS: %s\n' "$label"
		pass=$((pass + 1))
	else
		printf 'FAIL: %s (expected=%q actual=%q)\n' "$label" "$expected" "$actual" >&2
		fail=$((fail + 1))
	fi
	return 0
}

assert_true() {
	local label="$1"
	shift
	if "$@"; then
		printf 'PASS: %s\n' "$label"
		pass=$((pass + 1))
	else
		printf 'FAIL: %s\n' "$label" >&2
		fail=$((fail + 1))
	fi
	return 0
}

# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/pulse-dep-graph.sh"

_test_dep_identity_api() {
	local endpoint="$1"
	case "$endpoint" in
	repos/owner/repo) printf 'R_owner_repo\n' ;;
	repos/owner/repo/issues/20) printf '20\tI_20\n' ;;
	*) return 1 ;;
	esac
	return 0
}

_test_render_args() {
	local rendered=""
	local arg=""
	for arg in "$@"; do
		[[ -z "$rendered" ]] || rendered="${rendered} "
		rendered="${rendered}${arg}"
	done
	printf '%s' "$rendered"
	return 0
}

acc='{"open_nums":[],"closed_nums":[],"known_nums":[],"task_to_issue":{},"blocked_by_map":{},"defer_flags_map":{}}'
# shellcheck disable=SC2016  # Markdown backticks are literal fixture content.
issue='{"number":20,"title":"t20: roadmap child","state":"OPEN","body":"**Blocked by:** `t20`, #20, #10","labels":[]}'
parsed=$(_dep_graph_process_issue_json "$issue" "$acc")
assert_eq "self task reference ignored" '[]' "$(printf '%s' "$parsed" | jq -c '.blocked_by_map["20"].task_ids')"
assert_eq "self issue reference ignored" '["10"]' "$(printf '%s' "$parsed" | jq -c '.blocked_by_map["20"].issue_nums')"

# GH#33414: exercise the production cache reducer, not only the shell parser.
_test_cache_blocker_nums() {
	local body="$1"
	jq -n --arg body "$body" '[{number:30,title:"t30: child",state:"OPEN",body:$body,labels:[]}]' |
		jq -f "$DEP_GRAPH_REDUCE_FILTER" | jq -c '.blocked_by["30"].issue_nums // []'
	return 0
}

assert_eq "cache ignores prose blocked-by reference" '[]' \
	"$(_test_cache_blocker_nums '- **Blocked by #10:** open a Resolves #20 data PR.')"
assert_eq "cache preserves bold structured field" '["10"]' \
	"$(_test_cache_blocker_nums '**Blocked by:** #10')"
assert_eq "cache preserves bare list field and case" '["10"]' \
	"$(_test_cache_blocker_nums ' + BLOCKED-BY: #10')"
assert_eq "cache ignores inline and quoted fields" '[]' \
	"$(_test_cache_blocker_nums $'Prose blocked-by: #10\n> **Blocked by:** #20')"
assert_eq "cache strips comments and both fence types" '["10"]' \
	"$(_test_cache_blocker_nums $'```md\nblocked-by: #20\n```\n~~~\nblocked-by: #21\n~~~\n<!--\nblocked-by: #22\n-->\n<!-- hidden -->**Blocked by:** #10')"
assert_eq "cache requires matching fence character and length" '["10"]' \
	"$(_test_cache_blocker_nums $'````md\n```\nblocked-by: #20\n~~~~\nblocked-by: #21\n````\nblocked-by: #10')"
assert_eq "cache drops unterminated comments" '["10"]' \
	"$(_test_cache_blocker_nums $'blocked-by: #10\n<!--\nblocked-by: #20')"
assert_eq "cache drops unterminated fences" '["10"]' \
	"$(_test_cache_blocker_nums $'blocked-by: #10\n~~~\nblocked-by: #20')"
assert_eq "cache accepts CRLF fields" '["10"]' \
	"$(_test_cache_blocker_nums $'**Blocked by:** #10\r\n')"

consolidation_graph=$(jq -n '[
	{number:30,title:"consolidation-task: merge thread on #20 into single spec",state:"OPEN",
	 body:"**Blocked by:** #20, t20, #10, t10",labels:[{name:"consolidation-task"},{name:"blocked-by:#20"},{name:"blocked-by:t20"}]},
	{number:31,title:"consolidation-task: merge thread on #20 into single spec",state:"OPEN",
	 body:"blocked-by: #20, t20",labels:[{name:"consolidation-task"}]},
	{number:32,title:"ordinary issue",state:"OPEN",body:"blocked-by: #20, t20",labels:[]},
	{number:20,title:"t20: parent",state:"OPEN",body:"",labels:[]},
	{number:10,title:"t10: predecessor",state:"OPEN",body:"",labels:[]}
]' | jq -f "$DEP_GRAPH_REDUCE_FILTER")
assert_eq "consolidation cache excludes parent number including labels" '["10"]' \
	"$(printf '%s' "$consolidation_graph" | jq -c '.blocked_by["30"].issue_nums')"
assert_eq "consolidation cache excludes parent task aliases including labels" '["t10"]' \
	"$(printf '%s' "$consolidation_graph" | jq -c '.blocked_by["30"].task_ids')"
assert_eq "parent-only consolidation has no blocker entry" 'false' \
	"$(printf '%s' "$consolidation_graph" | jq -c '.blocked_by | has("31")')"
assert_eq "ordinary child still depends on parent" '["20"]' \
	"$(printf '%s' "$consolidation_graph" | jq -c '.blocked_by["32"].issue_nums')"

# GH#34783: failed rebuilds must not refresh the age of preserved repo data.
_test_preserved_repo_freshness() (
	local initial_fail="$fail"
	export HOME="${TMP_ROOT}/cache-home"
	mkdir -p "${HOME}/.config/aidevops"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/stale","pulse":true},{"slug":"owner/healthy","pulse":true},{"slug":"owner/legacy","pulse":true}]}' >"${HOME}/.config/aidevops/repos.json"
	local DEP_GRAPH_CACHE_FILE="${TMP_ROOT}/dep-cache.json"
	local DEP_GRAPH_CACHE_TTL_SECS=100
	local PULSE_DEP_GRAPH_FORCE_REBUILD=1
	local old_epoch=""
	old_epoch=$(($(date +%s) - 1000))
	jq -n --argjson old "$old_epoch" \
		'{repos:{"owner/stale":{built_at:$old,open_issues:[2],blocked_by:{}},"owner/legacy":{open_issues:[2],blocked_by:{}}}}' >"$DEP_GRAPH_CACHE_FILE"
	gh_issue_list() {
		local args="$*"
		[[ "$args" == *"owner/healthy"* ]] || return 1
		printf '%s\n' '[]'
		return 0
	}
	build_dependency_graph_cache
	assert_eq "failed repo retains successful build timestamp" "$old_epoch" \
		"$(jq -r '.repos["owner/stale"].built_at' "$DEP_GRAPH_CACHE_FILE")"
	assert_eq "fresh file does not revive stale repo" false \
		"$(_blocked_by_load_cache owner/stale | jq -r '.use_cache')"
	assert_eq "successful repo in mixed rebuild remains usable" true \
		"$(_blocked_by_load_cache owner/healthy | jq -r '.use_cache')"
	assert_eq "preserved legacy repo has unknown age" 0 \
		"$(jq -r '.repos["owner/legacy"].built_at' "$DEP_GRAPH_CACHE_FILE")"
	assert_eq "preserved legacy repo falls back to live lookup" false \
		"$(_blocked_by_load_cache owner/legacy | jq -r '.use_cache')"
	build_dependency_graph_cache
	assert_eq "repeated failures never reset repo age" "$old_epoch" \
		"$(jq -r '.repos["owner/stale"].built_at' "$DEP_GRAPH_CACHE_FILE")"
	local refreshed=""
	_refresh_graph_repo() {
		local slug="$1"
		refreshed="${refreshed}${slug} "
		return 0
	}
	refresh_blocked_status_from_graph
	assert_eq "normalization skips expired preserved repos" 'owner/healthy ' "$refreshed"
	printf '%s\n' '{"repos":{"owner/legacy":{"blocked_by":{}}}}' >"$DEP_GRAPH_CACHE_FILE"
	refreshed=""
	refresh_blocked_status_from_graph
	assert_eq "fresh legacy cache remains eligible for normalization" 'owner/legacy ' "$refreshed"
	touch -t 200001010000 "$DEP_GRAPH_CACHE_FILE"
	refreshed=""
	refresh_blocked_status_from_graph
	assert_eq "expired legacy cache cannot normalize status" '' "$refreshed"
	# Compiler diagnostics must be observable without polluting graph stdout.
	local DEP_GRAPH_REDUCE_FILTER="${TMP_ROOT}/invalid-filter.jq"
	printf '%s\n' 'reduce (' >"$DEP_GRAPH_REDUCE_FILTER"
	if _dep_graph_build_repo_data owner/healthy >/dev/null; then
		assert_eq "invalid reducer fails repo build" failure success
	fi
	assert_true "reducer compiler reason is logged" grep -q 'jq: error:' "$LOGFILE"
	assert_true "reducer failure identifies repo" grep -q 'reducer failed for owner/healthy' "$LOGFILE"
	[[ "$fail" -eq "$initial_fail" ]] || return 1
	return 0
)
assert_true "per-repo freshness and reducer diagnostics" _test_preserved_repo_freshness

# GH#37938: drive the production builder through deadline yield and resume.
_test_checkpoint_resume() (
	local initial_fail="$fail"
	export HOME="${TMP_ROOT}/resume-home"
	mkdir -p "${HOME}/.config/aidevops"
	local DEP_GRAPH_CACHE_FILE="${TMP_ROOT}/resume-cache.json"
	local DEP_GRAPH_CACHE_TTL_SECS=100
	local PULSE_DEP_GRAPH_FORCE_REBUILD=0 PULSE_STAGE_DEADLINE_EPOCH=1002
	local clock_file="${TMP_ROOT}/clock" reads="${TMP_ROOT}/reads" rc=0
	printf '1000\n' >"$clock_file"
	: >"$reads"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/a","pulse":true},{"slug":"owner/b","pulse":true},{"slug":"owner/c","pulse":true}]}' >"${HOME}/.config/aidevops/repos.json"
	date() {
		local arg="${1:-}"
		if [[ "$arg" == +%s ]]; then
			command cat "$clock_file"
		else
			command date "$@"
		fi
		return 0
	}
	_dep_graph_build_repo_data() {
		local slug="$1" now=""
		printf '%s\n' "$slug" >>"$reads"
		now=$(date +%s)
		printf '%s\n' "$((now + 1))" >"$clock_file"
		printf '%s\n' '{"open_issues":[],"blocked_by":{}}'
		return 0
	}
	build_dependency_graph_cache || rc=$?
	assert_eq "deadline yields resumably" 124 "$rc"
	assert_eq "checkpoint is incomplete after two repositories" false "$(jq -r '.rebuild_complete' "$DEP_GRAPH_CACHE_FILE")"
	assert_eq "completed repository data survives yield" 2 "$(jq '.repos | length' "$DEP_GRAPH_CACHE_FILE")"
	# Expire per-repo TTL, remove a completed repo, disable another, add unread d.
	printf '100000\n' >"$clock_file"
	printf '%s\n' '{"initialized_repos":[{"slug":"owner/b","pulse":true},{"slug":"owner/c","pulse":false},{"slug":"owner/d","pulse":true}]}' >"${HOME}/.config/aidevops/repos.json"
	PULSE_STAGE_DEADLINE_EPOCH=0
	build_dependency_graph_cache || assert_eq "resume succeeds" 0 "$?"
	assert_eq "resume skips completed reads even after TTL expires" 'owner/a owner/b owner/d ' "$(tr '\n' ' ' <"$reads")"
	assert_eq "resume drops removed and disabled repositories" '["owner/b","owner/d"]' "$(jq -c '.repos | keys' "$DEP_GRAPH_CACHE_FILE")"
	assert_eq "resume completes generation" true "$(jq -r '.rebuild_complete' "$DEP_GRAPH_CACHE_FILE")"
	assert_eq "checkpoint preserves own repository timestamp" 1002 "$(jq '.repos["owner/b"].built_at' "$DEP_GRAPH_CACHE_FILE")"
	# Missing field on a fresh legacy cache still short-circuits.
	printf '%s\n' '{"repos":{}}' >"$DEP_GRAPH_CACHE_FILE"
	build_dependency_graph_cache
	assert_eq "legacy cache within TTL is unchanged" '{"repos":{}}' "$(<"$DEP_GRAPH_CACHE_FILE")"
	# Explicit rebuilds must not mistake same-second prior data for this pass.
	PULSE_DEP_GRAPH_FORCE_REBUILD=1
	build_dependency_graph_cache
	build_dependency_graph_cache
	assert_eq "force rebuild rereads complete caches" 7 "$(wc -l <"$reads" | tr -d ' ')"
	local ordered=""
	ordered=$(_dep_graph_checkpoint_order $'{"slug":"new"}\n{"slug":"old"}\n{"slug":"older"}' '{"rebuild_pending":["new","old","older"],"repos":{"old":{"built_at":20},"older":{"built_at":10}}}')
	assert_eq "oldest snapshots are processed first" 'new older old ' "$(printf '%s\n' "$ordered" | jq -r '.slug' | tr '\n' ' ')"
	local before=""
	before=$(<"$DEP_GRAPH_CACHE_FILE")
	if _dep_graph_checkpoint_write "$DEP_GRAPH_CACHE_FILE" invalid false 2>/dev/null; then
		assert_eq "invalid write fails" failure success
	fi
	assert_eq "failed atomic write preserves cache" "$before" "$(<"$DEP_GRAPH_CACHE_FILE")"
	# Fail precisely the graph merge, after seed and timestamp jq calls succeed.
	jq() {
		local args="$*"
		# shellcheck disable=SC2016 # Match literal jq variables, not shell variables.
		[[ "$args" != *'.repos[$slug] = $rd'* ]] || return 1
		command jq "$@" || return 1
		return 0
	}
	rc=0
	build_dependency_graph_cache 2>/dev/null || rc=$?
	assert_eq "jq failure surfaces as failure" 1 "$rc"
	assert_eq "jq failure cannot mark checkpoint complete" false "$(jq -r '.rebuild_complete' "$DEP_GRAPH_CACHE_FILE")"
	[[ "$fail" -eq "$initial_fail" ]] || return 1
	return 0
)
assert_true "checkpoint deadline resume and atomic failure safety" _test_checkpoint_resume

entry='{"task_ids":["t10"],"issue_nums":["11"]}'
assert_true "closed roadmap predecessors resolve" \
	_refresh_all_blockers_resolved "$entry" '{"t10":10}' '[10,11]' '[10,11,20]'
if _refresh_all_blockers_resolved "$entry" '{"t10":10}' '[10]' '[10,20]'; then
	assert_eq "missing issue fails closed" "blocked" "resolved"
else
	assert_eq "missing issue fails closed" "blocked" "blocked"
fi
if _refresh_all_blockers_resolved '{"task_ids":["t404"],"issue_nums":[]}' '{}' '[]' '[20]'; then
	assert_eq "missing task fails closed" "blocked" "resolved"
else
	assert_eq "missing task fails closed" "blocked" "blocked"
fi

ISSUE_STATUS_LABEL_PRECEDENCE=("done" "in-review" "in-progress" "queued" "claimed" "available" "blocked")
ISSUE_TIER_LABEL_RANK=(reasoning standard simple)
# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/pulse-issue-reconcile-normalize.sh"
assert_eq "blocked wins inconsistent available pair" "blocked" "$(_pick_status_survivor available blocked)"
assert_eq "active lifecycle wins blocked available conflict" "in-review" "$(_pick_status_survivor available blocked in-review)"

status_write=""
current_status="status:available"
# Label-write tests below assume a live unresolved native dependency. Exercise
# the real native verifier separately in test-pulse-ready-block-audit.sh.
_blocked_by_check_native_relationships() {
	return 0
}
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command" == "api" ]]; then
		_test_dep_identity_api "$target"
		return $?
	elif [[ "$command $target" == "issue view" ]]; then
		printf '%s\n' "$current_status"
	elif [[ "$command $target" == "issue edit" ]]; then
		status_write=$(_test_render_args "$@")
		current_status="status:blocked"
	fi
	return 0
}
export -f gh
_refresh_ensure_unresolved_is_blocked "owner/repo" "20"
# GH#38360: the dependency hold names its unblocker with needs-dependency.
assert_eq "available issue normalized blocked" "issue edit 20 --repo owner/repo --remove-label status:available --add-label status:blocked --add-label needs-dependency" "$status_write"

status_write=""
current_status="status:available,status:queued"
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command" == "api" ]]; then
		_test_dep_identity_api "$target"
		return $?
	elif [[ "$command $target" == "issue view" ]]; then
		printf '%s\n' "$current_status"
	fi
	return 0
}
export -f gh
_refresh_ensure_unresolved_is_blocked "owner/repo" "20" || true
assert_eq "concurrent queued transition is preserved" "" "$status_write"

status_write=""
view_counter_file="${TMP_ROOT}/view-count"
printf '0\n' >"$view_counter_file"
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command" == "api" ]]; then
		_test_dep_identity_api "$target"
		return $?
	elif [[ "$command $target" == "issue view" ]]; then
		local view_count=""
		view_count=$(<"$view_counter_file")
		view_count=$((view_count + 1))
		printf '%s\n' "$view_count" >"$view_counter_file"
		if [[ "$view_count" -eq 1 ]]; then
			printf 'status:available\n'
		else
			printf 'status:queued,status:blocked\n'
		fi
	elif [[ "$command $target" == "issue edit" ]]; then
		status_write="${status_write}$(_test_render_args "$@")"$'\n'
	fi
	return 0
}
export -f gh
_refresh_ensure_unresolved_is_blocked "owner/repo" "20" || true
assert_true "post-read removes blocked after concurrent queue transition" \
	grep -Fq -- "--remove-label status:blocked" <<<"$status_write"

# Successful writes must survive later read/repair failures in either direction.
_test_partial_mutation_accounting() (
	local initial_fail="$fail"
	local scenario="" view_count=0 edit_count=0 expected=0
	local DEP_GRAPH_REFRESH_CURSOR_DIR="${TMP_ROOT}/mutation-cursors"
	local repo_data='{"blocked_by":{"20":{"issue_nums":["10"]}}}'
	_refresh_dependency_is_resolved() {
		[[ "$scenario" != block-* ]] || return 1
		return 0
	}
	_should_defer_auto_unblock() {
		return 1
	}
	gh() {
		local command="$1" target="${2:-}"
		if [[ "$command" == api ]]; then
			_test_dep_identity_api "$target"
			return $?
		elif [[ "$command $target" == "issue view" ]]; then
			view_count=$(<"$view_counter_file")
			view_count=$((view_count + 1))
			printf '%s\n' "$view_count" >"$view_counter_file"
			case "$scenario:$view_count" in
			cleanup-read-failure:1) printf 'status:blocked,blocked-by:#10\n' ;;
			cleanup-read-failure:*) return 1 ;;
			block-*:1) printf 'status:available\n' ;;
			block-*:*) printf 'status:queued,status:blocked\n' ;;
			unblock-*:1 | unblock-*:2 | failed-edit:*) printf 'status:blocked\n' ;;
			unblock-*:*) printf 'status:queued,status:available\n' ;;
			esac
		elif [[ "$command $target" == "issue edit" ]]; then
			edit_count=$((edit_count + 1))
			[[ "$scenario" != failed-edit ]] || return 1
			if [[ "$scenario" == *repair-failure && "$edit_count" -eq 2 ]]; then
				return 1
			fi
		fi
		return 0
	}
	for scenario in cleanup-read-failure block-repair-success block-repair-failure \
		unblock-repair-success unblock-repair-failure failed-edit; do
		printf '0\n' >"$view_counter_file"
		edit_count=0
		DEP_GRAPH_REFRESH_CHANGED_COUNT=0
		case "$scenario" in
		*-repair-success) expected=2 ;;
		failed-edit) expected=0 ;;
		*) expected=1 ;;
		esac
		_refresh_graph_repo owner/repo "$repo_data" 10 30 || return 1
		assert_eq "successful mutations counted for $scenario" "$expected" "$DEP_GRAPH_REFRESH_CHANGED_COUNT"
	done
	[[ "$fail" -eq "$initial_fail" ]] || return 1
	return 0
)
assert_true "partial mutation accounting through repository refresh" _test_partial_mutation_accounting

log_verbose() {
	return 0
}
_gh_with_timeout() {
	local mode="$1"
	shift
	[[ "$mode" == "read" || "$mode" == "write" ]] || return 1
	if "$@"; then
		return 0
	fi
	return 1
}
gh() {
	[[ "${AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE:-}" == "1" && "$*" == *"rateLimit"* ]] || return 1
	printf '%s\n' '{"data":{"node":{"blockedBy":{"nodes":[{"id":"I_blocker"}],"pageInfo":{"hasNextPage":false}}},"rateLimit":{"cost":1}}}'
	return 0
}
export -f gh log_verbose _gh_with_timeout
# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/issue-sync-lib-parse.sh"
# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/issue-sync-lib-ref.sh"
# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/issue-sync-relationships.sh"
assert_true "existing native relationship pre-read is idempotent" _gh_add_blocked_by "I_blocked" "I_blocker"

dependency_status="status:available,auto-dispatch"
dependency_status_writes=""
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command $target" == "issue view" ]]; then
		printf '%s\n' "$dependency_status"
	elif [[ "$command $target" == "issue edit" ]]; then
		dependency_status_writes="${dependency_status_writes}$(_test_render_args "$@")"$'\n'
		dependency_status="status:blocked,auto-dispatch"
	fi
	return 0
}
export -f gh
assert_true "linked dependency moves available issue to blocked" \
	_ensure_dependency_status_blocked "20" "owner/repo" "native_relationship_linked"
assert_true "dependency status edit preserves auto-dispatch" \
	grep -Fq -- "issue edit 20 --repo owner/repo --remove-label status:available --add-label status:blocked" \
	<<<"$dependency_status_writes"
assert_eq "auto-dispatch remains attached after dependency status edit" \
	"status:blocked,auto-dispatch" "$dependency_status"

dependency_status="status:available,status:in-progress,auto-dispatch"
dependency_status_writes=""
assert_true "active dependency lifecycle is left unchanged" \
	_ensure_dependency_status_blocked "20" "owner/repo" "native_relationship_linked"
assert_eq "active dependency lifecycle receives no status write" "" "$dependency_status_writes"

# GH#33957: enrich must not revert a verified unblock. A declared edge whose
# complete native blocker set is closed leaves the issue available; open,
# missing, truncated or unreadable native state still blocks.
native_blockers_json=""
native_read_rc=0
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command $target" == "api graphql" ]]; then
		[[ "$native_read_rc" -eq 0 ]] || return "$native_read_rc"
		printf '%s\n' "$native_blockers_json"
	elif [[ "$command $target" == "issue view" ]]; then
		printf '%s\n' "$dependency_status"
	elif [[ "$command $target" == "issue edit" ]]; then
		dependency_status_writes="${dependency_status_writes}$(_test_render_args "$@")"$'\n'
		dependency_status="status:blocked,auto-dispatch"
	fi
	return 0
}
export -f gh
_native_blockers_fixture() {
	local nodes="$1" has_next="${2:-false}"
	printf '{"data":{"repository":{"issue":{"blockedBy":{"nodes":%s,"pageInfo":{"hasNextPage":%s}}}}}}' "$nodes" "$has_next"
	return 0
}
closed_10='{"id":"I_10","number":10,"state":"CLOSED","repository":{"nameWithOwner":"owner/repo"}}'
closed_11='{"id":"I_11","number":11,"state":"CLOSED","repository":{"nameWithOwner":"owner/repo"}}'
open_11='{"id":"I_11","number":11,"state":"OPEN","repository":{"nameWithOwner":"owner/repo"}}'
_run_closed_blocker_case() {
	local label="$1" expected="$2" blocker_ref="$3" nodes="$4" has_next="${5:-false}" read_rc="${6:-0}"
	dependency_status="status:available,auto-dispatch"
	dependency_status_writes=""
	native_read_rc="$read_rc"
	native_blockers_json=$(_native_blockers_fixture "$nodes" "$has_next")
	_ensure_dependency_status_blocked "20" "owner/repo" "native_relationship_already_present" "$blocker_ref" || true
	if [[ -n "$dependency_status_writes" ]]; then
		assert_eq "$label" "$expected" "blocked"
	else
		assert_eq "$label" "$expected" "available"
	fi
	return 0
}
_run_closed_blocker_case "closed native blocker by number is not re-blocked" available 10 "[${closed_10}]"
_run_closed_blocker_case "closed native blocker by node ID is not re-blocked" available I_10 "[${closed_10},${closed_11}]"
_run_closed_blocker_case "another open native blocker still blocks" blocked 10 "[${closed_10},${open_11}]"
_run_closed_blocker_case "declared blocker missing from native set still blocks" blocked 12 "[${closed_10}]"
_run_closed_blocker_case "empty native set still blocks" blocked 10 "[]"
_run_closed_blocker_case "truncated native set still blocks" blocked 10 "[${closed_10}]" true
_run_closed_blocker_case "native read failure still blocks" blocked 10 "[${closed_10}]" false 1
dependency_status="status:available,auto-dispatch"
dependency_status_writes=""
native_read_rc=0
native_blockers_json=$(_native_blockers_fixture "[${closed_10}]")
_ensure_dependency_status_blocked "20" "owner/repo" "native_relationship_batch_failed" || true
assert_true "retry hold without blocker evidence still blocks" \
	grep -Fq -- "--add-label status:blocked" <<<"$dependency_status_writes"
# A closed-edge skip must not mark the issue synced: a later failed edge for
# the same issue in the same pass still holds it blocked.
_RELATIONSHIP_STATUS_SYNCED_FILE="${TMP_ROOT}/status-synced"
: >"$_RELATIONSHIP_STATUS_SYNCED_FILE"
dependency_status="status:available,auto-dispatch"
dependency_status_writes=""
_ensure_dependency_status_blocked "20" "owner/repo" "native_relationship_already_present" "10" || true
_hold_dependency_sync_retry "20" "owner/repo" "native_relationship_batch_failed" || true
assert_true "closed-edge skip leaves later retry hold effective" \
	grep -Fq -- "--add-label status:blocked" <<<"$dependency_status_writes"
unset _RELATIONSHIP_STATUS_SYNCED_FILE

_run_relationship_status_sync_cases() (
	local dependency_status="status:available,auto-dispatch"
	local dependency_status_writes=""
	local cross_phase_rc=0
	local batch_status_log="${TMP_ROOT}/relationship-batch-status.log"
	: >"$batch_status_log"

	_relationship_deadline_expired() {
		return 1
	}
	resolve_task_gh_number() {
		local task_id="$1"
		case "$task_id" in
		t10) printf '10\n' ;;
		t20) printf '20\n' ;;
		*) return 1 ;;
		esac
		return 0
	}
	_relationship_edge_should_attempt() {
		return 0
	}
	_cached_node_id() {
		local issue_num="$1"
		printf 'I_%s\n' "$issue_num"
		return 0
	}
	_dependency_cycle_should_skip_edge() {
		return 1
	}
	_gh_add_blocked_by() {
		return 0
	}
	_relationship_apply_planned_batches() {
		local repo="$1" triple="" blocked_id="" blocking_id="" blocked_num=""
		shift
		for triple in "$@"; do
			IFS='|' read -r blocked_id blocking_id blocked_num <<<"$triple"
			_ensure_dependency_status_blocked "$blocked_num" "$repo" "native_relationship_linked" || return 1
			printf 'issue edit %s --repo %s --remove-label status:available --add-label status:blocked\n' \
				"$blocked_num" "$repo" >>"$batch_status_log"
		done
		printf '%s:0\n' "$#"
		return 0
	}
	_relationship_record_outcome() {
		return 0
	}
	gh() {
		local command="$1"
		local target="${2:-}"
		if [[ "$command $target" == "issue view" ]]; then
			printf '%s\n' "$dependency_status"
		elif [[ "$command $target" == "issue edit" ]]; then
			dependency_status_writes="${dependency_status_writes}$(_test_render_args "$@")"$'\n'
			dependency_status="status:blocked,auto-dispatch"
		fi
		return 0
	}
	DRY_RUN="false"

	_sync_declared_blocked_by_edges "t20" "/dev/null" "owner/repo" "20" "I_20" "t10" \
		>"${TMP_ROOT}/direct-blocked-by.out"
	cp "$batch_status_log" "${TMP_ROOT}/direct-blocked-by-writes.out"

	dependency_status="status:available,auto-dispatch"
	dependency_status_writes=""
	: >"$batch_status_log"
	_sync_declared_blocks_edges "t10" "/dev/null" "owner/repo" "10" "I_10" "t20" \
		>"${TMP_ROOT}/inverse-blocks.out"
	cp "$batch_status_log" "${TMP_ROOT}/inverse-blocks-writes.out"

	dependency_status="status:available,auto-dispatch"
	dependency_status_writes=""
	_backfill_cross_phase_pair "20" "10" "I_20" "I_10" "owner/repo" || cross_phase_rc=$?
	printf '%s' "$dependency_status_writes" >"${TMP_ROOT}/cross-phase-writes.out"
	return "$cross_phase_rc"
)

relationship_sync_rc=0
_run_relationship_status_sync_cases || relationship_sync_rc=$?
assert_true "direct blocked-by sync normalizes the dependent issue" \
	grep -Fq -- "issue edit 20 --repo owner/repo --remove-label status:available --add-label status:blocked" \
	"${TMP_ROOT}/direct-blocked-by-writes.out"
assert_true "inverse blocks sync normalizes the dependent issue" \
	grep -Fq -- "issue edit 20 --repo owner/repo --remove-label status:available --add-label status:blocked" \
	"${TMP_ROOT}/inverse-blocks-writes.out"
assert_eq "cross-phase sync succeeds" "0" "$relationship_sync_rc"
assert_true "cross-phase sync normalizes the dependent issue" \
	grep -Fq -- "issue edit 20 --repo owner/repo --remove-label status:available --add-label status:blocked" \
	"${TMP_ROOT}/cross-phase-writes.out"

# GH#42342: blocked-by edge referencing a task archived to todo/done/YYYY-MM.md
# resolves on a cold coordinator DB without setting status:blocked when all
# native blockers are already closed.
_run_archived_blocker_sync_case() (
	local archived_root="${TMP_ROOT}/archived-blocker"
	local archived_todo="${archived_root}/TODO.md"
	local writes_log="${archived_root}/gh-writes.log"
	local sync_out=""
	mkdir -p "${archived_root}/todo/done"
	: >"$writes_log"
	printf '%s\n' '- [ ] t50 active dependent task blocked-by:t49 ref:GH#147' >"$archived_todo"
	printf '%s\n' '- [x] t49 archived blocker task ref:GH#145' >"${archived_root}/todo/done/2026-10.md"
	export AIDEVOPS_TASK_COORDINATOR_DB="${archived_root}/cold-ci.db"
	SCRIPT_DIR="$SCRIPTS_DIR"
	DRY_RUN="false"

	_relationship_deadline_expired() { return 1; }
	_relationship_edge_should_attempt() { return 1; }
	_relationship_record_outcome() { return 0; }
	_relationship_record_diagnostic() { return 0; }
	_relationship_run_timed() {
		shift
		"$@"
		return $?
	}
	_gh_with_timeout() {
		shift
		"$@"
		return $?
	}
	_cached_node_id() {
		printf 'I_%s\n' "$1"
		return 0
	}
	gh() {
		local group="${1:-}" sub="${2:-}"
		if [[ "$group" == "api" && "$sub" == "repos/owner/repo" ]]; then
			printf '%s\n' '{"node_id":"R_owner_repo","full_name":"owner/repo"}'
			return 0
		fi
		if [[ "$group" == "api" && "$sub" == "graphql" ]]; then
			printf '%s\n' '{"data":{"repository":{"issue":{"blockedBy":{"nodes":[{"id":"I_145","number":145,"state":"CLOSED","repository":{"nameWithOwner":"owner/repo"}}],"pageInfo":{"hasNextPage":false}}}}}}'
			return 0
		fi
		if [[ "$group" == "issue" && "$sub" == "view" ]]; then
			local num="${3:-}"
			if [[ "$*" == *"--json labels"* ]]; then
				printf '%s\n' 'status:available,auto-dispatch'
				return 0
			fi
			case "$num" in
			147) printf '%s\n' '{"id":"I_147","number":147,"state":"OPEN","updatedAt":"2026-12-09T15:00:00Z"}' ;;
			145) printf '%s\n' '{"id":"I_145","number":145,"state":"CLOSED","updatedAt":"2026-10-12T10:00:00Z"}' ;;
			*) return 1 ;;
			esac
			return 0
		fi
		if [[ "$group" == "issue" && "$sub" == "edit" ]]; then
			printf '%s\n' "$*" >>"$writes_log"
			return 0
		fi
		return 1
	}

	sync_out=$(_sync_blocked_by_for_task "t50" "$archived_todo" "owner/repo")
	printf '%s\n' "$sync_out" >"${archived_root}/sync.out"
	return 0
)

_run_archived_blocker_sync_case
assert_eq "archived blocker sync finishes without retryable error (GH#42342)" "RELS:0 RETRYABLE:0" \
	"$(<"${TMP_ROOT}/archived-blocker/sync.out")"
if [[ -s "${TMP_ROOT}/archived-blocker/gh-writes.log" ]]; then
	assert_eq "archived closed blocker does not re-block issue (GH#42342)" "none" \
		"$(<"${TMP_ROOT}/archived-blocker/gh-writes.log")"
else
	assert_eq "archived closed blocker does not re-block issue (GH#42342)" "none" "none"
fi

gh() {
	if [[ "$*" == *"query("* ]]; then
		printf '%s\n' '{"data":{"node":{"blockedBy":{"nodes":[{"id":"I_blocker"}],"pageInfo":{"hasNextPage":false}}},"rateLimit":{"cost":1}}}'
	else
		[[ "${AIDEVOPS_GH_QUOTA_COST:-}" == "1" && "$*" != *"rateLimit"* ]] || return 1
		printf '%s\n' '{"data":{"removeBlockedBy":{"issue":{"number":10}}}}'
	fi
	return 0
}
export -f gh
_RELATIONSHIP_NATIVE_CACHE_FILE="${TMP_ROOT}/remove-native-cache"
printf '%s\n' 'I_blocked|complete|' 'I_blocked|complete|I_blocker' >"$_RELATIONSHIP_NATIVE_CACHE_FILE"
assert_true "existing circular native edge is removed" _gh_remove_blocked_by "I_blocked" "I_blocker"
if grep -Fq -- 'I_blocked|' "$_RELATIONSHIP_NATIVE_CACHE_FILE"; then
	assert_eq "native cache is invalidated after relationship removal" "absent" "present"
else
	assert_eq "native cache is invalidated after relationship removal" "absent" "absent"
fi

cycle_todo="${TMP_ROOT}/cycle-todo.md"
printf '%s\n' '- [ ] t10 first blocked-by:t20 ref:GH#10' '- [ ] t20 second blocked-by:t10 ref:GH#20' >"$cycle_todo"
assert_true "ascending circular native edge is skipped" \
	_dependency_cycle_should_skip_edge "t10" "t20" "10" "20" "$cycle_todo"

gh() {
	return 1
}
export -f gh
if _hold_dependency_sync_retry "20" "owner/repo" "test"; then
	assert_eq "failed status read propagates retry" "failure" "success"
else
	assert_eq "failed status read propagates retry" "failure" "failure"
fi

cycle_graph='{"open_issues":[10,20],"closed_issues":[],"known_issues":[10,20],"task_to_issue":{"10":10,"20":20},"blocked_by":{"10":{"task_ids":[],"issue_nums":["20"]},"20":{"task_ids":[],"issue_nums":["10"]}}}'
pruned_graph=$(_dep_graph_prune_circular_edges "$cycle_graph")
assert_eq "cycle pruning keeps one dependency direction" '[]' \
	"$(printf '%s' "$pruned_graph" | jq -c '.blocked_by["10"].issue_nums')"

gh_issue_list() {
	printf '%s\n' '[{"number":10,"title":"t10: first","state":"OPEN","body":"Blocked by: #20","labels":[]},{"number":20,"title":"t20: second","state":"OPEN","body":"Blocked by: #10","labels":[]}]'
	return 0
}
export -f gh_issue_list
built_graph=$(_dep_graph_build_repo_data "owner/repo")
assert_eq "repo graph build prunes circular dependency" '[]' \
	"$(printf '%s' "$built_graph" | jq -c '.blocked_by["10"].issue_nums')"

if (
	unset DEP_GRAPH_CACHE_FILE
	_dep_graph_build_repo_data() {
		printf '%s\n' '{"open_issues":[],"task_to_issue":{},"blocked_by":{},"defer_flags":{}}'
		return 0
	}
	refresh_blocked_status_from_graph() {
		return 0
	}
	normalize_repo_dependency_readiness "owner/repo"
); then
	assert_eq "repo normalization tolerates unset cache path" "safe" "safe"
else
	assert_eq "repo normalization tolerates unset cache path" "safe" "failed"
fi

home_result=$(
	unset HOME
	if normalize_repo_dependency_readiness_if_due "owner/repo"; then
		printf '0'
	else
		printf '%s' "$?"
	fi
)
assert_eq "repo normalization fails safely without HOME" "1" "$home_result"

# The shared candidate selector must recover an all-blocked roadmap even when
# called directly by a workers sweep without the full pulse preflight.
SCRIPT_DIR="$SCRIPTS_DIR"
# shellcheck disable=SC1090
source "${SCRIPTS_DIR}/pulse-repo-meta.sh"
candidate_fetch_file="${TMP_ROOT}/candidate-fetch-count"
normalization_file="${TMP_ROOT}/normalization-count"
normalization_seconds_file="${TMP_ROOT}/normalization-seconds"
printf '0\n' >"$candidate_fetch_file"
printf '0\n' >"$normalization_file"
printf '0\n' >"$normalization_seconds_file"
# GH#38720: 1 adds one unrelated runnable issue to the first snapshot.
snapshot_has_runnable=1
export candidate_fetch_file normalization_file normalization_seconds_file snapshot_has_runnable
gh_issue_list() {
	local candidate_fetch_count=""
	candidate_fetch_count=$(<"$candidate_fetch_file")
	candidate_fetch_count=$((candidate_fetch_count + 1))
	printf '%s\n' "$candidate_fetch_count" >"$candidate_fetch_file"
	if [[ "$candidate_fetch_count" -eq 1 ]]; then
		# A complete snapshot with 118 blocked issues and optionally one
		# runnable issue.
		jq -cn --argjson runnable "$snapshot_has_runnable" '[20, range(100;217)] | map({number:., title:"blocked child",
			url:"", assignees:[], labels:[{name:"auto-dispatch"},{name:"status:blocked"}]})
			+ (if $runnable == 1 then [{number:30,title:"unrelated work",url:"",assignees:[],
			labels:[{name:"auto-dispatch"},{name:"status:available"}]}] else [] end)'
	else
		printf '%s\n' '[{"number":20,"title":"next child","url":"","updatedAt":"2026-07-11T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]},{"number":30,"title":"unrelated work","url":"","updatedAt":"2026-07-11T00:00:00Z","assignees":[],"labels":[{"name":"auto-dispatch"},{"name":"status:available"}]}]'
	fi
	return 0
}
normalize_repo_dependency_readiness_if_due() {
	local normalization_count="" normalization_seconds=0
	normalization_count=$(<"$normalization_file")
	normalization_count=$((normalization_count + 1))
	printf '%s\n' "$normalization_count" >"$normalization_file"
	# Simulate the observed 936-second backlog cost without a real sleep.
	normalization_seconds=$(<"$normalization_seconds_file")
	printf '%s\n' "$((normalization_seconds + 936))" >"$normalization_seconds_file"
	return 0
}
export -f gh_issue_list normalize_repo_dependency_readiness_if_due
completeness_file="${TMP_ROOT}/candidate-completeness"
fast_candidates=$(list_dispatchable_issue_candidates_json "owner/repo" 200 "" "" "skip" "$completeness_file")
assert_eq "fast candidate mode fetches once" "1" "$(<"$candidate_fetch_file")"
assert_eq "fast candidate mode skips dependency normalization" "0" "$(<"$normalization_file")"
assert_eq "slow backlog normalization consumes no fast refill time" "0" "$(<"$normalization_seconds_file")"
assert_eq "all 118 blocked candidates remain filtered" "1" "$(jq 'length' <<<"$fast_candidates")"
assert_eq "fast candidate mode keeps blocked child out" "0" \
	"$(printf '%s' "$fast_candidates" | jq 'map(select(.number == 20)) | length')"
assert_eq "deferred blocked readiness cannot lend reserved product slots" "0" "$(<"$completeness_file")"
assert_eq "fast candidate mode keeps already-available work" "30" \
	"$(printf '%s' "$fast_candidates" | jq -r '.[0].number')"

fast_candidates=$(list_dispatchable_issue_candidates_json "owner/repo" 200 "" "" "skip" "$completeness_file")
assert_eq "fast candidate mode with no blocked work retains completeness" "1" "$(<"$completeness_file")"

# GH#38720: blocked work beside runnable work is read in skip mode, even when
# the caller asks for normalization.
printf '0\n' >"$candidate_fetch_file"
mixed_candidates=$(list_dispatchable_issue_candidates_json "owner/repo" 200 "" "" "normalize" "$completeness_file")
assert_eq "runnable snapshot fetches once" "1" "$(<"$candidate_fetch_file")"
assert_eq "runnable snapshot skips inline normalization" "0" "$(<"$normalization_file")"
assert_eq "runnable snapshot returns the runnable issue" "30" "$(jq -r 'map(.number) | join(",")' <<<"$mixed_candidates")"
assert_eq "skipped normalization proves no absence" "0" "$(<"$completeness_file")"
assert_true "skipped normalization is logged" grep -q 'inline dependency normalization skipped for owner/repo; 1 candidate(s) already runnable (GH#38720)' "$LOGFILE"

snapshot_has_runnable=0
export snapshot_has_runnable
printf '0\n' >"$candidate_fetch_file"
printf '0\n' >"$normalization_file"
recovered_candidates=$(list_dispatchable_issue_candidates_json "owner/repo" 200 "" "" "normalize" "$completeness_file")
assert_eq "default candidate mode fetches again after normalization" "2" "$(<"$candidate_fetch_file")"
assert_eq "all-blocked roadmap triggers dependency normalization" "1" "$(<"$normalization_file")"
assert_eq "normal sweep retains the simulated slow normalization" "936" "$(<"$normalization_seconds_file")"
assert_eq "next dependency-ready child reaches shared candidate stream" "20" \
	"$(printf '%s' "$recovered_candidates" | jq -r 'map(select(.number == 20))[0].number')"
assert_eq "successful normal readiness scan retains completeness" "1" "$(<"$completeness_file")"

# GH#38275: skip the full refetch when normalization was fresh, or ran and
# changed no labels; refetch only when it changed labels.
normalization_stub_status="" normalization_stub_changed=""
export normalization_stub_status normalization_stub_changed
normalize_repo_dependency_readiness_if_due() {
	DEP_NORMALIZE_LAST_STATUS="$normalization_stub_status"
	DEP_GRAPH_REFRESH_CHANGED_COUNT="$normalization_stub_changed"
	return 0
}
export -f normalize_repo_dependency_readiness_if_due
for refetch_case in "fresh::1" "ran:0:1" "ran:2:2" "failed::2"; do
	IFS=: read -r normalization_stub_status normalization_stub_changed expected_fetches <<<"$refetch_case"
	export normalization_stub_status normalization_stub_changed
	printf '0\n' >"$candidate_fetch_file"
	list_dispatchable_issue_candidates_json "owner/repo" 200 "" "" "normalize" "$completeness_file" >/dev/null
	assert_eq "normalization ${normalization_stub_status}/${normalization_stub_changed:-n/a} fetch count" \
		"$expected_fetches" "$(<"$candidate_fetch_file")"
done

# A successful command that returns null after dependency normalization is not
# a complete empty snapshot. Preserve failure provenance so campaign renewal
# cannot infer that every previously open issue completed.
printf '0\n' >"$candidate_fetch_file"
null_refresh_raw="${TMP_ROOT}/null-refresh-raw.json"
null_refresh_status="${TMP_ROOT}/null-refresh-status.txt"
gh_issue_list() {
	local candidate_fetch_count=""
	candidate_fetch_count=$(<"$candidate_fetch_file")
	candidate_fetch_count=$((candidate_fetch_count + 1))
	printf '%s\n' "$candidate_fetch_count" >"$candidate_fetch_file"
	if [[ "$candidate_fetch_count" -eq 1 ]]; then
		printf '%s\n' '[{"number":20,"title":"next child","url":"","updatedAt":"2026-07-11T00:00:00Z","assignees":[],"labels":[{"name":"status:blocked"}]}]'
	else
		printf 'null\n'
	fi
	return 0
}
null_refresh_candidates=$(list_dispatchable_issue_candidates_json \
	"owner/repo" 100 "$null_refresh_raw" "$null_refresh_status")
assert_eq "null refresh records failed snapshot provenance" "0" "$(<"$null_refresh_status")"
assert_eq "null refresh persists a safe empty raw snapshot" "[]" "$(<"$null_refresh_raw")"
assert_eq "null refresh returns no dispatch candidates" "[]" "$null_refresh_candidates"

malformed_raw="${TMP_ROOT}/malformed-raw.json"
malformed_status="${TMP_ROOT}/malformed-status.txt"
gh_issue_list() {
	printf '%s\n' '[{"number":"invalid","labels":[],"assignees":[]}]'
	return 0
}
malformed_candidates=$(list_dispatchable_issue_candidates_json \
	"owner/repo" 100 "$malformed_raw" "$malformed_status")
assert_eq "malformed snapshot records failed provenance" "0" "$(<"$malformed_status")"
assert_eq "malformed snapshot persists a safe empty raw snapshot" "[]" "$(<"$malformed_raw")"
assert_eq "malformed snapshot returns no dispatch candidates" "[]" "$malformed_candidates"

gh_issue_list() {
	printf '%s\n' '[{"number":20,"labels":"status:available","assignees":[]}]'
	return 0
}
malformed_candidates=$(list_dispatchable_issue_candidates_json \
	"owner/repo" 100 "$malformed_raw" "$malformed_status")
assert_eq "malformed labels record failed provenance" "0" "$(<"$malformed_status")"
assert_eq "malformed labels return no dispatch candidates" "[]" "$malformed_candidates"

gh_issue_list() {
	printf '%s\n' '[{"number":20,"title":"normalized fields","url":"","createdAt":"2026-07-11T00:00:00Z","updatedAt":"2026-07-11T00:00:00Z","labels":["status:available"],"assignees":["example-runner"]}]'
	return 0
}
normalized_candidates=$(list_dispatchable_issue_candidates_json \
	"owner/repo" 100 "$malformed_raw" "$malformed_status")
assert_eq "normalized string fields retain successful provenance" "1" "$(<"$malformed_status")"
assert_eq "normalized string fields remain dispatchable" "20" \
	"$(printf '%s' "$normalized_candidates" | jq -r '.[0].number')"

status_write=""
view_counter_file="${TMP_ROOT}/unblock-view-count"
printf '0\n' >"$view_counter_file"
gh() {
	local command="$1"
	local target="${2:-}"
	if [[ "$command" == "api" ]]; then
		_test_dep_identity_api "$target"
		return $?
	elif [[ "$command $target" == "issue view" ]]; then
		local view_count=""
		view_count=$(<"$view_counter_file")
		view_count=$((view_count + 1))
		printf '%s\n' "$view_count" >"$view_counter_file"
		case "$view_count" in
			1 | 2) printf 'status:blocked\n' ;;
			*) printf 'status:queued,status:available\n' ;;
		esac
	elif [[ "$command $target" == "issue edit" ]]; then
		status_write="${status_write}$(_test_render_args "$@")"$'\n'
	fi
	return 0
}
_should_defer_auto_unblock() {
	return 1
}
_refresh_cleanup_resolved_blocker_labels() {
	return 1
}
export -f gh _should_defer_auto_unblock _refresh_cleanup_resolved_blocker_labels
_refresh_try_unblock_issue "owner/repo" "20" '{"task_ids":[],"issue_nums":[]}' '{}' || true
assert_true "concurrent queued transition wins resolved unblock" \
	grep -Fq -- "--remove-label status:available" <<<"$status_write"

# Missing native edges use declared fallback; return 2 means positively clear,
# not an incomplete repair. Keep both admission contracts covered separately.
fixture_native_clear=false
_blocked_by_check_native_relationships() {
	[[ "$fixture_native_clear" != true ]] || return 2
	return 1
}
_blocked_by_check_issue_num() {
	return 0
}
export -f _blocked_by_check_native_relationships _blocked_by_check_issue_num
if _refresh_dependency_is_resolved "owner/repo" "20" '{"task_ids":[],"issue_nums":["10"]}' '{}' '[]' '[10,20]'; then
	assert_eq "missing native relationships still check declared edge" "blocked" "resolved"
else
	assert_eq "missing native relationships still check declared edge" "blocked" "blocked"
fi
# Contract since 138608aa76: a complete, positively clear native set is
# authoritative over stale body/TODO edges (mirrors
# test-pulse-dep-graph-stale-label-cleanup.sh).
fixture_native_clear=true
assert_true "positively clear native relationships remain authoritative" \
	_refresh_dependency_is_resolved "owner/repo" "20" '{"task_ids":[],"issue_nums":["10"]}' '{}' '[]' '[10,20]'

python3 - "$SCRIPTS_DIR/pulse-check-queue-scan.py" <<'PY'
import datetime as dt
import importlib.util
import sys

path = sys.argv[1]
spec = importlib.util.spec_from_file_location("queue_scan", path)
module = importlib.util.module_from_spec(spec)
assert spec.loader is not None
spec.loader.exec_module(module)

def issue(number, body, labels=None):
    return {
        "number": number,
        "title": f"t{number}: child",
        "body": body,
        "labels": [{"name": name} for name in (labels or ["status:available", "auto-dispatch"])],
        "assignees": [],
        "updatedAt": "2026-07-11T00:00:00Z",
    }

# Native clear relationships still require every explicit declared edge closed.
module._native_dependency_state = lambda slug, number: module.NATIVE_CLEAR
module._run_gh_json = lambda cmd: {"state": "CLOSED"}
assert module._dependency_inconsistent("owner/repo", issue(102, "Blocked by: #101")) is False

# Native open relationships are always inconsistent with available.
module._native_dependency_state = lambda slug, number: module.NATIVE_UNRESOLVED
assert module._dependency_inconsistent("owner/repo", issue(102, "")) is True

# Text fallback holds ordered roadmap children when native links are absent.
module._native_dependency_state = lambda slug, number: module.NATIVE_ABSENT
module._run_gh_json = lambda cmd: {"state": "OPEN"} if cmd[1:3] == ["issue", "view"] else None
roadmap_child = issue(102, "Blocked by: #101")
assert module._dependency_inconsistent("owner/repo", roadmap_child) is True

# Missing textual references fail closed rather than becoming available.
module._run_gh_json = lambda cmd: None
assert module._dependency_inconsistent("owner/repo", issue(103, "Blocked by: #999999")) is True

# Native API uncertainty and pagination truncation fail closed and report an error.
module._native_dependency_state = lambda slug, number: module.NATIVE_UNKNOWN
assert module._dependency_diagnostic("owner/repo", issue(104, "")) == (True, True)

# Parent tasks remain unavailable through their independent blocking label.
aggregate = module._empty_aggregate()
parent = issue(200, "", ["status:available", "auto-dispatch", "parent-task"])
parent["dependency_inconsistent"] = False
available = module._count_issue(aggregate, parent, dt.datetime.now(dt.timezone.utc), 30)
assert available is False

# Contributor information waits remain unavailable even when stale runnable
# labels coexist, but stay distinct from explicit maintainer holds.
aggregate = module._empty_aggregate()
needs_info = issue(201, "", ["status:available", "status:needs-info", "auto-dispatch", "tier:standard"])
needs_info["dependency_inconsistent"] = False
available = module._count_issue(aggregate, needs_info, dt.datetime.now(dt.timezone.utc), 30)
assert available is False
assert aggregate["blocked_labels"] == 1
assert aggregate["blocked_explicit_hold"] == 0

# Dependency-inconsistent availability is reported separately and excluded.
aggregate = module._empty_aggregate()
roadmap_child["dependency_inconsistent"] = True
available = module._count_issue(aggregate, roadmap_child, dt.datetime.now(dt.timezone.utc), 30)
assert available is False
assert aggregate["dependency_inconsistent_available"] == 1
assert aggregate["available_unassigned"] == 0
print("PASS: queue scanner native/text/missing/parent/needs-info diagnostics")
PY
python_rc=$?
if [[ "$python_rc" -eq 0 ]]; then
	pass=$((pass + 1))
else
	fail=$((fail + 1))
fi

printf '\nResults: %d passed, %d failed\n' "$pass" "$fail"
[[ "$fail" -eq 0 ]] || exit 1
exit 0
