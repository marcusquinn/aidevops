#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# recovery-policy-helper.sh — read-only repo-delegated queue recovery policy
# (GH#35129). Resolves `.aidevops.json` `recovery_policy` ("path.md#Heading")
# and the referenced section's single fenced JSON block from ONE pinned
# remote default-branch commit. Never reads managed repository directories,
# never evaluates policy text, never writes.
# t19065 (GH#38636): `.aidevops.json` is local config that init gitignores and
# the update migration untracks, which silently dropped delegated policy. With
# no remote `.aidevops.json` or no `recovery_policy` key, the conventional
# tracked `.agents/recovery-policy.md#Recovery policy` applies instead.
#
# Usage: recovery-policy-helper.sh <owner/repo>
#        recovery-policy-helper.sh apply-split <owner/repo> <issue> --title <t>
#            --remaining-file <md> [--merged-prs <n,n,...>] [--tier <label>]
#   apply-split (GH#42618) mechanically applies the session_cap_split action:
#   split task, native blocked_by edge, parent receipt, wake=dependency_change
#   record. Idempotent; a rerun repairs missing side effects, never duplicates.
#
# Exit codes:
#   0  valid policy; stdout is {repo, revision, path, heading, actions}
#   3  no policy declared (no `.aidevops.json` pointer and no conventional
#      `.agents/recovery-policy.md`): existing recovery behaviour applies
#   1  invalid policy, insufficient access or API failure: fail closed,
#      existing recovery behaviour applies
# Reference: reference/recovery-policy.md
# =============================================================================

[[ "${BASH_SOURCE[0]}" == "$0" ]] && set -euo pipefail

RECOVERY_POLICY_NONE=3
RECOVERY_POLICY_CONVENTIONAL_PATH=".agents/recovery-policy.md"
RECOVERY_POLICY_CONVENTIONAL_HEADING="Recovery policy"

# Print one repository file's decoded content at an exact revision.
# Returns 0 on success, RECOVERY_POLICY_NONE on HTTP 404, 1 otherwise.
_recovery_policy_file() {
	local repo="$1"
	local revision="$2"
	local path="$3"
	local response=""
	if ! response=$(gh api -X GET "repos/${repo}/contents/${path}" -f ref="$revision" 2>&1); then
		[[ "$response" == *"HTTP 404"* ]] && return "$RECOVERY_POLICY_NONE"
		return 1
	fi
	# The contents API wraps base64 at 60 columns; jq's @base64d rejects the
	# embedded newlines, so strip whitespace before decoding.
	printf '%s' "$response" |
		jq -er 'select(.type == "file" and .encoding == "base64" and .size <= 65536)
			| .content | gsub("\\s"; "") | @base64d' || return 1
	return 0
}

