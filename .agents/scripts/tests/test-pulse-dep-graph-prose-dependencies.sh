#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Regression test (GH#33166): pulse-dep-graph.sh must read body dependencies
# only from structured fields, never from prose, inline code spans or fenced
# blocks that merely discuss the dependency syntax.
#
# shellcheck disable=SC2016  # literal markdown backticks are the format under test

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"
DEP_GRAPH="$REPO_ROOT/.agents/scripts/pulse-dep-graph.sh"

pass_count=0
fail_count=0

extract() {
	local body="$1"
	local tids nums
	tids=$(bash -c "source '$DEP_GRAPH' 2>/dev/null; _blocked_by_extract_tids \"\$1\" | tr '\n' ',' " _ "$body" | sed 's/,$//')
	nums=$(bash -c "source '$DEP_GRAPH' 2>/dev/null; _blocked_by_extract_nums \"\$1\" | tr '\n' ',' " _ "$body" | sed 's/,$//')
	printf '%s|%s' "$tids" "$nums"
	return 0
}

check() {
	local label="$1" body="$2" want="$3"
	local got
	got=$(extract "$body")
	if [[ "$got" == "$want" ]]; then
		printf 'PASS: %s\n' "$label"
		pass_count=$((pass_count + 1))
	else
		printf 'FAIL: %s\n  want=%q got=%q\n' "$label" "$want" "$got" >&2
		fail_count=$((fail_count + 1))
	fi
	return 0
}

# Negative: prose, code spans and fences yield no edges.
check 'prose mention' 'The parser treats blocked-by:t143 in a sentence as real.' '|'
check 'inline code span' 'Example: `blocked-by:t143,#18429` in text.' '|'
check 'code span at line start' '`blocked-by:t143` is the syntax' '|'
check 'blockquote' '> blocked-by:t143' '|'
check 'fenced block' "$(printf 'Intro\n```\nblocked-by:t143\n**Blocked by:** #18429\n```\nEnd')" '|'
check 'html comment' '<!-- blocked-by:t143 -->' '|'
check 'heading only' "$(printf '## Blocked-by\n\nSee t143 and #18429 for context.')" '|'

# Positive: structured fields still yield edges.
check 'bare todo field' 'blocked-by:t135,t145' 't135,t145|'
check 'bare todo issue field' 'blocked-by:#18429,#18430' '|18429,18430'
check 'bold field backticks' '**Blocked by:** `t143`, `t200`' 't143,t200|'
check 'bold field mixed' '**Blocked by:** `t143`, #18429' 't143|18429'
check 'list marker bold field' '- **Blocked by:** `t143`' 't143|'
check 'spaced case-insensitive' 'Blocked By: t143' 't143|'
check 'multiline body' "$(printf 'Why: quoting `blocked-by:t999`.\n\n**Blocked by:** `t143`\n\nMore.')" 't143|'

# GH#33881: one value grammar, pinned on both the bash path and the production
# jq reducer. Outputs are sorted so the two paths compare directly.
REDUCE_FILTER="$REPO_ROOT/.agents/scripts/pulse-dep-graph-reduce.jq"

extract_sorted_bash() {
	local body="$1"
	local tids nums
	tids=$(bash -c "source '$DEP_GRAPH' 2>/dev/null; _blocked_by_extract_tids \"\$1\"" _ "$body" | sort -u | paste -sd, -)
	nums=$(bash -c "source '$DEP_GRAPH' 2>/dev/null; _blocked_by_extract_nums \"\$1\"" _ "$body" | sort -u | paste -sd, -)
	printf '%s|%s' "$tids" "$nums"
	return 0
}

extract_sorted_jq() {
	local body="$1"
	jq -n --arg body "$body" '[{number: 900, title: "t900: subject", body: $body, labels: [], state: "OPEN"}]' |
		jq -r -f "$REDUCE_FILTER" |
		jq -r '(.blocked_by["900"] // {task_ids: [], issue_nums: []})
			| "\(.task_ids | sort | join(","))|\(.issue_nums | sort | join(","))"'
	return 0
}

check_grammar() {
	local label="$1" body="$2" want="$3"
	local got_bash got_jq
	got_bash=$(extract_sorted_bash "$body")
	got_jq=$(extract_sorted_jq "$body")
	if [[ "$got_bash" == "$want" && "$got_jq" == "$want" ]]; then
		printf 'PASS: %s\n' "$label"
		pass_count=$((pass_count + 1))
	else
		printf 'FAIL: %s\n  want=%q bash=%q jq=%q\n' "$label" "$want" "$got_bash" "$got_jq" >&2
		fail_count=$((fail_count + 1))
	fi
	return 0
}

