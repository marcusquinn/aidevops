#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Protected-default TODO publication: persist an isolated Pulse projection as
# a reviewable PR, never as a successful default-branch publication.

_PULSE_TODO_HANDOFF_PENDING="pending"
_PULSE_TODO_HANDOFF_CLOSED="closed"
_PULSE_TODO_HANDOFF_PREFIX="aidevops/pulse-todo-"
_PULSE_TODO_ARCHIVE_PREFIX="aidevops/pulse-todo-archive-"
_PULSE_TODO_JSON_ARRAY="array"
_PULSE_TODO_JSON_OBJECT="object"
_PULSE_TODO_ERR_NOT_ARRAY="not array"
_PULSE_TODO_BOOL_TRUE="true"
_PULSE_TODO_DEFER_DEFAULT_MAX_SECONDS=10800
_PULSE_TODO_DEFER_EXIT_CODE=5
_PULSE_TODO_DEFER_REASON=""
_PULSE_TODO_DEFER_DETAIL=""
_PULSE_TODO_DEFER_ELAPSED=""
_PULSE_TODO_DEFER_CAP=""
_PULSE_TODO_DEFER_CAP_EXCEEDED=0

if ! declare -F ci_skip_append_planning_directives >/dev/null 2>&1 &&
	[[ -f "${BASH_SOURCE[0]%/*}/ci-skip-directive-lib.sh" ]]; then
	# shellcheck source=./ci-skip-directive-lib.sh
	source "${BASH_SOURCE[0]%/*}/ci-skip-directive-lib.sh"
fi

# ---------------------------------------------------------------------------
# Pre-publication deferral guard (GH#43714)
#
# Defers Pulse TODO publication before advancing a default branch while:
#   1. The target branch enforces strict up-to-date required status checks
#      (classic or ruleset) and any open PR targeting it has a required check
#      queued or in progress; or
#   2. Any open PR targeting that branch edits overlapping TODO.md lines (or
#      same task/GH refs, or truncated patch).
#
# Uses REST endpoints exclusively (avoiding GraphQL statusCheckRollup per
# GH#15060 / GH#21799) and atomic per-repo state files for parallel safety.
# ---------------------------------------------------------------------------

_pulse_todo_defer_config_field() {
	local repo_slug="$1" repo_path="$2" workspace="$3" jq_filter="$4"
	local repos_json="${AIDEVOPS_REPOS_JSON:-${REPOS_JSON:-${HOME}/.config/aidevops/repos.json}}"
	local value=""
	command -v jq >/dev/null 2>&1 || return 0
	if [[ -n "$repo_path" && -f "${repo_path}/.aidevops.json" ]]; then
		value=$(jq -r "$jq_filter" "${repo_path}/.aidevops.json" 2>/dev/null | sed -n '1p' || true)
	fi
	if [[ -z "$value" && -n "$workspace" && "$workspace" != "$repo_path" &&
		-f "${workspace}/.aidevops.json" ]]; then
		value=$(jq -r "$jq_filter" "${workspace}/.aidevops.json" 2>/dev/null | sed -n '1p' || true)
	fi
	if [[ -z "$value" && -n "$repo_slug" && -f "$repos_json" ]]; then
		value=$(jq -r --arg slug "$repo_slug" \
			".initialized_repos[]? | select(.slug == \$slug) | ${jq_filter}" \
			"$repos_json" 2>/dev/null | sed -n '1p' || true)
	fi
	printf '%s\n' "$value"
	return 0
}

_pulse_todo_defer_enabled() {
	local repo_slug="$1" repo_path="${2:-}" workspace="${3:-}"
	local raw=""
	if [[ -n "${AIDEVOPS_PULSE_TODO_SYNC_DEFER_ON_ACTIVE_CHECKS:-}" ]]; then
		raw="$AIDEVOPS_PULSE_TODO_SYNC_DEFER_ON_ACTIVE_CHECKS"
	else
		raw=$(_pulse_todo_defer_config_field "$repo_slug" "$repo_path" "$workspace" \
			'if has("todo_sync_defer_on_active_checks") then (.todo_sync_defer_on_active_checks | tostring) else empty end')
	fi
	case "$raw" in
	0 | false | FALSE | no | off) return 1 ;;
	esac
	return 0
}

