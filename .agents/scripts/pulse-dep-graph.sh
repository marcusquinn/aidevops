#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dep-graph.sh — Cross-issue dependency graph cache and blocked-status resolution (t1935).
#
# Extracted from pulse-wrapper.sh in Phase 2 of the phased decomposition
# (parent: GH#18356, plan: todo/plans/pulse-wrapper-decomposition.md §6).
#
# This module is sourced by pulse-wrapper.sh. It MUST NOT be executed
# directly — it relies on the orchestrator having sourced:
#   shared-constants.sh
#   worker-lifecycle-common.sh
# and having defined all PULSE_* / FAST_FAIL_* / etc. configuration
# constants in the bootstrap section.
#
# Functions in this module (in source order):
#   - build_dependency_graph_cache
#   - refresh_blocked_status_from_graph
#   - is_blocked_by_unresolved
#
# This is a pure move from pulse-wrapper.sh. The function bodies are
# byte-identical to their pre-extraction form. Any change must go in a
# separate follow-up PR after the full decomposition (Phase 12) lands.

# Include guard — prevent double-sourcing.
[[ -n "${_PULSE_DEP_GRAPH_LOADED:-}" ]] && return 0
_PULSE_DEP_GRAPH_LOADED=1
[[ -n "${DEP_FALSE+x}" ]] || DEP_FALSE="false"
[[ -n "${DEP_CACHE_EMPTY_JSON+x}" ]] || DEP_CACHE_EMPTY_JSON='{"use_cache":false,"open_issues":[],"task_to_issue":{}}'
[[ -n "${DEP_AVAILABLE_STATUS+x}" ]] || DEP_AVAILABLE_STATUS="status:available"
# GH#38360: companion label that explains a dependency-owned status:blocked.
[[ -n "${DEP_NEEDS_DEPENDENCY+x}" ]] || DEP_NEEDS_DEPENDENCY="needs-dependency"
[[ -n "${DEP_JQ_NONEMPTY_LINES+x}" ]] || DEP_JQ_NONEMPTY_LINES='split("\n") | map(select(length > 0))'
[[ -n "${_DEP_CACHED_REPO_SLUG+x}" ]] || _DEP_CACHED_REPO_SLUG=""
[[ -n "${_DEP_CACHED_REPO_ID+x}" ]] || _DEP_CACHED_REPO_ID=""

_pulse_dep_graph_dir="${BASH_SOURCE[0]%/*}"
[[ "$_pulse_dep_graph_dir" == "${BASH_SOURCE[0]}" ]] && _pulse_dep_graph_dir="."
# shellcheck source=./task-identity-lib.sh
source "${_pulse_dep_graph_dir}/task-identity-lib.sh"
# shellcheck source=./issue-hold-marker-lib.sh
source "${_pulse_dep_graph_dir}/issue-hold-marker-lib.sh"
# shellcheck source=./dependency-supersession-lib.sh
source "${_pulse_dep_graph_dir}/dependency-supersession-lib.sh"
# shellcheck source=./terminal-blocker-circuit.sh
source "${_pulse_dep_graph_dir}/terminal-blocker-circuit.sh"
# shellcheck source=./pulse-dep-graph-checkpoint.sh
source "${_pulse_dep_graph_dir}/pulse-dep-graph-checkpoint.sh"
DEP_GRAPH_REDUCE_FILTER="${PULSE_DEP_GRAPH_REDUCE_FILTER:-${_pulse_dep_graph_dir}/pulse-dep-graph-reduce.jq}"
DEP_GRAPH_BRIEF_PARSER_AWK="${_pulse_dep_graph_dir}/brief-readiness-parser.awk"
DEP_GRAPH_BLOCKED_BY_VALUE_AWK="${_pulse_dep_graph_dir}/blocked-by-value.awk"
unset _pulse_dep_graph_dir

#######################################
# Emit only structured blocked-by field lines from an issue body (GH#33166).
#
# Accepted forms (optional list marker, case-insensitive, colon required):
#   blocked-by:t123,#456        (bare TODO field)
#   **Blocked by:** `t123`, #4  (brief-template bold field)
# Fenced code blocks and HTML comments are removed first with the shared
# brief parser. Prose or inline-code mentions that do not begin the line are
# ignored. Each matching line is emitted starting at the field label, with its
# value reduced by the shared blocked-by value grammar (GH#33881): negation-led
# values such as "none (t136 merged)" yield no references, and a leading
# reference list stops before trailing prose. The output is itself a field
# line, so re-parsing it is idempotent.
#
# Arguments: $1 - issue body
#######################################
_blocked_by_structured_lines() {
	local body="$1"
	local field_re='^[[:space:]]*([-*+][[:space:]]+)?(\*\*)?blocked[- ]by(\*\*)?[[:space:]]*:'
	local cleaned="$body"
	local lines=""
	if [[ -r "$DEP_GRAPH_BRIEF_PARSER_AWK" ]]; then
		cleaned=$(printf '%s\n' "$body" | awk -v mode="unfenced" -f "$DEP_GRAPH_BRIEF_PARSER_AWK" |
			awk -v mode="visible" -f "$DEP_GRAPH_BRIEF_PARSER_AWK")
	fi
	lines=$(printf '%s\n' "$cleaned" | tr -d '\r' | grep -iE "$field_re" |
		sed -E 's/^[[:space:]]*([-*+][[:space:]]+)?//' || true)
	[[ -n "$lines" ]] || return 0
	# Without the grammar file, keep whole-line extraction (over-parse, fail closed).
	if [[ -r "$DEP_GRAPH_BLOCKED_BY_VALUE_AWK" ]]; then
		awk -f "$DEP_GRAPH_BLOCKED_BY_VALUE_AWK" <<<"$lines" || printf '%s\n' "$lines"
	else
		printf '%s\n' "$lines"
	fi
	return 0
}