check_grammar 'negation nothing with range' '- **Blocked by:** nothing. The 11 template tasks (t139–t149) are independent and may run in parallel.' '|'
check_grammar 'negation none with merged tasks' '- **Blocked by:** none (t136 and t138 merged).' '|'
check_grammar 'negation none with prose' '- **Blocked by:** none (independent; touches the same function as #31001, so expect a trivial rebase)' '|'
check_grammar 'negation n/a' 'blocked-by: N/A, see #12' '|'
check_grammar 'negation em dash' '**Blocked by:** — (t5 shipped)' '|'
check_grammar 'list stops at trailing prose' '**Blocked by:** `t143`, #18429 (schema lands first; see t999 and #7)' 't143|18429'
check_grammar 'backticked compact list' '**Blocked by:** `t18467,t18458`' 't18458,t18467|'
check_grammar 'slash alias with GH ref' '- **Blocked by:** t18414 / GH#31459' 't18414|31459'
check_grammar 'repository references' '**Blocked by:** owner/repo#12 and owner/repo #13' '|owner/repo#12,owner/repo#13'
check_grammar 'bold value' 'Blocked by: **#10**' '|10'
check_grammar 'prose-led value fails closed' '- **Blocked by:** native relationship to t18418 / #31685' 't18418|31685'
check_grammar 'malformed list token fails closed' 'blocked-by:t143,t001' '__malformed__|'
check_grammar 'research path blocker fails closed' 'blocked-by: todo/research/t19048-t19049-note.md' '__malformed__|'
check_grammar 'unchanged bare list' 'blocked-by:t1,t2' 't1,t2|'

# GH#40686: exercise the production dispatch and cache-readiness paths with
# conflicting same-number local issues. Foreign references must use live state.
# shellcheck source=.agents/scripts/pulse-dep-graph.sh
source "$DEP_GRAPH"
TEST_TMP=$(mktemp -d)
trap 'rm -rf "$TEST_TMP"' EXIT
LOGFILE="$TEST_TMP/pulse.log"
CALLS="$TEST_TMP/calls"
foreign_state='CLOSED:COMPLETED'
local_state='OPEN:'
_blocked_by_check_native_relationships() { return 1; }
production_cache_loader=$(declare -f _blocked_by_load_cache)
_blocked_by_load_cache() {
	printf '%s' '{"use_cache":true,"open_issues":[99999],"task_to_issue":{}}'
	return 0
}
gh() {
	local command="$1" subcommand="$2" number="$3" option="$4" repo="$5"
	[[ "$command $subcommand $option" == 'issue view --repo' ]] || return 1
	printf '%s#%s\n' "$repo" "$number" >>"$CALLS"
	if [[ "$repo" == 'other/repo' ]]; then
		[[ "$foreign_state" == failed ]] && return 1
		printf '%s\n' "$foreign_state"
	elif [[ "$number" == 1 ]]; then
		printf '%s\n' 'CLOSED:COMPLETED'
	else
		[[ "$local_state" == failed ]] && return 1
		printf '%s\n' "$local_state"
	fi
	return 0
}
assert_rc() {
	local label="$1" want="$2"
	shift 2
	local rc=0
	"$@" || rc=$?
	if [[ "$rc" == "$want" ]]; then
		printf 'PASS: %s\n' "$label"
		pass_count=$((pass_count + 1))
	else
		printf 'FAIL: %s want=%s got=%s\n' "$label" "$want" "$rc" >&2
		fail_count=$((fail_count + 1))
	fi
	return 0
}
body='Blocked-by: #1, other/repo#99999'
assert_rc 'closed foreign blocker ignores local open cache' 1 is_blocked_by_unresolved "$body" local/repo 900
assert_rc 'qualified repo is passed to gh' 0 grep -qFx 'other/repo#99999' "$CALLS"
foreign_state='OPEN:'
assert_rc 'open foreign blocker blocks dispatch' 0 is_blocked_by_unresolved "$body" local/repo 900
assert_rc 'open foreign blocker supports persistent label' 0 _dep_structured_has_open_blocker "$body" local/repo 900
foreign_state=failed
assert_rc 'inaccessible foreign blocker fails closed' 0 is_blocked_by_unresolved "$body" local/repo 900
assert_rc 'foreign failure log preserves repository' 0 grep -qF 'cross-repo-unverifiable other/repo#99999' "$LOGFILE"
assert_rc 'unknown foreign blocker does not persist label' 1 _dep_structured_has_open_blocker "$body" local/repo 900
local_state=failed
assert_rc 'missing bare issue fails closed' 0 _blocked_by_check_issue_num_live 99999 local/repo 900
assert_rc 'same-repo failure retains diagnostic' 0 grep -qF 'blocked-by-unresolved-reference #99999' "$LOGFILE"

