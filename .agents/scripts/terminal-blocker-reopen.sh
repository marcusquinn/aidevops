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

# Read only authenticated marker comments, not arbitrary issue prose.
_terminal_blocker_observed_recheck_after() {
	local comments="$1" observation="" observation_marker="" circuit="" renewal="" retry=""
	observation=$(_terminal_blocker_latest_marker "$comments" "$_TBC_OBSERVATION_MARKER revision=") || return 1
	observation_marker="$observation"
	circuit=$(_terminal_blocker_latest_marker "$comments" "$_TBC_CIRCUIT_MARKER revision=") || return 1
	# GH#41836: a trusted supervisor renewal is the newest dated evidence when it
	# postdates the observation; same authority as observations, so it only holds.
	renewal=$(_terminal_blocker_latest_marker "$comments" "<!-- $_TBC_RENEWAL_MARKER -->") || return 1
	observation=$(jq -nc --argjson observation "${observation:-null}" --argjson circuit "${circuit:-null}" \
		--argjson renewal "${renewal:-null}" \
		"${_TBC_ORDER_JQ}"'[$observation, $circuit, $renewal] | map(select(. != null))
		| sort_by(.created_at, (comment_id // 9007199254740992), .body) | last // empty') || return 1
	[[ -n "$observation" ]] || return 1
	retry=$(_terminal_blocker_latest_retry_comment "$comments") || retry=""
	_terminal_blocker_retry_after "$retry" "$observation" && return 1
	# A renewal may only extend the marker it follows: bound it against the most
	# recent non-renewal marker created before it. A superseded observation date
	# must not outlive the newer circuit, and a renewal may not shorten the
	# followed marker's own deadline.
	jq -er --argjson selected "$observation" --argjson observation "${observation_marker:-null}" \
		--argjson circuit "${circuit:-null}" --arg renewal_marker "$_TBC_RENEWAL_MARKER" '
		def due: (.body // "") | (try capture("(?m)^Recheck after: (?<at>[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$").at catch null)
			| select(. != null) | select((try fromdateiso8601 catch 0) > 0);
		if ($selected.body | contains($renewal_marker)) then
			([$observation, $circuit] | map(select(. != null))
				| sort_by(.created_at, (.body // "")) | last) as $followed
			| [($selected | due), ($followed | due)] | map(select(. != null)) | sort | last // empty
		else
			$selected | due
		end' <<<"null" 2>/dev/null
	return $?
}

# A newer OWNER/MEMBER retry may override scheduling, never source access.
# Expiry wakes supervisor assessment, not an implementation worker: other
# ledger holds (consent, scope, session budget) still need their own decisions.
terminal_blocker_dated_hold_active() {
	local comments="$1" due="" now="${TERMINAL_BLOCKER_NOW_EPOCH:-}"
	due=$(_terminal_blocker_observed_recheck_after "$comments") || return 1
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