# Validate the declared section and print the normalized policy JSON.
# Policy text is data: no includes, evaluation or local file access.
_recovery_policy_parse() {
	local repo="$1"
	local revision="$2"
	local path="$3"
	local heading="$4"
	local document="$5"
	# shellcheck disable=SC2016 # Python regex anchors are not shell expansions.
	printf '%s' "$document" | python3 -c '
import json, re, sys
repo, revision, path, heading = sys.argv[1:]
lines = sys.stdin.read().splitlines()
# One CommonMark-style fence scanner: a fence closes only with the same
# character and at least the opening length. Headings and json blocks count
# only at top level; anything inside another fence is example content.
structural, blocks, fence, body = [], [], None, []
for i, line in enumerate(lines):
    m = re.match(r"^ {0,3}(`{3,}|~{3,})[ \t]*(.*?)[ \t]*$", line)
    if fence is None:
        if m and not (m[1][0] == "`" and "`" in m[2]):
            fence = (m[1][0], len(m[1]), m[2].split()[0].lower() if m[2] else "", i)
            body = []
            continue
        h = re.fullmatch(r"(#{1,6}) +(.+?)(?: +#+)? *", line)
        if h:
            structural.append((i, len(h[1]), h[2]))
        continue
    if m and not m[2] and m[1][0] == fence[0] and len(m[1]) >= fence[1]:
        if fence[2] == "json":
            blocks.append((fence[3], "\n".join(body)))
        fence = None
        continue
    body.append(line)
matches = [(i, level) for i, level, text in structural if text == heading]
if len(matches) != 1:
    sys.exit("policy: heading must occur exactly once")
start, level = matches[0]
end = next((i for i, lvl, _ in structural if i > start and lvl <= level), len(lines))
section_blocks = [text for i, text in blocks if start < i < end]
if len(section_blocks) != 1:
    sys.exit("policy: section requires exactly one top-level json fenced block")
try:
    policy = json.loads(section_blocks[0])
except ValueError as exc:
    sys.exit(f"policy: invalid JSON: {exc}")
actions = policy.get("actions") if isinstance(policy, dict) else None
allowed = {"outlier_hold", "session_cap_split", "brief_authority", "scope_acceptance"}
if not isinstance(actions, dict) or not actions.keys() <= allowed:
    sys.exit("policy: unknown action or invalid actions object")
def text(value):
    return isinstance(value, str) and value.strip() != ""
# Lifecycle, origin and approval labels belong to guarded helpers and trust
# gates; a repo policy can never apply them directly.
protected = re.compile(r"^(status:|origin:|ai-approved$|needs-maintainer-review$|external-contributor$)")
for name, action in actions.items():
    if not isinstance(action, dict):
        sys.exit(f"policy: {name} must be an object")
    conditions, labels = action.get("conditions"), action.get("labels")
    if not (isinstance(conditions, list) and conditions and all(text(c) for c in conditions)):
        sys.exit(f"policy: {name} requires non-empty conditions")
    if not text(action.get("issue_template")):
        sys.exit(f"policy: {name} requires issue_template")
    if not (isinstance(labels, list) and labels and all(text(l) for l in labels)):
        sys.exit(f"policy: {name} requires non-empty labels")
    # GitHub label names are case-insensitive; compare case-folded, trimmed.
    folded = [l.strip().casefold() for l in labels]
    if any(protected.match(l) for l in folded):
        sys.exit(f"policy: {name} names a protected lifecycle/trust label")
    if name == "outlier_hold" and "hold-for-review" not in folded:
        sys.exit("policy: outlier_hold must retain hold-for-review")
    if name == "session_cap_split" and not (
            type(action.get("session_budget")) is int and action["session_budget"] > 0 and
            text(action.get("split_pattern"))):
        sys.exit("policy: session_cap_split requires positive session_budget and split_pattern")
    # t19120: closing a phase needs the repo to name its own never-accept
    # boundary; framework exclusions apply on top of it.
    excluded = action.get("excluded_asks")
    if name == "scope_acceptance" and not (
            isinstance(excluded, list) and excluded and all(text(e) for e in excluded)):
        sys.exit("policy: scope_acceptance requires non-empty excluded_asks")
print(json.dumps(dict(repo=repo, revision=revision, path=path, heading=heading, actions=actions)))
' "$repo" "$revision" "$path" "$heading" || return 1
	return 0
}

