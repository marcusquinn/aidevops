#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# dispatch-dedup-cost.sh — Cost-per-issue circuit breaker for dispatch dedup (t2007)
#
# Extracted from dispatch-dedup-helper.sh (GH#18917) to bring that file
# below the 2000-line simplification gate.
#
# This module is sourced by dispatch-dedup-helper.sh. Depends on
# shared-constants.sh being sourced first (for set_issue_status).
# SCRIPT_DIR must be set by the sourcing script.
#
# Functions in this module (in source order):
#   - _get_cost_budget_for_tier
#   - _sum_issue_token_spend
#   - _issue_has_cost_breaker_comment
#   - _apply_cost_breaker_side_effects
#   - _check_cost_budget

[[ -n "${_DISPATCH_DEDUP_COST_LOADED:-}" ]] && return 0
_DISPATCH_DEDUP_COST_LOADED=1

# GH#43085: shared per-attempt comment-thread snapshot.
# shellcheck source=./dispatch-comment-thread.sh
# shellcheck disable=SC1091  # sibling library resolved at runtime via BASH_SOURCE
source "${BASH_SOURCE[0]%/*}/dispatch-comment-thread.sh"

#######################################
# Cost-per-issue circuit breaker (t2007)
# ─────────────────────────────────────────
# Tracks cumulative token spend across all worker attempts on an issue
# by parsing signature-footer patterns ("spent N tokens" / "has used N
# tokens") from comments. When spend exceeds the tier-appropriate budget,
# the breaker applies status:blocked, posts one explanatory comment per issue,
# and emits the COST_BUDGET_EXCEEDED signal.
#
# Design (paired with t1986 parent-task guard and t2008 stale escalation):
#   1. The breaker check runs in is_assigned() AFTER the parent-task
#      short-circuit (which is unconditional) but BEFORE the assignee
#      check. Cost-tripped issues should be blocked regardless of who
#      is assigned.
#   2. Aggregation parses ALL comments (not just the authenticated
#      user's) — multiple runners may have worked on the same issue,
#      and the budget is per-ISSUE, not per-runner.
#   3. Failure mode: fail-open. If we can't compute spend (gh failure,
#      no comments, jq error), allow dispatch. The breaker is a safety
#      net, not a hard gate. The other dedup layers still apply.
#   4. Side effects are idempotent through the status state machine and the
#      prior cost-circuit-breaker:fired marker.
#######################################

#######################################
# Bounds for repository budget overrides (t18729). A typo in a repository file
# can neither disable the breaker nor make it fire on the first attempt.
#######################################
_COST_REPO_BUDGET_MIN=100000
# GH#40483: the ceiling must sit above the framework tier defaults (up to 60M),
# otherwise a repository could only ever lower a budget, never raise it.
_COST_REPO_BUDGET_MAX=100000000
# GH#40030: GH#39951 switched footers to full usage (cache and reasoning
# included) and replaced the flat 800K non-cache default. Repository files
# written before then are in legacy non-cache units; read verbatim, a former
# 2.5x-default override (2M) became a tenth of the new default and tripped on a
# single ordinary attempt. Files without COST_BUDGET_UNIT=full-v1 are legacy.
# GH#40761: a fixed 25x scale (the then-flat 20M / 800K) went stale when
# GH#40483 split the defaults by tier (thinking 60M = 75x): a legacy 2M
# "raise" override became 50M, below the 60M thinking default, and tripped a
# thinking task after three median attempts. Legacy values are therefore
# multiples of this legacy flat default, rescaled against the current framework
# default for the same key before clamping.
_COST_LEGACY_DEFAULT_BUDGET=800000
_COST_FULL_BUDGET_UNIT="full-v1"

#######################################
# Resolve a registered repository's checkout path from repos.json.
# Args: $1 = repo slug (owner/repo)
# Stdout: checkout path, or nothing when unregistered/unreadable
#######################################
_cost_repo_path_for_slug() {
	local repo_slug="$1"
	local repos_file="${AIDEVOPS_REPOS_FILE:-$HOME/.config/aidevops/repos.json}"
	[[ -n "$repo_slug" && -f "$repos_file" ]] || return 0
	jq -r --arg slug "$repo_slug" '
		[.initialized_repos[]?
		 | select(((.slug // "") | ascii_downcase) == ($slug | ascii_downcase))
		 | .path // empty][0] // empty
	' "$repos_file" 2>/dev/null || true
	return 0
}

#######################################
# Print validated repository budget overrides as KEY=VALUE lines (t18729).
# The repository file is data, never sourced: only exact
# COST_BUDGET_(SIMPLE|STANDARD|THINKING|DEFAULT)=<digits> lines are accepted,
# and values are clamped to [_COST_REPO_BUDGET_MIN, _COST_REPO_BUDGET_MAX].
# Values are full-usage tokens only when the file declares
# COST_BUDGET_UNIT=full-v1; otherwise they are legacy non-cache tokens written
# against the flat _COST_LEGACY_DEFAULT_BUDGET and keep their ratio to it:
# value * current framework default for that key / legacy default, before
# clamping (GH#40030, GH#40761). A legacy raise therefore stays a raise for
# every tier, and future framework recalibrations carry legacy files along.
# Args: $1 = repo slug (owner/repo)
#       $2..$5 = current framework SIMPLE, STANDARD, THINKING, DEFAULT budgets
#######################################
_cost_repo_budget_overrides() {
	local repo_slug="$1"
	local base_simple="${2:-20000000}"
	local base_standard="${3:-40000000}"
	local base_thinking="${4:-60000000}"
	local base_default="${5:-40000000}"
	local repo_path conf line key value base
	repo_path=$(_cost_repo_path_for_slug "$repo_slug")
	[[ -n "$repo_path" ]] || return 0
	repo_path="${repo_path/#\~/$HOME}"
	conf="${repo_path}/.aidevops/dispatch-cost-budgets.conf"
	[[ -f "$conf" ]] || return 0
	local legacy_units=1
	if grep -qxE "COST_BUDGET_UNIT=${_COST_FULL_BUDGET_UNIT}"$'\r?' "$conf" 2>/dev/null; then
		legacy_units=0
	fi
	while IFS= read -r line || [[ -n "$line" ]]; do
		line="${line%$'\r'}"
		[[ "$line" =~ ^(COST_BUDGET_(SIMPLE|STANDARD|THINKING|DEFAULT))=([0-9]{1,9})$ ]] || continue
		key="${BASH_REMATCH[1]}"
		value=$((10#${BASH_REMATCH[3]}))
		if [[ "$legacy_units" -eq 1 ]]; then
			case "${BASH_REMATCH[2]}" in
			SIMPLE) base="$base_simple" ;;
			STANDARD) base="$base_standard" ;;
			THINKING) base="$base_thinking" ;;
			*) base="$base_default" ;;
			esac
			# Malformed framework value: fall back to the GH#40030 flat 25x scale.
			[[ "$base" =~ ^[0-9]{1,10}$ ]] || base=$((_COST_LEGACY_DEFAULT_BUDGET * 25))
			value=$((value * 10#$base / _COST_LEGACY_DEFAULT_BUDGET))
		fi
		if [[ "$value" -lt "$_COST_REPO_BUDGET_MIN" ]]; then
			value="$_COST_REPO_BUDGET_MIN"
		elif [[ "$value" -gt "$_COST_REPO_BUDGET_MAX" ]]; then
			value="$_COST_REPO_BUDGET_MAX"
		fi
		printf '%s=%s\n' "$key" "$value"
	done <"$conf"
	return 0
}

#######################################
# Look up the per-tier cost budget from .agents/configs/dispatch-cost-budgets.conf,
# overridden by the target repository's committed
# .aidevops/dispatch-cost-budgets.conf when present (t18729).
# Args: $1 = tier label or short name (simple|standard|thinking|tier:simple|...)
#       $2 = (optional) repo slug (owner/repo) for the repository override
# Stdout: integer token budget
#######################################
_get_cost_budget_for_tier() {
	local tier="$1"
	local repo_slug="${2:-}"
	local _conf="${SCRIPT_DIR}/../configs/dispatch-cost-budgets.conf"
	# Defaults match the documented tier sizing (see dispatch-cost-budgets.conf)
	local COST_BUDGET_SIMPLE=20000000
	local COST_BUDGET_STANDARD=40000000
	local COST_BUDGET_THINKING=60000000
	local COST_BUDGET_DEFAULT=40000000
	if [[ -f "$_conf" ]]; then
		# shellcheck source=/dev/null
		source "$_conf"
	fi

	local _override _key _value
	if [[ -n "$repo_slug" ]]; then
		while IFS= read -r _override; do
			_key="${_override%%=*}"
			_value="${_override#*=}"
			case "$_key" in
			COST_BUDGET_SIMPLE) COST_BUDGET_SIMPLE="$_value" ;;
			COST_BUDGET_STANDARD) COST_BUDGET_STANDARD="$_value" ;;
			COST_BUDGET_THINKING) COST_BUDGET_THINKING="$_value" ;;
			COST_BUDGET_DEFAULT) COST_BUDGET_DEFAULT="$_value" ;;
			esac
		done < <(_cost_repo_budget_overrides "$repo_slug" "$COST_BUDGET_SIMPLE" \
			"$COST_BUDGET_STANDARD" "$COST_BUDGET_THINKING" "$COST_BUDGET_DEFAULT")
	fi

	# Strip "tier:" prefix if present
	tier="${tier#tier:}"

	case "$tier" in
	simple) printf '%s' "$COST_BUDGET_SIMPLE" ;;
	standard) printf '%s' "$COST_BUDGET_STANDARD" ;;
	thinking) printf '%s' "$COST_BUDGET_THINKING" ;;
	*) printf '%s' "$COST_BUDGET_DEFAULT" ;;
	esac
	return 0
}

