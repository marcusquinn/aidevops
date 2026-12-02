#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Pre-ranking holds, consolidated checkpoints and attempt-recency state.
[[ -n "${_PULSE_DISPATCH_CANDIDATES_STATE_LIB_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_CANDIDATES_STATE_LIB_LOADED=1

#######################################
# GH#35038: consolidated issues that the dispatch management-label gate
# (_has_consolidated_label in pulse-dispatch-commit-gates.sh) always rejects
# cost a full 12-21s dispatch_with_dedup attempt every cycle. The pre-ranking
# filter applies that same shared predicate; dispatch_with_dedup keeps the
# gate as defense-in-depth. Candidate JSON carries .body only when the issue
# snapshot fetched it, so a consolidated candidate that has the auto-dispatch
# handoff but no body gets one bounded REST body read. Every read or parse
# failure keeps the candidate (fail-open to the dispatch-time gate).
#######################################
_DISPATCH_CONSOLIDATED_BODY_READ_MAX="${AIDEVOPS_DISPATCH_CONSOLIDATED_BODY_READ_MAX:-5}"
[[ "$_DISPATCH_CONSOLIDATED_BODY_READ_MAX" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_BODY_READ_MAX=5
_DISPATCH_CONSOLIDATED_ATTENTION_MAX="${AIDEVOPS_DISPATCH_CONSOLIDATED_ATTENTION_MAX:-3}"
[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_MAX" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_ATTENTION_MAX=3
_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS="${AIDEVOPS_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS:-21600}"
[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS" =~ ^[0-9]+$ ]] || _DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS=21600
_DISPATCH_CONSOLIDATED_ATTENTION_MARKER="aidevops:consolidated-checkpoint-attention"
# jq: true when the candidate's labels contain $label (object or string names).
# shellcheck disable=SC2016  # $label is jq program syntax, not a shell expansion
_DISPATCH_HAS_LABEL_JQ='((.labels // []) | map(.name? // .) | index($label)) != null'

# Runner-local stamp path for the consolidated checkpoint attention lookup.
_dispatch_consolidated_attention_stamp_path() {
	local repo="$1" issue="$2"
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s/.aidevops/logs/dispatch-consolidated-attention/%s--%s--%s\n' \
		"$HOME" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# Returns 0 while this issue's attention lookup ran within the TTL (skip it).
_dispatch_consolidated_attention_fresh() {
	local repo="$1" issue="$2"
	local stamp_file='' stamp='' now=''
	[[ "$_DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS" -gt 0 ]] || return 0
	stamp_file=$(_dispatch_consolidated_attention_stamp_path "$repo" "$issue") || return 0
	[[ -f "$stamp_file" && ! -L "$stamp_file" ]] || return 1
	read -r stamp <"$stamp_file" || return 1
	now=$(date +%s)
	[[ "$stamp" =~ ^[0-9]+$ ]] && ((now >= stamp && now - stamp < _DISPATCH_CONSOLIDATED_ATTENTION_TTL_SECONDS)) && return 0
	return 1
}

#######################################
# Surface one stranded draft checkpoint on a consolidated issue that lost its
# auto-dispatch handoff (GH#35038). Posts at most one trusted attention comment
# per draft PR head; it never changes labels (auto-dispatch is not re-added),
# assignees or PR state, and never dispatches. A runner-local TTL stamp bounds
# the PR/comment lookups to one per issue per TTL (the caller checks it with
# _dispatch_consolidated_attention_fresh). Best-effort: all output goes to
# LOGFILE so the caller's candidate JSON stdout stays clean.
# Arguments: repo slug, issue number
#######################################
_dispatch_consolidated_checkpoint_attention() {
	local repo="$1" issue="$2"
	local stamp_file='' prs='' draft='' pr='' head='' key=''
	local comments='' body='' ref_pattern='' seen_rc=0
	stamp_file=$(_dispatch_consolidated_attention_stamp_path "$repo" "$issue") || return 0
	prs=$(gh pr list --repo "$repo" --state open --search "#${issue} draft:true" \
		--json number,title,body,isDraft,headRefOid --limit 20 2>/dev/null) || return 0
	# Same explicit-reference rule as the dispatch draft-checkpoint lookup:
	# bare prose mentions are context, not checkpoint ownership.
	ref_pattern="([^[:alnum:]_]|^)((close[sd]?|fix(e[sd])?|resolve[sd]?|for|refs?):?[[:space:]]+([a-zA-Z0-9._-]+/[a-zA-Z0-9._-]+)?#${issue}|GH#${issue})([^[:alnum:]_]|$)"
	draft=$(jq -r --arg pattern "$ref_pattern" '
		[.[]? | select(.isDraft == true and ((.headRefOid // "") | test("^[0-9a-fA-F]{40,64}$")) and
			(((.title // "") | test($pattern; "i")) or ((.body // "") | test($pattern; "i"))))]
		| .[0] // empty | "\(.number) \(.headRefOid)"' <<<"$prs" 2>/dev/null) || return 0
	if [[ -n "$draft" ]]; then
		read -r pr head <<<"$draft"
		[[ "$pr" =~ ^[1-9][0-9]*$ && "$head" =~ ^[0-9a-fA-F]{40,64}$ ]] || return 0
		key="${_DISPATCH_CONSOLIDATED_ATTENTION_MARKER} pr=${pr} head=${head}"
		comments=$(gh api --paginate "repos/${repo}/issues/${issue}/comments?per_page=100" 2>/dev/null) || return 0
		# GH#38021: App installation reads report a private organization member
		# as CONTRIBUTOR, so resolve the author's write permission when possible.
		if declare -F _gh_keyed_comment_has_write_author >/dev/null 2>&1; then
			_gh_keyed_comment_has_write_author "$repo" "$comments" "$key" || seen_rc=$?
		else
			jq -se --arg key "$key" 'flatten | any(.[];
				((.author_association // "") as $a | $a == "OWNER" or $a == "MEMBER" or $a == "COLLABORATOR") and
				((.body // "") | contains($key)))' <<<"$comments" >/dev/null 2>&1 || seen_rc=1
		fi
		if [[ "$seen_rc" -eq 0 ]]; then
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_EXISTS #${issue} (${repo}) draft PR #${pr} head=${head}" >>"$LOGFILE"
		elif [[ "$seen_rc" -ne 1 ]]; then
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_UNVERIFIED #${issue} (${repo}) draft PR #${pr} head=${head} — author write access unconfirmed; not posting this TTL" >>"$LOGFILE"
		else
			body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
<!-- ${key} -->
CONSOLIDATED_CHECKPOINT_ATTENTION pr=${pr} head=${head}

This \`consolidated\` issue has no \`auto-dispatch\` label while draft PR #${pr} remains open at head \`${head}\`. The dispatch management-label gate rejects consolidated issues without the explicit \`auto-dispatch\` handoff, so Pulse skips this issue during candidate enumeration and nothing resumes or retires the checkpoint automatically. This record changes no labels and grants no continuation or approval.

Next action for the brief owner (write access required), one of:

1. If this is the canonical consolidated spec (its body keeps the \`_Supersedes #N — this issue is the consolidated spec._\` line) and work should continue, re-add \`auto-dispatch\`; ordinary draft-checkpoint handling then resumes.
2. Recover or finish the exact draft head through the guarded continuation workflow in \`reference/checkpoint-revision-recovery.md\`.
3. If the work landed elsewhere or is no longer planned, close draft PR #${pr} and this issue with a pointer to the verified outcome.

Posted once per draft PR head.
<!-- ops:end -->"
			gh api "repos/${repo}/issues/${issue}/comments" --method POST --raw-field body="$body" >/dev/null 2>&1 || {
				echo "[pulse-wrapper] Dispatch enumeration: consolidated checkpoint attention post failed for #${issue} (${repo}) draft PR #${pr}; retrying next cycle" >>"$LOGFILE"
				return 0
			}
			echo "[pulse-wrapper] Dispatch enumeration: CONSOLIDATED_CHECKPOINT_ATTENTION_POSTED #${issue} (${repo}) draft PR #${pr} head=${head}" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_consolidated_checkpoint_attention_posted"
		fi
	fi
	mkdir -p "${stamp_file%/*}" 2>/dev/null || return 0
	date +%s >"$stamp_file" 2>/dev/null || true
	return 0
}

#######################################
# Enumeration filter: drop consolidated candidates that dispatch_with_dedup
# would always reject, logging one summary line per repository (GH#35038).
# Stranded draft checkpoints on excluded issues without auto-dispatch are
# surfaced through _dispatch_consolidated_checkpoint_attention.
#
# Arguments: repo slug, candidates JSON array
# Stdout: filtered JSON array (input unchanged when nothing is consolidated)
#######################################
_dispatch_filter_consolidated_candidates() {
	local repo_slug="$1" candidates_json="$2"
	local auto_label="${_PULSE_DISPATCH_AUTO_LABEL:-auto-dispatch}"
	local candidate='' meta='' issue='' body='' skipped='' filtered=''
	local body_reads=0 attention_checks=0
	local -a stranded=()
	if ! declare -F _has_consolidated_label >/dev/null 2>&1 ||
		! jq -e --arg label consolidated "any(.[]?; ${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidates_json" >/dev/null 2>&1; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	while IFS= read -r candidate; do
		issue=$(jq -r '.number // ""' <<<"$candidate" 2>/dev/null) || continue
		[[ "$issue" =~ ^[1-9][0-9]*$ ]] || continue
		meta="$candidate"
		if jq -e --arg label "$auto_label" "(has(\"body\") | not) and (${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidate" >/dev/null 2>&1; then
			# Only a canonical body marker can make this one dispatchable.
			[[ "$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
			((body_reads < _DISPATCH_CONSOLIDATED_BODY_READ_MAX)) || continue
			body_reads=$((body_reads + 1))
			body=$(gh api "repos/${repo_slug}/issues/${issue}" --jq '.body // ""' 2>/dev/null) || continue
			meta=$(jq -c --arg body "$body" '. + {body: $body}' <<<"$candidate" 2>/dev/null) || continue
		fi
		_has_consolidated_label "$meta" || continue
		skipped="${skipped:+${skipped},}${issue}"
		if ! jq -e --arg label "$auto_label" "$_DISPATCH_HAS_LABEL_JQ" <<<"$candidate" >/dev/null 2>&1; then
			stranded+=("$issue")
			# Stranded without auto-dispatch: age it so the AI brief owner sees it even with no draft PR.
			bash "${_PULSE_DISPATCH_LIB_DIR:-${SCRIPT_DIR:-.}}/dispatch-exclusion-age-helper.sh" note "$repo_slug" "$issue" consolidated_stranded >/dev/null 2>&1 || true
		else
			# t19178: age auto-dispatch exclusions so persistent ones reach the AI brief owner.
			bash "${_PULSE_DISPATCH_LIB_DIR:-${SCRIPT_DIR:-.}}/dispatch-exclusion-age-helper.sh" note "$repo_slug" "$issue" consolidated >/dev/null 2>&1 || true
		fi
	done < <(jq -c --arg label consolidated ".[]? | select(${_DISPATCH_HAS_LABEL_JQ})" <<<"$candidates_json" 2>/dev/null)
	if [[ -z "$skipped" ]]; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	if ! filtered=$(jq -c --arg skipped "$skipped" \
		'($skipped | split(",") | map(tonumber)) as $excluded | map(select((.number as $n | $excluded | index($n)) == null) | del(.body))' \
		<<<"$candidates_json" 2>/dev/null); then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	echo "[pulse-wrapper] Dispatch enumeration: ${repo_slug} consolidated management-label gate skipped #${skipped//,/ #} (blocked:consolidated would always reject; GH#35038)" >>"$LOGFILE"
	# GH#37600: count each excluded candidate, not each repository pass, so the
	# counter is comparable with the dispatch-time blocked:consolidated count.
	local -a skipped_issues=()
	IFS=',' read -r -a skipped_issues <<<"$skipped"
	for issue in ${skipped_issues[@]+"${skipped_issues[@]}"}; do
		_dispatch_stats_increment "dispatch_candidate_consolidated_filtered"
	done
	# Stranded checkpoints: excluded issues that lost the auto-dispatch handoff.
	for issue in ${stranded[@]+"${stranded[@]}"}; do
		_dispatch_consolidated_attention_fresh "$repo_slug" "$issue" && continue
		((attention_checks < _DISPATCH_CONSOLIDATED_ATTENTION_MAX)) || break
		attention_checks=$((attention_checks + 1))
		_dispatch_consolidated_checkpoint_attention "$repo_slug" "$issue"
	done
	printf '%s\n' "$filtered"
	return 0
}

#######################################
# GH#41025: runner-local snapshot of the candidates the pre-ranking filters
# held back, so pulse-check counts only work this dispatcher would attempt.
# pulse-check-queue-scan.py reads it read-only and ignores stale snapshots.
#######################################
_dispatch_candidate_holds_dir() {
	printf '%s/.aidevops/logs/dispatch-candidate-holds\n' "$HOME"
	return 0
}

_dispatch_candidate_holds_file() {
	local repo="$1"
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s.json\n' "$(_dispatch_candidate_holds_dir)" "${repo%%/*}" "${repo##*/}"
	return 0
}

# Prints the candidate issue numbers as a compact JSON array ([] on error).
_dispatch_candidate_numbers() {
	local candidates_json="$1" numbers=""
	numbers=$(jq -c '[.[]? | .number? | numbers]' <<<"${candidates_json:-[]}" 2>/dev/null) || numbers='[]'
	printf '%s\n' "${numbers:-[]}"
	return 0
}

# Atomically writes the held issue numbers per reason. Each stage's holds are
# its input numbers minus its output numbers. Best effort: callers ignore
# failure, and a missing or stale snapshot makes pulse-check count every
# candidate as eligible (fail open).
# Arguments: snapshot file, then number arrays at entry, after the
# consolidated filter, after the checkpoint filter, and after the capability
# filter.
_dispatch_candidate_holds_record() {
	local file="$1" entry="$2" consolidated="$3" checkpoint="$4" final="$5"
	local tmp="" now=""
	[[ -n "$file" ]] || return 1
	now=$(date +%s)
	mkdir -p "${file%/*}" 2>/dev/null || return 1
	tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 1
	if ! jq -n --argjson now "$now" --argjson entry "${entry:-[]}" \
		--argjson consolidated "${consolidated:-[]}" --argjson checkpoint "${checkpoint:-[]}" \
		--argjson final "${final:-[]}" \
		'{schema: "aidevops-dispatch-candidate-holds/v1", stored_at: $now,
			consolidation_hold: ($entry - $consolidated),
			checkpoint_cooldown: ($consolidated - $checkpoint),
			capability_cooldown: ($checkpoint - $final)}' >"$tmp" 2>/dev/null ||
		! mv -f "$tmp" "$file" 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
		return 1
	fi
	return 0
}

#######################################
# Enumeration filter: drop this repository's cooled-down candidates before
# ranking, so a repository whose candidates are all cooled down is not the
# first wave's "first nonempty" repository (GH#33647). Fails open: any
# parse or state error returns the input unchanged.
#
# Arguments: repo slug, repo path, candidates JSON array, optional holds
#   snapshot file (GH#41025; only the full census scan passes it)
# Stdout: filtered JSON array
#######################################
_dispatch_filter_capability_cooled_candidates() {
	local repo_slug="$1" repo_path="$2" candidates_json="$3" holds_file="${4:-}"
	local dir="" config_fp="" rows="" issue="" skipped="" filtered=""
	local updated='' classes='' fingerprint=''
	local entry_numbers='' consolidated_numbers='' checkpoint_numbers=''
	[[ -z "$holds_file" ]] || entry_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	# Keep the engine's existing pre-ranking filter entrypoint for every reason.
	candidates_json=$(_dispatch_filter_consolidated_candidates "$repo_slug" "$candidates_json")
	[[ -z "$holds_file" ]] || consolidated_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	candidates_json=$(_dispatch_filter_checkpoint_cooled_candidates "$repo_slug" "$candidates_json")
	[[ -z "$holds_file" ]] || checkpoint_numbers=$(_dispatch_candidate_numbers "$candidates_json")
	filtered="$candidates_json"
	dir=$(_dispatch_capability_cooldown_dir)
	if [[ "$_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS" -ne 0 && -d "$dir" &&
		"$repo_slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] &&
		compgen -G "${dir}/${repo_slug%%/*}--${repo_slug##*/}--*" >/dev/null 2>&1; then
		config_fp=$(_dispatch_capability_config_fingerprint "$repo_path")
		rows=$(jq -r ".[] | ${_DISPATCH_CAPABILITY_FIELDS_JQ}" <<<"$candidates_json" 2>/dev/null) || rows=""
		while IFS=$'\t' read -r issue updated classes; do
			[[ "$issue" =~ ^[0-9]+$ && "$updated" =~ ^[0-9TZ:.-]+$ ]] || continue
			fingerprint=$(_dispatch_capability_fingerprint "$updated" "$classes" "$config_fp") || continue
			_dispatch_capability_cooldown_active "$issue" "$repo_slug" "$fingerprint" || continue
			skipped="${skipped:+${skipped},}${issue}"
		done <<<"$rows"
		if [[ -z "$skipped" ]] || ! filtered=$(jq -c --arg skipped "$skipped" \
			'($skipped | split(",") | map(tonumber)) as $cooled | map(select((.number as $n | $cooled | index($n)) == null))' \
			<<<"$candidates_json" 2>/dev/null); then
			filtered="$candidates_json"
		else
			echo "[pulse-wrapper] Dispatch enumeration: ${repo_slug} runner_capability_unmet cooldown skipped #${skipped//,/ #} (requirements unchanged; ttl=${_DISPATCH_CAPABILITY_COOLDOWN_TTL_SECONDS}s)" >>"$LOGFILE"
			_dispatch_stats_increment "dispatch_candidate_capability_cooldown_filtered"
		fi
	fi
	if [[ -n "$holds_file" ]]; then
		_dispatch_candidate_holds_record "$holds_file" "$entry_numbers" "$consolidated_numbers" \
			"$checkpoint_numbers" "$(_dispatch_candidate_numbers "$filtered")" || true
	fi
	printf '%s\n' "$filtered"
	return 0
}

#######################################
# GH#34363: attempt-recency rotation. Rounds are bounded by the cycle budget
# and each attempt costs a full dedup/eligibility ceremony, so a deterministic
# ranking re-attempted the same blocked head candidates every cycle and never
# reached the untried tail. Every DISPATCH_CANDIDATE_ATTEMPT stamps the
# candidate; a confirmed worker launch clears the stamp. dispatch_max then puts
# candidates stamped within the window after fresh urgent work, oldest attempt
# first within each tier, sharing attempts with fresh rank-0 work (GH#36712).
# Order only: every live gate still runs for every
# attempted candidate. Runner-local soft state; 0 disables; capped at 7 days.
#######################################
_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS="${AIDEVOPS_DISPATCH_ATTEMPT_RECENCY_SECONDS:-86400}"
[[ "$_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS" =~ ^(0|[1-9][0-9]{0,6})$ ]] || _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS=86400
((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS <= 604800)) || _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS=604800

_dispatch_attempt_recency_dir() {
	printf '%s/.aidevops/cache/dispatch-attempt-recency\n' "$HOME"
	return 0
}

_dispatch_attempt_recency_path() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 1
	printf '%s/%s--%s--%s\n' "$(_dispatch_attempt_recency_dir)" "${repo%%/*}" "${repo##*/}" "$issue"
	return 0
}

# Arguments: issue number, repo slug, attempt epoch. Best effort; returns 0.
_dispatch_attempt_recency_stamp() {
	local issue="$1" repo="$2" epoch="$3" file tmp
	((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS > 0)) || return 0
	[[ "$epoch" =~ ^[1-9][0-9]{0,11}$ ]] || return 0
	file=$(_dispatch_attempt_recency_path "$issue" "$repo") || return 0
	mkdir -p "${file%/*}" 2>/dev/null || return 0
	tmp=$(mktemp "${file}.XXXXXX" 2>/dev/null) || return 0
	if ! { printf '%s\n' "$epoch" >"$tmp" && mv -f "$tmp" "$file"; } 2>/dev/null; then
		rm -f "$tmp" 2>/dev/null || true
	fi
	return 0
}

# Arguments: issue number, repo slug. Called once a worker launch is confirmed.
_dispatch_attempt_recency_clear() {
	local issue="$1" repo="$2" file=""
	file=$(_dispatch_attempt_recency_path "$issue" "$repo") || return 0
	rm -f "$file" 2>/dev/null || true
	return 0
}

# Emit "<owner>--<repo>--<issue>\t<epoch>" for each stamp inside the window and
# remove expired, future-dated and malformed stamps. In-flight mktemp files do
# not match the exact name and are left alone.
# Arguments: stamp directory, current epoch
_dispatch_attempt_recency_stamps() {
	local dir="$1" now="$2" file name stamp
	for file in "$dir"/*; do
		name="${file##*/}"
		[[ "$name" =~ ^[A-Za-z0-9._-]+--[A-Za-z0-9._-]+--[0-9]+$ && -f "$file" && ! -L "$file" ]] || continue
		stamp=""
		IFS= read -r stamp 2>/dev/null <"$file" || true
		if [[ "$stamp" =~ ^[1-9][0-9]{0,11}$ ]] && ((stamp <= now && now - stamp < _DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS)); then
			printf '%s\t%s\n' "$name" "$stamp"
		else
			rm -f "$file" 2>/dev/null || true
		fi
	done
	return 0
}

#######################################
# Order one round's ranked candidates for attempt-recency rotation (see
# above): fresh urgent candidates lead strictly by tier (GH#32703). Then share
# attempts 3:1 between urgent retries and fresh rank-0 work, so a blocked urgent
# backlog cannot consume the whole first wave (GH#36712). Each stream retains
# tier/oldest-attempt/incoming-rank order; unused share is borrowed immediately.
# Each shared slot starts with fresh work, including waves of fewer than four attempts.
# Rank-0 retries remain last. Fails open: any state or jq error returns the input
# unchanged. "Fresh" means no stamp inside the runner-local recency window.
#
# Arguments: ranked candidate JSON array
# Stdout: reordered JSON array
#######################################
_dispatch_order_attempt_recency_candidates() {
	# Every local below is assigned before it is read (dispatch_max style).
	local candidates_json="$1" dir now stamps result demoted ordered
	dir=$(_dispatch_attempt_recency_dir)
	now=$(date +%s)
	if ((_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS == 0)) || [[ ! -d "$dir" || ! "$now" =~ ^[0-9]+$ ]]; then
		printf '%s\n' "$candidates_json"
		return 0
	fi
	stamps=$(_dispatch_attempt_recency_stamps "$dir" "$now")
	if [[ -z "$stamps" ]] || ! result=$(jq -c --arg stamps "$stamps" '
		def stamp_key: "\((.repo_slug // "") | sub("/"; "--"))--\(.number // "")";
		($stamps | split("\n") | map(select(length > 0) | split("\t") | {key: .[0], value: (.[1] | tonumber)}) | from_entries) as $at |
		[to_entries[] | {i: .key, c: .value, tier: (.value.priority_rank // 0), at: $at[.value | stamp_key]}] as $rows |
		($rows | sort_by([-.tier, (if .at == null then 0 else 1 end), (.at // 0), .i])) as $sorted |
		($sorted | map(select(.tier > 0 and .at == null))) as $urgent |
		($sorted | map(select(.tier > 0 and .at != null))) as $retries |
		($sorted | map(select(.tier <= 0 and .at == null))) as $fresh |
		($sorted | map(select(.tier <= 0 and .at != null))) as $tail |
		($rows | map(select(.at != null)) | length),
		(($urgent +
			(([$retries | to_entries[] | {slot: ((.key / 3) | floor), stream: 1, i: .key, row: .value}] +
			  [$fresh | to_entries[] | {slot: .key, stream: 0, i: .key, row: .value}]) |
			 sort_by([.slot, .stream, .i]) | map(.row)) + $tail) | map(.c))
	' <<<"$candidates_json" 2>/dev/null) || ! { IFS= read -r demoted && IFS= read -r ordered; } <<<"$result" ||
		[[ ! "$demoted" =~ ^[1-9][0-9]*$ || -z "$ordered" ]]; then
		# No stamped candidate in this round (or a parse failure): keep the
		# incoming order byte-for-byte.
		printf '%s\n' "$candidates_json"
		return 0
	fi
	echo "[pulse-wrapper] Dispatch_max: attempt-recency rotation — ${demoted} candidate(s) attempted without launch in the last ${_DISPATCH_ATTEMPT_RECENCY_WINDOW_SECONDS}s; fresh urgent work first, urgent retries share attempts 3:1 with fresh rank-0 work (GH#34363/GH#36712)" >>"$LOGFILE"
	_dispatch_stats_increment "dispatch_candidate_attempt_recency_demoted"
	printf '%s\n' "$ordered"
	return 0
}

#######################################
# Move a status:available candidate to status:blocked after dispatch proved
# an unresolved dependency (an open blocker, or a superseded blocker whose
# successor is open). Left available, the issue re-entered the candidate
# set every cycle and spent ~20-60s of dispatch evaluation each time, while
# telling humans it was ready. Once blocked, it leaves the candidate set and
# the dependency reconcilers return it to available when the blocker closes.
# Inconclusive lookups (failed/unavailable reads) are never normalized.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
#   $3 - recent pulse log lines for this candidate
# Returns: 0 always (best effort).
#######################################
_dispatch_normalize_dependency_blocked_candidate() {
	local issue_number="$1"
	local repo_slug="$2"
	local recent_lines="$3"
	local owner="${repo_slug%%/*}" name="${repo_slug#*/}" open_count=""
	[[ "${AIDEVOPS_DISPATCH_NORMALIZE_DEP_BLOCKED:-1}" == "1" ]] || return 0
	[[ "$(type -t _refresh_ensure_unresolved_is_blocked 2>/dev/null)" == "function" ]] || return 0
	[[ "$issue_number" =~ ^[0-9]+$ && "$repo_slug" == */* ]] || return 0
	# Positive evidence only: the supersession verdict line (it names the
	# repo, so it is attributable to this candidate), or a fresh native read
	# showing at least one OPEN blocker. Unknown or failed reads do nothing.
	if [[ "$recent_lines" != *"#${issue_number} blocker ${repo_slug}#"*" is open — keeping blocked (GH#34341)"* ]]; then
		# shellcheck disable=SC2016 # GraphQL variables are expanded by GitHub.
		open_count=$(gh api graphql -F owner="$owner" -F name="$name" -F number="$issue_number" \
			-f query='query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){issue(number:$number){blockedBy(first:50){nodes{state}}}}}' \
			--jq '[.data.repository.issue.blockedBy.nodes[]? | select(.state == "OPEN")] | length' 2>/dev/null) || return 0
		[[ "$open_count" =~ ^[1-9][0-9]*$ ]] || return 0
	fi
	if _refresh_ensure_unresolved_is_blocked "$repo_slug" "$issue_number"; then
		_dispatch_stats_increment "dispatch_candidate_dependency_normalized"
	fi
	return 0
}

#######################################
# Record a non-zero dispatch_with_dedup outcome for one candidate.
#
# Arguments:
#   $1 - issue number
#   $2 - repo slug
#   $3 - dispatch_with_dedup return code
#   $4 - optional ranked candidate JSON (enables the GH#33743 cooldown record)
# Returns: 0 always (caller handles the skip/continue decision).
#######################################
_dispatch_record_nonzero_dispatch_result() {
	local issue_number="$1"
	local repo_slug="$2"
	local dispatch_rc="$3"
	local candidate_json="${4:-}"
	local recent_lines=""
	# Attempt-local write receipt: eligibility alone does not prove persistence.
	_DISPATCH_CHECKPOINT_COOLDOWN_RECORDED=0

	recent_lines=$(_dispatch_candidate_recent_lines "$issue_number" "$repo_slug") || recent_lines=""
	echo "[pulse-wrapper] Dispatch_max: skipping #${issue_number} (${repo_slug}) — dispatch_with_dedup returned rc=${dispatch_rc}" >>"$LOGFILE"
	if [[ "$recent_lines" == *"worker_launch_rc_"* ]]; then
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) launch failed before validation" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_worker_launch_failed"
		_dispatch_stats_increment_candidate_failed "launch_error"
		return 0
	fi
	if [[ "$dispatch_rc" -eq 2 ]]; then
		if [[ "$recent_lines" == *"blocked_by_native_lookup_unavailable"* ]]; then
			echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure reason=blocked_by_native_lookup_unavailable" >>"$LOGFILE"
			_dispatch_stats_increment_candidate_failed "blocked_by_native_lookup_unavailable"
			return 0
		fi
		# GH#33524: transient metadata failure; the candidate retries next cycle.
		if [[ "$recent_lines" == *"reason=issue_metadata_unavailable signal=transient"* ]]; then
			echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure reason=issue_metadata_unavailable transient=true" >>"$LOGFILE"
			_dispatch_stats_increment_candidate_failed "issue_metadata_unavailable"
			return 0
		fi
		_dispatch_stats_increment "dispatch_candidate_noop"
		return 0
	fi

	local failure_reason
	failure_reason=$(_dispatch_candidate_failure_reason "$issue_number" "$repo_slug" "$dispatch_rc" "$recent_lines")
	if _dispatch_candidate_benign_block_reason "$failure_reason"; then
		_DISPATCH_CANDIDATE_ELIGIBILITY="$_DISPATCH_ELIGIBILITY_INELIGIBLE"
		_dispatch_mark_benign_blocked_candidate "$issue_number" "$repo_slug" "$failure_reason"
		case "$failure_reason" in
		dedup_active_claim | dedup_active_claim_durable_launch) _dispatch_claim_cache_record "$issue_number" "$repo_slug" "$recent_lines" ;;
		esac
		echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) blocked:${failure_reason} benign dispatch block" >>"$LOGFILE"
		_dispatch_stats_increment "dispatch_candidate_blocked_${failure_reason}"
		if [[ "$failure_reason" == dedup_active_claim || "$failure_reason" == worker_draft_checkpoint_blocked ]] && _dispatch_checkpoint_cooldown_eligible "$recent_lines"; then
			local checkpoint_pr="" checkpoint_pattern='WORKER_DRAFT_CHECKPOINT: draft PR #([1-9][0-9]*)'
			if [[ "$recent_lines" =~ $checkpoint_pattern ]]; then
				checkpoint_pr="${BASH_REMATCH[1]}"
				_dispatch_negative_cache_record "$candidate_json" worker_draft_checkpoint_cooldown "$checkpoint_pr"
			fi
		fi
		[[ "$failure_reason" != blocked_by_unresolved ]] ||
			_dispatch_normalize_dependency_blocked_candidate "$issue_number" "$repo_slug" "$recent_lines"
		return 0
	fi

	echo "[pulse-wrapper] Dispatch_max: #${issue_number} (${repo_slug}) pre-launch failure stage=dispatch_with_dedup rc=${dispatch_rc} reason=${failure_reason}" >>"$LOGFILE"
	_dispatch_stats_increment_candidate_failed "$failure_reason"
	if [[ "$failure_reason" == runner_capability_unmet ]]; then
		_dispatch_capability_cooldown_record "$candidate_json" "$recent_lines"
	fi
	return 0
}