_pulse_todo_defer_max_seconds() {
	local repo_slug="$1" repo_path="${2:-}" workspace="${3:-}"
	local raw=""
	raw=$(_pulse_todo_defer_config_field "$repo_slug" "$repo_path" "$workspace" \
		'if has("todo_sync_defer_max_seconds") and (.todo_sync_defer_max_seconds | type == "number") then (.todo_sync_defer_max_seconds | floor | tostring) else empty end')
	if [[ "$raw" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$raw"
		return 0
	fi
	if [[ "${AIDEVOPS_PULSE_TODO_SYNC_DEFER_MAX_SECONDS:-}" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$AIDEVOPS_PULSE_TODO_SYNC_DEFER_MAX_SECONDS"
		return 0
	fi
	printf '%s\n' "$_PULSE_TODO_DEFER_DEFAULT_MAX_SECONDS"
	return 0
}

_pulse_todo_defer_state_file() {
	local repo_slug="$1"
	local defer_dir="${AIDEVOPS_PULSE_TODO_SYNC_DEFER_DIR:-${HOME}/.aidevops/.agent-workspace/work/pulse-todo-sync-defer}"
	local hex_key=""
	hex_key=$(printf '%s' "$repo_slug" | od -An -v -tx1 | tr -d ' \n')
	[[ -n "$hex_key" ]] || hex_key="empty"
	printf '%s/%s.since\n' "$defer_dir" "$hex_key"
	return 0
}

_pulse_todo_defer_clear() {
	local repo_slug="$1"
	local state_file=""
	[[ -n "$repo_slug" ]] || return 0
	state_file=$(_pulse_todo_defer_state_file "$repo_slug") || return 0
	rm -f "$state_file" 2>/dev/null || true
	return 0
}

# Returns 0 while still within the deferral cap (caller defers), 1 when cap is
# exceeded (caller logs defer_cap_exceeded and proceeds).
_pulse_todo_defer_check_cap() {
	local repo_slug="$1" max_seconds="$2"
	local state_file="" state_dir="" tmp_file="" now="" first_epoch="" elapsed=0
	_PULSE_TODO_DEFER_CAP="$max_seconds"
	_PULSE_TODO_DEFER_ELAPSED="0"
	now=$(date +%s) || return 0
	[[ "$now" =~ ^[0-9]+$ ]] || return 0
	state_file=$(_pulse_todo_defer_state_file "$repo_slug") || return 0
	if [[ -f "$state_file" ]]; then
		first_epoch=$(tr -d '[:space:]' <"$state_file" 2>/dev/null || true)
	fi
	if [[ "$first_epoch" =~ ^[0-9]+$ && "$first_epoch" -le "$now" ]]; then
		elapsed=$((now - first_epoch))
	else
		state_dir="${state_file%/*}"
		mkdir -p "$state_dir" 2>/dev/null || true
		tmp_file="${state_file}.tmp.$$"
		if printf '%s\n' "$now" >"$tmp_file" 2>/dev/null; then
			mv "$tmp_file" "$state_file" 2>/dev/null || rm -f "$tmp_file" 2>/dev/null || true
		fi
		elapsed=0
	fi
	_PULSE_TODO_DEFER_ELAPSED="$elapsed"
	if [[ "$max_seconds" -gt 0 && "$elapsed" -ge "$max_seconds" ]]; then
		return 1
	fi
	return 0
}

_pulse_todo_defer_uri_encode() {
	local raw="$1"
	if command -v jq >/dev/null 2>&1; then
		jq -rn --arg v "$raw" '$v | @uri'
		return 0
	fi
	printf '%s\n' "$raw"
	return 0
}

# List non-handoff open PRs targeting default_branch via REST (zero GraphQL).
# Prints compact JSON array [{number, head_ref, head_sha}]. Returns 0 on valid
# list (possibly empty []), 2 on API/parse error.
_pulse_todo_defer_open_prs() {
	local repo_slug="$1" default_branch="$2"
	local encoded_branch="" raw="" filtered=""
	encoded_branch=$(_pulse_todo_defer_uri_encode "$default_branch")
	raw=$(gh api "repos/${repo_slug}/pulls?state=open&base=${encoded_branch}&per_page=100" --paginate --slurp 2>/dev/null) || return 2
	filtered=$(printf '%s\n' "$raw" | jq -ce \
		--arg array "$_PULSE_TODO_JSON_ARRAY" --arg err "$_PULSE_TODO_ERR_NOT_ARRAY" '
		if type != $array then error($err) else . end
		| (if (.[0]? | type) == $array then add else . end)
		| [.[] | select(
			((.head.ref // "") | startswith("aidevops/pulse-todo-") | not) and
			((.head.ref // "") | startswith("aidevops/issue-sync-todo") | not)
		) | {number: .number, head_ref: (.head.ref // ""), head_sha: (.head.sha // "")}]
	' 2>/dev/null) || return 2
	printf '%s\n' "$filtered"
	return 0
}

_pulse_todo_defer_is_unprotected_error() {
	local resp="$1"
	case "$resp" in
	*"Branch not protected"* | *"Required status checks not enabled"* | *"HTTP 404"* | *"Not Found"*)
		return 0 ;;
	*"Upgrade to GitHub Pro or make this repository public to enable this feature."*)
		return 0 ;;
	esac
	return 1
}

# Resolve whether default_branch enforces strict up-to-date required checks
# (classic protection or active rulesets). Prints required context names (one
# per line). Returns: 0 = strict enabled, 1 = not strict, 2 = lookup error.
_pulse_todo_defer_strict_contexts() {
	local repo_slug="$1" default_branch="$2"
	local strict_enabled=0 contexts="" encoded_branch=""
	local prot_resp="" prot_rc=0 rules_resp="" rules_rc=0
	local classic_strict="" classic_contexts="" rules_strict="" rules_contexts=""
	encoded_branch=$(_pulse_todo_defer_uri_encode "$default_branch")

	prot_resp=$(gh api "repos/${repo_slug}/branches/${encoded_branch}/protection/required_status_checks" 2>&1) || prot_rc=$?
	if [[ "$prot_rc" -eq 0 ]]; then
		classic_strict=$(printf '%s\n' "$prot_resp" | jq -r \
			--arg obj "$_PULSE_TODO_JSON_OBJECT" --arg yes "$_PULSE_TODO_BOOL_TRUE" \
			'if type == $obj and .strict == true then $yes else "false" end' 2>/dev/null) || return 2
		if [[ "$classic_strict" == "$_PULSE_TODO_BOOL_TRUE" ]]; then
			strict_enabled=1
			classic_contexts=$(printf '%s\n' "$prot_resp" | jq -r '(.contexts // [])[], (.checks // [])[].context? // empty' 2>/dev/null) || return 2
		fi
	elif ! _pulse_todo_defer_is_unprotected_error "$prot_resp"; then
		return 2
	fi

	rules_resp=$(gh api "repos/${repo_slug}/rules/branches/${encoded_branch}" 2>&1) || rules_rc=$?
	if [[ "$rules_rc" -eq 0 ]]; then
		rules_strict=$(printf '%s\n' "$rules_resp" | jq -r \
			--arg array "$_PULSE_TODO_JSON_ARRAY" --arg err "$_PULSE_TODO_ERR_NOT_ARRAY" --arg yes "$_PULSE_TODO_BOOL_TRUE" '
			if type != $array then error($err)
			elif any(.[]; .type == "required_status_checks" and (.parameters.strict_required_status_checks_policy // false) == true) then $yes
			else "false" end
		' 2>/dev/null) || return 2
		if [[ "$rules_strict" == "$_PULSE_TODO_BOOL_TRUE" ]]; then
			strict_enabled=1
			rules_contexts=$(printf '%s\n' "$rules_resp" | jq -r '
				.[] | select(.type == "required_status_checks" and (.parameters.strict_required_status_checks_policy // false) == true)
				| (.parameters.required_status_checks // [])[]? | (.context // .name // empty)
			' 2>/dev/null) || return 2
		fi
	elif ! _pulse_todo_defer_is_unprotected_error "$rules_resp"; then
		return 2
	fi

	[[ "$strict_enabled" -eq 1 ]] || return 1
	contexts=$(printf '%s\n%s\n' "$classic_contexts" "$rules_contexts" | awk 'NF && !seen[$0]++')
	[[ -z "$contexts" ]] || printf '%s\n' "$contexts"
	return 0
}

# Inspect REST check-runs and commit statuses for one PR head against the
# required context list. Applies GH#38234 completion normalization and GH#41682
# latest-id selection. Prints the first active check name on match.
# Returns: 0 = active required check found, 1 = none active, 2 = API/parse error.
_pulse_todo_defer_pr_has_active_required_check() {
	local repo_slug="$1" head_sha="$2" required_contexts="$3"
	local runs_json="" status_json="" active=""
	[[ -n "$head_sha" && -n "$required_contexts" ]] || return 1
	runs_json=$(gh api "repos/${repo_slug}/commits/${head_sha}/check-runs?per_page=100" --paginate --slurp 2>/dev/null) || return 2
	status_json=$(gh api "repos/${repo_slug}/commits/${head_sha}/status" 2>/dev/null) || return 2
	active=$(printf '%s\n%s\n' "$runs_json" "$status_json" | jq -rs \
		--arg req "$required_contexts" \
		--arg array "$_PULSE_TODO_JSON_ARRAY" \
		--arg obj "$_PULSE_TODO_JSON_OBJECT" \
		--arg pend "$_PULSE_TODO_HANDOFF_PENDING" '
		if length != 2 or (.[1] | type) != $obj then error("invalid") else . end
		| (if (.[0] | type) == $array then [.[0][]?.check_runs[]?]
		   elif (.[0] | type) == $obj then [.[0].check_runs[]?]
		   else error("invalid") end) as $runs
		| ($req | split("\n") | map(select(length > 0))) as $wanted
		| (
			[$runs[]? | select((.name // "") as $n | ($wanted | index($n) != null))]
			| sort_by(.name, (.id // 0))
			| group_by(.name)
			| map(last)
			| map(
				((.conclusion // "") | ascii_downcase) as $conc
				| (if $conc != "" and .completed_at != null then "completed" else ((.status // "") | ascii_downcase) end) as $st
				| select(["queued", "in_progress", "waiting", $pend, "requested"] | index($st) != null)
				| .name
			)
		) + (
			[.[1].statuses[]?
				| select((.context // "") as $c | ($wanted | index($c) != null))
				| select(((.state // "") | ascii_downcase) == $pend)
				| .context
			]
		)
		| .[0] // ""
	' 2>/dev/null) || return 2
	[[ -n "$active" ]] || return 1
	printf '%s\n' "$active"
	return 0
}

# Return 0 when local_diff and pr_patch touch overlapping TODO.md line ranges
# (expanded by Git's 3-line merge context) or share a modified task/GH ref.
_pulse_todo_defer_patches_overlap() {
	local local_diff="$1" pr_patch="$2"
	[[ -n "$pr_patch" ]] || return 0
	awk -v ctx=3 '
		function add_range(store_s, store_e, count_key, line,   s, n, c, parts, a, b) {
			if (!match(line, /^@@ -[0-9]+(,[0-9]+)? /)) { return }
			s = substr(line, 5, RLENGTH - 5)
			n = split(s, parts, ",")
			a = parts[1] + 0
			c = (n >= 2 && parts[2] != "") ? (parts[2] + 0) : 1
			if (c == 0) { b = a + 1 } else { b = a + c - 1 }
			counts[count_key]++
			store_s[counts[count_key]] = a
			store_e[counts[count_key]] = b
		}
		function collect_tokens(store, line,   rest, tok) {
			if (line !~ /^[+-]/ || line ~ /^(\+\+\+|---)/) { return }
			rest = line
			while (match(rest, /ref:GH#[0-9]+/)) {
				tok = substr(rest, RSTART, RLENGTH)
				store[tok] = 1
				rest = substr(rest, RSTART + RLENGTH)
			}
			rest = line
			while (match(rest, /(^|[^A-Za-z0-9.])t[0-9]+(\.[0-9]+)*([^A-Za-z0-9.]|$)/)) {
				tok = substr(rest, RSTART, RLENGTH)
				gsub(/[^0-9t.]/, "", tok)
				if (tok != "") { store[tok] = 1 }
				rest = substr(rest, RSTART + RLENGTH)
			}
		}
		FNR == NR {
			add_range(ls, le, "l", $0)
			collect_tokens(ltok, $0)
			next
		}
		{
			add_range(ps, pe, "p", $0)
			collect_tokens(ptok, $0)
		}
		END {
			for (i = 1; i <= counts["l"]; i++) {
				for (j = 1; j <= counts["p"]; j++) {
					if ((ls[i] - ctx) <= pe[j] && ps[j] <= (le[i] + ctx)) { exit 0 }
				}
			}
			for (tok in ltok) {
				if (tok in ptok) { exit 0 }
			}
			exit 1
		}
	' <(printf '%s\n' "$local_diff") <(printf '%s\n' "$pr_patch")
	return $?
}

_pulse_todo_defer_check_active_checks() {
	local repo_slug="$1" default_branch="$2" prs_json="$3"
	local contexts="" strict_rc=0 pr_rows="" pr_num="" head_sha=""
	local active_check="" check_rc=0
	contexts=$(_pulse_todo_defer_strict_contexts "$repo_slug" "$default_branch") || strict_rc=$?
	if [[ "$strict_rc" -eq 2 ]]; then
		_PULSE_TODO_DEFER_REASON="protection_lookup_unavailable"
		_PULSE_TODO_DEFER_DETAIL="branch=${default_branch}"
		return 0
	fi
	[[ "$strict_rc" -eq 0 && -n "$contexts" ]] || return 1
	pr_rows=$(printf '%s\n' "$prs_json" | jq -r '.[] | "\(.number)\t\(.head_sha)"' 2>/dev/null) || return 1
	while IFS=$'\t' read -r pr_num head_sha; do
		[[ -n "$pr_num" && -n "$head_sha" ]] || continue
		check_rc=0
		active_check=$(_pulse_todo_defer_pr_has_active_required_check "$repo_slug" "$head_sha" "$contexts") || check_rc=$?
		if [[ "$check_rc" -eq 0 ]]; then
			_PULSE_TODO_DEFER_REASON="strict_required_checks_in_flight"
			_PULSE_TODO_DEFER_DETAIL="pr=#${pr_num} check=${active_check}"
			return 0
		elif [[ "$check_rc" -eq 2 ]]; then
			_PULSE_TODO_DEFER_REASON="check_runs_lookup_unavailable"
			_PULSE_TODO_DEFER_DETAIL="pr=#${pr_num}"
			return 0
		fi
	done <<<"$pr_rows"
	return 1
}

_pulse_todo_defer_check_todo_conflicts() {
	local workspace="$1" repo_slug="$2" prs_json="$3"
	local local_diff="" pr_nums="" pr_num="" pr_tag="" files_json="" todo_entry="" pr_patch=""
	local_diff=$(git -C "$workspace" diff --unified=0 HEAD -- TODO.md 2>/dev/null || true)
	[[ -n "$local_diff" ]] || return 1
	pr_nums=$(printf '%s\n' "$prs_json" | jq -r '.[].number' 2>/dev/null) || return 1
	while IFS= read -r pr_num; do
		[[ -n "$pr_num" ]] || continue
		pr_tag="pr=#${pr_num}"
		files_json=$(gh api "repos/${repo_slug}/pulls/${pr_num}/files?per_page=100" --paginate --slurp 2>/dev/null) || {
			_PULSE_TODO_DEFER_REASON="pr_files_lookup_unavailable"
			_PULSE_TODO_DEFER_DETAIL="$pr_tag"
			return 0
		}
		todo_entry=$(printf '%s\n' "$files_json" | jq -ce \
			--arg array "$_PULSE_TODO_JSON_ARRAY" --arg err "$_PULSE_TODO_ERR_NOT_ARRAY" '
			if type != $array then error($err) else . end
			| (if (.[0]? | type) == $array then add else . end)
			| ([.[] | select(.filename == "TODO.md")][0]) as $hit
			| if $hit == null then {found: false, patch: ""}
			  else {found: true, patch: ($hit.patch // "")} end
		' 2>/dev/null) || {
			_PULSE_TODO_DEFER_REASON="pr_files_lookup_unavailable"
			_PULSE_TODO_DEFER_DETAIL="$pr_tag"
			return 0
		}
		[[ "$(printf '%s\n' "$todo_entry" | jq -r '.found')" == "$_PULSE_TODO_BOOL_TRUE" ]] || continue
		pr_patch=$(printf '%s\n' "$todo_entry" | jq -r '.patch' 2>/dev/null || true)
		if [[ -z "$pr_patch" ]] || _pulse_todo_defer_patches_overlap "$local_diff" "$pr_patch"; then
			_PULSE_TODO_DEFER_REASON="open_pr_todo_conflict"
			_PULSE_TODO_DEFER_DETAIL="${pr_tag} file=TODO.md"
			return 0
		fi
	done <<<"$pr_nums"
	return 1
}

# Pre-publication deferral check for Pulse TODO sync and archive stages.
# Returns: 0 = proceed with publication (sets _PULSE_TODO_DEFER_CAP_EXCEEDED=1
#          when proceeding after cap expiry), 5 = defer until next cycle.
pulse_todo_check_publication_deferral() {
	local workspace="$1" repo_slug="$2" default_branch="$3" changed_paths="$4" repo_path="${5:-}"
	local prs_json="" prs_rc=0 max_seconds=""
	_PULSE_TODO_DEFER_REASON=""
	_PULSE_TODO_DEFER_DETAIL=""
	_PULSE_TODO_DEFER_ELAPSED=""
	_PULSE_TODO_DEFER_CAP=""
	_PULSE_TODO_DEFER_CAP_EXCEEDED=0

	[[ -n "$changed_paths" ]] || return 0
	_pulse_todo_defer_enabled "$repo_slug" "$repo_path" "$workspace" || return 0

	prs_json=$(_pulse_todo_defer_open_prs "$repo_slug" "$default_branch") || prs_rc=$?
	if [[ "$prs_rc" -ne 0 ]]; then
		_PULSE_TODO_DEFER_REASON="open_pr_lookup_unavailable"
		_PULSE_TODO_DEFER_DETAIL="branch=${default_branch}"
	elif [[ "$prs_json" == "[]" ]]; then
		_pulse_todo_defer_clear "$repo_slug"
		return 0
	else
		if ! _pulse_todo_defer_check_active_checks "$repo_slug" "$default_branch" "$prs_json"; then
			if printf '%s\n' "$changed_paths" | grep -Fx "TODO.md" >/dev/null; then
				_pulse_todo_defer_check_todo_conflicts "$workspace" "$repo_slug" "$prs_json" || true
			fi
		fi
	fi

	if [[ -z "$_PULSE_TODO_DEFER_REASON" ]]; then
		_pulse_todo_defer_clear "$repo_slug"
		return 0
	fi
	max_seconds=$(_pulse_todo_defer_max_seconds "$repo_slug" "$repo_path" "$workspace")
	if _pulse_todo_defer_check_cap "$repo_slug" "$max_seconds"; then
		return "$_PULSE_TODO_DEFER_EXIT_CODE"
	fi
	_PULSE_TODO_DEFER_CAP_EXCEEDED=1
	return 0
}

_pulse_todo_handoff_identity() {
	local workspace="$1" repo_slug="$2" base_sha="$3" changed_paths="$4" kind="${5:-todo}"
	local snapshot="" digest="" prefix="$_PULSE_TODO_HANDOFF_PREFIX"
	[[ "$kind" != "archive" ]] || prefix="$_PULSE_TODO_ARCHIVE_PREFIX"
	snapshot=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-handoff.XXXXXX") || return 1
	if ! _planning_publish_snapshot_readonly "$workspace" "$changed_paths" "$snapshot" planning; then
		rm -f "$snapshot"
		return 1
	fi
	digest=$( { printf '%s\n%s\n' "$repo_slug" "$base_sha"; sort "$snapshot"; } |
		git -C "$workspace" hash-object --stdin) || { rm -f "$snapshot"; return 1; }
	rm -f "$snapshot"
	_PULSE_TODO_HANDOFF_ID="$digest"
	_PULSE_TODO_HANDOFF_BRANCH="${prefix}${digest:0:16}"
	return 0
}

_pulse_todo_handoff_existing() {
	local repo_slug="$1" default_branch="$2" branch="$3" handoff_id="$4" kind="${5:-todo}"
	local existing="" count=0 state="" body="" pending="" matches=""
	local prefix="$_PULSE_TODO_HANDOFF_PREFIX" marker_name="pulse-todo-handoff"
	if [[ "$kind" == "archive" ]]; then
		prefix="$_PULSE_TODO_ARCHIVE_PREFIX"
		marker_name="pulse-todo-archive"
	fi
	_PULSE_TODO_HANDOFF_URL=""
	_PULSE_TODO_HANDOFF_STATE="absent"
	# Default may advance while the first handoff is awaiting review. Its
	# snapshot-derived branch then differs, but a second PR would compete with
	# the pending projection. Fail closed if the bounded listing is saturated.
	pending=$(gh pr list --repo "$repo_slug" --base "$default_branch" --state open \
		--json url,state,body,headRefName --limit 100) || return 1
	count=$(printf '%s\n' "$pending" | jq 'length') || return 1
	[[ "$count" -lt 100 ]] || return 1
	matches=$(printf '%s\n' "$pending" | jq --arg prefix "$prefix" \
		--arg marker "<!-- aidevops:${marker_name} id=[0-9a-f]{40} -->" \
		'[.[] | select(.state == "OPEN" and
			(.headRefName // "" | startswith($prefix)) and
			(.body // "" | test($marker))) ]') || return 1
	count=$(printf '%s\n' "$matches" | jq 'length') || return 1
	[[ "$count" -le 1 ]] || return 1
	if [[ "$count" -eq 1 ]]; then
		_PULSE_TODO_HANDOFF_URL=$(printf '%s\n' "$matches" | jq -r '.[0].url') || return 1
		[[ -n "$_PULSE_TODO_HANDOFF_URL" ]] || return 1
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
		return 0
	fi
	existing=$(gh pr list --repo "$repo_slug" --head "$branch" --base "$default_branch" \
		--state all --json url,state,body --limit 10) || return 1
	count=$(printf '%s\n' "$existing" | jq 'length') || return 1
	[[ "$count" -le 1 ]] || return 1
	[[ "$count" -ne 0 ]] || return 0
	state=$(printf '%s\n' "$existing" | jq -r '.[0].state') || return 1
	body=$(printf '%s\n' "$existing" | jq -r '.[0].body') || return 1
	[[ "$body" == *"<!-- aidevops:${marker_name} id=${handoff_id} -->"* ]] || return 1
	_PULSE_TODO_HANDOFF_URL=$(printf '%s\n' "$existing" | jq -r '.[0].url') || return 1
	case "$state" in
	OPEN) _PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING" ;;
	*) _PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_CLOSED" ;;
	esac
	return 0
}

_pulse_todo_handoff_linkage() {
	local workspace="$1" refs="" issue_num=""
	refs=$(git -C "$workspace" diff --unified=0 HEAD -- TODO.md |
		grep -E '^\+[^+]' | grep -oE 'ref:GH#[0-9]+' |
		grep -oE '[0-9]+' | LC_ALL=C sort -nu) || return 1
	[[ -n "$refs" ]] || return 1
	while IFS= read -r issue_num; do
		[[ "$issue_num" =~ ^[1-9][0-9]*$ ]] || return 1
		printf -- '- Ref #%s\n' "$issue_num"
	done <<<"$refs"
	return 0
}

# Called on every changed snapshot before the default push and again on GH006.
# Return 0 only when an existing reviewable handoff is pending; return 4 after
# creating one; return 1 for unsafe or unavailable publication.
pulse_todo_publication_handoff() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" changed_paths="$5" mode="$6"
	local branch="" handoff_id="" linkage="" body_file="" pr_url="" publish_rc=0
	local remote_branch="" permission="" issue_num=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && -n "$changed_paths" ]] || return 1
	_pulse_todo_handoff_identity "$workspace" "$repo_slug" "$base_sha" "$changed_paths" || return 1
	branch="$_PULSE_TODO_HANDOFF_BRANCH"; handoff_id="$_PULSE_TODO_HANDOFF_ID"
	_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" || return 1
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 0
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_CLOSED" ]] || return 1
	[[ "$mode" == "publish" ]] || return 4
	permission=$(gh repo view "$repo_slug" --json viewerPermission --jq '.viewerPermission') || return 1
	case "$permission" in ADMIN | MAINTAIN | WRITE) ;; *) return 1 ;; esac
	linkage=$(_pulse_todo_handoff_linkage "$workspace") || return 1
	issue_num=$(printf '%s\n' "$linkage" | grep -oE '#[0-9]+' | grep -oE '[0-9]+' | sed -n '1p') || return 1
	# The pipeline exits through sed, which succeeds on empty input. Without an
	# identity the title would read "GH#:" and the body could only carry a bare
	# "For #", so fail the handoff instead of publishing a malformed PR.
	[[ "$issue_num" =~ ^[0-9]+$ ]] || return 1
	remote_branch=$(git -C "$workspace" ls-remote --heads origin "refs/heads/${branch}") || return 1
	if [[ -n "$remote_branch" ]]; then
		git -C "$workspace" fetch -q origin "$branch" || return 1
		git -C "$workspace" log -1 --format=%B FETCH_HEAD |
			grep -Fx "Pulse-TODO-Handoff-ID: ${handoff_id}" >/dev/null || return 1
	fi
	_pulse_todo_sync_exact_default_snapshot "$workspace" "$default_branch" "$base_sha" || return 1
	AIDEVOPS_PLANNING_PARENT_BRANCH="$default_branch" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" PLANNING_PUBLISH_MAX_RETRIES=1 \
		planning_publish "$workspace" "chore: sync GitHub issue refs to TODO.md
Pulse-TODO-Handoff-ID: ${handoff_id}" origin "$branch" "$changed_paths" || publish_rc=$?
	[[ "$publish_rc" -eq 0 ]] || return 1
	# Confirm that the candidate is still a planning-only projection before PR creation.
	[[ -n "$PLANNING_PUBLISHED_COMMIT" ]] || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-pr.XXXXXX") || return 1
	{
		printf '<!-- aidevops:pulse-todo-handoff id=%s -->\n' "$handoff_id"
		# shellcheck disable=SC2016 # Backticks in the Markdown body are literal.
		printf '## Pulse TODO publication\n\nValidated allowlisted planning changes from default-base `%s` are pending review. This PR is not a completed TODO update. Required checks and review gates still apply; Pulse merges it once its exact head is verified as a TODO.md handoff (plus only newly added todo/tasks brief captures) from a maintainer-equivalent author.\n\n' "$base_sha"
		# A standalone non-closing declaration in the primary section: the
		# origin:worker identity guard reads the body, not the title, and skips
		# everything under the "Related issues" heading as secondary. A planning
		# handoff closes no issue, so "For" is correct and "Resolves" is not.
		printf 'For #%s\n\n' "$issue_num"
		printf '## Related issues\n\n%s\n' "$linkage"
	} >"$body_file"
	# The wrapper supplies the signature, origin and policy checks at publication.
	if ! declare -F gh_create_pr >/dev/null 2>&1; then
		# shellcheck source=shared-gh-wrappers.sh
		source "${BASH_SOURCE[0]%/*}/shared-gh-wrappers.sh"
	fi
	pr_url=$(AIDEVOPS_PR_CREATE_READY=1 gh_create_pr --repo "$repo_slug" \
		--base "$default_branch" --head "$branch" \
		--title "GH#${issue_num}: sync verified TODO refs" \
		--body-file "$body_file") || pr_url=""
	rm -f "$body_file"
	if [[ -z "$pr_url" ]]; then
		_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" || return 1
		[[ "$_PULSE_TODO_HANDOFF_STATE" == "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 1
	else
		_PULSE_TODO_HANDOFF_URL="$pr_url"
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
	fi
	return 4
}

# GH#41658: monthly archive handoff. Mirrors pulse_todo_publication_handoff with
# its own branch prefix and marker, and needs no added `ref:GH#` line: the
# linkage is the issue that introduced the archive. The merge pass verifies the
# head by row conservation (todo-archive-helper.sh verify-diff).
# Returns 0 when an archive handoff is already pending, 4 after creating one,
# 1 for unsafe or unavailable publication.
_PULSE_TODO_ARCHIVE_ISSUE="41532"
# The archive-introducing issue lives only in the framework repo. A bare
# same-repo ref elsewhere resolves to a missing issue and the merge safety
# check refuses the PR permanently (GH#41769).
_PULSE_TODO_ARCHIVE_ISSUE_REPO="marcusquinn/aidevops"
pulse_todo_archive_handoff() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" changed_paths="$5" mode="$6"
	local branch="" handoff_id="" body_file="" pr_url="" publish_rc=0 remote_branch="" permission="" pr_title=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && -n "$changed_paths" ]] || return 1
	_pulse_todo_handoff_identity "$workspace" "$repo_slug" "$base_sha" "$changed_paths" archive || return 1
	branch="$_PULSE_TODO_HANDOFF_BRANCH"; handoff_id="$_PULSE_TODO_HANDOFF_ID"
	_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" archive || return 1
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 0
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_CLOSED" ]] || return 1
	[[ "$mode" == "publish" ]] || return 4
	permission=$(gh repo view "$repo_slug" --json viewerPermission --jq '.viewerPermission') || return 1
	case "$permission" in ADMIN | MAINTAIN | WRITE) ;; *) return 1 ;; esac
	remote_branch=$(git -C "$workspace" ls-remote --heads origin "refs/heads/${branch}") || return 1
	if [[ -n "$remote_branch" ]]; then
		git -C "$workspace" fetch -q origin "$branch" || return 1
		git -C "$workspace" log -1 --format=%B FETCH_HEAD |
			grep -Fx "Pulse-TODO-Handoff-ID: ${handoff_id}" >/dev/null || return 1
	fi
	_pulse_todo_sync_exact_default_snapshot "$workspace" "$default_branch" "$base_sha" || return 1
	AIDEVOPS_PLANNING_PARENT_BRANCH="$default_branch" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" PLANNING_PUBLISH_MAX_RETRIES=1 \
		planning_publish "$workspace" "chore: archive done TODO rows to todo/done/
Pulse-TODO-Handoff-ID: ${handoff_id}" origin "$branch" "$changed_paths" || publish_rc=$?
	[[ "$publish_rc" -eq 0 && -n "$PLANNING_PUBLISHED_COMMIT" ]] || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-pr.XXXXXX") || return 1
	{
		printf '<!-- aidevops:pulse-todo-archive id=%s -->\n' "$handoff_id"
		# shellcheck disable=SC2016 # Backticks in the Markdown body are literal.
		printf '## Pulse TODO archive\n\nCompleted and declined TODO.md rows from ended months, moved verbatim into `todo/done/` (plus briefs of archived closed tasks) from default-base `%s`. Pulse merges this PR once its exact head is verified as a pure row move by `todo-archive-helper.sh verify-diff`.\n\n' "$base_sha"
		if [[ "$repo_slug" == "$_PULSE_TODO_ARCHIVE_ISSUE_REPO" ]]; then
			printf 'For #%s\n\n' "$_PULSE_TODO_ARCHIVE_ISSUE"
			printf '## Related issues\n\n- Ref #%s\n' "$_PULSE_TODO_ARCHIVE_ISSUE"
		fi
	} >"$body_file"
	pr_title="chore: archive done TODO rows"
	[[ "$repo_slug" != "$_PULSE_TODO_ARCHIVE_ISSUE_REPO" ]] || pr_title="GH#${_PULSE_TODO_ARCHIVE_ISSUE}: archive done TODO rows"
	if ! declare -F gh_create_pr >/dev/null 2>&1; then
		# shellcheck source=shared-gh-wrappers.sh
		source "${BASH_SOURCE[0]%/*}/shared-gh-wrappers.sh"
	fi
	pr_url=$(AIDEVOPS_PR_CREATE_READY=1 gh_create_pr --repo "$repo_slug" \
		--base "$default_branch" --head "$branch" \
		--title "$pr_title" \
		--body-file "$body_file") || pr_url=""
	rm -f "$body_file"
	if [[ -z "$pr_url" ]]; then
		_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" archive || return 1
		[[ "$_PULSE_TODO_HANDOFF_STATE" == "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 1
	else
		_PULSE_TODO_HANDOFF_URL="$pr_url"
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
	fi
	return 4
}

# Open archive handoff PR URL on stdout when one exists; rc 1 when none or unknown.
_pulse_todo_archive_pending_pr() {
	local repo_slug="$1" default_branch="$2"
	local listing="" url=""
	listing=$(gh pr list --repo "$repo_slug" --base "$default_branch" --state open \
		--json url,headRefName --limit 100) || return 1
	url=$(printf '%s\n' "$listing" | jq -r --arg prefix "$_PULSE_TODO_ARCHIVE_PREFIX" \
		'[.[] | select(.headRefName // "" | startswith($prefix))][0].url // empty') || return 1
	[[ -n "$url" ]] || return 1
	printf '%s\n' "$url"
	return 0
}

# GH#41658: monthly archive stage of the per-repo TODO sync. Call only when the
# ref sync produced nothing to publish. Mid-month the dry run reports moved=0
# and nothing else happens. Returns 10 when there is nothing to archive, 0 after
# a direct archive commit, 4 when an archive handoff PR is pending or was
# created, and 1 for any failure (the caller keeps the ref sync result).
pulse_todo_archive_stage() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" script_dir="$5"
	local repo_path="${6:-$workspace}"
	local helper="${script_dir}/todo-archive-helper.sh" log="${WRAPPER_LOGFILE:-/dev/null}"
	local out="" moved="" pending_url="" open_file="" open_count="" changed_paths="" rc=0 defer_rc=0
	local msg="chore: archive done TODO rows to todo/done/"
	if declare -F ci_skip_append_planning_directives >/dev/null 2>&1; then
		msg=$(ci_skip_append_planning_directives "$msg" "$repo_slug" "$repo_path" "$workspace")
	else
		msg="${msg} ${CI_SKIP_PLANNING_DIRECTIVES:-[skip ci] [skip render]}"
	fi
	[[ -f "$helper" ]] || return 10
	out=$(TODO_ARCHIVE_REPO_SLUG="$repo_slug" bash "$helper" archive --repo "$workspace" --dry-run) || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=probe repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	moved=$(printf '%s\n' "$out" | sed -n 's/.*moved=\([0-9][0-9]*\).*/\1/p' | tail -n 1)
	[[ "$moved" =~ ^[1-9][0-9]*$ ]] || return 10
	if pending_url=$(_pulse_todo_archive_pending_pr "$repo_slug" "$default_branch"); then
		printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
			"$repo_slug" "$pending_url" >>"$log"
		return 4
	fi
	TODO_ARCHIVE_REPO_SLUG="$repo_slug" bash "$helper" archive --repo "$workspace" >/dev/null || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=archive repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	# Pruning fails closed: without a complete open-issue list no brief is deleted.
	open_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/archive-open.XXXXXX") || return 1
	if gh issue list --repo "$repo_slug" --state open --limit 10000 --json number --jq '.[].number' >"$open_file" &&
		open_count=$(wc -l <"$open_file" | tr -d ' ') && [[ "$open_count" -lt 10000 ]]; then
		bash "$helper" prune-briefs --repo "$workspace" --open-issues "$open_file" >/dev/null || rc=1
	else
		printf '[pulse-wrapper] TODO archive status=prune_skipped reason=open_issue_list_unavailable repo=%s\n' "$repo_slug" >>"$log"
	fi
	rm -f "$open_file"
	[[ "$rc" -eq 0 ]] || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=prune repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	changed_paths=$(_planning_publish_changed_paths "$workspace")
	[[ -n "$changed_paths" ]] || return 10
	pulse_todo_archive_handoff "$workspace" "$repo_slug" "$default_branch" "$base_sha" "$changed_paths" check || rc=$?
	case "$rc" in
	0)
		printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
			"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$log"
		return 4 ;;
	4) ;;
	*)
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=handoff_lookup repo=%s\n' "$repo_slug" >>"$log"
		return 1 ;;
	esac
	pulse_todo_check_publication_deferral "$workspace" "$repo_slug" "$default_branch" "$changed_paths" "$repo_path" || defer_rc=$?
	if [[ "$defer_rc" -eq "$_PULSE_TODO_DEFER_EXIT_CODE" ]]; then
		printf '[pulse-wrapper] TODO archive status=deferred reason=%s repo=%s %s elapsed=%ss cap=%ss\n' \
			"$_PULSE_TODO_DEFER_REASON" "$repo_slug" "$_PULSE_TODO_DEFER_DETAIL" \
			"$_PULSE_TODO_DEFER_ELAPSED" "$_PULSE_TODO_DEFER_CAP" >>"$log"
		return "$_PULSE_TODO_DEFER_EXIT_CODE"
	fi
	if [[ "$_PULSE_TODO_DEFER_CAP_EXCEEDED" -eq 1 ]]; then
		printf '[pulse-wrapper] TODO archive status=defer_cap_exceeded reason=%s repo=%s %s elapsed=%ss cap=%ss\n' \
			"$_PULSE_TODO_DEFER_REASON" "$repo_slug" "$_PULSE_TODO_DEFER_DETAIL" \
			"$_PULSE_TODO_DEFER_ELAPSED" "$_PULSE_TODO_DEFER_CAP" >>"$log"
	fi
	PLANNING_PUBLISH_RESULT=""
	PLANNING_PUBLICATION_ID=""
	PLANNING_PUBLISHED_COMMIT=""
	rc=0
	TMPDIR="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" \
		planning_publish "$workspace" "$msg" origin "$default_branch" "$changed_paths" || rc=$?
	case "$rc" in
	0)
		_pulse_todo_defer_clear "$repo_slug"
		printf '[pulse-wrapper] TODO archive status=%s repo=%s moved=%s commit=%s\n' \
			"${PLANNING_PUBLISH_RESULT:-published}" "$repo_slug" "$moved" "${PLANNING_PUBLISHED_COMMIT:0:12}" >>"$log"
		return 0 ;;
	4)
		rc=0
		pulse_todo_archive_handoff "$workspace" "$repo_slug" "$default_branch" "$base_sha" "$changed_paths" publish || rc=$?
		if [[ "$rc" -eq 4 ]]; then
			printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
				"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$log"
			return 4
		fi
		printf '[pulse-wrapper] TODO archive status=protected_branch_publication_deferred repo=%s wake=handoff_recovery\n' "$repo_slug" >>"$log"
		return 1 ;;
	*)
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=publication repo=%s rc=%s\n' "$repo_slug" "$rc" >>"$log"
		return 1 ;;
	esac
}