# GH#34598: installation-authenticated REST (pulse App routing) reports private
# org members as CONTRIBUTOR, so association alone dropped every closeout receipt
# and re-charged delivered work. Resolve ambiguous authors of checkpoint
# nominations (closeout markers, signed PR reports) through the collaborator
# permission endpoint; at most 5 distinct logins to bound REST calls.
# Args: repo slug, slurped comments JSON.
# Stdout: JSON array of logins with admin/maintain/write permission.
# Returns 1 on lookup failure (caller fail-open: cannot classify the evidence).
_COST_TRUSTED_ASSOCIATIONS='["OWNER","MEMBER","COLLABORATOR"]'
_COST_SIGNATURE_MARKER='<!-- aidevops:sig -->'
_cost_verified_nominator_logins() {
	local repo_slug="$1" comments_json="$2"
	local logins login permission lookup_rc
	local verified='[]'
	logins=$(printf '%s' "$comments_json" | jq -r --arg sig "$_COST_SIGNATURE_MARKER" --argjson assoc "$_COST_TRUSTED_ASSOCIATIONS" '
		[.[][] | select((.author_association // "NONE") as $a | $assoc | index($a) | not)
		 | select(.body // "" | test("<!-- PARTIAL_PARENT_CLOSEOUT:PR#[0-9]+ -->")
			or (contains($sig) and test("\\bPR #[0-9]+\\b|https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+\\b")))
		 | .user.login // empty] | unique | .[:5][]
	' 2>/dev/null) || return 1
	while IFS= read -r login; do
		[[ "$login" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || continue
		permission=""
		lookup_rc=0
		#aidevops:trust-boundary GH#34598: only an authenticated write-level
		# permission verdict promotes an ambiguous association; a confirmed
		# non-collaborator (404 → none) stays untrusted, uncertainty fails open.
		# Without the shared lookup a 404 is indistinguishable from an outage,
		# so the bare fallback treats any failure as untrusted.
		if declare -F _gh_collaborator_permission_lookup >/dev/null 2>&1; then
			_gh_collaborator_permission_lookup "$repo_slug" "$login" permission || lookup_rc=$?
			[[ "$lookup_rc" -eq 0 ]] || return 1
		else
			permission=$(gh api "repos/${repo_slug}/collaborators/${login}/permission" \
				--jq '.permission // ""' 2>/dev/null) || permission=""
		fi
		case "$permission" in
		admin | maintain | write)
			verified=$(printf '%s' "$verified" | jq -c --arg login "$login" '. + [$login]') || return 1
			;;
		esac
	done <<<"$logins"
	printf '%s' "$verified"
	return 0
}

# Bound aliased GraphQL PR verification batch size (GH#43652).
# Default 40 fits ~100KB / 1 GraphQL point per batch; hard-capped at 50.
_COST_PR_BATCH_DEFAULT=40
_COST_PR_BATCH_MAX=50
_COST_KIND_CLOSEOUT="closeout"
_COST_KIND_REPORT="report"
_COST_DIGITS_RE='^[0-9]+$'
_COST_TYPE_OBJECT="object"
_COST_TYPE_NUMBER="number"

_cost_pr_batch_size() {
	local size="${AIDEVOPS_DISPATCH_COST_PR_BATCH_SIZE:-$_COST_PR_BATCH_DEFAULT}"
	if [[ ! "$size" =~ ^[1-9][0-9]*$ ]]; then
		size="$_COST_PR_BATCH_DEFAULT"
	elif [[ ${#size} -gt ${#_COST_PR_BATCH_MAX} || "$size" -gt "$_COST_PR_BATCH_MAX" ]]; then
		size="$_COST_PR_BATCH_MAX"
	fi
	printf '%s\n' "$size"
	return 0
}

_cost_issue_link_regex() {
	local issue_number="$1"
	printf '(?i)\\b(for|ref|resolves)\\s+#%s([^0-9]|$)' "$issue_number"
	return 0
}

# Extract the latest verified merge epoch and verified cross-referenced PR map
# from the live slurped timeline payload in one jq pass.
# Args: issue number, repo slug, slurped timeline JSON.
# Stdout: JSON {"epoch": <int>, "prs": {"<pr>": <epoch>, ...}}
# Returns 1 on parse failure.
_cost_timeline_checkpoint_summary() {
	local issue_number="$1" repo_slug="$2" timeline_json="$3"
	local link_re
	link_re=$(_cost_issue_link_regex "$issue_number")
	printf '%s' "$timeline_json" | jq -c \
		--arg repo "$repo_slug" --arg link_re "$link_re" \
		--arg t_obj "$_COST_TYPE_OBJECT" --arg t_num "$_COST_TYPE_NUMBER" '
		[.[][]
		 | select(.event == "cross-referenced")
		 | .source.issue
		 | select(.repository.full_name == $repo)
		 | select(([.title, .body] | map(. // empty) | join("\n")) | test($link_re))
		 | select((.pull_request.merged_at // "") != "")
		 | {
			epoch: (.pull_request.merged_at | fromdateiso8601),
			pr: (if ((.pull_request | type) == $t_obj) and ((.number | type) == $t_num)
				then (.number | tostring) else null end)
		   }] as $hits
		| {
			epoch: ([$hits[].epoch] | max // 0),
			prs: (reduce ($hits[] | select(.pr != null)) as $h ({};
				if (.[$h.pr] // 0) < $h.epoch then .[$h.pr] = $h.epoch else . end))
		  }
	' 2>/dev/null
	return $?
}

# Validate and evaluate one GraphQL PR batch response against repository
# identity, issue linkage and live merge timestamp. Only confirmed per-alias
# NOT_FOUND errors are accepted alongside partial data; any other error marks
# the batch unusable so the caller falls back to REST.
# Args: response JSON, batch meta JSON, repo slug, issue number, graphql exit code.
_cost_eval_pr_batch_graphql_json() {
	local response="$1" meta_json="$2" repo_slug="$3" issue_number="$4" graphql_rc="$5"
	local link_re
	link_re=$(_cost_issue_link_regex "$issue_number")
	printf '%s' "$response" | jq -c \
		--argjson meta "$meta_json" --arg repo "$repo_slug" \
		--arg link_re "$link_re" --argjson graphql_rc "$graphql_rc" \
		--arg t_obj "$_COST_TYPE_OBJECT" --arg t_num "$_COST_TYPE_NUMBER" \
		--arg k_closeout "$_COST_KIND_CLOSEOUT" '
		"invalid" as $st_bad | "verified" as $st_ok | "missing" as $st_miss
		| if (type != $t_obj) or ((.data.repository | type) != $t_obj) then
			{usable: 0}
		else
			.data.repository as $r
			| (.errors // []) as $errs
			| ($meta | map(.alias)) as $aliases
			| if (all($meta[]; .alias as $a | $r | has($a)) | not)
				or (($errs | type) != "array")
				or (($graphql_rc != 0) and (($errs | length) == 0))
				or (all($errs[];
					(type == $t_obj)
					and (.type == "NOT_FOUND")
					and ((.path | type) == "array")
					and ((.path | length) == 2)
					and (.path[0] == "repository")
					and ((.path[1] | type) == "string")
					and (.path[1] as $a | (($aliases | index($a)) != null) and ($r[$a] == null))) | not) then
				{usable: 0}
			else
				[$meta[] as $m
				 | $r[$m.alias] as $pr
				 | if $pr == null then
					{kind: $m.kind, pr: $m.pr, status: $st_miss}
				   elif (($pr | type) != $t_obj)
					or (($pr.number != null) and ($pr.number != $m.pr))
					or (($pr.baseRepository != null) and (($pr.baseRepository | type) != $t_obj)) then
					{kind: $m.kind, pr: $m.pr, status: $st_bad}
				   elif (($pr.baseRepository.nameWithOwner // "") != $repo) then
					{kind: $m.kind, pr: $m.pr, status: "unmatched"}
				   elif ((([$pr.title, $pr.body] | map(. // empty) | join("\n"))
					| test($link_re)) | not) then
					{kind: $m.kind, pr: $m.pr, status: "unmatched"}
				   elif (($pr.mergedAt // "") == "") then
					{kind: $m.kind, pr: $m.pr, status: "unmerged"}
				   else
					(try ($pr.mergedAt | fromdateiso8601) catch null) as $epoch
					| if ($epoch | type) == $t_num then
						{kind: $m.kind, pr: $m.pr, status: $st_ok, epoch: $epoch}
					  else
						{kind: $m.kind, pr: $m.pr, status: $st_bad}
					  end
				   end] as $rows
				| {
					usable: 1,
					closeout_failed: (if any($rows[]; .kind == $k_closeout
						and (.status == $st_miss or .status == $st_bad)) then 1 else 0 end),
					verified: [$rows[] | select(.status == $st_ok)
						| "\(.kind) \(.pr) \(.epoch)"]
				  }
			end
		end
	' 2>/dev/null
	return $?
}

# Strip padding and bound significant digits before comparing with GraphQL's
# signed Int maximum. Write to the caller's local variable without a subshell.
_cost_normalize_pr_number() {
	local raw="$1" dest="$2"
	[[ "$raw" =~ ^0*([1-9][0-9]{0,9})$ ]] || return 1
	[[ "${BASH_REMATCH[1]}" -le 2147483647 ]] || return 1
	printf -v "$dest" '%s' "${BASH_REMATCH[1]}"
	return 0
}

# Verify one bounded batch of candidate PRs through aliased GraphQL reads
# (GH#43652). Fetches live title/body/mergedAt/baseRepository on every call so
# edited, unmerged or unrelated PRs cannot create stale budget resets.
# Args: issue number, repo slug, "kind:pr" items...
# Stdout: "<kind> <pr> <epoch>" lines for verified PRs.
# Returns: 0 = verified batch, 1 = GraphQL unavailable (fall back to REST),
#          2 = confirmed missing/invalid required closeout PR (caller fail-open).
_cost_verify_pr_batch_graphql() {
	local issue_number="$1" repo_slug="$2"
	shift 2
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	[[ "$#" -gt 0 ]] || return 0

	local owner="${repo_slug%%/*}" name="${repo_slug#*/}"
	local fields="" meta_items="" item kind pr pr_num alias idx=0
	for item in "$@"; do
		kind="${item%%:*}"
		pr="${item#*:}"
		[[ "$kind" == "$_COST_KIND_CLOSEOUT" || "$kind" == "$_COST_KIND_REPORT" ]] || continue
		if ! _cost_normalize_pr_number "$pr" pr_num; then
			[[ "$kind" == "$_COST_KIND_REPORT" ]] && continue
			return 2
		fi
		alias="p${idx}"
		fields+=" ${alias}:pullRequest(number:${pr_num}){number title body mergedAt baseRepository{nameWithOwner}}"
		if [[ -n "$meta_items" ]]; then
			meta_items+=","
		fi
		meta_items+="{\"alias\":\"${alias}\",\"kind\":\"${kind}\",\"pr\":${pr_num}}"
		idx=$((idx + 1))
	done
	[[ "$idx" -gt 0 ]] || return 0

	local query meta_json="[${meta_items}]"
	# shellcheck disable=SC2016  # GraphQL variable syntax must remain literal
	query='query($owner:String!,$name:String!){rateLimit{cost} repository(owner:$owner,name:$name){'"${fields}"'}}'

	local response="" graphql_rc=0
	response=$(AIDEVOPS_GH_GRAPHQL_COST_FROM_RESPONSE=1 \
		AIDEVOPS_GH_ROUTE_DECISION="dispatch-cost-pr-batch-exact-cost" \
		gh api graphql -f owner="$owner" -f name="$name" -f query="$query" 2>/dev/null) || graphql_rc=$?
	[[ -n "$response" ]] || return 1

	local parsed="" usable="" closeout_failed=""
	parsed=$(_cost_eval_pr_batch_graphql_json "$response" "$meta_json" \
		"$repo_slug" "$issue_number" "$graphql_rc") || return 1
	usable=$(printf '%s' "$parsed" | jq -r '.usable' 2>/dev/null) || return 1
	[[ "$usable" == "1" ]] || return 1
	closeout_failed=$(printf '%s' "$parsed" | jq -r '.closeout_failed' 2>/dev/null) || return 1
	[[ "$closeout_failed" == "1" ]] && return 2
	printf '%s' "$parsed" | jq -r '.verified[]' 2>/dev/null || return 1
	return 0
}

# REST fallback for verifying a batch of candidate PRs when GraphQL is
# unavailable or unsupported. Preserves fail-open on missing/invalid closeout
# PRs and skip-on-error for optional prose report PRs.
# Args: issue number, repo slug, "kind:pr" items...
# Stdout: "<kind> <pr> <epoch>" lines for verified PRs.
_cost_verify_pr_batch_rest() {
	local issue_number="$1" repo_slug="$2"
	shift 2
	local link_re item kind pr_number pr_json merge_epoch
	link_re=$(_cost_issue_link_regex "$issue_number")
	for item in "$@"; do
		kind="${item%%:*}"
		if ! _cost_normalize_pr_number "${item#*:}" pr_number; then
			[[ "$kind" == "$_COST_KIND_REPORT" ]] && continue
			return 1
		fi
		if ! pr_json=$(gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null); then
			[[ "$kind" == "$_COST_KIND_REPORT" ]] && continue
			return 1
		fi
		if ! merge_epoch=$(printf '%s' "$pr_json" | jq -r --arg repo "$repo_slug" --arg link_re "$link_re" '
			select(.base.repo.full_name == $repo)
			| select(([.title, .body] | map(. // empty) | join("\n")) | test($link_re))
			| .merged_at // empty | fromdateiso8601
		' 2>/dev/null); then
			[[ "$kind" == "$_COST_KIND_REPORT" ]] && continue
			return 1
		fi
		if [[ "$merge_epoch" =~ ^[0-9]+$ ]]; then
			printf '%s %s %s\n' "$kind" "$pr_number" "$merge_epoch"
		fi
	done
	return 0
}

# Verify candidate PRs by reusing live timeline matches first, then fetching
# remaining PRs in bounded GraphQL batches with REST fallback (GH#43652).
# Args: issue number, repo slug, candidate lines ("kind pr"), timeline PR map JSON.
# Stdout: "<kind> <pr> <epoch>" lines for verified PRs.
# Returns 1 on required closeout failure or parse error.
_cost_verify_pr_candidates() {
	local issue_number="$1" repo_slug="$2" candidates="$3" timeline_prs_json="${4:-}"
	[[ -n "$timeline_prs_json" ]] || timeline_prs_json='{}'
	local batch_size
	batch_size=$(_cost_pr_batch_size)

	local plan_lines="" line tag rest
	plan_lines=$(printf '%s\n' "$candidates" | jq -Rr \
		--argjson known "$timeline_prs_json" \
		--arg k_closeout "$_COST_KIND_CLOSEOUT" --arg k_report "$_COST_KIND_REPORT" \
		--arg digits_re "$_COST_DIGITS_RE" --arg t_num "$_COST_TYPE_NUMBER" '
		select(length > 0)
		| split(" ")
		| select(length == 2 and (.[0] == $k_closeout or .[0] == $k_report)
			and (.[1] | test($digits_re)))
		| .[0] as $kind | .[1] as $pr
		| if ($known[$pr] | type) == $t_num then
			"v \($kind) \($pr) \($known[$pr])"
		  else
			"f \($kind):\($pr)"
		  end
	' 2>/dev/null) || return 1

	local -a fetch_items=()
	local verified_out=""
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		tag="${line%% *}"
		rest="${line#* }"
		if [[ "$tag" == "v" ]]; then
			verified_out+="${rest}"$'\n'
		elif [[ "$tag" == "f" ]]; then
			fetch_items+=("$rest")
		fi
	done <<<"$plan_lines"

	local total="${#fetch_items[@]}" idx=0 graphql_ok=1 batch_out="" batch_rc=0
	while [[ "$idx" -lt "$total" ]]; do
		local -a batch=("${fetch_items[@]:$idx:$batch_size}")
		batch_out=""
		batch_rc=0
		if [[ "$graphql_ok" -eq 1 ]]; then
			batch_out=$(_cost_verify_pr_batch_graphql "$issue_number" "$repo_slug" "${batch[@]}") || batch_rc=$?
			case "$batch_rc" in
			0)
				if [[ -n "$batch_out" ]]; then
					verified_out+="${batch_out}"$'\n'
				fi
				idx=$((idx + batch_size))
				continue
				;;
			2)
				return 1
				;;
			*)
				graphql_ok=0
				;;
			esac
		fi
		batch_out=$(_cost_verify_pr_batch_rest "$issue_number" "$repo_slug" "${batch[@]}") || return 1
		if [[ -n "$batch_out" ]]; then
			verified_out+="${batch_out}"$'\n'
		fi
		idx=$((idx + batch_size))
	done

	printf '%s' "$verified_out"
	return 0
}

# GH#34248: GitHub can omit cross-reference events for delivered partial PRs.
# Closeout markers supply candidates only; verify each PR through live GitHub
# PR data (timeline reuse + bounded GraphQL batches with REST fallback,
# GH#43652) before treating its actual merge time as a checkpoint. Never reset
# from prose alone.
# Args: issue number, repo slug, slurped comments JSON.
# Stdout: JSON with latest verified merge epoch and verified closeout PRs.
# Returns 1 on fetch/parse failure.
_cost_checkpoint_from_closeouts() {
	local issue_number="$1" repo_slug="$2" comments_json="$3"
	# Delivered checkpoints start a new spend window, not a lifetime budget.
	# Reference creation time is not merge time; unrelated PRs cannot reset spend.
	local timeline_json timeline_summary checkpoint_epoch timeline_prs_json
	timeline_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/timeline" \
		--method GET -f per_page=100 --paginate --slurp 2>/dev/null) || return 1
	timeline_summary=$(_cost_timeline_checkpoint_summary "$issue_number" "$repo_slug" \
		"$timeline_json") || return 1
	checkpoint_epoch=$(printf '%s' "$timeline_summary" | jq -r '.epoch' 2>/dev/null) || return 1
	[[ "$checkpoint_epoch" =~ ^[0-9]+$ ]] || return 1
	timeline_prs_json=$(printf '%s' "$timeline_summary" | jq -c '.prs' 2>/dev/null) || return 1

	# GH#34342: continuation workers often report merged checkpoints only as
	# "PR #N" prose in their signed comments, with neither timeline events nor a
	# closeout marker. Those mentions are candidates only (at most the three
	# highest numbers, to bound lookups); unlike closeouts, an unreadable or
	# non-PR mention is skipped rather than failing the whole aggregation.
	local candidates trusted_logins verified_lines=""
	trusted_logins=$(_cost_verified_nominator_logins "$repo_slug" "$comments_json") || return 1
	candidates=$(printf '%s' "$comments_json" | jq -r --arg repo "$repo_slug" --argjson logins "$trusted_logins" \
		--arg sig "$_COST_SIGNATURE_MARKER" --argjson assoc "$_COST_TRUSTED_ASSOCIATIONS" \
		--arg k_closeout "$_COST_KIND_CLOSEOUT" --arg k_report "$_COST_KIND_REPORT" '
		[.[][] | select(((.author_association // "NONE") as $a | $assoc | index($a) != null)
			or ((.user.login // "") as $who | $logins | index($who) != null))
		 | .body // ""] as $trusted
		| ([$trusted[] | scan("<!-- PARTIAL_PARENT_CLOSEOUT:PR#([0-9]+) -->") | .[0] | tonumber]
			| unique) as $closeouts
		| ($closeouts[] | "\($k_closeout) \(.)"),
		  ([$trusted[] | select(contains($sig))
			| select(test("<!-- PARTIAL_PARENT_CLOSEOUT:PR#[0-9]+ -->") | not)
			| (scan("\\bPR #([0-9]+)\\b") | .[0] | tonumber),
			  (scan("https://github\\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([0-9]+)\\b")
				| select(.[0] == $repo) | .[1] | tonumber)]
			| unique - $closeouts | reverse | .[:3][] | "\($k_report) \(.)")
	' 2>/dev/null) || return 1
	if [[ -n "$candidates" ]]; then
		verified_lines=$(_cost_verify_pr_candidates "$issue_number" "$repo_slug" \
			"$candidates" "$timeline_prs_json") || return 1
	fi
	printf '%s\n' "$verified_lines" | jq -Rsc \
		--argjson base_epoch "$checkpoint_epoch" \
		--arg repo "$repo_slug" \
		--argjson logins "$trusted_logins" \
		--arg k_closeout "$_COST_KIND_CLOSEOUT" \
		--arg k_report "$_COST_KIND_REPORT" \
		--arg digits_re "$_COST_DIGITS_RE" '
		[split("\n")[]
		 | select(length > 0)
		 | split(" ")
		 | select(length == 3 and (.[0] == $k_closeout or .[0] == $k_report)
			and (.[1] | test($digits_re)) and (.[2] | test($digits_re)))
		 | {kind: .[0], pr: (.[1] | tonumber), epoch: (.[2] | tonumber)}] as $items
		| {
			epoch: (([$base_epoch] + [$items[].epoch]) | max // 0),
			closeouts: [$items[] | select(.kind == $k_closeout) | {pr, epoch}],
			reports: [$items[] | select(.kind == $k_report) | {pr, epoch}],
			repo: $repo,
			trusted_logins: $logins
		  }
	' || return 1
	return 0
}

#######################################
# Sum token spend across all signature footers in an issue's comments.
# Aggregates ALL workers (no author filter) — the breaker is per-issue,
# not per-runner.
#
# Args: $1 = issue number, $2 = repo slug,
#       $3 = optional issue updatedAt (ISO, e.g. 2026-11-14T12:00:00Z). When
#            valid, a spent|attempts result is cached per issue and reused while
#            updatedAt is unchanged and younger than
#            AIDEVOPS_DISPATCH_COST_CACHE_TTL_SECONDS (default 1800).
# Stdout: "spent_tokens|attempt_count"
# Returns: 0 on success, 1 on fetch/parse failure (caller fail-open)
#######################################
_sum_issue_token_spend() {
	local issue_number="$1"
	local repo_slug="$2"
	local updated_at="${3:-}"

	if [[ ! "$issue_number" =~ ^[0-9]+$ ]] || [[ -z "$repo_slug" ]]; then
		return 1
	fi

	local cache_file=""
	if [[ "$updated_at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]]; then
		cache_file=$(_cost_cache_path "$issue_number" "$repo_slug") || cache_file=""
	fi
	if [[ -n "$cache_file" ]]; then
		local cached
		if cached=$(_cost_cache_read "$cache_file" "$updated_at"); then
			printf '%s\n' "$cached"
			return 0
		fi
	fi

	local result
	result=$(_sum_issue_token_spend_uncached "$issue_number" "$repo_slug") || return 1
	[[ -n "$cache_file" ]] && _cost_cache_write "$cache_file" "$updated_at" "$result"
	printf '%s\n' "$result"
	return 0
}

#######################################
# Cache file path for an issue: <state>/dispatch-cost-cache/<owner>__<repo>/<issue>
# Args: $1 = issue number, $2 = repo slug
# Returns: 1 when the slug has unsafe characters.
#######################################
_cost_cache_path() {
	local issue_number="$1"
	local repo_slug="$2"
	local repo_dir="${repo_slug//\//__}"
	if [[ ! "$repo_dir" =~ ^[A-Za-z0-9_.-]+$ ]]; then
		return 1
	fi
	printf '%s/dispatch-cost-cache/full-v1/%s/%s\n' \
		"${AIDEVOPS_STATE_DIR:-$HOME/.aidevops/state}" "$repo_dir" "$issue_number"
	return 0
}

#######################################
# Print cached "spent|attempts" when the entry matches updatedAt and is fresh.
# Args: $1 = cache file, $2 = updatedAt
# Returns: 0 on hit, 1 on any miss/invalid entry.
#######################################
_cost_cache_read() {
	local cache_file="$1"
	local updated_at="$2"
	[[ -f "$cache_file" ]] || return 1

	if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
		# shellcheck source=portable-stat.sh
		source "${SCRIPT_DIR:-${BASH_SOURCE[0]%/*}}/portable-stat.sh" 2>/dev/null || return 1
	fi

	local ttl="${AIDEVOPS_DISPATCH_COST_CACHE_TTL_SECONDS:-1800}"
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=1800
	local mtime now
	mtime=$(_file_mtime_epoch "$cache_file" 2>/dev/null) || return 1
	[[ "$mtime" =~ ^[0-9]+$ ]] || return 1
	now=$(date +%s)
	if [[ "$mtime" -le 0 || $((now - mtime)) -ge "$ttl" ]]; then
		return 1
	fi

	local line cached_ts cached_val
	IFS= read -r line <"$cache_file" 2>/dev/null || true
	cached_ts="${line%% *}"
	cached_val="${line#* }"
	[[ "$cached_ts" == "$updated_at" ]] || return 1
	[[ "$cached_val" =~ ^[0-9]+\|[0-9]+$ ]] || return 1
	printf '%s' "$cached_val"
	return 0
}

#######################################
# Atomically write "updatedAt spent|attempts". Failures are ignored.
# Args: $1 = cache file, $2 = updatedAt, $3 = spent|attempts
#######################################
_cost_cache_write() {
	local cache_file="$1"
	local updated_at="$2"
	local value="$3"
	[[ "$value" =~ ^[0-9]+\|[0-9]+$ ]] || return 0
	local cache_dir="${cache_file%/*}"
	mkdir -p "$cache_dir" 2>/dev/null || return 0
	local tmp_file
	tmp_file=$(mktemp "${cache_dir}/.tmp.XXXXXX" 2>/dev/null) || return 0
	if printf '%s %s\n' "$updated_at" "$value" >"$tmp_file" 2>/dev/null; then
		mv -f "$tmp_file" "$cache_file" 2>/dev/null || rm -f "$tmp_file"
	else
		rm -f "$tmp_file"
	fi
	return 0
}

#######################################
# Uncached aggregation (fetch comments, verify closeouts, sum footers).
# Args: $1 = issue number, $2 = repo slug
#######################################
_sum_issue_token_spend_uncached() {
	local issue_number="$1"
	local repo_slug="$2"

	local comments_json
	comments_json=$(dispatch_comment_thread_fetch "$repo_slug" "$issue_number" 2>/dev/null) || return 1
	if [[ -z "$comments_json" || "$comments_json" == "null" ]]; then
		return 1
	fi

	local checkpoint_data
	checkpoint_data=$(_cost_checkpoint_from_closeouts "$issue_number" "$repo_slug" \
		"$comments_json") || return 1

	_cost_spend_from_comments "$comments_json" "$checkpoint_data" || return 1
	return 0
}

# Aggregate fetched comments against verified checkpoint data, without API calls.
# Args: slurped comments JSON, checkpoint JSON. Stdout: spent_tokens|attempt_count.
# Returns 1 on parse failure or malformed output (caller fail-open).
# Interactive footers are maintainer activity, not worker spend (GH#20047).
# Ops audit-trail footers describe the posting session, not an attempt (GH#43526).
# Approvals and merged checkpoints reset the window, preventing immediate re-trips.
# Footer shapes include "spent 4m and 30,000 tokens" and "has used N tokens";
# the running "N total tokens on this issue" aggregate is never matched.
# GH#34342: resumed-session footers are cumulative. Overlapping implied session
# starts with nondecreasing counters count only increments; pre-window footers
# and merge-adjacent delivery reports supply baselines, never new window spend.
# GH#43703: an in-window footer whose session started before the reset
# (post-merge report or closing-comment copy of the delivering attempt) seeds a
# baseline charged only its post-reset time share; exact timed footer copies,
# from any poster, never add spend or attempts.
_cost_spend_from_comments() {
	local comments_json="$1" checkpoint_data="$2"
	local records
	records=$(printf '%s' "$comments_json" | jq -c --arg sig "$_COST_SIGNATURE_MARKER" --argjson checkpoint "$checkpoint_data" \
		--arg rearm "<!-- aidevops:terminal-blocker-rearmed key=" '
		def epoch: try ((.created_at // "") | fromdateiso8601) catch 0;
		# Durations are truncated to their smallest displayed unit
		# (_format_duration drops minutes once days are shown).
		def duration:
			if test("^[0-9]+[dhms]( [0-9]+[dhms])*$") then
				{secs: ([scan("([0-9]+)([dhms])")
					| (.[0] | tonumber) * ({"d": 86400, "h": 3600, "m": 60, "s": 1}[.[1]])] | add),
				 res: (if test("d") then 3600 elif test("[hm]") then 60 else 1 end)}
			else null end;
		120 as $slack
		| [.[][]] as $all
		| ($all | map(select(
				((.body // "") | contains("<!-- aidevops-signed-approval -->"))
				or ((.body // "") | contains("<!-- cost-circuit-breaker:reset"))
			) | epoch) + [$checkpoint.epoch] | max // 0) as $reset_epoch
		| [$all[]
			| select((.body // "") | contains("with the user in an interactive session") | not)
			# GH#40366: terminal-blocker re-arm receipts are runtime bookkeeping
			# posted from whichever session ran recovery. Their signature footer
			# carries the whole posting session usage (observed: 18.3M tokens on
			# #40029), which is not worker spend on this issue.
			| select((.body // "") | test("(^|\\n)" + $rearm) | not)
			# GH#43526: an ops audit-trail comment (body opens with marker lines
			# then <!-- ops:start) is runtime bookkeeping: interactive claims,
			# runtime verification, hold scopes, recovery receipts. Its footer
			# describes whichever session posted it, which is often a long
			# maintainer or misdetected session typed "headless worker" (public
			# sample: frozen 87,688-token sessions across 10h to 2d 12h on claim
			# comments), not a worker attempt. It may seed a resumed-session
			# baseline but never adds spend or attempts.
			| (.body // "" | test("^\\s*(<!--[^\\n]*-->[ \\t]*\\r?\\n\\s*)*<!-- ops:start")) as $ops
			| epoch as $t
			# GH#39969: signed reports can be the only evidence of a merged
			# checkpoint (URL rather than PR #N). A report posted near its
			# verified merge is a baseline just like a copied closeout receipt.
			| (.body // "") as $body
			| (.author_association == "OWNER" or .author_association == "MEMBER"
				or .author_association == "COLLABORATOR"
				or ((.user.login // "") as $who | ($checkpoint.trusted_logins // []) | index($who) != null)) as $trusted
			| ([$body | (scan("\\bPR #([0-9]+)\\b") | .[0] | tonumber),
				(scan("https://github\\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([0-9]+)\\b")
				 | select(.[0] == $checkpoint.repo) | .[1] | tonumber)]) as $mentions
			| ($trusted and ($body | contains($sig))
				and any(($checkpoint.reports // [])[]; .pr as $pr
					| ($mentions | index($pr)) != null and $t >= .epoch and $t <= .epoch + $slack)) as $report
			| (($body | test("<!-- PARTIAL_PARENT_CLOSEOUT:PR#[0-9]+ -->")) or $report) as $receipt
			# GH#34510: a trusted receipt posted within posting slack of its
			# verified merge supplies a cumulative session baseline, never spend.
			# Delayed copies cannot reliably identify the original session start.
			| select($report or $receipt == false or ($trusted and
				([(.body // "" | scan("<!-- PARTIAL_PARENT_CLOSEOUT:PR#([0-9]+) -->")
					| .[0] | tonumber)] as $prs
				 | any($checkpoint.closeouts[]; .pr as $pr
					| ($prs | index($pr)) != null and $t >= .epoch and $t <= .epoch + $slack))))
			| (.user.login // "") as $who
			| ((.body // "") | contains("<!-- aidevops:usage:full-v1 -->")) as $full
			| (.body // "")
			| match("(spent|has used) (?:(.*) and )?([0-9,]+) tokens"; "g")
			| (.captures[2].string | gsub(","; "")) as $raw
			| select($raw | test("^[0-9]+$"))
			| (.captures[1].string // "") as $dur_text
			| ($dur_text | duration) as $dur
			| (if $dur != null and $who != "" and $t > 0 then
				{lo: ($t - $dur.secs - $dur.res - $slack), hi: ($t - $dur.secs + $slack)}
				else null end) as $session
			| {t: $t, who: $who, full: $full, tok: ($raw | tonumber),
			   inwin: ($receipt == false and $ops == false
				and (($reset_epoch == 0) or ($t > $reset_epoch))),
			   # GH#43703: the session began before the reset (latest bound).
			   prestart: ($reset_epoch > 0 and $session != null and $session.hi <= $reset_epoch),
			   post: ($t - $reset_epoch), secs: ($dur.secs // 0),
			   fp: "\($raw)|\($dur_text)|\($full)",
			   session: $session}]
	' 2>/dev/null) || return 1

	_cost_reduce_footer_records "$records" || return 1
	return 0
}

# Reduce footer records (from _cost_spend_from_comments) to spent|attempts.
# GH#34342: footers from one resumed session (same poster and unit, overlapping
# implied starts, nondecreasing counters) count only their increments.
# GH#43703: a session that began before the reset (the delivering attempt's
# post-merge report, or a merge-pass closing comment copying the merged PR
# summary footer) is mostly pre-window spend. Durations are attempt-scoped and
# copies keep their original, shorter duration, so the implied start never
# precedes the true one. Its first in-window footer seeds the baseline and is
# charged only the share of the session elapsed after the reset; later footers
# add increments. Exact timed footer copies (same count, duration text and
# unit), from any poster, add neither spend nor an attempt; untimed legacy
# footers with equal counts may be distinct attempts and stay counted.
# Args: footer records JSON array. Stdout: spent_tokens|attempt_count.
# Returns 1 on parse failure or malformed output.
_cost_reduce_footer_records() {
	local records="$1"
	local spend_data
	spend_data=$(printf '%s' "$records" | jq -r '
		sort_by(.t)
		| reduce .[] as $f ({chains: [], total: 0, attempts: 0, seen: {}};
			(if $f.session == null then null else
				([.chains | to_entries[] | .value as $c
					| select($c.who == $f.who and $c.full == $f.full and $c.last <= $f.tok
						and $c.lo <= $f.session.hi and $f.session.lo <= $c.hi) | .key]
				 | last) end) as $idx
			| (if $idx != null then $f.tok - .chains[$idx].last
				elif $f.prestart then
					([$f.tok, ($f.tok * $f.post / ([$f.secs, 1] | max) | floor)] | min)
				else $f.tok end) as $inc
			| ($f.session != null and .seen[$f.fp] == true) as $copy
			| (if $f.session == null then .
				elif $idx == null then .chains += [$f.session + {who: $f.who, full: $f.full, last: $f.tok}]
				else .chains[$idx] = ($f.session + {who: $f.who, full: $f.full, last: $f.tok}) end)
			| (if $f.session != null then .seen[$f.fp] = true else . end)
			| if $f.inwin and ($copy | not)
				then .total += $inc | .attempts += 1 else . end)
		| "\(.total)|\(.attempts)"
	' 2>/dev/null) || return 1
	if [[ ! "$spend_data" =~ ^[0-9]+\|[0-9]+$ ]]; then
		return 1
	fi

	printf '%s' "$spend_data"
	return 0
}

#######################################
# Check whether a cost-breaker explanatory comment already exists.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#
# Returns:
#   0 = prior cost-circuit-breaker:fired marker found
#   1 = no marker found or comments could not be inspected (fail-open)
#######################################
_issue_has_cost_breaker_comment() {
	local issue_number="$1"
	local repo_slug="$2"

	if [[ ! "$issue_number" =~ ^[0-9]+$ ]] || [[ -z "$repo_slug" ]]; then
		return 1
	fi

	local comments_json
	comments_json=$(dispatch_comment_thread_fetch "$repo_slug" "$issue_number" 2>/dev/null) || return 1
	if [[ -z "$comments_json" || "$comments_json" == "null" ]]; then
		return 1
	fi

	local marker_count
	marker_count=$(printf '%s' "$comments_json" | jq -r '
		(if type == "array" and (.[0]? | type) == "array" then [.[][]]
		elif type == "array" then .
		else [] end)
		| [.[] | select((.body // "") | test("cost-circuit-breaker:fired"))]
		| length
	' 2>/dev/null) || return 1
	if ! [[ "$marker_count" =~ ^[0-9]+$ ]]; then
		return 1
	fi

	if [[ "$marker_count" -gt 0 ]]; then
		return 0
	fi
	return 1
}

#######################################
# Apply cost-breaker side effects: structural block + one explanatory comment.
# The root-cause meta-issue provides the machine-recoverable release path.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = spent (tokens, integer)
#   $4 = budget (tokens, integer)
#   $5 = tier short name (simple|standard|thinking)
#   $6 = attempts count (integer)
#######################################
_apply_cost_breaker_side_effects() {
	local issue_number="$1"
	local repo_slug="$2"
	local spent="$3"
	local budget="$4"
	local tier="$5"
	local attempts="$6"
	# NMR is an external-author trust gate, not a circuit breaker. Preserve any
	# independently valid trust gate while recording the budget stop as lifecycle state.
	# GH#38360: root-cause triage is AI-owned (the meta flow below), so the
	# hold routes to AI recovery; the meta filer adds needs-dependency once linked.
	set_issue_status "$issue_number" "$repo_slug" "blocked" \
		--add-label "${BLOCKED_NEEDS_AI_RECOVERY:-needs-ai-recovery}" 2>/dev/null || true

	local _spent_k=$((spent / 1000))
	local _budget_k=$((budget / 1000))

	local already_commented="false"
	if _issue_has_cost_breaker_comment "$issue_number" "$repo_slug"; then
		already_commented="true"
	fi

	if [[ "$already_commented" != "true" ]]; then
		gh_issue_comment "$issue_number" --repo "$repo_slug" \
			--body "$(aidevops_ops_marker cost-circuit-breaker)"$'\n'"<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- cost-circuit-breaker:fired tier=${tier} spent=${spent} budget=${budget} -->
🛑 **Cost circuit breaker fired** (t2007)

Cumulative spend **${_spent_k}K tokens** across **${attempts}** worker attempt(s) exceeds \`tier:${tier}\` budget of **${_budget_k}K tokens**.
New full-usage footers include cache and reasoning; historical footers remain a lower bound. This is a token-volume fail-safe, not a USD cost limit.

Further automated dispatch is suspended with \`status:blocked\` while a root-cause meta-issue is investigated.

Maintainer review required before further dispatch. Possible causes:
- Brief is unimplementable as written (refine scope or split the task)
- Hidden blocker (missing dependency, environment issue, design conflict)
- Worker stuck in a loop (model can't decompose the task — escalate tier)
- Wrong tier assigned (downgrade a tier:thinking task to standard, or vice versa)

The circuit-breaker meta flow restores \`status:available\` automatically after its fix merges. Manual recovery should requeue only after the root cause is fixed.

_This is the cost-runaway fail-safe from t2007 (paired with t1986 parent-task guard and t2008 stale-recovery escalation)._
<!-- ops:end -->" 2>/dev/null || true
	fi

	# t3076: file root-cause meta-issue with forensics and dispatch a
	# tier:thinking worker against it. Idempotent — second trip on the
	# same original is a no-op. Best-effort: failures are logged but
	# never propagate (status:blocked is canonical; the meta-issue is the
	# self-healing channel).
	local _cb_meta_filer="${SCRIPT_DIR:-${HOME}/.aidevops/agents/scripts}/circuit-breaker-meta-filer.sh"
	if [[ -x "$_cb_meta_filer" ]]; then
		"$_cb_meta_filer" file \
			--issue "$issue_number" --repo "$repo_slug" \
			--breaker cost --tier "$tier" \
			--spent "$spent" --budget "$budget" \
			--failure-count "$attempts" >/dev/null 2>&1 || true
	fi

	return 0
}

#######################################
# Check whether the cost-per-issue circuit breaker should fire for an issue.
#
# Aggregates token spend from all signature footers on the issue's comments
# and compares against the tier-appropriate budget. If over budget, applies
# the side effects (idempotent) and emits the COST_BUDGET_EXCEEDED signal.
#
# Args:
#   $1 = issue number
#   $2 = repo slug
#   $3 = (optional) tier label or short name (default: standard)
#   $4 = (optional) issue_meta_json — used for has-label idempotency check
#
# Stdout: COST_BUDGET_EXCEEDED line on block, nothing on allow.
# Returns:
#   0 = breaker fired (block dispatch)
#   1 = under budget OR aggregation failed (fail-open: allow dispatch)
#
# t2061 audit (2026-04-14):
#
# Error path classification for _check_cost_budget:
#
#   Invalid args (non-numeric issue_number, empty repo_slug):
#     → return 1 (allow dispatch)
#     → FAIL-OPEN INTENTIONAL: guard cannot operate without valid inputs.
#       Cannot enforce a budget we can't identify the issue for.
#
#   _get_cost_budget_for_tier failure or non-numeric budget:
#     → return 1 (allow dispatch)
#     → FAIL-OPEN INTENTIONAL: cannot enforce a budget we can't determine.
#
#   _sum_issue_token_spend failure (gh API error, sed/grep error):
#     → || return 1 (allow dispatch)
#     → FAIL-OPEN INTENTIONAL: cannot enforce a budget we can't measure.
#       Transient GitHub API failures should not permanently block dispatch.
#
#   Non-numeric spent/attempts values from _sum_issue_token_spend:
#     → return 1 (allow dispatch)
#     → FAIL-OPEN INTENTIONAL: defensive guard against malformed aggregation.
#
#   jq label_hit extraction failure (idempotency check on over-budget path):
#     → || label_hit="false" → has_label="false" → side effects re-applied
#     → _apply_cost_breaker_side_effects is idempotent (gh label ops are
#       idempotent), so re-application is harmless.
#     → FAIL-OPEN INTENTIONAL for idempotency check only; the COST_BUDGET_EXCEEDED
#       signal and return 0 (block) still fire correctly.
#
# t2007 design intent: the cost budget is a secondary safety measure for
# runaway spending. Fail-open prevents spending limits from becoming permanent
# dispatch deadlocks. The critical safety gates (parent-task GUARD_UNCERTAIN,
# gh-api-failure GUARD_UNCERTAIN) sit above this function in is_assigned() and
# do not tolerate errors. This is confirmed by the docstring:
# "1 = under budget OR aggregation failed (fail-open: allow dispatch)".
# ALREADY CONFIRMED FAIL-OPEN BY DESIGN — no hardening needed (t2061).
#######################################
_check_cost_budget() {
	local issue_number="$1"
	local repo_slug="$2"
	local tier="${3:-standard}"
	local issue_meta_json="${4:-}"

	if [[ ! "$issue_number" =~ ^[0-9]+$ ]] || [[ -z "$repo_slug" ]]; then
		return 1
	fi

	# GH#29691: assignment inspection can run while completion reconciliation is
	# still removing a task from the dispatch projection.  A completed worker's
	# footer may exceed the budget, but terminal work cannot consume another
	# dispatch and must not be relabelled or spawn a root-cause meta-issue.  Check
	# the metadata already fetched by is_assigned() before the side-effectful cost
	# path.  The direct diagnostic command omits metadata and retains its existing
	# aggregation behaviour.
	if [[ -n "$issue_meta_json" ]] && printf '%s' "$issue_meta_json" |
		jq -e '((.state // "" | ascii_downcase) == "closed") or any(.labels[]?.name; . == "status:done" or . == "status:resolved")' \
			>/dev/null 2>&1; then
		return 1
	fi

	local budget
	budget=$(_get_cost_budget_for_tier "$tier" "$repo_slug")
	if [[ -z "$budget" ]] || ! [[ "$budget" =~ ^[0-9]+$ ]]; then
		return 1
	fi

	local spend_data
	local updated_at=""
	if [[ -n "$issue_meta_json" ]]; then
		updated_at=$(printf '%s' "$issue_meta_json" | jq -r '.updatedAt // ""' 2>/dev/null) || updated_at=""
	fi
	spend_data=$(_sum_issue_token_spend "$issue_number" "$repo_slug" "$updated_at") || return 1

	local spent attempts
	spent="${spend_data%%|*}"
	attempts="${spend_data##*|}"

	if ! [[ "$spent" =~ ^[0-9]+$ ]] || ! [[ "$attempts" =~ ^[0-9]+$ ]]; then
		return 1
	fi

	if [[ "$spent" -le "$budget" ]]; then
		# Under budget — allow dispatch
		return 1
	fi

	local _cost_trip_msg
	_cost_trip_msg="cost-circuit-breaker:fired issue=#${issue_number} repo=${repo_slug} tier=${tier#tier:} spent=${spent} budget=${budget} attempts=${attempts}"
	if [[ -n "${LOGFILE:-}" ]]; then
		printf '[pulse-wrapper] %s\n' "$_cost_trip_msg" >>"$LOGFILE" 2>/dev/null || true
	fi
	local _audit_log_helper="${SCRIPT_DIR:-${HOME}/.aidevops/agents/scripts}/audit-log-helper.sh"
	if [[ -x "$_audit_log_helper" ]]; then
		"$_audit_log_helper" log cost-circuit-breaker "$_cost_trip_msg" >/dev/null 2>&1 || true
	fi

	# Apply the structural block and marker-idempotent diagnostics.
	_apply_cost_breaker_side_effects "$issue_number" "$repo_slug" \
		"$spent" "$budget" "${tier#tier:}" "$attempts"

	# Emit signal for caller pattern matching (mirrors PARENT_TASK_BLOCKED)
	printf 'COST_BUDGET_EXCEEDED (spent=%dK budget=%dK tier=%s attempts=%d)\n' \
		"$((spent / 1000))" "$((budget / 1000))" "${tier#tier:}" "$attempts"
	return 0
}