recovery_policy_load() {
	local repo="${1:-}"
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	local metadata="" branch="" revision="" config="" pointer="" path="" heading="" document="" rc=0
	metadata=$(gh api "repos/${repo}") || {
		printf 'recovery-policy: api_error: cannot read repository metadata\n' >&2
		return 1
	}
	#aidevops:trust-boundary — remote policy is authority only for a writer on
	# this repo, and only from its committed default branch, never a PR checkout.
	# REST .permissions can be all false for org private repos; fall back to the
	# GraphQL viewerPermission, accepting only ADMIN, MAINTAIN or WRITE.
	if ! printf '%s' "$metadata" | jq -e '.permissions | (.admin == true or .maintain == true or .push == true)' >/dev/null 2>&1; then
		local viewer=""
		viewer=$(gh repo view "$repo" --json viewerPermission --jq '.viewerPermission' 2>/dev/null) || {
			printf 'recovery-policy: api_error: REST permissions deny writes and viewerPermission request failed\n' >&2
			return 1
		}
		case "$viewer" in
		ADMIN | MAINTAIN | WRITE) ;;
		*)
			printf 'recovery-policy: insufficient_access: viewerPermission=%s\n' "${viewer:-none}" >&2
			return 1
			;;
		esac
	fi
	branch=$(printf '%s' "$metadata" | jq -er '.default_branch | select(type == "string" and length > 0)') || {
		printf 'recovery-policy: api_error: default branch missing\n' >&2
		return 1
	}
	revision=$(gh api -X GET "repos/${repo}/commits" -f sha="$branch" -f per_page=1 --jq '.[0].sha') || return 1
	[[ "$revision" =~ ^[0-9a-f]{40}$ ]] || return 1
	config=$(_recovery_policy_file "$repo" "$revision" .aidevops.json) || rc=$?
	[[ "$rc" -eq 0 || "$rc" -eq "$RECOVERY_POLICY_NONE" ]] || return 1
	if [[ "$rc" -eq 0 ]]; then
		printf '%s' "$config" | jq -e 'type == "object"' >/dev/null 2>&1 || return 1
		if printf '%s' "$config" | jq -e 'has("recovery_policy")' >/dev/null; then
			pointer=$(printf '%s' "$config" | jq -er '.recovery_policy | select(type == "string" and length > 0)') || return 1
		fi
	fi
	if [[ -n "$pointer" ]]; then
		# A repository-relative Markdown file plus an exact ATX heading, not a URL.
		path="${pointer%%#*}"
		heading="${pointer#*#}"
		[[ "$pointer" == *'#'* && "$path" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*\.md$ && -n "$heading" ]] || return 1
		case "/$path/" in */../* | */./*) return 1 ;; esac
		# A declared but missing document is invalid, not "no policy".
		document=$(_recovery_policy_file "$repo" "$revision" "$path") || return 1
	else
		# t19065: the conventional tracked document survives the untrack
		# migration; its absence is "no policy", an invalid one fails closed.
		path="$RECOVERY_POLICY_CONVENTIONAL_PATH"
		heading="$RECOVERY_POLICY_CONVENTIONAL_HEADING"
		rc=0
		document=$(_recovery_policy_file "$repo" "$revision" "$path") || rc=$?
		[[ "$rc" -eq 0 ]] || return "$rc"
	fi
	_recovery_policy_parse "$repo" "$revision" "$path" "$heading" "$document" || return 1
	return 0
}

# --- apply-split (GH#42618) -------------------------------------------------
_RP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
: "${RP_GH_WRITE_HELPER:=${_RP_DIR}/gh-write-helper.sh}"
: "${RP_RECORD_HELPER:=${_RP_DIR}/terminal-blocker-recovery-helper.sh}"

# Print the split issue number already tied to the parent, or nothing.
# Reliable sources first (parent receipt, native edges); search is the fallback
# for a run that created the split but died before the edge or receipt.
_rp_find_split() {
	local repo="$1"
	local parent="$2"
	local marker="$3"
	local found=""
	found=$(gh api --paginate "repos/${repo}/issues/${parent}/comments?per_page=100" 2>/dev/null |
		jq -rs --arg m "$marker" '[.[][] | select((.body // "") | startswith($m))
			| (.body | capture("Split task: #(?<n>[0-9]+)").n // empty)] | first // empty') || found=""
	if [[ "$found" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$found"
		return 0
	fi
	found=$(gh api "repos/${repo}/issues/${parent}/dependencies/blocked_by" 2>/dev/null |
		jq -r --arg m "$marker" '[.[] | select((.body // "") | gsub("^\\s+"; "") | startswith($m)) | .number] | first // empty') || found=""
	if [[ "$found" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$found"
		return 0
	fi
	found=$(gh api -X GET search/issues -f q="repo:${repo} is:issue in:body \"session_cap_split:${parent}\"" 2>/dev/null |
		jq -r --arg m "$marker" '[.items[] | select((.body // "") | gsub("^\\s+"; "") | startswith($m)) | .number] | sort | first // empty') || found=""
	if [[ "$found" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s\n' "$found"
		return 0
	fi
	# GH#42846: legacy split written before public markers existed: a brief-owner
	# section session-cap-split-<parent> naming an open native blocked_by edge.
	found=$(_rp_find_legacy_split "$repo" "$parent")
	[[ "$found" =~ ^[1-9][0-9]*$ ]] && printf '%s\n' "$found"
	return 0
}

# Print the lowest open blocked_by edge named in the parent's legacy
# session-cap-split brief-owner section, or nothing.
_rp_find_legacy_split() {
	local repo="$1"
	local parent="$2"
	local body="" edges="" section="" mark=""
	mark="<!-- aidevops:brief-owner-section id=session-cap-split-${parent} -->"
	body=$(gh api "repos/${repo}/issues/${parent}" --jq '.body // ""' 2>/dev/null) || return 0
	[[ "$body" == *"$mark"* ]] || return 0
	section="${body#*"$mark"}"
	section="${section%%<!-- /aidevops:brief-owner-section -->*}"
	section="${section%%<!-- aidevops:brief-owner-section*}"
	edges=$(gh api "repos/${repo}/issues/${parent}/dependencies/blocked_by" 2>/dev/null) || return 0
	local open_edge=""
	while IFS= read -r open_edge; do
		[[ "$open_edge" =~ ^[1-9][0-9]*$ ]] || continue
		if grep -Eq "#${open_edge}([^0-9]|$)" <<<"$section"; then
			printf '%s\n' "$open_edge"
			return 0
		fi
	done < <(printf '%s' "$edges" | jq -r '[.[] | select(.state == "open") | .number] | sort | .[]' 2>/dev/null)
	return 0
}

# GH#42652: round 1 keeps the original marker; round N>1 appends ":rN" so the
# exact-prefix dedupe never matches an earlier round's split.
_rp_round_marker() {
	local parent="$1"
	local round="$2"
	if [[ "$round" -le 1 ]]; then
		printf '<!-- aidevops:recovery-policy:session_cap_split:%s -->' "$parent"
	else
		printf '<!-- aidevops:recovery-policy:session_cap_split:%s:r%s -->' "$parent" "$round"
	fi
	return 0
}

# Walk rounds from 1: a closed split advances to the next round; the first
# round with no split, or with an open split, is current. Prints the marker on
# line 1 and the open split number (if any) on line 2.
_rp_resolve_round() {
	local repo="$1"
	local parent="$2"
	local round=1 found="" state="" marker=""
	while [[ "$round" -le 20 ]]; do
		marker=$(_rp_round_marker "$parent" "$round")
		found=$(_rp_find_split "$repo" "$parent" "$marker")
		if [[ -z "$found" ]]; then
			printf '%s\n' "$marker"
			return 0
		fi
		state=$(gh api "repos/${repo}/issues/${found}" --jq '.state' 2>/dev/null) || state=""
		if [[ "$state" != "closed" ]]; then
			printf '%s\n%s\n' "$marker" "$found"
			return 0
		fi
		round=$((round + 1))
	done
	return 1
}

_rp_split_body() {
	local marker="$1"
	local parent="$2"
	local template="$3"
	local merged="$4"
	local remaining_file="$5"
	printf '%s\n\n## Session-cap split of #%s\n\n' "$marker" "$parent"
	printf 'Parent #%s spent its declared session budget. This task carries the unfinished work.\n\n' "$parent"
	[[ -z "$merged" ]] || printf 'Merged partial PRs: %s\n\n' "$merged"
	printf '### Policy template\n\n%s\n\n### Remaining ledger rows\n\n' "$template"
	cat "$remaining_file"
	printf '\n\nParent: For #%s (blocked by this task).\n' "$parent"
	return 0
}

_rp_parse_split_args() {
	# Sets RP_TITLE, RP_REMAINING, RP_MERGED, RP_TIER from the option list.
	RP_TITLE="" RP_REMAINING="" RP_MERGED="" RP_TIER="tier:standard"
	local merged_raw="" pr=""
	local opt="" val=""
	while [[ $# -gt 0 ]]; do
		opt="${1:-}"
		[[ $# -ge 2 ]] || {
			printf 'apply-split: missing value for %s\n' "$opt" >&2
			return 2
		}
		val="${2:-}"
		case "$opt" in
		--title) RP_TITLE="$val" ;;
		--remaining-file) RP_REMAINING="$val" ;;
		--merged-prs) merged_raw="$val" ;;
		--tier) RP_TIER="$val" ;;
		*)
			printf 'apply-split: unknown argument %s\n' "$opt" >&2
			return 2
			;;
		esac
		shift 2
	done
	[[ -n "$RP_TITLE" && -s "$RP_REMAINING" ]] || {
		printf 'apply-split: --title and a non-empty --remaining-file are required\n' >&2
		return 2
	}
	for pr in ${merged_raw//,/ }; do
		[[ "$pr" =~ ^#?[1-9][0-9]*$ ]] || {
			printf 'apply-split: bad merged PR %s\n' "$pr" >&2
			return 2
		}
		RP_MERGED="${RP_MERGED:+${RP_MERGED}, }#${pr#\#}"
	done
	return 0
}

recovery_policy_apply_split() {
	local repo="${1:-}"
	local issue="${2:-}"
	[[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && "$issue" =~ ^[1-9][0-9]*$ ]] || {
		printf 'apply-split: need <owner/repo> <issue>\n' >&2
		return 2
	}
	shift 2
	_rp_parse_split_args "$@" || return 2

	# Step 1: policy, parent state.
	local policy="" policy2="" revision="" action=""
	policy=$(recovery_policy_load "$repo") || {
		printf 'apply-split: no usable recovery policy\n' >&2
		return 1
	}
	action=$(printf '%s' "$policy" | jq -c '.actions.session_cap_split // empty')
	[[ -n "$action" ]] || {
		printf 'apply-split: session_cap_split is not enabled by policy\n' >&2
		return 1
	}
	revision=$(printf '%s' "$policy" | jq -r '.revision')
	local parent_json=""
	parent_json=$(gh api "repos/${repo}/issues/${issue}") || return 1
	printf '%s' "$parent_json" | jq -e '.state == "open" and ((.assignees // []) | length == 0) and (has("pull_request") | not)' >/dev/null || {
		printf 'apply-split: parent #%s must be an open, unassigned issue\n' "$issue" >&2
		return 1
	}
	local split=""
	local resolved="" marker=""
	resolved=$(_rp_resolve_round "$repo" "$issue") || {
		printf 'apply-split: too many split rounds for #%s\n' "$issue" >&2
		return 1
	}
	marker=$(sed -n 1p <<<"$resolved")
	split=$(sed -n 2p <<<"$resolved")

	# Step 2: create the split only when none exists. Labels: declared + tier.
	local body_file="" url=""
	if [[ -z "$split" ]]; then
		policy2=$(recovery_policy_load "$repo") || return 1
		[[ "$(printf '%s' "$policy2" | jq -r '.revision')" == "$revision" ]] || {
			printf 'apply-split: policy revision changed; rerun\n' >&2
			return 1
		}
		body_file=$(mktemp) || return 1
		_rp_split_body "$marker" "$issue" "$(printf '%s' "$action" | jq -r '.issue_template')" "$RP_MERGED" "$RP_REMAINING" >"$body_file"
		local -a label_args=(--label "$RP_TIER")
		local label=""
		while IFS= read -r label; do
			label_args+=(--label "$label")
		done < <(printf '%s' "$action" | jq -r '.labels[]')
		url=$(bash "$RP_GH_WRITE_HELPER" issue create --repo "$repo" --title "$RP_TITLE" --body-file "$body_file" "${label_args[@]}") || {
			rm -f "$body_file"
			printf 'apply-split: split creation failed\n' >&2
			return 1
		}
		rm -f "$body_file"
		split="${url##*/}"
		[[ "$split" =~ ^[1-9][0-9]*$ ]] || {
			printf 'apply-split: cannot parse created issue %s\n' "$url" >&2
			return 1
		}
	fi

	# Step 3: native blocked_by edge, compared by global issue id.
	local split_id="" edges=""
	split_id=$(gh api "repos/${repo}/issues/${split}" --jq '.id') || return 1
	[[ "$split_id" =~ ^[0-9]+$ ]] || return 1
	edges=$(gh api "repos/${repo}/issues/${issue}/dependencies/blocked_by" --jq '.[].id') || return 1
	if ! grep -qx "$split_id" <<<"$edges"; then
		gh api -X POST "repos/${repo}/issues/${issue}/dependencies/blocked_by" -F "issue_id=${split_id}" >/dev/null || return 1
	fi

	# Step 4: one parent receipt carrying the marker.
	local has_receipt=""
	has_receipt=$(gh api --paginate "repos/${repo}/issues/${issue}/comments?per_page=100" |
		jq -rs --arg m "$marker" '[.[][] | select((.body // "") | startswith($m))] | length') || return 1
	if [[ "$has_receipt" == "0" ]]; then
		body_file=$(mktemp) || return 1
		printf '%s\nSplit task: #%s\nPolicy revision: %s\n\nSession budget spent; remaining work moved to #%s, which now blocks this issue.\n' \
			"$marker" "$split" "$revision" "$split" >"$body_file"
		bash "$RP_GH_WRITE_HELPER" issue comment "$issue" --repo "$repo" --body-file "$body_file" >/dev/null || {
			rm -f "$body_file"
			return 1
		}
		rm -f "$body_file"
	fi

	# Step 5: wake on dependency change.
	jq -nc --arg next "Wait for split #${split}; parent resumes when it closes" --arg ev "session_cap_split applied at policy revision ${revision}" \
		'{wake:"dependency_change",next_action:$next,evidence:$ev}' |
		bash "$RP_RECORD_HELPER" record "$repo" "$issue" || return 1
	printf 'apply-split: repo=%s parent=%s split=%s\n' "$repo" "$issue" "$split"
	return 0
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	if [[ "${1:-}" == apply-split ]]; then
		shift
		recovery_policy_apply_split "$@"
	else
		recovery_policy_load "$@"
	fi
fi
