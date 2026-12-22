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

# GH#34248: GitHub can omit cross-reference events for delivered partial PRs.
# Closeout markers supply candidates only; verify each PR through REST before
# treating its actual merge time as a checkpoint. Never reset from prose alone.
# Args: issue number, repo slug, slurped comments JSON.
# Stdout: JSON with latest verified merge epoch and verified closeout PRs.
# Returns 1 on fetch/parse failure.
_cost_checkpoint_from_closeouts() {
	local issue_number="$1" repo_slug="$2" comments_json="$3"
	# Delivered checkpoints start a new spend window, not a lifetime budget.
	# Reference creation time is not merge time; unrelated PRs cannot reset spend.
	local timeline_json checkpoint_epoch
	timeline_json=$(gh api "repos/${repo_slug}/issues/${issue_number}/timeline" --paginate --slurp 2>/dev/null) || return 1
	checkpoint_epoch=$(printf '%s' "$timeline_json" | jq -r --arg repo "$repo_slug" --arg issue "$issue_number" '
		[.[][]
		 | select(.event == "cross-referenced")
		 | .source.issue
		 | select(.repository.full_name == $repo)
		 | select(((.title // "") + "\n" + (.body // ""))
			| test("(?i)\\b(for|ref|resolves)\\s+#" + $issue + "([^0-9]|$)"))
		 | .pull_request.merged_at // empty
		 | fromdateiso8601] | max // 0
	' 2>/dev/null) || return 1

	# GH#34342: continuation workers often report merged checkpoints only as
	# "PR #N" prose in their signed comments, with neither timeline events nor a
	# closeout marker. Those mentions are candidates only (at most the three
	# highest numbers, to bound REST calls); unlike closeouts, an unreadable or
	# non-PR mention is skipped rather than failing the whole aggregation.
	local candidates kind pr_number pr_json merge_epoch trusted_logins
	local verified_closeouts='[]' verified_reports='[]'
	trusted_logins=$(_cost_verified_nominator_logins "$repo_slug" "$comments_json") || return 1
	candidates=$(printf '%s' "$comments_json" | jq -r --arg repo "$repo_slug" --argjson logins "$trusted_logins" \
		--arg sig "$_COST_SIGNATURE_MARKER" --argjson assoc "$_COST_TRUSTED_ASSOCIATIONS" '
		[.[][] | select(((.author_association // "NONE") as $a | $assoc | index($a) != null)
			or ((.user.login // "") as $who | $logins | index($who) != null))
		 | .body // ""] as $trusted
		| ([$trusted[] | scan("<!-- PARTIAL_PARENT_CLOSEOUT:PR#([0-9]+) -->") | .[0] | tonumber]
			| unique) as $closeouts
		| ($closeouts[] | "closeout \(.)"),
		  ([$trusted[] | select(contains($sig))
			| select(test("<!-- PARTIAL_PARENT_CLOSEOUT:PR#[0-9]+ -->") | not)
			| (scan("\\bPR #([0-9]+)\\b") | .[0] | tonumber),
			  (scan("https://github\\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)/pull/([0-9]+)\\b")
				| select(.[0] == $repo) | .[1] | tonumber)]
			| unique - $closeouts | reverse | .[:3][] | "report \(.)")
	' 2>/dev/null) || return 1
	while read -r kind pr_number; do
		[[ "$pr_number" =~ ^[0-9]+$ ]] || continue
		if ! pr_json=$(gh api "repos/${repo_slug}/pulls/${pr_number}" 2>/dev/null); then
			[[ "$kind" == "report" ]] && continue
			return 1
		fi
		if ! merge_epoch=$(printf '%s' "$pr_json" | jq -r --arg repo "$repo_slug" --arg issue "$issue_number" '
			select(.base.repo.full_name == $repo)
			| select(((.title // "") + "\n" + (.body // ""))
				| test("(?i)\\b(for|ref|resolves)\\s+#" + $issue + "([^0-9]|$)"))
			| .merged_at // empty | fromdateiso8601
		' 2>/dev/null); then
			[[ "$kind" == "report" ]] && continue
			return 1
		fi
		if [[ "$merge_epoch" =~ ^[0-9]+$ ]]; then
			if [[ "$kind" == "closeout" ]]; then
				verified_closeouts=$(printf '%s' "$verified_closeouts" | jq -c \
					--argjson pr "$pr_number" --argjson epoch "$merge_epoch" \
					'. + [{pr: $pr, epoch: $epoch}]') || return 1
			else
				verified_reports=$(printf '%s' "$verified_reports" | jq -c \
					--argjson pr "$pr_number" --argjson epoch "$merge_epoch" \
					'. + [{pr: $pr, epoch: $epoch}]') || return 1
			fi
			if [[ "$merge_epoch" -gt "$checkpoint_epoch" ]]; then
				checkpoint_epoch="$merge_epoch"
			fi
		fi
	done <<<"$candidates"
	jq -cn --argjson epoch "$checkpoint_epoch" --argjson closeouts "$verified_closeouts" \
		--argjson reports "$verified_reports" --arg repo "$repo_slug" --argjson logins "$trusted_logins" \
		'{epoch: $epoch, closeouts: $closeouts, reports: $reports, repo: $repo, trusted_logins: $logins}' || return 1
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
_cost_spend_from_comments() {
	local comments_json="$1" checkpoint_data="$2"
	local spend_data
	spend_data=$(printf '%s' "$comments_json" | jq -r --arg sig "$_COST_SIGNATURE_MARKER" --argjson checkpoint "$checkpoint_data" \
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
			| ((.captures[1].string // "") | duration) as $dur
			| {t: $t, who: $who, full: $full, tok: ($raw | tonumber),
			   inwin: ($receipt == false and $ops == false
				and (($reset_epoch == 0) or ($t > $reset_epoch))),
			   session: (if $dur != null and $who != "" and $t > 0 then
				{lo: ($t - $dur.secs - $dur.res - $slack), hi: ($t - $dur.secs + $slack)}
				else null end)}]
		| sort_by(.t)
		| reduce .[] as $f ({chains: [], total: 0, attempts: 0};
			(if $f.session == null then null else
				([.chains | to_entries[] | .value as $c
					| select($c.who == $f.who and $c.full == $f.full and $c.last <= $f.tok
						and $c.lo <= $f.session.hi and $f.session.lo <= $c.hi) | .key]
				 | last) end) as $idx
			| (if $idx == null then $f.tok else $f.tok - .chains[$idx].last end) as $inc
			| (if $f.session == null then .
				elif $idx == null then .chains += [$f.session + {who: $f.who, full: $f.full, last: $f.tok}]
				else .chains[$idx] = ($f.session + {who: $f.who, full: $f.full, last: $f.tok}) end)
			| if $f.inwin then .total += $inc | .attempts += 1 else . end)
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