issue='{"number":900,"title":"subject","body":"","labels":[{"name":"blocked-by:other/repo#99999"}]}'
acc='{"open_nums":[],"closed_nums":[],"known_nums":[],"task_to_issue":{},"blocked_by_map":{},"defer_flags_map":{}}'
shell_entry=$(_dep_graph_process_issue_json "$issue" "$acc" | jq -c '.blocked_by_map["900"]')
jq_entry=$(printf '[%s]' "$issue" | jq -f "$REDUCE_FILTER" | jq -c '.blocked_by["900"]')
assert_rc 'shell label parser preserves qualifier' 0 jq -e '.issue_nums == ["other/repo#99999"]' <<<"$shell_entry"
assert_rc 'production label parser preserves qualifier' 0 jq -e '.issue_nums == ["other/repo#99999"]' <<<"$jq_entry"
graph=$(jq -cn --argjson entry "$jq_entry" '{blocked_by:{"900":$entry},task_to_issue:{}}')
pruned=$(_dep_graph_prune_circular_edges "$graph")
assert_rc 'cycle pruning preserves foreign references' 0 jq -e '.blocked_by["900"].issue_nums == ["other/repo#99999"]' <<<"$pruned"
foreign_state='CLOSED:COMPLETED'
assert_rc 'closed foreign label resolves readiness despite local collision' 0 _refresh_dependency_is_resolved local/repo 900 "$jq_entry" '{}' '[]' '[99999]'
foreign_state='OPEN:'
assert_rc 'open foreign label blocks readiness despite local closure' 1 _refresh_dependency_is_resolved local/repo 900 "$jq_entry" '{}' '[99999]' '[99999]'
foreign_state=failed
assert_rc 'inaccessible foreign label fails closed' 1 _refresh_dependency_is_resolved local/repo 900 "$jq_entry" '{}' '[99999]' '[99999]'

# Review regressions: local qualifiers normalize before self/cycle removal.
issues='[{"number":900,"title":"subject","body":"Blocked-by: LOCAL/REPO#900, local/repo#901, other/repo#900","labels":[{"name":"blocked-by:local/repo#900"}]},{"number":901,"title":"subject","body":"Blocked-by: local/repo#900","labels":[]}]'
shell_graph=$(_dep_graph_build_repo_data_reference "$issues" local/repo)
jq_graph=$(_dep_graph_reduce_issues_json "$issues" local/repo)
assert_rc 'shell normalizes local body and label refs, excluding self' 0 jq -e '.blocked_by["900"].issue_nums == ["901","other/repo#900"]' <<<"$shell_graph"
assert_rc 'production normalizes local body and label refs, excluding self' 0 jq -e '.blocked_by["900"].issue_nums == ["901","other/repo#900"]' <<<"$jq_graph"
pruned=$(_dep_graph_prune_circular_edges "$jq_graph")
assert_rc 'local qualified cycle is pruned, foreign self-number retained' 0 jq -e '.blocked_by["900"].issue_nums == ["other/repo#900"] and .blocked_by["901"].issue_nums == ["900"]' <<<"$pruned"
assert_rc 'qualified local body self-reference does not block dispatch' 1 is_blocked_by_unresolved 'Blocked-by: LOCAL/REPO#900' local/repo 900
assert_rc 'qualified local label self-reference does not block dispatch' 1 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:local/repo#900"}]'
labels='[{"name":"blocked-by:other/repo#99999"}]'
foreign_state='OPEN:'
assert_rc 'label-only foreign blocker prevents dispatch' 0 is_blocked_by_unresolved '' local/repo 900 "$labels"
foreign_state=failed
assert_rc 'label-only inaccessible foreign blocker fails closed' 0 is_blocked_by_unresolved '' local/repo 900 "$labels"
foreign_state='CLOSED:COMPLETED'
assert_rc 'label-only closed foreign blocker permits dispatch' 1 is_blocked_by_unresolved '' local/repo 900 "$labels"
assert_rc 'bare issue label prevents dispatch' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:#99999"}]'
assert_rc 'GH issue label prevents dispatch' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:GH#99999"}]'
_blocked_by_check_native_relationships() { return 2; }
foreign_state='OPEN:'
assert_rc 'closed native blockers do not override open label blocker' 0 is_blocked_by_unresolved '' local/repo 900 "$labels"