#######################################
# Parse a single issue for the dep-graph cache (t2031 refactor)
#
# Consumes one issue JSON blob (from `gh issue list --json
# number,title,body,labels`) and the current per-repo accumulator state,
# and emits updated accumulator state. Extracted from
# build_dependency_graph_cache so that function stays under the 100-line
# complexity gate.
#
# Arguments:
#   $1 - issue JSON (single object)
#   $2 - current accumulator JSON (compact object with keys:
#        open_nums, closed_nums, known_nums, task_to_issue, blocked_by_map,
#        defer_flags_map)
#
# Output: a single compact JSON object with the updated accumulator.
# If the input issue JSON is invalid or missing a number, emits the
# input accumulator unchanged.
#######################################
_dep_graph_process_issue_json() {
	local issue_json="$1"
	local acc_json="$2"
	local repo_slug="${3:-}"

	local num="" title="" body="" state=""
	num=$(printf '%s' "$issue_json" | jq -r '.number // empty' 2>/dev/null)
	title=$(printf '%s' "$issue_json" | jq -r '.title // ""' 2>/dev/null)
	body=$(printf '%s' "$issue_json" | jq -r '.body // ""' 2>/dev/null)
	state=$(printf '%s' "$issue_json" | jq -r '.state // "OPEN" | ascii_upcase' 2>/dev/null)

	if ! [[ "$num" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$acc_json"
		return 0
	fi

	# Preserve the complete canonical task ID as the graph key.
	local task_id_in_title
	task_id_in_title=$(task_identity_parse_title_prefix "$title" || true)

	# Extract blocked-by task IDs and issue numbers from body and labels. Two-step
	# parse tolerates both the markdown format emitted by
	# brief-template.md (`**Blocked by:** ` + backtick-quoted IDs) and
	# the bare TODO.md format (`blocked-by:tNNN,tMMM`). BSD/GNU portable
	# via POSIX `[^[:cntrl:]]` (see t1983 / t2015 for history).
	# Subtask decimal suffixes (t325.1) are preserved (GH#19165).
	local blocker_lines="" body_blocker_tids="" body_blocker_nums="" label_names="" label_blocker_tids="" label_blocker_nums="" blocker_tids="" blocker_nums=""
	blocker_lines=$(_blocked_by_structured_lines "$body")
	body_blocker_tids=$(_blocked_by_extract_tids "$blocker_lines")
	body_blocker_nums=$(_blocked_by_extract_nums "$body")
	label_names=$(printf '%s' "$issue_json" | jq -r '.labels[]?.name // empty' 2>/dev/null) || label_names=""
	while IFS= read -r label_name; do
		[[ "$label_name" == blocked-by:* ]] || continue
		local label_task_id="${label_name#blocked-by:}"
		if task_identity_validate "$label_task_id"; then
			label_blocker_tids="${label_blocker_tids:+${label_blocker_tids}$'\n'}${label_task_id}"
		elif task_identity_has_malformed_candidate "$label_task_id"; then
			label_blocker_tids="${label_blocker_tids:+${label_blocker_tids}$'\n'}__malformed__"
		fi
	done <<<"$label_names"
	# claim-task-id.sh emits both blocked-by:#N and blocked-by:GH#N (GH#34264).
	label_blocker_nums=$(printf '%s' "$label_names" |
		grep -E '^blocked-by:((GH)?|[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)#[0-9]+$' || true)
	label_blocker_nums=$(_blocked_by_extract_nums "$label_blocker_nums")
	blocker_tids=$(printf '%s\n%s\n' "$body_blocker_tids" "$label_blocker_tids" | sed '/^$/d' | sort -u)
	blocker_nums=$(printf '%s\n%s\n' "$body_blocker_nums" "$label_blocker_nums" | sed '/^$/d' | sort -u)
	blocker_nums=$(_blocked_by_normalize_nums "$blocker_nums" "$repo_slug")
	# A copied roadmap marker can accidentally point back to the issue itself.
	# Self edges are never dependencies and must not create permanent deadlocks.
	[[ -n "$task_id_in_title" ]] && blocker_tids=$(printf '%s\n' "$blocker_tids" | grep -vxF "$task_id_in_title" || true)
	blocker_nums=$(printf '%s\n' "$blocker_nums" | grep -vxF "$num" || true)

	local tid_arr="" num_arr=""
	tid_arr=$(printf '%s' "$blocker_tids" | jq -Rsc "$DEP_JQ_NONEMPTY_LINES" 2>/dev/null) || tid_arr='[]'
	num_arr=$(printf '%s' "$blocker_nums" | jq -Rsc "$DEP_JQ_NONEMPTY_LINES" 2>/dev/null) || num_arr='[]'
	local has_blockers="${DEP_FALSE}"
	[[ -n "$blocker_tids" || -n "$blocker_nums" ]] && has_blockers="true"

	# Body defer/hold marker detection (t2031).
	local has_defer_marker
	has_defer_marker=$(issue_body_has_defer_marker "$body")

	# Single jq call merges every accumulator update in one pass.
	# Keeps the shell shorter and guarantees compact single-line output.
	printf '%s' "$acc_json" | jq -c \
		--argjson n "$num" \
		--arg tid "$task_id_in_title" \
		--argjson tids "$tid_arr" \
		--argjson nums "$num_arr" \
		--arg has_blockers "$has_blockers" \
		--arg state "$state" \
		--argjson defer "$has_defer_marker" \
		'
		.known_nums = ((.known_nums // []) + [$n])
		| (if $state == "\u0043LOSED" then .closed_nums = ((.closed_nums // []) + [$n]) else .open_nums = (.open_nums + [$n]) end)
		| (if $tid != "" then .task_to_issue[$tid] = $n else . end)
		| (if $has_blockers == "true" and $state != "C\u004cOSED"
			then .blocked_by_map[($n | tostring)] = {"task_ids": $tids, "issue_nums": $nums, "has_defer_marker": $defer}
			else . end)
		| (if $defer == true
			then .defer_flags_map[($n | tostring)] = true
			else . end)
	' 2>/dev/null || printf '%s\n' "$acc_json"
}

#######################################
# Remove deterministic break edges from declared dependency cycles.
#
# Dependency edges point from the blocked issue to its blocker. For every edge
# that participates in a cycle, discard the ascending numeric edge
# (blocked issue number < blocker issue number). Every numeric cycle contains
# at least one ascending edge, so this breaks deadlocks while preserving a
# stable ordering across runners. Task-ID edges are resolved through the
# repo-level task_to_issue map before applying the same rule.
#
# Arguments: $1 - per-repo dependency graph JSON
# Output: the pruned graph JSON
# Returns: 0 on success, 1 for invalid JSON
#######################################
_dep_graph_prune_circular_edges() {
	local repo_data="$1"
	printf '%s' "$repo_data" | jq -c '
		def resolved_blockers($root; $issue):
			(((($root.blocked_by[$issue].issue_nums // []) | map(tostring))
			+ (($root.blocked_by[$issue].task_ids // [])
				| map($root.task_to_issue[.]? // empty | tostring))) | unique);
		def reaches($root; $from; $target; $seen):
			if $from == $target then true
			elif ($seen | index($from)) != null then false
			else any(resolved_blockers($root; $from)[];
				reaches($root; .; $target; ($seen + [$from])))
			end;
		. as $root
		| .blocked_by |= with_entries(
			.key as $blocked
			| .value.issue_nums = ((.value.issue_nums // []) | map(select(
				. as $raw
				| ($raw | tostring) as $blocker
				# Foreign edges are not nodes in the per-repo cycle graph.
				| (if ($blocker | contains("#")) then true else
				  (((($blocked | tonumber?) != null)
					and (($blocker | tonumber?) != null)
					and (($blocked | tonumber) < ($blocker | tonumber))
					and reaches($root; $blocker; $blocked; [])) | not) end))))
			| .value.task_ids = ((.value.task_ids // []) | map(select(
				. as $task
				| ($root.task_to_issue[$task]? // null) as $resolved
				| ((($resolved != null)
					and (($blocked | tonumber?) != null)
					and (($blocked | tonumber) < ($resolved | tonumber))
					and reaches($root; ($resolved | tostring); $blocked; [])) | not))))
		)
		# Record positive pruning decisions; absence from the graph is not proof
		# that a newly declared blocker may be ignored at dispatch.
		| .blocked_by as $pruned
		| .pruned_cycle_edges = ($root.blocked_by | with_entries(
			.key as $issue
			| .value = {
				task_ids: ((.value.task_ids // []) - ($pruned[$issue].task_ids // [])),
				issue_nums: ((.value.issue_nums // []) - ($pruned[$issue].issue_nums // []))
			}
			| select((.value.task_ids | length) + (.value.issue_nums | length) > 0)
		))
	' 2>/dev/null || return 1
	return 0
}

#######################################
# Build per-repo dep graph data (t2031 refactor, GH#18593 perf)
#
# Fetches the bounded issue set for one repo slug and validates each task token
# through the shared codec before pruning deterministic circular edges.
#
# The jq program replicates the logic of _dep_graph_process_issue_json:
#   - task ID extraction from title (^tNNN: prefix)
#   - blocked-by line detection and tID/issueNum extraction
#   - defer/hold marker detection (same patterns as _body_has_defer_marker)
#
# _dep_graph_process_issue_json is retained for unit testing and as a
# reference implementation.
#
# Arguments: $1 - issue-list JSON array
# Output:    one unpruned JSON object on stdout
#######################################
_dep_graph_build_repo_data_reference() {
	local issues_json="$1"
	local repo_slug="${2:-}"
	local acc='{"open_nums":[],"closed_nums":[],"known_nums":[],"task_to_issue":{},"blocked_by_map":{},"defer_flags_map":{}}'
	local issue_json=""
	while IFS= read -r issue_json; do
		[[ -n "$issue_json" ]] || continue
		acc=$(_dep_graph_process_issue_json "$issue_json" "$acc" "$repo_slug") || return 1
	done < <(printf '%s' "$issues_json" | jq -c '.[]' 2>/dev/null)
	printf '%s' "$acc" | jq -c '{open_issues:.open_nums,closed_issues:.closed_nums,known_issues:.known_nums,task_to_issue:.task_to_issue,blocked_by:.blocked_by_map,defer_flags:.defer_flags_map}' || return 1
	return 0
}

#######################################
# Reduce one bounded issue-list response without per-issue subprocesses.
#######################################
_dep_graph_reduce_issues_json() {
	local issues_json="$1"
	local repo_slug="${2:-}"
	[[ -f "$DEP_GRAPH_REDUCE_FILTER" ]] || return 1
	# Keep compiler/runtime diagnostics in the pulse log, not silently discarded.
	if [[ -n "${LOGFILE:-}" ]]; then
		printf '%s' "$issues_json" | jq -c --arg repo "$repo_slug" -f "$DEP_GRAPH_REDUCE_FILTER" 2>>"$LOGFILE" || return 1
	else
		printf '%s' "$issues_json" | jq -c --arg repo "$repo_slug" -f "$DEP_GRAPH_REDUCE_FILTER" || return 1
	fi
	return 0
}

#######################################
# Fetch and build one repository graph through the bounded jq fast path.
# The shell-loop implementation remains available above for parity tests.
# Arguments: $1 - repo slug (owner/repo)
# Output:    one pruned JSON object on stdout
#######################################
_dep_graph_build_repo_data() {
	local slug="$1"
	local issues_json=""
	if ! issues_json=$(gh_issue_list --repo "$slug" --state all --limit 500 \
		--json number,title,body,labels,state 2>/dev/null); then
		echo "[pulse-wrapper] dep-graph-cache: failed to list open issues for ${slug}; preserving previous repo cache when available" >>"$LOGFILE"
		return 1
	fi

	local parsed_repo_data=""
	if ! parsed_repo_data=$(_dep_graph_reduce_issues_json "$issues_json" "$slug"); then
		echo "[pulse-wrapper] dep-graph-cache: reducer failed for ${slug}; see jq diagnostics above" >>"$LOGFILE"
		return 1
	fi
	_dep_graph_prune_circular_edges "$parsed_repo_data" || return 1
	return 0
}

#######################################
# Dependency graph cache (t1935)
#
# Builds a JSON cache of all blocked-by relationships across pulse repos.
# The cache is rebuilt once per cycle (or when stale) so that
# is_blocked_by_unresolved() can answer without any live API calls.
#
# Cache format (DEP_GRAPH_CACHE_FILE):
# {
#   "built_at": "<ISO timestamp>",
#   "rebuild_started_at": <epoch seconds of generation start>,
#   "rebuild_complete": true|false,  # absent means complete for legacy caches
#   "rebuild_pending": ["owner/repo", ...],  # unread/failed repos in this pass
#   "repos": {
#     "owner/repo": {
#       "built_at": <epoch seconds of last successful repo build>,
#       "open_issues": [<number>, ...],
#       "task_to_issue": { "tNNN": <number>, ... },
#       "blocked_by": {
#         "<issue_number>": {
#           "task_ids": ["NNN", ...],
#           "issue_nums": ["NNN", ...],
#           "has_defer_marker": true|false  # t2031 — body signals human hold
#         }
#       },
#       "defer_flags": { "<issue_number>": true, ... }  # t2031 — body defer
#                                                       # markers for issues
#                                                       # without blocked-by
#     }
#   }
# }
#
# Returns: 0 complete/fresh, 124 resumable deadline yield, 1 build/write failure.
#######################################
build_dependency_graph_cache() {
	local cache_file="${DEP_GRAPH_CACHE_FILE:-}"

	# No cache path configured: nothing to write (callers use live resolution)
	[[ -n "$cache_file" ]] || return 1

	local ttl_secs="$DEP_GRAPH_CACHE_TTL_SECS"

	# Skip rebuild if cache is fresh
	if [[ -f "$cache_file" && "${PULSE_DEP_GRAPH_FORCE_REBUILD:-0}" != "1" ]]; then
		local cache_age
		cache_age=$(($(date +%s) - $(date -r "$cache_file" +%s 2>/dev/null || echo 0)))
		if [[ "$cache_age" -lt "$ttl_secs" ]] &&
			jq -e '.rebuild_complete != false' "$cache_file" >/dev/null 2>&1; then
			echo "[pulse-wrapper] dep-graph-cache: cache fresh (${cache_age}s < ${ttl_secs}s TTL), skipping rebuild" >>"$LOGFILE"
			return 0
		fi
	fi
	if [[ "${PULSE_DEP_GRAPH_FORCE_REBUILD:-0}" == "1" ]]; then
		echo "[pulse-wrapper] dep-graph-cache: force rebuild requested after issue-state sync" >>"$LOGFILE"
	fi

	echo "[pulse-wrapper] dep-graph-cache: building dependency graph cache (t1935)" >>"$LOGFILE"
	local build_start
	build_start=$(date +%s)

	local repos_json
	repos_json=$(jq -c '.initialized_repos[] | select(.maintenance != false and .pulse == true and (.local_only != true))' \
		"${HOME}/.config/aidevops/repos.json" 2>/dev/null) || return 1

	# Build the graph JSON incrementally
	local graph_json="" old_graph_json=""
	if [[ -f "$cache_file" ]]; then
		old_graph_json=$(<"$cache_file") || old_graph_json=""
	fi
	graph_json=$(_dep_graph_checkpoint_seed "$old_graph_json" "$repos_json" "$build_start") || return 1
	repos_json=$(_dep_graph_checkpoint_order "$repos_json" "$graph_json") || return 1
	_dep_graph_checkpoint_write "$cache_file" "$graph_json" false || return 1
	local build_failed=0

	while IFS= read -r repo_entry; do
		[[ -n "$repo_entry" ]] || continue
		if ! _dep_graph_checkpoint_budget_allows; then
			echo "[pulse-wrapper] dep-graph-cache: deadline reached; checkpoint retained for resume" >>"$LOGFILE"
			return 124
		fi
		local slug
		slug=$(printf '%s' "$repo_entry" | jq -r '.slug // empty' 2>/dev/null)
		[[ -n "$slug" ]] || continue

		# Proven-dormant repo with a valid cached snapshot: carry it forward.
		local carried_graph=""
		if carried_graph=$(_dep_graph_checkpoint_carry_forward "$graph_json" "$slug" "$(date +%s)") && [[ -n "$carried_graph" ]]; then
			graph_json="$carried_graph"
			_dep_graph_checkpoint_write "$cache_file" "$graph_json" false || return 1
			continue
		fi

		# Delegate the per-repo fetch + parse to _dep_graph_build_repo_data
		# (t2031 refactor — keeps build_dependency_graph_cache under the
		# 100-line complexity gate).
		local repo_data
		if ! repo_data=$(_dep_graph_build_repo_data "$slug") || [[ -z "$repo_data" ]]; then
			# Seeded data retains its original age; only successful reads advance it.
			build_failed=1
			continue
		fi
		repo_data=$(printf '%s' "$repo_data" | jq -c --argjson now "$(date +%s)" '.built_at = $now') || return 1

		# Merge repo data into graph
		graph_json=$(printf '%s' "$graph_json" |
			jq --arg slug "$slug" --argjson rd "$repo_data" \
				'.repos[$slug] = $rd | .rebuild_pending -= [$slug]' 2>/dev/null) || return 1
		_dep_graph_checkpoint_write "$cache_file" "$graph_json" false || return 1
	done <<<"$repos_json"

	[[ "$build_failed" -eq 0 ]] || return 1
	_dep_graph_checkpoint_write "$cache_file" "$graph_json" true || return 1

	local build_end="" build_dur=""
	build_end=$(date +%s)
	build_dur=$((build_end - build_start))
	echo "[pulse-wrapper] dep-graph-cache: built in ${build_dur}s → ${cache_file}" >>"$LOGFILE"
	return 0
}

#######################################
# Non-dep-block comment markers (t2031)
#
# Patterns that indicate `status:blocked` was applied for a reason other
# than the blocked-by chain. When any of these markers appears in recent
# comments, the refresh routine must NOT auto-unblock — removing the
# label would discard worker/watchdog/human evidence and waste cycles on
# a guaranteed re-BLOCKED dispatch.
#
# Sources:
#   - `**BLOCKED**.*cannot proceed` — worker exit BLOCKED with evidence
#   - `Worker Watchdog Kill`        — watchdog thrash kill (zero-commit loops)
#   - `Terminal blocker detected`   — pulse-dispatch-core._apply_terminal_blocker
#   - `ACTION REQUIRED`             — supervisor-posted human-action escalation
#   - `HUMAN_UNBLOCK_REQUIRED`      — explicit machine-readable hold marker
#   - `CLAIM_RELEASED reason=blocked` — terminal worker blocker lifecycle event
#######################################
_PULSE_DEP_GRAPH_NON_DEP_BLOCK_MARKERS='\*\*BLOCKED\*\*.*cannot proceed|Worker Watchdog Kill|Terminal blocker detected|ACTION REQUIRED|HUMAN_UNBLOCK_REQUIRED|CLAIM_RELEASED reason=blocked([[:space:]]|$)|aidevops:brief-hold'

#######################################
# Decide whether to defer auto-unblock for an issue (t2031)
#
# Conservative gate for `refresh_blocked_status_from_graph`. An issue with
# a resolved blocked-by chain should still NOT be auto-unblocked when the
# `status:blocked` label was applied for another reason (worker BLOCKED
# exit, watchdog thrash kill, terminal blocker, manual human hold). Those
# origins leave evidence that auto-unblock would silently discard,
# producing repeat BLOCKED dispatches.
#
# Two signals:
#   (a) Defer/hold marker in the issue body (cached, zero API cost).
#   (b) Non-dep BLOCKED markers in trusted comments among the 10 most recent (one API
#       call per unblock candidate — candidates are rare, cost is fine).
#
# Arguments:
#   $1 - repo slug (owner/repo)
#   $2 - issue number
#   $3 - cached defer flag ("true" or "false" from build time)
#
# Output (stdout):
#   A short machine-readable reason token when the refresh should defer
#   ("brief-hold", "body-defer", "comment-marker", "not-before",
#   "comments-unavailable" or "issue-unavailable").
#   Empty string when safe to unblock.
#
# Exit codes:
#   0 - defer (do NOT auto-unblock); reason printed to stdout
#   1 - safe to unblock (no signal)
#######################################
_should_defer_auto_unblock() {
	local repo_slug="$1"
	local issue_num="$2"
	local has_defer_flag="$3"
	if declare -F issue_brief_hold_blocks_auto_release >/dev/null 2>&1 &&
		issue_brief_hold_blocks_auto_release "$issue_num" "$repo_slug"; then
		printf 'brief-hold\n'
		return 0
	fi

	# (a) Body defer marker — cached at build time, free to consult.
	if [[ "$has_defer_flag" == "true" ]]; then
		printf 'body-defer\n'
		return 0
	fi

	# (b) Non-dep BLOCKED markers in recent trusted comments. Use the paginated REST
	# issue-comments endpoint because only comment bodies are needed; native
	# `gh issue view --json comments` is GraphQL-only and cannot expose
	# response-owned cost. Unblock candidates are rare (typical cycle: 0-5
	# across all repos), so the cost is well-bounded. Fail closed on fetch or
	# shape failures (GH#37200): an unreadable history cannot prove that no
	# terminal-blocker circuit holds the issue, so defer and retry next cycle.
	local recent_bodies="" comments_json=""
	comments_json=$(set -o pipefail; gh api \
		"repos/${repo_slug}/issues/${issue_num}/comments?per_page=100" --paginate --slurp 2>/dev/null |
		jq -ce 'if type != "array" then error("invalid comments") elif ((.[0]? | type) == "array") then add else . end') || {
		printf 'comments-unavailable\n'
		return 0
	}
	# GH#39856: an unexpired or malformed aidevops:not-before time gate is a
	# strong hold. The body is author-editable, so it may hold but not release;
	# the dependency reconciler owns the one-shot release after `at`.
	local issue_body=""
	issue_body=$(gh api "repos/${repo_slug}/issues/${issue_num}" --jq 'objects | .body // ""' 2>/dev/null) || {
		printf 'issue-unavailable\n'
		return 0
	}
	if issue_not_before_blocks "$comments_json" "$issue_body" false; then
		printf 'not-before\n'
		return 0
	fi
	if terminal_blocker_has_current_hold "$comments_json"; then
		printf 'comment-marker\n'
		return 0
	fi
	recent_bodies=$(jq -r "${_TBC_HOLD_EVIDENCE_JQ}"'
			def trusted_association:
				. == "OWNER" or . == "MEMBER" or . == "COLLABORATOR";
			.[-10:]
			| map(select(hold_shaped | not))
			| map(select((.author_association // "") | trusted_association) | (.body // "") | gsub("aidevops:brief-hold"; "expired-brief-hold"))
			| join("\n---\n")
		' <<<"$comments_json") || recent_bodies=""

	if [[ -n "$recent_bodies" ]]; then
		if printf '%s' "$recent_bodies" | grep -E "$_PULSE_DEP_GRAPH_NON_DEP_BLOCK_MARKERS" >/dev/null; then
			printf 'comment-marker\n'
			return 0
		fi
	fi

	return 1
}

#######################################
# Check whether all blocked-by entries of a single cache entry are
# resolved (t2031 refactor helper).
#
# Arguments:
#   $1 - entry_json (blocked_by cache entry for one issue)
#   $2 - task_to_issue_json (repo-level task→issue mapping)
#   $3 - closed_issues_json (repo-level positively closed issue numbers)
#   $4 - known_issues_json (repo-level fetched issue numbers)
#
# Exit codes:
#   0 - all blockers resolved
#   1 - at least one blocker still open
#######################################
_refresh_all_blockers_resolved() {
	local entry_json="$1"
	local task_to_issue_json="$2"
	local closed_issues_json="$3"
	local known_issues_json="$4"

	# Task ID blockers
	local blocker_tids="" tid="" blocker_issue_num="" is_open=""
	blocker_tids=$(printf '%s' "$entry_json" | jq -r '.task_ids[]' 2>/dev/null) || blocker_tids=""
	while IFS= read -r tid; do
		[[ -n "$tid" ]] || continue
		task_identity_validate "$tid" || return 1
		blocker_issue_num=$(printf '%s' "$task_to_issue_json" | jq -r --arg t "$tid" '.[$t] // empty' 2>/dev/null)
		# A missing task mapping is not proof that a blocker resolved. It may be
		# newly created, outside the bounded fetch, or malformed; fail closed.
		[[ -n "$blocker_issue_num" ]] || return 1
		is_open=$(printf '%s' "$closed_issues_json" | jq --argjson n "$blocker_issue_num" 'index($n) == null' 2>/dev/null) || is_open="true"
		[[ "$is_open" == "true" ]] && return 1
	done <<<"$blocker_tids"

	# Issue number blockers
	local blocker_nums="" bnum=""
	blocker_nums=$(printf '%s' "$entry_json" | jq -r '.issue_nums[]?' 2>/dev/null || true)
	while IFS= read -r bnum; do
		# A per-repo cache cannot prove a qualified reference closed.
		[[ "$bnum" == *'#'* ]] && return 1
		[[ "$bnum" =~ ^[0-9]+$ ]] || continue
		is_open=$(printf '%s' "$known_issues_json" | jq --argjson n "$bnum" 'index($n) == null' 2>/dev/null) || is_open="true"
		[[ "$is_open" == "true" ]] && return 1
		is_open=$(printf '%s' "$closed_issues_json" | jq --argjson n "$bnum" 'index($n) == null' 2>/dev/null) || is_open="true"
		[[ "$is_open" == "true" ]] && return 1
	done <<<"$blocker_nums"

	return 0
}

#######################################
# Resolve dependency readiness with native relationships taking precedence.
# Text/TODO cache edges are repair input only when no native relationship is
# present. An unavailable native lookup falls back to those explicit edges and
# remains blocked unless every edge is positively known closed.
#
# Args: $1=slug $2=issue_num $3=entry_json $4=task_map $5=closed $6=known
# Returns: 0 only when dependencies are positively resolved; 1 otherwise.
#######################################
_refresh_dependency_is_resolved() {
	local slug="$1"
	local issue_num="$2"
	local entry_json="$3"
	local task_to_issue_json="$4"
	local closed_issues_json="$5"
	local known_issues_json="$6"
	local native_rc=0

	_blocked_by_check_native_relationships "$slug" "$issue_num" || native_rc=$?
	case "$native_rc" in
		0) return 1 ;;
		2) return 0 ;;
	esac
	# A complete, positively clear native set is authoritative. Text and TODO
	# markers remain repair input only when no native relationship exists or the
	# lookup is unavailable.

	local open_issues_json="" cache_state=""
	open_issues_json=$(jq -cn --argjson known "$known_issues_json" --argjson closed "$closed_issues_json" \
		'$known - $closed' 2>/dev/null) || open_issues_json='[]'
	cache_state=$(jq -cn --argjson open "$open_issues_json" --argjson tasks "$task_to_issue_json" \
		'{use_cache:true,open_issues:$open,task_to_issue:$tasks}' 2>/dev/null) || \
		cache_state="$DEP_CACHE_EMPTY_JSON"

	local blocker_tids="" tid="" blocker_nums="" blocker_num=""
	blocker_tids=$(printf '%s' "$entry_json" | jq -r '.task_ids[]?' 2>/dev/null || true)
	while IFS= read -r tid; do
		[[ -n "$tid" ]] || continue
		_blocked_by_check_task_id "$tid" "$slug" "$issue_num" "$cache_state" || continue
		return 1
	done <<<"$blocker_tids"

	blocker_nums=$(printf '%s' "$entry_json" | jq -r '.issue_nums[]?' 2>/dev/null || true)
	while IFS= read -r blocker_num; do
		[[ -n "$blocker_num" ]] || continue
		_blocked_by_check_issue_num "$blocker_num" "$slug" "$issue_num" "$cache_state" || continue
		return 1
	done <<<"$blocker_nums"
	return 0
}

_dep_labels_has() {
	local labels_csv="$1"
	local expected_label="$2"
	[[ ",${labels_csv}," == *",${expected_label},"* ]]
	return $?
}

_dep_labels_has_active_status() {
	local labels_csv="$1"
	_dep_labels_has "$labels_csv" "status:queued" ||
		_dep_labels_has "$labels_csv" "status:claimed" ||
		_dep_labels_has "$labels_csv" "status:in-progress" ||
		_dep_labels_has "$labels_csv" "status:in-review" ||
		_dep_labels_has "$labels_csv" "status:done"
	return $?
}

# Resolve a numeric dependency target only after GitHub proves both the
# repository node and issue node identities for the supplied slug/number pair.
_dep_validate_issue_target() {
	local slug="$1"
	local issue_num="$2"
	local repository_id="" resolved_num="" issue_id=""
	[[ "$slug" =~ ^[^/[:space:]]+/[^/[:space:]]+$ && "$issue_num" =~ ^[1-9][0-9]*$ ]] || return 1
	if [[ "$_DEP_CACHED_REPO_SLUG" == "$slug" && -n "$_DEP_CACHED_REPO_ID" ]]; then
		repository_id="$_DEP_CACHED_REPO_ID"
	else
		repository_id=$(AIDEVOPS_GH_QUOTA_COST=1 \
			AIDEVOPS_GH_ROUTE_DECISION="pulse-dep-repository-identity-rest" \
			gh api "repos/${slug}" --jq '.node_id // ""' || true)
		if [[ -n "$repository_id" ]]; then
			_DEP_CACHED_REPO_SLUG="$slug"
			_DEP_CACHED_REPO_ID="$repository_id"
		fi
	fi
	[[ -n "$repository_id" ]] || return 1
	IFS=$'\t' read -r resolved_num issue_id < <(
		AIDEVOPS_GH_QUOTA_COST=1 \
			AIDEVOPS_GH_ROUTE_DECISION="pulse-dep-issue-identity-rest" \
			gh api "repos/${slug}/issues/${issue_num}" \
				--jq '[.number // "", .node_id // ""] | @tsv' 2>/dev/null || true
	)
	[[ "$resolved_num" == "$issue_num" && -n "$issue_id" ]]
	return $?
}

#######################################
# Atomically move an issue advertised as available to blocked when dependency
# evidence is unresolved. Re-read labels immediately before the write so a
# concurrent runner cannot have advanced it to queued/claimed in the meantime.
#
# Args: $1=slug $2=issue_num
# Returns: 0 when status changed, 1 when no safe change was needed.
#######################################
_refresh_ensure_unresolved_is_blocked() {
	local slug="$1"
	local issue_num="$2"
	local current_labels=""
	_dep_validate_issue_target "$slug" "$issue_num" || return 1

	# GH#37684: callers can carry an old cache/supersession verdict. Recheck
	# at the write boundary; a removed edge or a now-closed native blocker
	# must not turn an available issue back into a persistent dependency hold.
	local native_rc=0 block_reason="dependency_native_unresolved" issue_body=""
	_blocked_by_check_native_relationships "$slug" "$issue_num" || native_rc=$?
	case "$native_rc" in
	2 | 3)
		printf '[pulse-wrapper] DEPENDENCY_BLOCK_DEFERRED issue=#%s repo=%s native_rc=%s reason=clear_or_unavailable\n' \
			"$issue_num" "$slug" "$native_rc" >>"$LOGFILE"
		return 1
		;;
	1)
		# No native edges: only a current structured declaration can justify
		# a body fallback. Secret declarations and free prose are not edges.
		issue_body=$(gh issue view "$issue_num" --repo "$slug" --json body --jq '.body // ""' 2>/dev/null) || return 1
		[[ -n "$(_blocked_by_structured_lines "$issue_body")" ]] || return 1
		_dep_structured_has_open_blocker "$issue_body" "$slug" "$issue_num" || return 1
		block_reason="dependency_structured_unresolved"
		;;
	esac

	current_labels=$(gh issue view "$issue_num" --repo "$slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || return 1
	_dep_labels_has "$current_labels" "$DEP_AVAILABLE_STATUS" || return 1
	if _dep_labels_has_active_status "$current_labels"; then
		return 1
	fi
	# GH#38360: the dependency hold names what unblocks it.
	if declare -F ensure_blocked_companion_label >/dev/null 2>&1; then
		ensure_blocked_companion_label "$slug" "$DEP_NEEDS_DEPENDENCY" || true
	fi
	if ! gh issue edit "$issue_num" --repo "$slug" \
		--remove-label "$DEP_AVAILABLE_STATUS" --add-label "status:blocked" \
		--add-label "$DEP_NEEDS_DEPENDENCY" >/dev/null 2>&1; then
		return 1
	fi
	DEP_GRAPH_REFRESH_CHANGED_COUNT=$((${DEP_GRAPH_REFRESH_CHANGED_COUNT:-0} + 1))
	# Preserve a lifecycle transition that raced the first label read. The direct
	# edit above intentionally leaves active labels intact so this repair can
	# remove only the dependency block instead of clobbering queued/in-progress.
	current_labels=$(gh issue view "$issue_num" --repo "$slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || current_labels=""
	if _dep_labels_has "$current_labels" "status:blocked" &&
		_dep_labels_has_active_status "$current_labels"; then
		if gh issue edit "$issue_num" --repo "$slug" --remove-label "status:blocked" \
			--remove-label "$DEP_NEEDS_DEPENDENCY" >/dev/null 2>&1; then
			DEP_GRAPH_REFRESH_CHANGED_COUNT=$((${DEP_GRAPH_REFRESH_CHANGED_COUNT:-0} + 1))
		fi
		return 1
	fi
	printf '[pulse-wrapper] dep-graph-cache: normalized #%s in %s available -> blocked DISPATCH_BLOCK_APPLIED reason=%s source=dependency_normalization native_rc=%s\n' \
		"$issue_num" "$slug" "$block_reason" "$native_rc" >>"$LOGFILE"
	return 0
}

#######################################
# Remove stale direct issue-number blocked-by labels after all blockers resolve.
#
# Arguments:
#   $1 - slug
#   $2 - issue_num
#   $3 - entry_json (blocked_by cache entry)
#   $4 - current_labels (comma-separated label names)
#
# Exit codes:
#   0 - at least one stale label was removed
#   1 - no labels removed
#######################################
_refresh_cleanup_resolved_blocker_labels() {
	local slug="$1"
	local issue_num="$2"
	local entry_json="$3"
	local current_labels="$4"
	_dep_validate_issue_target "$slug" "$issue_num" || return 1

	local removed_count=0
	local blocker_nums="" blocker_num="" stale_label=""
	blocker_nums=$(printf '%s' "$entry_json" | jq -r '.issue_nums[]?' 2>/dev/null || true)
	while IFS= read -r blocker_num; do
		[[ "$blocker_num" =~ ^[0-9]+$ ]] || continue
		# Both sanctioned label spellings resolve to the same blocker (GH#34264).
		for stale_label in "blocked-by:#${blocker_num}" "blocked-by:GH#${blocker_num}"; do
			[[ ",${current_labels}," == *",${stale_label},"* ]] || continue
			if gh issue edit "$issue_num" --repo "$slug" --remove-label "$stale_label" >/dev/null 2>&1; then
				removed_count=$((removed_count + 1))
				DEP_GRAPH_REFRESH_CHANGED_COUNT=$((${DEP_GRAPH_REFRESH_CHANGED_COUNT:-0} + 1))
				echo "[pulse-wrapper] dep-graph-cache: removed stale ${stale_label} from #${issue_num} in ${slug} — blocker resolved (GH#25922)" >>"$LOGFILE"
			fi
		done
	done <<<"$blocker_nums"

	[[ "$removed_count" -gt 0 ]] && return 0
	return 1
}

#######################################
# Attempt to auto-unblock a single issue (t2031 refactor helper).
#
# Consults the non-dep defer gate and only unblocks when both body and
# comments are clean. Extracted from refresh_blocked_status_from_graph
# so that function stays under the 100-line complexity gate.
#
# Arguments:
#   $1 - slug
#   $2 - issue_num
#   $3 - entry_json (blocked_by cache entry)
#   $4 - defer_flags_json (repo-level defer flags)
#
# Exit codes:
#   0 - issue unblocked (caller should increment counter)
#   1 - skipped (label absent, API error, or non-dep block detected)
#######################################
_refresh_try_unblock_issue() {
	local slug="$1"
	local issue_num="$2"
	local entry_json="$3"
	local defer_flags_json="$4"
	_dep_validate_issue_target "$slug" "$issue_num" || return 1

	local current_labels
	current_labels=$(gh issue view "$issue_num" --repo "$slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || current_labels=""
	local has_blocked_status="${DEP_FALSE}"
	[[ ",${current_labels}," == *",status:blocked,"* ]] && has_blocked_status="true"

	# Cached defer flag — either inside the blocked_by entry or in the
	# repo-level defer_flags map. Either "true" triggers defer.
	local entry_defer="" top_defer="" has_defer_flag=""
	entry_defer=$(printf '%s' "$entry_json" | jq -r '.has_defer_marker // false' 2>/dev/null) || entry_defer="${DEP_FALSE}"
	top_defer=$(printf '%s' "$defer_flags_json" | jq -r --arg n "$issue_num" '.[$n] // false' 2>/dev/null) || top_defer="${DEP_FALSE}"
	has_defer_flag="${DEP_FALSE}"
	[[ "$entry_defer" == "true" || "$top_defer" == "true" ]] && has_defer_flag="true"

	local skip_reason=""
	if skip_reason=$(_should_defer_auto_unblock "$slug" "$issue_num" "$has_defer_flag"); then
		echo "[pulse-wrapper] dep-graph-cache: NOT unblocking #${issue_num} in ${slug} — non-dep block detected (${skip_reason}) (t2031)" >>"$LOGFILE"
		return 1
	fi

	local changed="${DEP_FALSE}"
	if _refresh_cleanup_resolved_blocker_labels "$slug" "$issue_num" "$entry_json" "$current_labels"; then
		changed="true"
	fi

	[[ "$has_blocked_status" == "true" ]] || {
		[[ "$changed" == "true" ]] && return 0
		return 1
	}

	# Re-read before mutation because comment/label cleanup above performs API
	# work during which a dispatcher may have advanced the lifecycle.
	current_labels=$(gh issue view "$issue_num" --repo "$slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || return 1
	_dep_labels_has "$current_labels" "status:blocked" || return 1
	_dep_labels_has_active_status "$current_labels" && return 1
	# Preserve any lifecycle transition that races this edit: mutate only the
	# dependency statuses, then remove available if an active status appeared.
	# GH#38360: the dependency companion leaves with status:blocked.
	local -a unblock_args=(--remove-label "status:blocked" --add-label "$DEP_AVAILABLE_STATUS")
	_dep_labels_has "$current_labels" "$DEP_NEEDS_DEPENDENCY" && unblock_args+=(--remove-label "$DEP_NEEDS_DEPENDENCY")
	gh issue edit "$issue_num" --repo "$slug" "${unblock_args[@]}" >/dev/null 2>&1 || return 1
	DEP_GRAPH_REFRESH_CHANGED_COUNT=$((${DEP_GRAPH_REFRESH_CHANGED_COUNT:-0} + 1))
	current_labels=$(gh issue view "$issue_num" --repo "$slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || current_labels=""
	if _dep_labels_has "$current_labels" "$DEP_AVAILABLE_STATUS" &&
		_dep_labels_has_active_status "$current_labels"; then
		if gh issue edit "$issue_num" --repo "$slug" --remove-label "$DEP_AVAILABLE_STATUS" >/dev/null 2>&1; then
			DEP_GRAPH_REFRESH_CHANGED_COUNT=$((${DEP_GRAPH_REFRESH_CHANGED_COUNT:-0} + 1))
		fi
		return 1
	fi
	echo "[pulse-wrapper] dep-graph-cache: unblocked #${issue_num} in ${slug} — all blockers resolved, no non-dep markers (t1935/t2031)" >>"$LOGFILE"
	return 0
}

# GH#34055: use the stale-sweep numeric cursor/atomic replacement pattern, but
# not its helpers: sourcing dependency-event-reconciler would pull in unrelated
# reconciliation policy, and sharing its cursor would skip independent work.
_refresh_graph_cursor_file() {
	local slug="$1"
	local dir="${DEP_GRAPH_REFRESH_CURSOR_DIR:-${HOME:-}/.aidevops/cache/dep-graph-refresh}"
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	case "$slug" in
	./* | ../* | */. | */..) return 1 ;;
	esac
	[[ -n "${DEP_GRAPH_REFRESH_CURSOR_DIR:-}${HOME:-}" ]] || return 1
	printf '%s/%s.cursor\n' "$dir" "$slug"
	return 0
}

_refresh_graph_cursor_read() {
	local file="$1"
	local value=""
	if [[ -f "$file" ]]; then
		IFS= read -r value <"$file" 2>/dev/null || true
	fi
	# Canonical decimal, bounded to jq's exact integer range. Corruption restarts
	# traversal; it cannot manufacture dependency resolution or skip via a hold.
	[[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || value=0
	printf '%s\n' "$value"
	return 0
}

_refresh_graph_cursor_write() {
	local file="$1"
	local value="$2"
	local tmp_file=""
	[[ "$value" =~ ^(0|[1-9][0-9]{0,14})$ ]] || return 1
	mkdir -p "${file%/*}" 2>/dev/null || return 1
	tmp_file=$(mktemp "${file}.tmp.XXXXXX" 2>/dev/null) || return 1
	if ! printf '%s\n' "$value" >"$tmp_file" || ! mv -f "$tmp_file" "$file"; then
		rm -f "$tmp_file"
		return 1
	fi
	return 0
}

# The elapsed budget is cooperative: finish the current candidate's safety
# checks, but launch no further candidate after the repository's fair share.
# Persist after EVERY visit (including holds/unresolved/API failures), so a
# stage kill only repeats the in-flight candidate. Failures retry next traversal.
_refresh_graph_repo() {
	local slug="$1"
	local repo_data="$2"
	local max_candidates="$3"
	local budget_secs="$4"
	local cursor_file="" cursor=0 candidates="" total=0 pending=0 visited=0
	local complete=true cursor_failed=false started="$SECONDS"
	local closed_issues_json="" known_issues_json="" task_to_issue_json="" blocked_by_json="" defer_flags_json=""
	local issue_num="" entry_json="" unblocked_count=0 blocked_count=0
	cursor_file=$(_refresh_graph_cursor_file "$slug") || return 1
	cursor=$(_refresh_graph_cursor_read "$cursor_file")
	closed_issues_json=$(printf '%s' "$repo_data" | jq -c '.closed_issues // []') || return 1
	known_issues_json=$(printf '%s' "$repo_data" | jq -c '.known_issues // []') || return 1
	task_to_issue_json=$(printf '%s' "$repo_data" | jq -c '.task_to_issue // {}') || return 1
	blocked_by_json=$(printf '%s' "$repo_data" | jq -ce '.blocked_by // {} | objects') || return 1
	defer_flags_json=$(printf '%s' "$repo_data" | jq -c '.defer_flags // {}') || return 1
	# Sort numerically, not lexically; reject noncanonical/path-like issue keys.
	candidates=$(printf '%s' "$blocked_by_json" | jq -c --argjson cursor "$cursor" '
		keys | map(select(test("^[1-9][0-9]{0,14}$"))) | sort_by(tonumber)
		| {total:length, pending:map(select(tonumber > $cursor))}') || return 1
	total=$(printf '%s' "$candidates" | jq '.total') || return 1
	pending=$(printf '%s' "$candidates" | jq '.pending | length') || return 1
	candidates=$(printf '%s' "$candidates" | jq -r --argjson limit "$max_candidates" '.pending[:$limit][]') || return 1
	[[ "$pending" -le "$max_candidates" ]] || complete=false
	while IFS= read -r issue_num; do
		[[ -n "$issue_num" ]] || continue
		if [[ "$visited" -gt 0 && $((SECONDS - started)) -ge "$budget_secs" ]]; then
			complete=false
			break
		fi
		entry_json=$(printf '%s' "$blocked_by_json" | jq -c --arg n "$issue_num" '.[$n]') || return 1
		if _refresh_dependency_is_resolved "$slug" "$issue_num" "$entry_json" "$task_to_issue_json" "$closed_issues_json" "$known_issues_json"; then
			if _refresh_try_unblock_issue "$slug" "$issue_num" "$entry_json" "$defer_flags_json"; then
				unblocked_count=$((unblocked_count + 1))
			fi
		elif _refresh_ensure_unresolved_is_blocked "$slug" "$issue_num"; then
			blocked_count=$((blocked_count + 1))
		fi
		visited=$((visited + 1))
		if ! _refresh_graph_cursor_write "$cursor_file" "$issue_num"; then
			cursor_failed=true
			complete=false
			break
		fi
	done <<<"$candidates"
	if [[ "$complete" == true ]]; then
		_refresh_graph_cursor_write "$cursor_file" 0 || cursor_failed=true
	fi
	printf '[pulse-wrapper] dep-graph-cache: refresh repo=%s candidates=%s resumed_after=%s pending=%s visited=%s blocked=%s unblocked=%s batch_limit=%s budget_secs=%s complete=%s cursor_write_failed=%s\n' \
		"$slug" "$total" "$cursor" "$pending" "$visited" "$blocked_count" "$unblocked_count" "$max_candidates" "$budget_secs" "$complete" "$cursor_failed" >>"$LOGFILE"
	[[ "$cursor_failed" == false ]] || return 1
	return 0
}

#######################################
# Refresh blocked status from dependency graph (t1935, hardened t2031)
#
# Reads the cached dependency graph and relabels issues from
# status:blocked → status:available when all their blockers are closed.
# Runs once per cycle with zero API calls for the resolution check
# (the graph already contains open issue numbers).
#
# t2031 hardening: before removing the label, consults
# _should_defer_auto_unblock() via _refresh_try_unblock_issue() to skip
# issues whose block origin is clearly non-dep (body defer gate, worker
# BLOCKED exit, watchdog kill, terminal blocker, human hold). The old
# behaviour — blindly unblocking on dep resolution — wasted worker
# budget on guaranteed-re-BLOCKED dispatches (webapp#2273).
#
# Returns: 0 always (non-fatal)
#######################################
refresh_blocked_status_from_graph() {
	local cache_file="${DEP_GRAPH_CACHE_FILE:-}"
	# GH#38275: count successful writes at mutation sites, independently of later
	# reads/repairs or helper return status (census refetch gate).
	DEP_GRAPH_REFRESH_CHANGED_COUNT=0

	if [[ ! -f "$cache_file" ]]; then
		echo "[pulse-wrapper] dep-graph-cache: no cache file, skipping blocked-status refresh" >>"$LOGFILE"
		return 0
	fi

	local graph_json
	graph_json=$(cat "$cache_file" 2>/dev/null) || return 0
	[[ -n "$graph_json" ]] || return 0

	# Bound each repo independently so the first large repo cannot consume every
	# cycle. These limits do not alter stage timeouts or interrupt safety checks.
	local max_candidates="${DEP_GRAPH_REFRESH_MAX_CANDIDATES:-10}"
	local budget_secs="${DEP_GRAPH_REFRESH_BUDGET_SECS:-30}"
	[[ "$max_candidates" =~ ^[1-9][0-9]{0,5}$ ]] || max_candidates=10
	[[ "$budget_secs" =~ ^[1-9][0-9]{0,5}$ ]] || budget_secs=30
	local cache_mtime=""
	cache_mtime=$(date -r "$cache_file" +%s 2>/dev/null || echo 0)
	local slugs="" slug="" entry_count="" repo_data="" active_left=0 share_secs=1 started="$SECONDS"
	# t18663: only repos with dependency entries can spend time, so the budget
	# is shared among them alone (a fixed split across every configured repo
	# rounded each share down to 1s). Smallest backlogs run first and unused
	# time rolls forward, so the largest backlog receives what remains.
	# Exclude expired preserved data before allocating any refresh budget.
	slugs=$(printf '%s' "$graph_json" | jq -r --argjson mtime "$cache_mtime" \
		--argjson max_age "$((${DEP_GRAPH_CACHE_TTL_SECS:-300} * 2))" 'now as $now | .repos | to_entries
		| map(select(if .value.built_at == null then $now - $mtime < $max_age
			else (.value.built_at | type) == "number" and $now - .value.built_at < $max_age end))
		| map([((.value.blocked_by // {}) | if type == "object" then length else 0 end), .key])
		| sort | .[] | "\(.[0])\t\(.[1])"' 2>/dev/null) || slugs=""
	[[ -n "$slugs" ]] || return 0
	active_left=$(printf '%s\n' "$slugs" | awk -F '\t' '$1 > 0 { n++ } END { print n + 0 }')
	[[ "$active_left" =~ ^[0-9]+$ ]] || active_left=0

	while IFS=$'\t' read -r entry_count slug; do
		[[ -n "$slug" ]] || continue
		repo_data=$(printf '%s' "$graph_json" | jq -c --arg s "$slug" '.repos[$s]' 2>/dev/null) || continue
		share_secs=1
		if [[ "$entry_count" =~ ^[1-9][0-9]*$ && "$active_left" -gt 0 ]]; then
			share_secs=$(((budget_secs - (SECONDS - started)) / active_left))
			[[ "$share_secs" -gt 0 ]] || share_secs=1
			active_left=$((active_left - 1))
		fi
		if ! _refresh_graph_repo "$slug" "$repo_data" "$max_candidates" "$share_secs"; then
			printf '[pulse-wrapper] dep-graph-cache: refresh failed repo=%s — invalid data or cursor persistence failure\n' "$slug" >>"$LOGFILE"
		fi
	done <<<"$slugs"
	return 0
}

#######################################
# Rebuild and normalize dependency readiness for one repository on demand.
#
# Candidate sweeps normally consume the cycle cache built by pulse-wrapper.
# When every remaining roadmap child is status:blocked, however, the shared
# candidate selector has no issue on which to run its dispatch-time dependency
# guard. Daily/worker sweeps can also call that selector without running the
# full pulse preflight. This repository-scoped fallback provides a fresh view
# when a candidate snapshot contains dependency-blocked work, so the next
# dependency-ready child can become available without rebuilding every
# configured repository.
#
# Args: $1=repo slug
# Returns: 0 when normalization ran, 1 when fresh repository data was unavailable.
#######################################
normalize_repo_dependency_readiness() {
	local slug="$1"
	local repo_data=""
	[[ -n "$slug" ]] || return 1

	repo_data=$(_dep_graph_build_repo_data "$slug") || return 1
	local graph_json=""
	graph_json=$(jq -cn --arg slug "$slug" --argjson data "$repo_data" \
		'{repos:{($slug):$data}}' 2>/dev/null) || return 1

	local previous_cache_file="${DEP_GRAPH_CACHE_FILE:-}"
	local scoped_cache_file=""
	scoped_cache_file=$(mktemp 2>/dev/null || true)
	[[ -n "$scoped_cache_file" ]] || return 1
	if ! printf '%s\n' "$graph_json" >"$scoped_cache_file"; then
		rm -f "$scoped_cache_file"
		return 1
	fi
	DEP_GRAPH_CACHE_FILE="$scoped_cache_file"
	refresh_blocked_status_from_graph
	DEP_GRAPH_CACHE_FILE="$previous_cache_file"
	rm -f "$scoped_cache_file"
	return 0
}

# Sets DEP_NORMALIZE_LAST_STATUS (GH#38275): fresh = skipped within TTL,
# ran = normalization completed, failed = unavailable. When "ran",
# DEP_GRAPH_REFRESH_CHANGED_COUNT is the number of labels changed.
# The return contract is unchanged.
normalize_repo_dependency_readiness_if_due() {
	local slug="$1"
	DEP_NORMALIZE_LAST_STATUS="failed"
	DEP_GRAPH_REFRESH_CHANGED_COUNT=0
	local ttl_secs="${PULSE_DEP_NORMALIZE_TTL_SECS:-60}"
	local marker_dir="${HOME:+$HOME/.aidevops/cache/dependency-normalization}"
	local marker_file=""
	local marker_age=0
	[[ -n "$slug" ]] || return 1
	[[ -n "$marker_dir" ]] || return 1
	[[ "$ttl_secs" =~ ^[0-9]+$ ]] || ttl_secs=60
	marker_file="${marker_dir}/${slug//\//_}"

	if [[ -f "$marker_file" ]]; then
		marker_age=$(($(date +%s) - $(date -r "$marker_file" +%s 2>/dev/null || echo 0)))
		if [[ "$marker_age" -lt "$ttl_secs" ]]; then
			DEP_NORMALIZE_LAST_STATUS="fresh"
			return 0
		fi
	fi
	mkdir -p "$marker_dir" 2>/dev/null || return 1
	if normalize_repo_dependency_readiness "$slug"; then
		: >"$marker_file"
		DEP_NORMALIZE_LAST_STATUS="ran"
		return 0
	fi
	return 1
}

#######################################
# Extract blocked-by task IDs and issue numbers from an issue body.
#
# (GH#18693 refactor helper — keeps is_blocked_by_unresolved under 100 lines.)
#
# Patterns matched:
#   - "blocked-by:tNNN" or "blocked-by: tNNN" (TODO.md format)
#   - "Blocked by tNNN" or "blocked by tNNN" (prose)
#   - "blocked-by:#NNN" (GitHub issue reference)
#
# Arguments: $1 - issue body text
# Output:    two newline-separated lists on stdout, separated by a NUL:
#            <task_ids>\0<issue_nums>
#######################################
# GH#18830: Single-return helpers for blocked-by extraction.
#
# History: Before GH#18830, these were combined into a single
# `_blocked_by_extract_refs` helper that returned both lists via
# `printf '%s\0%s'` and a `${refs%%$'\0'*}` split. That pattern was
# fatally broken on bash 3.2:
#
#   1. Bash strings cannot hold NUL bytes — command substitution
#      `refs=$(printf '%s\0%s' "$a" "$b")` truncated at the first NUL,
#      silently losing the second value.
#   2. Even worse, `${refs%%$'\0'*}` triggered a bash 3.2 parser bug:
#      "bad substitution: no closing '}'", aborting the shell. The
#      error went to stderr (never LOGFILE) and propagated up through
#      the dispatch command-substitution subshell, killing every
#      dispatch candidate that reached `is_blocked_by_unresolved`.
#
# On macOS default `/bin/bash` (3.2.57), this silently broke the
# dispatch_max for weeks. Contained only by the subshell
# wrapper added in PR #18826 (GH#18804) which isolated the abort
# without identifying its cause.
#
# Fix: two single-return helpers, each printing one value to stdout.
# No NUL, no parser traps, trivially portable across bash versions.
_blocked_by_extract_tids() {
	local body="$1"
	local blocker_lines
	# Match the dep-graph whole-line parser so compact blocker lists such as
	# `blocked-by:t001,t002,t003` are enforced consistently at dispatch time.
	# Capture full subtask ID including decimal suffix (e.g. t325.1 → 325.1).
	blocker_lines=$(_blocked_by_structured_lines "$body")
	# Research-note paths are valid file paths, not dependency references. Because
	# task extraction deliberately ignores their embedded IDs, keep path-only or
	# mixed path values fail-closed instead of silently dropping the declaration.
	if [[ "$blocker_lines" =~ $TASK_IDENTITY_RESEARCH_PATH_ERE ]]; then
		printf '%s\n' '__malformed__'
		return 0
	fi
	if task_identity_has_malformed_candidate "$blocker_lines"; then
		printf '%s\n' '__malformed__'
		return 0
	fi
	task_identity_extract_all "$blocker_lines" || true
	return 0
}

_blocked_by_extract_nums() {
	local body="$1"
	local blocker_lines
	blocker_lines=$(_blocked_by_structured_lines "$body")
	# Retain repository identity; bare references keep the legacy numeric form.
	# The value grammar also accepts a space between owner/repo and #N.
	printf '%s' "$blocker_lines" |
		sed -E 's@([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)[[:space:]]+#@\1#@g' |
		grep -oE '([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)?#[0-9]+' |
		sed 's/^#//' || true
	return 0
}

#######################################
# Check GitHub's native blocked-by relationship field for unresolved blockers.
#
# GitHub's issue relationship graph is the canonical source once blockers have
# been synced by issue-sync-relationships.sh. Body/TODO `blocked-by:*` tokens are
# retained as fallback intent and repair signals, but dispatch must consult the
# native relationship first so UI-created/backfilled dependencies are enforced
# even when the issue body does not repeat them.
#
# Arguments:
#   $1 - repo slug
#   $2 - issue number
# Exit codes:
#   0 - native relationship is open/unknown (caller should block dispatch)
#   1 - no native relationships were found (caller should check text fallback)
#   2 - native relationships exist and are positively clear
#   3 - native relationship lookup unavailable (caller should check text
#       fallback, then fail closed if no fallback marker can prove intent)
#######################################
_blocked_by_check_native_relationships() {
	local repo_slug="$1"
	local issue_number="$2"

	[[ -n "$repo_slug" && -n "$issue_number" ]] || return 1
	[[ "$repo_slug" == */* ]] || return 1
	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1

	local owner="" repo_name=""
	owner="${repo_slug%%/*}"
	repo_name="${repo_slug#*/}"
	[[ -n "$owner" && -n "$repo_name" ]] || return 1

	local response="" reported_cost="" rel_states=""
	# shellcheck disable=SC2016  # GraphQL variables are expanded by GitHub, not shell.
	if ! response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="pulse-blocked-by-exact-cost" \
		gh api graphql \
		-f query='
query($owner:String!,$name:String!,$number:Int!) {
  repository(owner:$owner, name:$name) {
    issue(number:$number) {
      blockedBy(first: 50) {
        nodes { number state stateReason repository { nameWithOwner } }
		pageInfo { hasNextPage }
      }
    }
  }
	rateLimit { cost }
}' \
		-F owner="$owner" -F name="$repo_name" -F number="$issue_number" \
		2>/dev/null); then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} native blockedBy lookup unavailable — checking body fallback (GH#24576)" >>"$LOGFILE"
		return 3
	fi
	reported_cost=$(printf '%s' "$response" | jq -r '.data.rateLimit.cost // empty' 2>/dev/null) || reported_cost=""
	if [[ ! "$reported_cost" =~ ^[1-9][0-9]*$ ]]; then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} native blockedBy cost unavailable — checking body fallback (GH#27777)" >>"$LOGFILE"
		return 3
	fi
	rel_states=$(printf '%s' "$response" | jq -r '
		.data.repository.issue.blockedBy as $b
		| (if $b.pageInfo.hasNextPage then "__TRUNCATED__:UNKNOWN" else empty end),
		  ($b.nodes[]? | "\(.number):\(.state):\(.stateReason // ""):\(.repository.nameWithOwner // "")")
	' 2>/dev/null) || {
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} native blockedBy response invalid — checking body fallback (GH#24576)" >>"$LOGFILE"
		return 3
	}

	local rel_state="" rel_num="" state="" rel_reason="" rel_repo="" saw_relationship="${DEP_FALSE}"
	while IFS= read -r rel_state; do
		[[ -n "$rel_state" ]] || continue
		saw_relationship="true"
		IFS=':' read -r rel_num state rel_reason rel_repo <<<"$rel_state"
		case "$state" in
			[Oo][Pp][Ee][Nn])
				echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked by native relationship #${rel_num} (open) — skipping dispatch (GH#23932)" >>"$LOGFILE"
				return 0
				;;
			[Cc][Ll][Oo][Ss][Ee][Dd])
				# Clear unless its work moved to a still-open successor (GH#34341).
				dep_supersession_blocks "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number}" "${rel_repo:-$repo_slug}" "$rel_num" "$rel_reason" "${repo_slug}#${issue_number}" && return 0
				;;
			*)
				echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} native blockedBy #${rel_num} has unknown state '${state}' — skipping dispatch (GH#23932)" >>"$LOGFILE"
				return 0
				;;
		esac
	done <<<"$rel_states"

	if [[ "$saw_relationship" == "true" ]]; then
		return 2
	fi

	return 1
}

#######################################
# Load cached dep-graph state for a repo (GH#18693 refactor helper).
#
# Reads DEP_GRAPH_CACHE_FILE (if present and within 2× TTL) and extracts
# the per-repo open_issues and task_to_issue maps. Emits a single compact
# JSON object on stdout with the fields the resolver needs:
#   {"use_cache": bool, "open_issues": [...], "task_to_issue": {...}}
#
# Cache errors emit use_cache:false so the caller falls through to live API
# resolution; unresolved live lookups fail closed at the blocker check.
#
# Arguments: $1 - repo slug
# Output:    one JSON object on stdout
#######################################
_blocked_by_load_cache() {
	local repo_slug="$1"
	local cache_file="${DEP_GRAPH_CACHE_FILE:-}"

	[[ -f "$cache_file" ]] || {
		printf '%s' "$DEP_CACHE_EMPTY_JSON"
		return 0
	}

	local cache_age
	cache_age=$(($(date +%s) - $(date -r "$cache_file" +%s 2>/dev/null || echo 0)))
	# Accept cache up to 2× TTL to tolerate slow rebuild cycles
	if [[ "$cache_age" -ge $((DEP_GRAPH_CACHE_TTL_SECS * 2)) ]]; then
		printf '%s' "$DEP_CACHE_EMPTY_JSON"
		return 0
	fi

	local graph_json
	graph_json=$(<"$cache_file") || graph_json=""
	if [[ -z "$graph_json" ]]; then
		printf '%s' "$DEP_CACHE_EMPTY_JSON"
		return 0
	fi

	printf '%s' "$graph_json" | jq -c --arg s "$repo_slug" \
		--argjson now "$(date +%s)" --argjson cache_age "$cache_age" \
		--argjson max_age "$((DEP_GRAPH_CACHE_TTL_SECS * 2))" '
		.repos[$s] as $repo
		| (if $repo.built_at == null then $cache_age
		   elif ($repo.built_at | type) == "number" then $now - $repo.built_at
		   else $max_age end) as $repo_age
		| if $repo == null or $repo_age >= $max_age then
			{"use_cache":false,"open_i\u0073sues":[],"task_to_issue":{}}
		else
			{"use_cache":true,"open_is\u0073ues":(.repos[$s].open_issues // []),"task_to_issue":(.repos[$s].task_to_issue // {}),"pruned_cycle_edges":($repo.pruned_cycle_edges // {})}
		end
	' 2>/dev/null || printf '%s' "$DEP_CACHE_EMPTY_JSON"
	return 0
}

#######################################
# Resolve a single task-ID blocker to blocked/clear/unknown (GH#18693 refactor helper).
#
# Uses the cached dep graph first; falls back to a live `gh issue list`
# search when the task is not found in the cache.
#
# Arguments:
#   $1 - canonical task ID
#   $2 - repo slug
#   $3 - issue_number (for logging)
#   $4 - cache_state JSON (from _blocked_by_load_cache)
#
# Exit codes:
#   0 - blocker is open or unknown (caller should return "blocked")
#   1 - blocker is positively resolved (caller should continue)
#######################################
_blocked_by_check_task_id() {
	local task_id="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local cache_state="$4"
	# Dispatch fails closed by default; label writers request a distinct unknown.
	local unknown_rc="${5:-0}"
	_blocked_by_edge_was_pruned "$task_id" task_ids "$issue_number" "$cache_state" && return 1
	if ! task_identity_validate "$task_id"; then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} malformed blocked-by task ID — skipping dispatch" >>"$LOGFILE"
		return "$unknown_rc"
	fi

	local use_cache
	use_cache=$(printf '%s' "$cache_state" | jq -r '.use_cache' 2>/dev/null || echo "${DEP_FALSE}")

	if [[ "$use_cache" == "true" ]]; then
		local blocker_issue_num
		blocker_issue_num=$(printf '%s' "$cache_state" |
			jq -r --arg t "$task_id" '.task_to_issue[$t] // empty' 2>/dev/null)
		if [[ -n "$blocker_issue_num" ]]; then
			local is_open
			is_open=$(printf '%s' "$cache_state" |
				jq --argjson n "$blocker_issue_num" '.open_issues | index($n) != null' 2>/dev/null) || is_open="${DEP_FALSE}"
			if [[ "$is_open" == "true" ]]; then
				echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked by ${task_id}=#${blocker_issue_num} (cache: open) — skipping dispatch (t1935)" >>"$LOGFILE"
				return 0
			fi
			if _blocked_by_todo_marks_incomplete "$task_id" "$repo_slug" "$issue_number"; then
				return 0
			fi
			return 1
		fi
		# Task not in map → fall through to live API (may be a new issue).
	fi

	# Live API fallback: search all issues with this task ID in the title.
	# Empty/error is not proof of resolution because GitHub search can lag
	# immediately after rapid task creation. Treat that as unknown and block.
	local blocker_state=""
	local live_matches=""
	if ! live_matches=$(gh_issue_list --repo "$repo_slug" --state all \
		--search "${task_id} in:title" --json number,title,state 2>/dev/null); then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked-by-unresolved-reference ${task_id} (live lookup failed) — skipping dispatch" >>"$LOGFILE"
		return "$unknown_rc"
	fi
	blocker_state=$(printf '%s' "$live_matches" | jq -r \
		--arg current_issue "$issue_number" \
		--arg task_id "$task_id" '
		def canonical_title:
			(.title // "" | ascii_downcase) as $title
			| ($task_id | ascii_downcase) as $needle
			| (($title | startswith($needle + ":")) or ($title | startswith($needle + " ")));
		[.[] | select((.number | tostring) != $current_issue)] as $matches
		| (($matches | map(select(canonical_title)) | .[0]) // $matches[0] // {})
		| .state // ""
		' 2>/dev/null) || blocker_state=""
	case "$blocker_state" in
		[Oo][Pp][Ee][Nn])
			echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked by ${task_id} (live: open) — skipping dispatch (t1927)" >>"$LOGFILE"
			return 0
			;;
		[Cc][Ll][Oo][Ss][Ee][Dd])
			if _blocked_by_todo_marks_incomplete "$task_id" "$repo_slug" "$issue_number"; then
				return 0
			fi
			return 1
			;;
	esac
	echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked-by-unresolved-reference ${task_id} (cache miss / live lookup inconclusive) — skipping dispatch" >>"$LOGFILE"
	return "$unknown_rc"
}

#######################################
# Check whether local TODO.md still marks a task blocker incomplete.
#
# GitHub closure proves the blocker resolved. When dispatch supplied
# PULSE_DEP_GRAPH_REPO_PATH and TODO.md still has an unchecked canonical tNNN
# entry, log the stale local ledger but do not re-block dispatch; the pulse
# issue-state sync stage reconciles TODO.md before cache rebuilds.
#
# Args: $1=task_id digits, $2=repo_slug, $3=issue_number
# Returns: 1 always so stale TODO never overrides closed GitHub state.
#######################################
_blocked_by_todo_marks_incomplete() {
	local task_id="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local repo_path="${PULSE_DEP_GRAPH_REPO_PATH:-}"

	[[ -n "$repo_path" ]] || return 1
	[[ -f "${repo_path}/TODO.md" ]] || return 1
	local task_id_ere=""
	task_id_ere=$(task_identity_escape_ere "$task_id") || return 1
	if grep -Eq "^- \[ \] ${task_id_ere}([:[:space:]]|$)" "${repo_path}/TODO.md" 2>/dev/null; then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} stale-todo-after-closed-blocker ${task_id} in ${repo_slug} — GitHub blocker is closed; ignoring stale TODO.md and relying on issue-state sync" >>"$LOGFILE"
		return 1
	fi
	return 1
}

#######################################
# Resolve a single GitHub issue-number blocker through live API.
#
# Arguments:
#   $1 - blocker_num
#   $2 - repo slug
#   $3 - issue_number (for logging)
#
# Exit codes:
#   0 - blocker is open or unknown
#   1 - blocker is positively resolved
#######################################
_blocked_by_check_issue_num_live() {
	local blocker_num="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local unknown_rc="${4:-0}"
	local dependent_repo="$repo_slug" blocker_ref="#${blocker_num}"
	local unknown_signal="blocked-by-unresolved-reference"
	if [[ "$blocker_num" == *'#'* ]]; then
		local qualified_repo="${blocker_num%#*}"
		blocker_num="${blocker_num##*#}"
		if [[ -n "$qualified_repo" ]]; then
			repo_slug="$qualified_repo"
			blocker_ref="${repo_slug}#${blocker_num}"
			[[ "$repo_slug" != "$dependent_repo" ]] && unknown_signal="cross-repo-unverifiable"
		else
			blocker_ref="#${blocker_num}"
		fi
	fi

	local blocker_state="" blocker_reason=""
	if ! blocker_state=$(gh issue view "$blocker_num" --repo "$repo_slug" \
		--json state,stateReason --jq '"\(.state // ""):\(.stateReason // "")"' 2>/dev/null); then
		echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} ${unknown_signal} ${blocker_ref} (live lookup failed) — skipping dispatch" >>"$LOGFILE"
		return "$unknown_rc"
	fi
	IFS=':' read -r blocker_state blocker_reason <<<"$blocker_state"
	case "$blocker_state" in
		[Oo][Pp][Ee][Nn])
			echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked by ${blocker_ref} (live: open) — skipping dispatch (t1927)" >>"$LOGFILE"
			return 0
			;;
		[Cc][Ll][Oo][Ss][Ee][Dd])
			dep_supersession_blocks "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number}" "$repo_slug" "$blocker_num" "$blocker_reason" "${dependent_repo}#${issue_number}" && return 0
			return 1
			;;
	esac
	echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} ${unknown_signal} ${blocker_ref} (live lookup inconclusive) — skipping dispatch" >>"$LOGFILE"
	return "$unknown_rc"
}

#######################################
# Confirm structured fallback evidence for a label write, not dispatch gating.
# Unknown/malformed references must not create persistent dependency holds.
# Bypass cached state and do not repeat the already-completed native lookup.
# Args: $1=body $2=repo slug $3=issue number
# Returns: 0 for a live unresolved blocker; 1 for clear or unknown evidence.
#######################################
_dep_structured_has_open_blocker() {
	local body="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local task_ids="" issue_nums="" ref=""
	task_ids=$(_blocked_by_extract_tids "$body")
	issue_nums=$(_blocked_by_extract_nums "$body")
	while IFS= read -r ref; do
		[[ -n "$ref" ]] || continue
		if _blocked_by_check_task_id "$ref" "$repo_slug" "$issue_number" "$DEP_CACHE_EMPTY_JSON" 2; then
			return 0
		fi
	done <<<"$task_ids"
	while IFS= read -r ref; do
		[[ -n "$ref" ]] || continue
		if _blocked_by_check_issue_num_live "$ref" "$repo_slug" "$issue_number" 2; then
			return 0
		fi
	done <<<"$issue_nums"
	return 1
}

#######################################
# Resolve a single GitHub issue-number blocker (GH#18693 refactor helper).
#
# Arguments:
#   $1 - blocker_num
#   $2 - repo slug
#   $3 - issue_number (for logging)
#   $4 - cache_state JSON (from _blocked_by_load_cache)
#
# Exit codes:
#   0 - blocker is open or unknown
#   1 - blocker is positively resolved
#######################################
_blocked_by_check_issue_num() {
	local blocker_num="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local cache_state="$4"

	_blocked_by_edge_was_pruned "$blocker_num" issue_nums "$issue_number" "$cache_state" && return 1
	# Qualified references must never read the dependant repository's cache.
	if [[ "$blocker_num" == *'#'* ]]; then
		_blocked_by_check_issue_num_live "$blocker_num" "$repo_slug" "$issue_number"
		return $?
	fi

	local use_cache
	use_cache=$(printf '%s' "$cache_state" | jq -r '.use_cache' 2>/dev/null || echo "${DEP_FALSE}")

	if [[ "$use_cache" == "true" ]]; then
		local is_open
		is_open=$(printf '%s' "$cache_state" |
			jq --argjson n "$blocker_num" '.open_issues | index($n) != null' 2>/dev/null) || is_open="${DEP_FALSE}"
		if [[ "$is_open" == "true" ]]; then
			echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} blocked by #${blocker_num} (cache: open) — skipping dispatch (t1935)" >>"$LOGFILE"
			return 0
		fi
		# Cache absence is not positive proof for direct issue-number blockers:
		# the issue may have been created after the cache snapshot. Verify live.
	fi

	_blocked_by_check_issue_num_live "$blocker_num" "$repo_slug" "$issue_number"
	return $?
}

#######################################
# Canonicalize only same-repository references; foreign identities stay intact.
# Args: $1=newline-separated references $2=current repo slug
#######################################
_blocked_by_normalize_nums() {
	local refs="$1" repo_slug="$2"
	printf '%s' "$refs" | jq -Rsr --arg repo "$repo_slug" '
		split("\n") | map(select(length > 0)
		| if contains("#") and ((split("#")[0] | ascii_downcase) == ($repo | ascii_downcase))
		  then split("#")[1] else . end) | unique[]'
	return 0
}

# Honor explicit cycle-break decisions equally for body and label references.
# Missing/stale caches and foreign refs never grant an exemption.
_blocked_by_edge_was_pruned() {
	local ref="$1" kind="$2" issue_number="$3" cache_state="$4"
	[[ "$ref" != *'#'* && "$ref" != '__malformed__' ]] || return 1
	printf '%s' "$cache_state" | jq -e --arg ref "$ref" --arg kind "$kind" --arg issue "$issue_number" '
		.use_cache == true and ((.pruned_cycle_edges[$issue][$kind] // []) | index($ref) != null)
	' >/dev/null 2>&1 || return 1
	return 0
}

# Labels are independent declarations, including when native blockers are closed.
# Args: $1=labels JSON $2=repo slug $3=dependent issue number $4=issue title
_blocked_by_check_labels() {
	local labels="$1" repo_slug="$2" issue_number="$3"
	local issue_title="${4:-}" dependent_task_id="" parent="" resolved=""
	local body="" refs="" ref="" cache_state=""
	body=$(printf '%s' "$labels" | jq -r '.[]? | (if type == "string" then . else .name // "" end)
		| select(startswith("blocked-by:"))') || return 0
	[[ -n "$body" ]] || return 1
	cache_state=$(_blocked_by_load_cache "$repo_slug")
	dependent_task_id=$(task_identity_parse_title_prefix "$issue_title" || true)
	# Match the reducer's generated-child label/title contract exactly.
	parent=$(printf '%s' "$labels" | jq -r --arg title "$issue_title" '
		if any(.[]?; (if type == "string" then . else .name end) == "consolidation-task")
		then (try ($title | capture("^consolidation-task: merge thread on #(?<number>[0-9]+) into single spec$").number) catch "") // ""
		else "" end') || return 0
	refs=$(_blocked_by_extract_tids "$body")
	while IFS= read -r ref; do
		[[ -n "$ref" && "$ref" != "$dependent_task_id" ]] || continue
		if [[ -n "$parent" ]]; then
			resolved=$(printf '%s' "$cache_state" | jq -r --arg ref "$ref" '.task_to_issue[$ref] // empty')
			[[ "$resolved" == "$parent" ]] && continue
		fi
		_blocked_by_check_task_id "$ref" "$repo_slug" "$issue_number" "$cache_state" && return 0
	done <<<"$refs"
	refs=$(_blocked_by_extract_nums "$body")
	refs=$(_blocked_by_normalize_nums "$refs" "$repo_slug")
	while IFS= read -r ref; do
		[[ -n "$ref" && "$ref" != "$issue_number" && "$ref" != "$parent" ]] || continue
		_blocked_by_check_issue_num "$ref" "$repo_slug" "$issue_number" "$cache_state" && return 0
	done <<<"$refs"
	return 1
}

#######################################
# Blocked-by enforcement (t1927, enhanced t1935, decomposed GH#18693)
#
# Checks GitHub's native blockedBy relationship field first, then parses the
# issue body for blocked-by dependencies and checks whether the blocking
# task/issue is still open. Uses the cached dependency graph (built once per
# cycle) for zero-API-call body-token resolution. Falls back to live API calls
# only when the cache is absent or the blocker is not found in it.
#
# Decomposed into _blocked_by_extract_tids, _blocked_by_extract_nums,
# _blocked_by_load_cache, _blocked_by_check_task_id, and
# _blocked_by_check_issue_num so this outer orchestrator stays under the
# 100-line complexity gate. GH#18830: split extract into two single-return
# helpers to avoid the broken NUL-delimited two-value return channel.
#
# Args:
#   $1 - issue body text
#   $2 - repo slug (owner/repo)
#   $3 - issue number (for logging)
#   $4 - issue labels JSON (optional; default [])
#   $5 - issue title (optional; used for label self/parent exclusions)
# Returns:
#   exit 0 = blocker is unresolved (do NOT dispatch)
#   exit 1 = no blocker or blocker is resolved (safe to dispatch)
#######################################
is_blocked_by_unresolved() {
	local issue_body="$1"
	local repo_slug="$2"
	local issue_number="$3"
	local issue_labels="${4:-[]}"
	local issue_title="${5:-}"

	[[ -n "$repo_slug" ]] || return 1
	[[ -n "$issue_number" ]] || return 1
	_blocked_by_check_labels "$issue_labels" "$repo_slug" "$issue_number" "$issue_title" && return 0

	# Native GitHub dependencies are the primary source of truth once present.
	# Body/TODO markers remain as fallback repair intent only when no native
	# relationships exist yet. GH#23952: closed native blockers must not be
	# re-blocked by stale duplicate text markers.
	local native_rc=0
	_blocked_by_check_native_relationships "$repo_slug" "$issue_number" || native_rc=$?
	if [[ "$native_rc" -eq 0 ]]; then
		return 0
	fi
	if [[ "$native_rc" -eq 2 ]]; then
		return 1
	fi

	if [[ -z "$issue_body" ]]; then
		if [[ "$native_rc" -eq 3 ]]; then
			echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} DISPATCH_BLOCK_REASON reason=blocked_by_native_lookup_unavailable signal=native blockedBy lookup unavailable and issue body is empty — skipping dispatch (GH#24576)" >>"$LOGFILE"
			return 0
		fi
		return 1
	fi

	# Extract blocked-by references (tNNN and #NNN) via two single-return
	# helpers. GH#18830: the previous NUL-delimited two-value return was
	# fatally broken on bash 3.2 — see `_blocked_by_extract_refs` header.
	local blocker_task_ids="" blocker_issue_nums=""
	blocker_task_ids=$(_blocked_by_extract_tids "$issue_body")
	blocker_issue_nums=$(_blocked_by_extract_nums "$issue_body")
	blocker_issue_nums=$(_blocked_by_normalize_nums "$blocker_issue_nums" "$repo_slug")

	# No blocked-by references → not blocked
	if [[ -z "$blocker_task_ids" && -z "$blocker_issue_nums" ]]; then
		if [[ "$native_rc" -eq 3 ]]; then
			echo "[pulse-wrapper] is_blocked_by_unresolved: #${issue_number} DISPATCH_BLOCK_REASON reason=blocked_by_native_lookup_unavailable signal=native blockedBy lookup unavailable and no body blocked-by markers found — skipping dispatch (GH#24576)" >>"$LOGFILE"
			return 0
		fi
		return 1
	fi

	# Load cache state once for this repo (one JSON object the helpers consume).
	local cache_state
	cache_state=$(_blocked_by_load_cache "$repo_slug")

	# Check task ID blockers
	if [[ -n "$blocker_task_ids" ]]; then
		local task_id
		while IFS= read -r task_id; do
			[[ -n "$task_id" ]] || continue
			if _blocked_by_check_task_id "$task_id" "$repo_slug" "$issue_number" "$cache_state"; then
				return 0
			fi
		done <<<"$blocker_task_ids"
	fi

	# Check GitHub issue number blockers
	if [[ -n "$blocker_issue_nums" ]]; then
		local blocker_num
		while IFS= read -r blocker_num; do
			[[ -n "$blocker_num" && "$blocker_num" != "$issue_number" ]] || continue
			if _blocked_by_check_issue_num "$blocker_num" "$repo_slug" "$issue_number" "$cache_state"; then
				return 0
			fi
		done <<<"$blocker_issue_nums"
	fi

	return 1
}
