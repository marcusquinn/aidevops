#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Shared strict resolver for one authoritative GitHub PR closing-issue identity.

[[ -n "${_PR_CLOSING_LINK_LIB_LOADED:-}" ]] && return 0
_PR_CLOSING_LINK_LIB_LOADED=1

# Resolve exactly one same-repository issue from `gh pr view`'s authoritative
# closingIssuesReferences metadata. gh 2.96 requests 100 nodes per page and
# pkg/cmd/pr/shared/finder.go::preloadPrClosingIssuesReferences drains every
# nested page before api/export_pr.go flattens the nodes. Do not pass `gh pr
# list` metadata here: list results do not run that per-PR nested-page preload.
# Text references, quotations, code blocks, cross-repository issues, and
# ambiguous closing identities fail closed.
# Args: $1=PR JSON, $2=expected repository slug
# Output: issue number
_pr_closing_link_issue_from_metadata() {
	local pr_json="$1"
	local repo_slug="$2"
	local repo_owner=""
	local repo_name=""
	local linked_issue=""

	[[ "$repo_slug" =~ ^[^/]+/[^/]+$ ]] || return 1
	repo_owner="${repo_slug%%/*}"
	repo_name="${repo_slug#*/}"
	linked_issue=$(printf '%s' "$pr_json" | jq -er \
		--arg owner "$repo_owner" --arg name "$repo_name" '
		(.closingIssuesReferences // null) as $references |
		select(($references | type) == "array" and ($references | length) == 1) |
		$references[0] |
		select((.number | type) == "number" and .number > 0) |
		select(((.repository.name // "") | ascii_downcase) == ($name | ascii_downcase)) |
		select(((.repository.owner.login // "") | ascii_downcase) == ($owner | ascii_downcase)) |
		.number
	' 2>/dev/null) || return 1
	[[ "$linked_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	printf '%s' "$linked_issue"
	return 0
}

# Args: $1=PR JSON, $2=expected repository slug, $3=expected issue number
_pr_closing_link_matches_issue() {
	local pr_json="$1"
	local repo_slug="$2"
	local expected_issue="$3"
	local linked_issue=""

	[[ "$expected_issue" =~ ^[1-9][0-9]*$ ]] || return 1
	linked_issue=$(_pr_closing_link_issue_from_metadata "$pr_json" "$repo_slug") || return 1
	[[ "$linked_issue" == "$expected_issue" ]] || return 1
	return 0
}

# GH#41681: one title-target rule for Pulse explicit association
# (_pmpc_corroborated_target) and the CI-repair ownership fence
# (dispatch-claim-helper.sh verify-pr-repair-target).
# Args: $1=PR title
# Output: the `tNNN`/`GH#NNN` title-prefix number
_pr_title_issue_target() {
	local pr_title="$1"
	[[ "$pr_title" =~ ^(t|GH#)([0-9]+)([^[:alnum:]_]|$) ]] || return 1
	printf '%s' "${BASH_REMATCH[2]}"
	return 0
}

# A title target counts only when a visible For/Ref body reference names the
# same number. Unlike the explicit-identity resolver, secondary sections and
# mid-line references are eligible: the title independently identifies the
# target. Quoted, fenced, indented-code and HTML-comment text never counts.
# Args: $1=PR title, $2=PR body
# Output: corroborated issue number
# Returns: 0 when corroborated, 1 otherwise
_pr_title_corroborated_issue() {
	local pr_title="$1"
	local pr_body="$2"
	local title_target="" target=""
	title_target=$(_pr_title_issue_target "$pr_title") || return 1
	target=$(printf '%s\n' "$pr_body" | awk -v target="$title_target" '
		{
			line = $0
			# Quoted fences must not open or close an unquoted code block.
			if (!comment && line ~ /^[[:space:]]*>/) next
			if (!fence) {
				visible = ""
				while (length(line)) {
					if (comment) {
						if (!match(line, /-->/)) { line = ""; break }
						line = substr(line, RSTART + RLENGTH)
						comment = 0
					} else if (match(line, /<!--/)) {
						visible = visible substr(line, 1, RSTART - 1) " "
						line = substr(line, RSTART + RLENGTH)
						comment = 1
					} else { visible = visible line; break }
				}
				line = visible
			}
			# Markdown fences allow at most three leading spaces, not tabs.
			if (line ~ /^ ? ? ?(```|~~~)/) {
				sub(/^[[:space:]]*/, "", line)
				match(line, /^(`+|~+)/)
				run = substr(line, 1, RLENGTH)
				if (!fence) {
					fence = 1; marker = substr(run, 1, 1); size = length(run)
				} else if (substr(run, 1, 1) == marker && length(run) >= size &&
					substr(line, length(run) + 1) ~ /^[[:space:]]*$/) fence = 0
				next
			}
			if (fence || line ~ /^[[:space:]]*>/ || line ~ /^(    |\t)/) next
			if (tolower(line) ~ ("(^|[^[:alnum:]_])(for|ref)[:[:space:]]+#" target "([^[:alnum:]_]|$)")) found = 1
		}
		END { if (found) print target }
	') || return 1
	[[ "$target" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$target"
	return 0
}