# Task self-edges must be excluded even without a cache hit.
_blocked_by_check_native_relationships() { return 1; }
_blocked_by_load_cache() {
	printf '%s' '{"use_cache":true,"open_issues":[900,901],"task_to_issue":{"t900":900,"t901":901}}'
	return 0
}
self_labels='[{"name":"blocked-by:t900"}]'
assert_rc 'cached self task label permits dispatch' 1 is_blocked_by_unresolved '' local/repo 900 "$self_labels" 't900: subject'
assert_rc 'unrelated task label still blocks' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:t901"}]' 't900: subject'
child_title='consolidation-task: merge thread on #901 into single spec'
child_labels='[{"name":"consolidation-task"},{"name":"blocked-by:#901"},{"name":"blocked-by:t901"}]'
assert_rc 'consolidation numeric and task parent labels are context' 1 is_blocked_by_unresolved '' local/repo 900 "$child_labels" "$child_title"
child_labels='[{"name":"consolidation-task"},{"name":"blocked-by:local/repo#901"},{"name":"blocked-by:other/repo#99999"}]'
assert_rc 'unrelated foreign blocker still blocks consolidation child' 0 is_blocked_by_unresolved '' local/repo 900 "$child_labels" "$child_title"
_blocked_by_load_cache() { printf '%s' "$DEP_CACHE_EMPTY_JSON"; return 0; }
assert_rc 'uncached self task label permits dispatch' 1 is_blocked_by_unresolved '' local/repo 900 "$self_labels" 't900: subject'
assert_rc 'uncached numeric consolidation parent label is context' 1 is_blocked_by_unresolved '' local/repo 900 '[{"name":"consolidation-task"},{"name":"blocked-by:#901"}]' "$child_title"
assert_rc 'parent-shaped title without consolidation label grants no exemption' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:#901"}]' "$child_title"

# Exercise explicit pruning decisions through the production cache loader.
eval "$production_cache_loader"
DEP_GRAPH_CACHE_FILE="$TEST_TMP/dep-cache.json"
DEP_GRAPH_CACHE_TTL_SECS=300
issues='[{"number":900,"title":"t900: subject","labels":[{"name":"blocked-by:#901"},{"name":"blocked-by:t901"}]},{"number":901,"title":"t901: subject","body":"Blocked-by: #900, t900"}]'
graph=$(_dep_graph_reduce_issues_json "$issues" local/repo)
pruned=$(_dep_graph_prune_circular_edges "$graph")
assert_rc 'cycle break records only removed edges' 0 jq -e '.pruned_cycle_edges == {"900":{"task_ids":["t901"],"issue_nums":["901"]}}' <<<"$pruned"
jq -cn --argjson graph "$pruned" '{repos:{"local/repo":$graph}}' >"$DEP_GRAPH_CACHE_FILE"
loaded=$(_blocked_by_load_cache local/repo)
assert_rc 'production cache loader retains explicit cycle decisions' 0 jq -e '.use_cache and .pruned_cycle_edges["900"].issue_nums == ["901"]' <<<"$loaded"
local_state='OPEN:'
assert_rc 'pruned numeric body edge permits dispatch' 1 is_blocked_by_unresolved 'Blocked-by: #901' local/repo 900
assert_rc 'pruned numeric label edge permits dispatch' 1 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:#901"}]'
assert_rc 'pruned task body edge permits dispatch' 1 is_blocked_by_unresolved 'Blocked-by: t901' local/repo 900
assert_rc 'pruned task label edge permits dispatch' 1 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:t901"}]'
assert_rc 'remaining reciprocal body edge still blocks' 0 is_blocked_by_unresolved 'Blocked-by: #900' local/repo 901
assert_rc 'remaining reciprocal label edge still blocks' 0 is_blocked_by_unresolved '' local/repo 901 '[{"name":"blocked-by:#900"}]'
assert_rc 'new absent-from-cache body blocker still blocks' 0 is_blocked_by_unresolved 'Blocked-by: #902' local/repo 900
assert_rc 'new absent-from-cache label blocker still blocks' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:#902"}]'
assert_rc 'foreign same-number label is not exempted by cycle pruning' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:other/repo#901"}]'
_blocked_by_check_native_relationships() { return 0; }
assert_rc 'cycle pruning never overrides native blocker' 0 is_blocked_by_unresolved 'Blocked-by: #901' local/repo 900
_blocked_by_check_native_relationships() { return 1; }
jq -cn --argjson graph "$pruned" '{repos:{"local/repo":($graph + {built_at:0})}}' >"$DEP_GRAPH_CACHE_FILE"
assert_rc 'expired cache cannot exempt body blocker' 0 is_blocked_by_unresolved 'Blocked-by: #901' local/repo 900
assert_rc 'expired cache cannot exempt label blocker' 0 is_blocked_by_unresolved '' local/repo 900 '[{"name":"blocked-by:#901"}]'

printf '\n%d passed, %d failed\n' "$pass_count" "$fail_count"
[[ "$fail_count" -eq 0 ]]
