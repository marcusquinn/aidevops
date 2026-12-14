#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# GH#40206: dated holds and exhausted session budgets are shared scheduling data.

# Parse only bounded, explicit reopen syntax from the final assistant report.
# Never reinterpret a permission/input class, or publish the surrounding prose.
_terminal_blocker_recheck_after() {
	local captured="$1" now="${TERMINAL_BLOCKER_NOW_EPOCH:-}"
	[[ "$now" =~ ^[0-9]+$ ]] || now=$(date -u +%s)
	python3 -c '
import datetime as dt, json, re, sys
text = json.load(sys.stdin)["detail"]
now = int(sys.argv[1])
dates = []
for n, unit in re.findall(r"\brecheck\s+after\s+([1-9][0-9]{0,3})\s*(h(?:ours?)?|d(?:ays?)?|minutes?|mins?)\b", text, re.I):
    dates.append(now + int(n) * (86400 if unit.lower().startswith("d") else 3600 if unit.lower().startswith("h") else 60))
for value in re.findall(r"(?:\b(?:recheck\s+)?after\s+|^TERMINAL_BLOCKER_RECHECK_AFTER=)(\d{4}-\d{2}-\d{2}(?:T\d{2}:\d{2}:\d{2}Z)?)(?![\w:+-])", text, re.I | re.M):
    try:
        dates.append(int(dt.datetime.fromisoformat(value.replace("Z", "+00:00")).replace(tzinfo=dt.timezone.utc).timestamp()))
    except ValueError:
        pass
if dates and max(dates) > now:
    print(dt.datetime.fromtimestamp(max(dates), dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"))
' "$now" <<<"$captured"
	return $?
}

# GH#42943: keep the recorded deadline effective locally even if publishing
# failed. Only expose scheduling fields, never the private decision evidence.
_terminal_blocker_local_renewal() {
	local repo="$1" issue="$2" file=""
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$issue" =~ ^[0-9]+$ ]] || return 1
	file="${AIDEVOPS_BLOCKER_RECOVERY_DIR:-${HOME}/.aidevops/.agent-workspace/terminal-blocker-recovery}/decisions/${repo//\//--}--${issue}.json"
	[[ -f "$file" ]] || return 1
	jq -ce --arg repo "$repo" --arg issue "$issue" '
		select(.wake == "external_trigger" and .repo == $repo and (.issue | tostring) == $issue)
		| {created_at:(.recorded_epoch | todateiso8601), at:.recheck_after, brief:.brief_revision}
	' "$file" 2>/dev/null || return 1
	return 0
}

# aidevops:trust-boundary — only a real, dated renewal can supersede an
# earlier one. Ignore quotes, malformed dates and non-renewal peer prose.
_terminal_blocker_latest_renewal() {
	local comments="$1"
	[[ "$comments" == *"$_TBC_RENEWAL_MARKER"* ]] || return 0
	jq -c --arg marker "<!-- $_TBC_RENEWAL_MARKER -->" --arg self "$(_terminal_blocker_self_login)" \
		--argjson trusted "$_TBC_TRUSTED_ASSOCIATIONS" "${_TBC_ORDER_JQ}${_TBC_HOLD_EVIDENCE_JQ}"'
		[.[] | select(hold_evidence($trusted; $self) and valid_time)
		 | ((.body // "") | split("\n") | map(rtrimstr("\r"))) as $lines
		 | select($lines[0] == $marker)
		 | ($lines[1] // "" | capture("^Recheck after: (?<at>.+)$").at) as $at
		 | select((try ($at | fromdateiso8601 | todateiso8601) catch null) == $at and $at > .created_at)
		 | {id,created_at,at:$at,brief:([($lines[2] // "") |
			capture("^<!-- aidevops:renewal-brief revision=(?<rev>[a-f0-9]{24}) -->$").rev] | first)}]
		| sort_by(.created_at, (comment_id // 9007199254740992), .at) | last // empty
	' <<<"$comments" || return 1
	return 0
}

# Read only authenticated marker comments, not arbitrary issue prose. A
# supervisor renewal and the latest worker marker are independent clocks:
# neither a later runner-local failure nor a shorter renewal clears the other.
_terminal_blocker_observed_recheck_after() {
	local comments="$1" issue_json="${2:-}" repo="${3:-}" issue="${4:-}"
	local observation="" circuit="" renewal="" retry="" decision="" brief=""
	observation=$(_terminal_blocker_latest_marker "$comments" "$_TBC_OBSERVATION_MARKER revision=") || return 1
	circuit=$(_terminal_blocker_latest_marker "$comments" "$_TBC_CIRCUIT_MARKER revision=") || return 1
	renewal=$(_terminal_blocker_latest_renewal "$comments") || return 1
	decision=$(_terminal_blocker_local_renewal "$repo" "$issue") || decision=""
	[[ -n "$observation$circuit$renewal$decision" ]] || return 1
	if [[ -n "$renewal$decision" && -n "$issue_json" ]] && jq -e 'has("title") and has("body")' <<<"$issue_json" >/dev/null; then
		brief=$(terminal_blocker_permission_brief_revision "$issue_json") || brief=""
	fi
	retry=$(_terminal_blocker_latest_retry_comment "$comments") || retry=""
	jq -ner --argjson observation "${observation:-null}" --argjson circuit "${circuit:-null}" \
		--argjson renewal "${renewal:-null}" --argjson decision "${decision:-null}" \
		--argjson retry "${retry:-null}" --arg brief "$brief" "${_TBC_ORDER_JQ}"'
		def latest: map(select(. != null)) | sort_by(.created_at, (comment_id // 9007199254740992), .body) | last;
		def pending: select(. != null) | . as $event | select($retry | retry_after($event) | not);
		def due: (.body // "") | capture("(?m)^Recheck after: (?<at>[^\\r\\n]+)\\r?$").at;
		def unchanged: select($brief == "" or .brief == null or .brief == $brief);
		[([$observation, $circuit] | latest | pending | due),
		 (($renewal, $decision) | pending | unchanged | .at)]
		| map(strings | select((try (fromdateiso8601 | todateiso8601) catch null) == .))
		| max // empty'
	return $?
}

# A newer OWNER/MEMBER retry may override scheduling, never source access.
# Expiry wakes supervisor assessment, not an implementation worker: other
# ledger holds (consent, scope, session budget) still need their own decisions.
terminal_blocker_dated_hold_active() {
	local comments="$1" due="" now="${TERMINAL_BLOCKER_NOW_EPOCH:-}"
	due=$(_terminal_blocker_observed_recheck_after "$comments" "${2:-}" "${3:-}" "${4:-}") || return 1
	due=$(jq -nr --arg at "$due" '$at | fromdateiso8601') || return 1
	[[ "$now" =~ ^[0-9]+$ ]] || now=$(date -u +%s)
	[[ "$now" -lt "$due" ]] || return 1
	printf 'TERMINAL_BLOCKER_DATED_HOLD recheck_after_epoch=%s\n' "$due"
	return 0
}

# A cap is a supervisor checkpoint, not authority for this helper to split work.
# Count distinct merged PRs explicitly cross-referencing this issue, never local
# attempt counters. Unavailable/incomplete evidence keeps a declared cap held.
terminal_blocker_session_cap_hold_active() {
	local issue_json="$1" repo="$2" issue="$3" cap="" timeline="" numbers="" number="" pr="" count=0 merged=""
	# No issue metadata (e.g. CLI has-dispatch-comment without ISSUE_META_JSON)
	# declares no cap; skip the parser instead of feeding json.load empty input.
	[[ -n "${issue_json//[[:space:]]/}" ]] || return 1
	cap=$(python3 -c '
import json, re, sys
body = json.load(sys.stdin).get("body", "")
patterns = [r"\b([1-9][0-9]*)[- ]session\s+(?:cap|budget)\b", r"\b(?:session[_ -](?:cap|budget)|max[_ -]sessions)\s*[:=]\s*([1-9][0-9]*)\b"]
values = [int(n) for p in patterns for n in re.findall(p, body, re.I)]
if re.search(r"\btwo[- ]session\s+(?:cap|budget)\b", body, re.I): values.append(2)
words = {"one": 1, "two": 2, "three": 3, "four": 4, "five": 5}
num = r"([1-9][0-9]*|one|two|three|four|five)"
for p in (r"\bat most " + num + r" (?:worker )?sessions?\b", r"\b" + num + r" (?:worker )?sessions? (?:at most|maximum)\b"):
    for n in re.findall(p, body, re.I):
        n = n.lower()
        values.append(words.get(n) or int(n))
if values: print(min(values))
' <<<"$issue_json") || return 1
	[[ "$cap" =~ ^[1-9][0-9]*$ ]] || return 1
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$issue" =~ ^[0-9]+$ ]] || return 0
	timeline=$(GH_HTTP_TIMEOUT=20 gh api --paginate "repos/${repo}/issues/${issue}/timeline?per_page=100" 2>/dev/null) || return 0
	# Validate completeness independently from the negative (unspent) result.
	# HTTP success with malformed JSON is not proof that no session was spent.
	jq -es 'length > 0 and all(.[]; type == "array") and
		all(.[][] | select(.event == "cross-referenced") | .source.issue | select(has("pull_request"));
			(.number | type == "number" and . > 0 and floor == .) and
			((.repository.full_name // .repository_url) | type == "string" and length > 0))' \
		<<<"$timeline" >/dev/null 2>&1 || return 0
	# Cross-repository references do not consume this issue's implementation budget.
	numbers=$(jq -rs --arg repo "$repo" '[.[][] | select(.event == "cross-referenced") | .source.issue
		| select(.pull_request and (((.repository.full_name // (.repository_url // "" | sub("^https://api.github.com/repos/"; ""))) | ascii_downcase) == ($repo | ascii_downcase)))
		| .number] | unique[]' <<<"$timeline") || return 0
	while IFS= read -r number; do
		[[ "$number" =~ ^[0-9]+$ ]] || continue
		pr=$(GH_HTTP_TIMEOUT=20 gh api "repos/${repo}/pulls/${number}" 2>/dev/null) || return 0
		jq -e 'type == "object" and (.merged | type == "boolean") and
			(if .merged then (.merged_at | strings | length > 0) else .merged_at == null end) and
			all(.title, .body; . == null or type == "string")' <<<"$pr" >/dev/null 2>&1 || return 0
		# Partial/checkpoint PRs or explicit For/Ref issue references are evidence
		# of a non-final session; incidental mentions must not spend the budget.
		if jq -e --arg issue "$issue" '.merged_at != null and .merged == true and
			(((.title // "") + "\n" + (.body // "")) | test("(?i)\\b(partial|checkpoint)\\b|\\b(?:For|Ref) #" + $issue + "\\b"))' <<<"$pr" >/dev/null; then
			count=$((count + 1))
			merged="${merged}${merged:+,}${number}"
		fi
		if [[ "$count" -ge "$cap" ]]; then
			printf 'TERMINAL_BLOCKER_SESSION_CAP_HOLD budget=%s merged_prs=%s next_action=session_cap_split\n' "$cap" "$merged"
			return 0
		fi
	done <<<"$numbers"
	return 1
}
