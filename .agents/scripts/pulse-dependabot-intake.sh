#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dependabot-intake.sh — idempotent worker intake for stalled bot PRs.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_DEPENDABOT_INTAKE_LOADED:-}" ]] && return 0
_PULSE_DEPENDABOT_INTAKE_LOADED=1

: "${LOGFILE:=${HOME}/.aidevops/logs/pulse.log}"

# GH#39027: printed approval commands need approval_cli_prefix even when this
# module is sourced without shared-constants.sh.
if ! declare -F approval_cli_prefix >/dev/null 2>&1; then
	# shellcheck source=./shared-approval-cli.sh
	source "$(dirname "${BASH_SOURCE[0]}")/shared-approval-cli.sh"
fi

_pulse_dependabot_intake_marker() {
	local repo_slug="$1"
	local pr_number="$2"
	printf '<!-- aidevops:dependabot-pr-intake repo=%s pr=%s -->' "$repo_slug" "$pr_number"
	return 0
}

# Per-route dependency-bot identity (GH#39280). Dependabot keeps its built-in
# lane; other GitHub App bots qualify only via the maintainer-local
# `trusted_dependency_bots` repos.json field and are re-proven at exact head.
_PULSE_INTAKE_DEPENDABOT_SLUG="dependabot"
_PULSE_INTAKE_BASE_MISMATCH="base-entry-mismatch"
_PULSE_INTAKE_BOT_SLUG="$_PULSE_INTAKE_DEPENDABOT_SLUG"
_PULSE_INTAKE_BOT_NAME="Dependabot"

_pulse_dependency_bot_route_identity() {
	local pr_author="$1"
	local repo_slug="$2"
	local bot_slug=""

	_PULSE_INTAKE_BOT_SLUG="$_PULSE_INTAKE_DEPENDABOT_SLUG"
	_PULSE_INTAKE_BOT_NAME="Dependabot"
	case "$pr_author" in
	dependabot\[bot\] | app/dependabot | "") return 0 ;;
	esac
	declare -F _trusted_dependency_bot_for_author >/dev/null 2>&1 || return 1
	bot_slug=$(_trusted_dependency_bot_for_author "$pr_author" "$repo_slug") || return 1
	_PULSE_INTAKE_BOT_SLUG="$bot_slug"
	_PULSE_INTAKE_BOT_NAME="Dependency bot ${bot_slug}"
	return 0
}

# Build executable scope from the authentic source PR's exact current diff.
# The identity gate runs first; this second read binds the scope to the same
# head and rejects paths that cannot be represented safely in Markdown.
_pulse_dependabot_intake_scope_lines() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local reason="${4:-}"
	local scope_json=""
	local scope_head=""
	local paths=""
	local path=""

	scope_json=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json headRefOid,files 2>/dev/null) || return 1
	scope_head=$(printf '%s' "$scope_json" | jq -r '.headRefOid // ""' 2>/dev/null) || return 1
	[[ "$scope_head" == "$expected_head_sha" ]] || return 1
	paths=$(printf '%s' "$scope_json" | jq -er '
		if ((.files | type) != "array") or (.files | length) == 0
		then error("Dependabot diff files unavailable")
		else .files[] | .path
		end' 2>/dev/null) || return 1

	# approval-required briefs forbid allowlist edits. Declaring the shared
	# allowlist there made every intake overlap, so one stuck replacement
	# footprint-deferred all ecosystems (GH#36704).
	if [[ "$repo_slug" == "marcusquinn/aidevops" && "$reason" != "approval-required" ]]; then
		# shellcheck disable=SC2016 # Literal Markdown scope declaration.
		printf '%s\n' '- EDIT: `.agents/configs/trusted-dependabot-updates.conf`'
	fi
	while IFS= read -r path; do
		case "$path" in
		"" | /* | ../* | */../* | */.. | *'`'*) return 1 ;;
		esac
		[[ "$path" != *$'\r'* ]] || return 1
		# shellcheck disable=SC2016 # Literal Markdown code-span delimiters.
		printf -- '- EDIT: `%s`\n' "$path"
	done <<<"$paths"
	return 0
}

_pulse_dependabot_intake_election_rows() {
	local repo_slug="$1"
	local marker="$2"
	local issues_json="[]"

	# Do not use GitHub search for this identity check. Search indexing can lag
	# issue creation, so two Pulse cycles may both observe an invented absence.
	# The repository issue list is authoritative and the dependencies label keeps
	# the bounded read focused on generated intake candidates. The extra result is
	# a truncation sentinel: a saturated read is unknown, never absence.
	issues_json=$(gh_issue_list --repo "$repo_slug" --state open \
		--label dependencies --limit 501 \
		--json number,body,url,labels,assignees 2>/dev/null) || return 1
	printf '%s' "$issues_json" | jq -r --arg marker "$marker" '
		if length >= 501 then error("intake lookup truncated") else [.[]
			| ([.labels[]?.name // ""] | unique) as $labels
			| select(($labels | index("origin:worker")) != null)
			| select(($labels | index("dependencies")) != null)
			| select((.body // "") | contains($marker))] as $matches
		| if ($matches | length) == 0 then empty else
			(([$matches[]
				| select(((.assignees // []) | length) > 0 or
					([.labels[]?.name // ""] | any(. == "status:in-progress" or . == "status:in-review")))]
				| min_by(.number)) // ($matches | min_by(.number))) as $owner
			| $matches[]
			| (((.assignees // []) | length) == 0 and
				(([.labels[]?.name // ""] | any(. == "status:in-progress" or . == "status:in-review")) | not)) as $idle
			| [$owner.number, $owner.url, .number, $idle] | @tsv
		end end' 2>/dev/null
	return $?
}

_pulse_dependabot_existing_intake_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local marker="$3"
	local election_rows=""
	local canonical_number=""
	local canonical_url=""
	local candidate_number=""
	local candidate_idle=""

	[[ "$pr_number" =~ ^[0-9]+$ ]] || return 1
	election_rows=$(_pulse_dependabot_intake_election_rows "$repo_slug" "$marker") || return 1
	while IFS=$'\t' read -r canonical_number canonical_url candidate_number candidate_idle; do
		if [[ "$canonical_number" =~ ^[0-9]+$ && "$canonical_number" == "$candidate_number" ]]; then
			printf '%s\n' "$canonical_url"
			return 0
		fi
	done <<<"$election_rows"
	return 0
}

# Converge cross-runner search-then-create races on the same owner election used
# by dispatch. Active work wins; otherwise the oldest exact-marker issue wins.
# Only idle duplicates are closed, so reconciliation cannot terminate a live
# worker if two hosts briefly overlap before the dispatch target gate settles.
_pulse_dependabot_reconcile_duplicate_intakes() {
	local pr_number="$1"
	local repo_slug="$2"
	local marker="$3"
	local election_rows=""
	local canonical_number=""
	local canonical_url=""
	local duplicate_number=""
	local duplicate_idle=""
	local comment_marker=""
	local comment_body=""

	election_rows=$(_pulse_dependabot_intake_election_rows "$repo_slug" "$marker") || return 1
	while IFS=$'\t' read -r canonical_number canonical_url duplicate_number duplicate_idle; do
		[[ "$canonical_number" =~ ^[0-9]+$ && "$duplicate_number" =~ ^[0-9]+$ ]] || continue
		[[ "$duplicate_number" != "$canonical_number" && "$duplicate_idle" == "true" ]] || continue
		comment_marker="<!-- aidevops:dependabot-intake-duplicate canonical=${canonical_number} source_pr=${pr_number} -->"
		comment_body="${comment_marker}
Closing this generated intake as a duplicate of #${canonical_number}. Both issues target the same authenticated Dependabot PR #${pr_number}; Pulse elected the active issue, or otherwise the oldest exact-marker issue, as the canonical worker target."
		if [[ "${DRY_RUN:-0}" == "1" ]]; then
			echo "[pulse-dependabot-intake] DRY-RUN: would close duplicate intake #${duplicate_number}; canonical=#${canonical_number} source_pr=#${pr_number}" >>"$LOGFILE"
			continue
		fi
		declare -F _gh_idempotent_comment >/dev/null 2>&1 || return 1
		_gh_idempotent_comment "$duplicate_number" "$repo_slug" "$comment_marker" "$comment_body" "issue" || return 1
		gh issue close "$duplicate_number" --repo "$repo_slug" --reason "not planned" >/dev/null 2>&1 || return 1
		echo "[pulse-dependabot-intake] Closed duplicate intake #${duplicate_number}; canonical=#${canonical_number} source_pr=#${pr_number}" >>"$LOGFILE"
	done <<<"$election_rows"
	return 0
}

#
# GH#41092: Dependabot can retarget the same PR to a newer head after an intake
# completed. Prefer the completed intake recorded for the current head, else the
# newest. Prints "<number>\t<recorded-head>" (head from the head marker or the
# legacy "Observed head" line; empty when unrecorded). GH#43581: a closed
# worker intake awaiting labels prints "pending\t<number>" instead. It can
# suppress duplicate work but must never authorize closing the source.
_pulse_dependabot_completed_intake_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local marker="$3"
	local expected_head_sha="${4:-}"
	local issues_json="[]"

	issues_json=$(gh_issue_list --repo "$repo_slug" --state closed \
		--search "${_PULSE_INTAKE_BOT_NAME:-Dependabot} PR #${pr_number} in:title" --limit 20 \
		--json number,body,labels 2>/dev/null) || return 1
	printf '%s' "$issues_json" | jq -r --arg marker "$marker" --arg head "$expected_head_sha" '
		[.[]
			 | select((.body // "") | contains($marker))
			 | ([.labels[]?.name // ""] | unique) as $labels
			 | select(($labels | index("origin:worker")) != null)
			 | ($labels | index("status:done") != null) as $done
			 | select(($done and ($labels | index("solved:worker") != null))
				or ($labels | all(.[]; startswith("solved:") | not)))
			 | {number: .number, done: $done, head: (
				((.body // "") | capture("aidevops:dependabot-intake-head head=(?<h>[A-Za-z0-9_-]+) -->").h)
				// ((.body // "") | capture("Observed head: `(?<h>[A-Za-z0-9_-]+)`").h)
				// "")}
			 | select(.done or .head == "" or .head == $head)]
		| sort_by(-.number) as $matches
		| ($matches | map(select(.done))) as $completed
		| (first($completed[] | select($head != "" and .head == $head))
			// first($matches[] | select(.done | not))
			// $completed[0])
		| if . == null then ""
		  elif .done then "\(.number)\t\(.head)"
		  else "pending\t\(.number)"
		  end' 2>/dev/null
	return $?
}

# Prove that every file in the authentic source PR's exact current diff already
# has the same Git entry on the current default branch. This deliberately accepts
# exact content and mode equivalence only. Ecosystem-specific "newer version"
# inference is ambiguous, so unknown or non-identical state preserves the source.
_pulse_dependabot_source_content_on_base() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local snapshot=""
	local snapshot_values=""
	local snapshot_head=""
	local base_head=""
	local base_ref=""
	local default_branch=""
	local changed_files=""
	local file_count=""
	local paths=""
	local path=""
	local source_tree=""
	local base_tree=""
	local source_entry=""
	local base_entry=""

	_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON="evidence-unavailable"
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_HEAD=""
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_REF=""
	snapshot=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json headRefOid,baseRefOid,baseRefName,changedFiles,files 2>/dev/null) || return 2
	snapshot_values=$(printf '%s' "$snapshot" | jq -er '
		[.headRefOid, .baseRefOid, .baseRefName] as $refs
		| (.changedFiles | numbers) as $changed
		| (.files | arrays) as $files
		| if (($refs | map(select(strings and length > 0)) | length) == 3) and ($changed >= 0)
		  then [$refs[0], $refs[1], $refs[2], ($changed | tostring), ($files | length | tostring)] | @tsv
		  else error("invalid Dependabot coverage snapshot")
		  end' 2>/dev/null) || return 2
	IFS=$'\t' read -r snapshot_head base_head base_ref changed_files file_count <<<"$snapshot_values"
	[[ "$snapshot_head" == "$expected_head_sha" && "$file_count" == "$changed_files" ]] || return 2
	default_branch=$(gh api -X GET "repos/${repo_slug}" \
		--jq '.default_branch | strings | select(length > 0)' 2>/dev/null) || return 2
	[[ "$base_ref" == "$default_branch" ]] || return 2
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_HEAD="$base_head"
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_REF="$base_ref"
	if [[ "$changed_files" -eq 0 ]]; then
		_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON="no-remaining-source-diff"
		return 0
	fi
	paths=$(printf '%s' "$snapshot" | jq -er '
		.changedFiles as $changed
		| [.files[] | (.path | strings) as $path
			| select(.changeType == "ADDED" or .changeType == "MODIFIED") | $path] as $paths
		| if (($paths | length) == $changed) and (($paths | unique | length) == $changed)
		  then $paths[] else error("unsupported or duplicate Dependabot diff path") end' 2>/dev/null) || return 2

	source_tree=$(gh api -X GET "repos/${repo_slug}/git/trees/${expected_head_sha}" \
		-f recursive=1 2>/dev/null) || return 2
	base_tree=$(gh api -X GET "repos/${repo_slug}/git/trees/${base_head}" \
		-f recursive=1 2>/dev/null) || return 2
	printf '%s' "$source_tree" | jq -e '(.truncated == false) and (.tree | arrays | true)' >/dev/null 2>&1 || return 2
	printf '%s' "$base_tree" | jq -e '(.truncated == false) and (.tree | arrays | true)' >/dev/null 2>&1 || return 2

	while IFS= read -r path; do
		case "$path" in
		"" | /* | ../* | */../* | */..) return 2 ;;
		esac
		[[ "$path" != *$'\r'* ]] || return 2
		source_entry=$(printf '%s' "$source_tree" | jq -er --arg path "$path" \
			'[.tree[] | select(.path == $path and .type == "blob")] | if length == 1 then .[0] | [.sha, .mode, .type] | @tsv else error("source entry unavailable") end' 2>/dev/null) || return 2
		base_entry=$(printf '%s' "$base_tree" | jq -er --arg path "$path" \
			'[.tree[] | select(.path == $path and .type == "blob")] | if length == 1 then .[0] | [.sha, .mode, .type] | @tsv else error("base entry unavailable") end' 2>/dev/null) || return 2
		if [[ "$source_entry" != "$base_entry" ]]; then
			_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON="$_PULSE_INTAKE_BASE_MISMATCH"
			return 1
		fi
	done <<<"$paths"
	_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON="exact-source-content-on-base"
	return 0
}

# Close an authentic policy-held source PR only when its generated worker intake is
# terminal, a different same-repository PR verifiably merged to close it, and the
# current base exactly contains every file from the source dependency update.
# Missing, truncated, stale-head, or unavailable evidence preserves the hold.
_pulse_dependabot_close_superseded_source_pr() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local marker="$4"
	local intake_issue=""
	local intake_row=""
	local intake_head=""
	local superseding_pr=""
	local final_json=""
	local final_state=""
	local final_head=""
	local final_base_head=""
	local final_base_ref=""
	local close_comment=""
	local coverage_rc=0

	_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE=""
	_PULSE_DEPENDABOT_SUPERSEDING_PR=""
	_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON=""
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_HEAD=""
	_PULSE_DEPENDABOT_SUPERSESSION_BASE_REF=""
	_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD=""
	intake_row=$(_pulse_dependabot_completed_intake_issue \
		"$pr_number" "$repo_slug" "$marker" "$expected_head_sha") || return 2
	IFS=$'\t' read -r intake_issue intake_head <<<"$intake_row"
	if [[ "$intake_issue" == "pending" && "$intake_head" =~ ^[0-9]+$ ]]; then
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: closed intake #${intake_head} awaiting terminal labels; preserving source without duplicate intake" >>"$LOGFILE"
		return 3
	fi
	[[ "$intake_issue" =~ ^[0-9]+$ ]] || return 1
	_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD="${intake_head:-}"
	_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE="$intake_issue"
	declare -F _psh_find_merged_closer_for_closed_issue >/dev/null 2>&1 || return 2
	declare -F gh_pr_close_safe >/dev/null 2>&1 || return 2
	superseding_pr=$(_psh_find_merged_closer_for_closed_issue \
		"$repo_slug" "$intake_issue" "$pr_number" 2>/dev/null) || return 2
	[[ "$superseding_pr" =~ ^[0-9]+$ && "$superseding_pr" != "$pr_number" ]] || return 2
	_PULSE_DEPENDABOT_SUPERSEDING_PR="$superseding_pr"
	_pulse_dependabot_source_content_on_base \
		"$pr_number" "$repo_slug" "$expected_head_sha" || coverage_rc=$?
	if [[ "$coverage_rc" -ne 0 ]]; then
		[[ "$_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON" == "$_PULSE_INTAKE_BASE_MISMATCH" ]] && return 2
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: merged replacement PR #${superseding_pr} lacks exact source-content coverage (${_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON:-unknown}); preserving source" >>"$LOGFILE"
		return 2
	fi

	final_json=$(gh_pr_view "$pr_number" --repo "$repo_slug" \
		--json state,headRefOid,baseRefOid,baseRefName,labels 2>/dev/null) || return 2
	final_state=$(printf '%s' "$final_json" | jq -r '.state // ""' 2>/dev/null) || return 2
	final_head=$(printf '%s' "$final_json" | jq -r '.headRefOid // ""' 2>/dev/null) || return 2
	final_base_head=$(printf '%s' "$final_json" | jq -r '.baseRefOid // ""' 2>/dev/null) || return 2
	final_base_ref=$(printf '%s' "$final_json" | jq -r '.baseRefName // ""' 2>/dev/null) || return 2
	[[ "$final_state" == "OPEN" && "$final_head" == "$expected_head_sha" &&
		"$final_base_head" == "$_PULSE_DEPENDABOT_SUPERSESSION_BASE_HEAD" &&
		"$final_base_ref" == "$_PULSE_DEPENDABOT_SUPERSESSION_BASE_REF" ]] || return 2

	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-dependabot-intake] DRY-RUN: PR #${pr_number} in ${repo_slug} would close as superseded by merged PR #${superseding_pr} for completed intake #${intake_issue}" >>"$LOGFILE"
		return 0
	fi

	close_comment="<!-- aidevops:dependabot-source-superseded intake=${intake_issue} replacement=${superseding_pr} -->
Closing this Dependabot source PR as superseded: generated worker intake #${intake_issue} is terminal and was closed by verified merged replacement PR #${superseding_pr}.

The external-authority policy prevented unsafe automatic merge while the replacement converged. Pulse revalidated the authentic source head and proved that the current default branch exactly contains every file entry from the source dependency update immediately before this close.

_Closed by deterministic Dependabot lifecycle reconciliation (GH#30478)._"
	if ! gh_pr_close_safe "$pr_number" --repo "$repo_slug" --comment "$close_comment" >/dev/null 2>&1; then
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: verified replacement PR #${superseding_pr}, but source close failed" >>"$LOGFILE"
		return 2
	fi
	if declare -F _pulse_merge_invalidate_pr_list_cache >/dev/null 2>&1; then
		_pulse_merge_invalidate_pr_list_cache "$repo_slug" "closed superseded Dependabot source PR #${pr_number}"
	fi
	echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: closed as superseded by merged PR #${superseding_pr} for completed intake #${intake_issue}" >>"$LOGFILE"
	return 0
}

# Classify the one authenticity failure that is both exact-head verified and
# actionable without guessing: a genuine Dependabot PR whose commit set contains
# a commit not authored by Dependabot. Unknown snapshot failures remain write-free.
_pulse_dependabot_mark_modified_source_pr() {
	local pr_number="$1"
	local repo_slug="$2"
	local expected_head_sha="$3"
	local marker="<!-- aidevops:dependabot-modified-source head=${expected_head_sha} -->"
	local body=""

	declare -F _gh_idempotent_comment >/dev/null 2>&1 || return 1
	declare -F gh_pr_edit_safe >/dev/null 2>&1 || return 1
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-dependabot-intake] DRY-RUN: PR #${pr_number} in ${repo_slug} would receive an actionable maintainer hold for non-Dependabot commit authorship" >>"$LOGFILE"
		return 0
	fi
	body="${marker}
Pulse verified this PR's GitHub Bot identity, same-repository head, and exact head SHA, but the current commit set contains non-Dependabot commit authorship. Automated merge and worker intake remain blocked because a modified bot branch cannot be treated as an authentic Dependabot update.

Maintainer action: inspect the added commits, then either close and recreate the update from Dependabot or use the repository's existing current-head maintainer approval workflow after accepting the modified branch."
	_gh_idempotent_comment "$pr_number" "$repo_slug" "$marker" "$body" "pr" || return 1
	gh_pr_edit_safe "$pr_number" --repo "$repo_slug" \
		--add-label "needs-maintainer-review" >/dev/null 2>&1 || return 1
	echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: exact-head bot branch contains non-Dependabot commit authorship; added actionable maintainer hold" >>"$LOGFILE"
	return 0
}

# GH#43586: a closing reference is useful evidence for a hold, never proof
# for closing a source. Keep it separate from the verified superseding PR.
_pulse_dependabot_defer_source() {
	local pr="$1" repo="$2" head="$3" intake="$4" replacement="$5"
	local snapshot="" refs="" detail="No merged replacement could be verified." marker="" body=""
	snapshot=$(gh_pr_view "$pr" --repo "$repo" --json state,headRefOid,baseRefOid,baseRefName,labels 2>/dev/null) || return 1
	jq -e --arg head "$head" '.state == "OPEN" and .headRefOid == $head and
		(.labels | type == "array" and all(.[]; .name | type == "string"))' <<<"$snapshot" >/dev/null || return 1
	if jq -e 'any(.labels[]; .name == "hold-for-review")' <<<"$snapshot" >/dev/null; then
		return 0
	fi
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-dependabot-intake] DRY-RUN: would hold PR #${pr} in ${repo} for completed intake #${intake}" >>"$LOGFILE"
		return 0
	fi
	declare -F _gh_idempotent_comment >/dev/null 2>&1 || return 1
	declare -F gh_pr_edit_safe >/dev/null 2>&1 || return 1
	if [[ -z "$replacement" ]]; then
		refs=$(gh issue view "$intake" --repo "$repo" --json state,closedByPullRequestsReferences 2>/dev/null) || return 1
		replacement=$(jq -er --arg repo "$repo" --arg pr "$pr" '
			select(.state == "CLOSED") | [.closedByPullRequestsReferences[]
			| select((.repository.owner.login + "/" + .repository.name) == $repo)
			| .number | select(type == "number" and tostring != $pr)]
			| if length == 1 then .[0] else "none" end' <<<"$refs") || return 1
	fi
	if [[ "$replacement" =~ ^[0-9]+$ ]]; then
		detail="Related PR #${replacement} does not establish coverage of this update."
		if gh_pr_view "$replacement" --repo "$repo" --json state,changedFiles 2>/dev/null |
			jq -e '.state == "MERGED" and .changedFiles == 0' >/dev/null; then
			detail="Related PR #${replacement} merged with zero changed files."
		fi
	fi
	marker="<!-- aidevops:dependabot-source-deferred intake=${intake} replacement=${replacement} -->"
	body="${marker}
Intake #${intake} completed without verified coverage of this Dependabot update. ${detail}

Holding this PR for review. Please confirm whether to decline the update or resume it."
	_gh_idempotent_comment "$pr" "$repo" "$marker" "$body" "pr" || return 1
	gh_pr_edit_safe "$pr" --repo "$repo" --add-label hold-for-review >/dev/null 2>&1 || return 1
	echo "[pulse-dependabot-intake] Held PR #${pr} in ${repo} for completed intake #${intake}: ${detail}" >>"$LOGFILE"
	return 0
}

_pulse_dependabot_preflight_route() {
	local pr_number="$1" repo_slug="$2" pr_author="$3" expected_head_sha="$4" marker="$5"
	local reconcile_rc=0
	local bot_slug="${_PULSE_INTAKE_BOT_SLUG:-$_PULSE_INTAKE_DEPENDABOT_SLUG}"
	local authentic_rc=0

	#aidevops:trust-boundary — only a typed failure reached after exact-head Bot,
	# repository, and source-head verification may trigger a maintainer hold write.
	# GH#39280: configured bots get the same exact-head proof but no hold writes.
	if [[ "$bot_slug" == "$_PULSE_INTAKE_DEPENDABOT_SLUG" ]]; then
		_is_authentic_dependabot_pr "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" || authentic_rc=$?
	else
		declare -F _is_authentic_dependency_bot_pr >/dev/null 2>&1 || return 1
		_is_authentic_dependency_bot_pr "$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "$bot_slug" || authentic_rc=$?
	fi
	if [[ "$authentic_rc" -ne 0 ]]; then
		if [[ "$bot_slug" != "$_PULSE_INTAKE_DEPENDABOT_SLUG" ]]; then
			echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: configured dependency bot ${bot_slug} failed exact-head authenticity (${_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON:-unknown}); no intake" >>"$LOGFILE"
			return 1
		fi
		if [[ "${_TRUSTED_DEPENDABOT_AUTH_FAILURE_REASON:-}" == "commit-author-mismatch" ]] &&
			_pulse_dependabot_mark_modified_source_pr "$pr_number" "$repo_slug" "$expected_head_sha"; then
			return 5
		fi
		return 1
	fi
	if _pulse_dependabot_close_superseded_source_pr \
		"$pr_number" "$repo_slug" "$expected_head_sha" "$marker"; then
		return 4
	else
		reconcile_rc=$?
	fi
	[[ "$reconcile_rc" -eq 1 ]] && return 0
	[[ "$reconcile_rc" -eq 3 ]] && return 6
	# GH#41092: Dependabot retargeted this PR after the intake completed. The
	# default branch does not cover the current head (base-entry-mismatch) and the
	# completed intake was recorded for a different head (or a legacy intake
	# recorded none), so it cannot cover this head: create a fresh intake. The
	# open-intake marker check prevents duplicates on later same-head passes.
	if [[ "${_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE:-}" =~ ^[0-9]+$ &&
		"${_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON:-}" == "$_PULSE_INTAKE_BASE_MISMATCH" &&
		"${_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD:-}" != "$expected_head_sha" ]]; then
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: completed intake #${_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE} was for head ${_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD:-unrecorded}, not current head ${expected_head_sha}; creating fresh intake" >>"$LOGFILE"
		return 0
	fi
	if [[ "${_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE:-}" =~ ^[0-9]+$ ]]; then
		# Never turn transient tree failures, close failures or stale heads into holds.
		if [[ "$bot_slug" == "$_PULSE_INTAKE_DEPENDABOT_SLUG" &&
			(-z "$_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD" || "$_PULSE_DEPENDABOT_COMPLETED_INTAKE_HEAD" == "$expected_head_sha") &&
			(-z "$_PULSE_DEPENDABOT_SUPERSEDING_PR" || "$_PULSE_DEPENDABOT_SUPERSESSION_COVERAGE_REASON" == "$_PULSE_INTAKE_BASE_MISMATCH") ]] &&
			_pulse_dependabot_defer_source "$pr_number" "$repo_slug" "$expected_head_sha" \
				"$_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE" "$_PULSE_DEPENDABOT_SUPERSEDING_PR"; then
			return 6
		fi
		if [[ "${_PULSE_DEPENDABOT_SUPERSEDING_PR:-}" =~ ^[0-9]+$ ]]; then
			echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: completed intake #${_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE} replacement #${_PULSE_DEPENDABOT_SUPERSEDING_PR} lacks verified dependency-content coverage; preserving source without duplicate intake" >>"$LOGFILE"
		else
			echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: completed intake #${_PULSE_DEPENDABOT_COMPLETED_INTAKE_ISSUE} has no verified merged replacement; preserving source without duplicate intake" >>"$LOGFILE"
		fi
	else
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: completed-intake reconciliation evidence unavailable; preserving source without duplicate intake" >>"$LOGFILE"
	fi
	return 6
}

# Return 0 when the source PR carries an explicit maintainer-review hold,
# 1 when it does not, and 2 when the live label state cannot be verified.
_pulse_dependabot_pr_has_maintainer_hold() {
	local pr_number="$1"
	local repo_slug="$2"
	local labels=""

	declare -F gh_pr_view >/dev/null 2>&1 || return 2
	labels=$(gh_pr_view "$pr_number" --repo "$repo_slug" --json labels \
		--jq '[.labels[].name] | join(",")' 2>/dev/null) || return 2
	[[ ",${labels}," == *",needs-maintainer-review,"* ]]
	return $?
}

_pulse_dependabot_intake_body() {
	local pr_number="$1"
	local repo_slug="$2"
	local head_sha="$3"
	local reason="$4"
	local marker="$5"
	local scope_lines="$6"
	local policy_guidance="Do not edit framework trust policy from this project repository."
	local reference_guidance="Preserve exact-head bot identity, repository ownership, commit provenance, dependency allowlist, and security checks; route repairs without granting merge authority."
	local approval_guidance=""
	local bot_name="${_PULSE_INTAKE_BOT_NAME:-Dependabot}"

	if [[ "$repo_slug" == "marcusquinn/aidevops" ]]; then
		policy_guidance="If the source PR is safe but only outside the maintained trust policy, update the narrow policy with evidence."
		reference_guidance="Follow the trusted boundary in \`.agents/scripts/trusted-dependabot-lib.sh\` and the repair-routing pattern in \`.agents/scripts/pulse-merge-process-routing.sh::_route_pr_to_fix_worker\`."
	fi
	if [[ "$reason" == "approval-required" ]]; then
		approval_guidance="The dependency allowlist and security checks passed; only current-head maintainer crypto-approval is missing. Do not change the allowlist to resolve this gate. Valid resolutions: an authorized maintainer runs \`$(approval_cli_prefix) approve pr ${pr_number} ${repo_slug}\`, or deliver a maintainer-authored replacement PR with the identical diff. Pulse closes the bot PR as superseded after the replacement merges. Never manufacture approval or weaken the approval gate."
		policy_guidance=""
	fi

	cat <<-EOF
		## ${bot_name} PR worker intake

		Pulse verified GitHub's live ${bot_name} Bot identity, same-repository head ownership,
		the exact observed head, and ${bot_name} commit authorship. Automated merge did not
		proceed because: **${reason}**.

		Source PR: https://github.com/${repo_slug}/pull/${pr_number}
		Observed head: \`${head_sha}\`

		### Worker objective

		Inspect the dependency update and terminal checks, reproduce relevant failures, and
		deliver the smallest safe replacement or repair PR. ${policy_guidance} If the
		update is unsafe or intentionally deferred, apply an explicit maintainer-review hold
		with rationale. Close or supersede the source PR only after preserving this evidence.

		${approval_guidance}

		In the replacement PR body, refer to the source PR only as \`Supersedes #${pr_number}\`.
		Never put a closing keyword (close, fix, resolve) before the source PR number; the only
		closing reference is this intake issue.

		### Files Scope

		${scope_lines}

		Start from the source PR diff. The exact paths above are the initial executable boundary.
		${reference_guidance}

		### Verification

		Run the dependency ecosystem's targeted install, typecheck, tests, and security checks;
		then run repository-required checks for changed files. Verify the source PR is merged,
		closed as superseded, or explicitly held before completing this issue.

		${marker}
		<!-- aidevops:dependabot-intake-head head=${head_sha} -->
	EOF
	return 0
}

_pulse_dependabot_intake_lock_dir() {
	local pr_number="$1"
	local repo_slug="$2"
	local lock_root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/locks"
	local repo_key="${repo_slug//[^a-zA-Z0-9_.-]/-}"

	printf '%s/dependabot-intake-%s-%s.lock' "$lock_root" "$repo_key" "$pr_number"
	return 0
}

_pulse_dependabot_acquire_intake_lock() {
	local pr_number="$1"
	local repo_slug="$2"
	local output_var="$3"
	local lock_path=""
	local lock_pid=""
	local stale_dir=""
	local attempt=0

	lock_path=$(_pulse_dependabot_intake_lock_dir "$pr_number" "$repo_slug") || return 1
	mkdir -p "${lock_path%/*}" 2>/dev/null || return 1
	while ! mkdir "$lock_path" 2>/dev/null; do
		lock_pid=""
		[[ -f "${lock_path}/pid" ]] && lock_pid=$(<"${lock_path}/pid")
		if [[ "$lock_pid" =~ ^[1-9][0-9]*$ ]] && ! kill -0 "$lock_pid" 2>/dev/null; then
			stale_dir="${lock_path}.stale.$$"
			if mv "$lock_path" "$stale_dir" 2>/dev/null; then
				rm -rf "$stale_dir"
				continue
			fi
		fi
		attempt=$((attempt + 1))
		[[ "$attempt" -lt 300 ]] || return 1
		sleep 0.1
	done
	printf '%s\n' "$$" >"${lock_path}/pid" 2>/dev/null || {
		rmdir "$lock_path" 2>/dev/null || true
		return 1
	}
	printf -v "$output_var" '%s' "$lock_path"
	return 0
}

_pulse_dependabot_release_intake_lock() {
	local lock_dir="$1"
	local lock_pid=""

	[[ -n "$lock_dir" && -d "$lock_dir" ]] || return 0
	[[ -f "${lock_dir}/pid" ]] && lock_pid=$(<"${lock_dir}/pid")
	[[ "$lock_pid" == "$$" ]] || return 1
	rm -f "${lock_dir}/pid" 2>/dev/null || return 1
	rmdir "$lock_dir" 2>/dev/null || return 1
	return 0
}

_pulse_dependabot_preserve_existing_intake() {
	local pr_number="$1"
	local repo_slug="$2"
	local marker="$3"
	local existing_url="$4"

	_pulse_dependabot_reconcile_duplicate_intakes "$pr_number" "$repo_slug" "$marker" ||
		echo "[pulse-dependabot-intake] WARN: duplicate intake reconciliation unavailable for PR #${pr_number} in ${repo_slug}; preserving canonical issue" >>"$LOGFILE"
	echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: existing worker issue ${existing_url}" >>"$LOGFILE"
	return 0
}

_pulse_dependabot_reconcile_after_create() {
	local pr_number="$1"
	local repo_slug="$2"
	local marker="$3"

	# A local mutex cannot serialize separate Pulse hosts. Give the authoritative
	# issue list a short consistency window, then close any idle later duplicate.
	sleep "${PULSE_DEPENDABOT_RECONCILE_DELAY_SECONDS:-3}"
	_pulse_dependabot_reconcile_duplicate_intakes "$pr_number" "$repo_slug" "$marker" ||
		echo "[pulse-dependabot-intake] WARN: post-create duplicate reconciliation unavailable for PR #${pr_number} in ${repo_slug}; next cycle will retry" >>"$LOGFILE"
	return 0
}

# Provision every requested intake label, then create the worker issue.
# On any failure: remove body file, release lock, log, and return non-zero.
# On success: print the created issue output on stdout.
_pulse_dependabot_create_intake_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local body_file="$3"
	local lock_dir="$4"
	local issue_output=""
	local create_rc=0
	local create_reason=""

	# gh rejects issue creation if any requested label is missing. Ensure the
	# full intake set (including the dedup label dependencies) idempotently first.
	if ! declare -F managed_labels_ensure_dependabot_intake_set >/dev/null 2>&1 ||
		! declare -F _gh_managed_label_names_snapshot >/dev/null 2>&1 ||
		! declare -F _gh_managed_label_create_runner >/dev/null 2>&1 ||
		! managed_labels_ensure_dependabot_intake_set "$repo_slug" \
			_gh_managed_label_names_snapshot _gh_managed_label_create_runner; then
		rm -f "$body_file"
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: intake labels unavailable; worker issue not created" >>"$LOGFILE"
		return 1
	fi
	issue_output=$(gh_create_issue --repo "$repo_slug" \
		--title "${_PULSE_INTAKE_BOT_NAME:-Dependabot} PR #${pr_number} requires worker resolution" \
		--body-file "$body_file" \
		--label "auto-dispatch,origin:worker,tier:standard,dependencies" 2>&1) || {
		create_rc=$?
		# Wrapper INFO notices may precede (or follow) the actual gh error.
		# Keep the last non-empty diagnostic, flattened and bounded for the log.
		local output_line=""
		while IFS= read -r output_line; do
			[[ -n "${output_line//[[:space:]]/}" && "$output_line" != *"[INFO]"* ]] || continue
			create_reason="$output_line"
		done <<<"$issue_output"
		create_reason=$(printf '%s' "${create_reason:-gh issue create exited ${create_rc} without a diagnostic}" | tr -c '[:print:]' ' ' | cut -c 1-200)
		rm -f "$body_file"
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: worker issue creation failed: ${create_reason}" >>"$LOGFILE"
		return "$create_rc"
	}
	printf '%s\n' "$issue_output"
	return 0
}

_pulse_route_dependabot_pr_to_worker_issue() {
	local pr_number="$1"
	local repo_slug="$2"
	local pr_author="$3"
	local expected_head_sha="$4"
	local reason="${5:-policy-ineligible}"
	local marker=""
	local existing_url=""
	local temp_dir=""
	local body_file=""
	local issue_output=""
	local lock_dir=""
	local hold_rc=0
	local preflight_rc=0
	local scope_lines=""

	case "$reason" in
	policy-ineligible | approval-required | terminal-ci-failure | merge-conflict) ;;
	*) reason="policy-ineligible" ;;
	esac
	declare -F _is_authentic_dependabot_pr >/dev/null 2>&1 || return 1
	_pulse_dependency_bot_route_identity "$pr_author" "$repo_slug" || return 1
	# GH#39280: configured non-Dependabot bots have no dependency allowlist, so
	# only exact-head terminal CI failures and merge conflicts route to intake.
	if [[ "$_PULSE_INTAKE_BOT_SLUG" != "$_PULSE_INTAKE_DEPENDABOT_SLUG" ]]; then
		case "$reason" in
		terminal-ci-failure | merge-conflict) ;;
		*) return 1 ;;
		esac
	fi
	declare -F gh_create_issue >/dev/null 2>&1 || return 1
	declare -F gh_issue_list >/dev/null 2>&1 || return 1
	declare -F gh_pr_view >/dev/null 2>&1 || return 1
	marker=$(_pulse_dependabot_intake_marker "$repo_slug" "$pr_number") || return 1
	existing_url=$(_pulse_dependabot_existing_intake_issue "$pr_number" "$repo_slug" "$marker") || return 1
	if [[ -n "$existing_url" ]]; then
		_pulse_dependabot_preserve_existing_intake "$pr_number" "$repo_slug" "$marker" "$existing_url"
		return 0
	fi
	_pulse_dependabot_preflight_route \
		"$pr_number" "$repo_slug" "$pr_author" "$expected_head_sha" "$marker" || preflight_rc=$?
	[[ "$preflight_rc" -eq 0 ]] || return "$preflight_rc"
	_pulse_dependabot_pr_has_maintainer_hold "$pr_number" "$repo_slug" || hold_rc=$?
	case "$hold_rc" in
	0)
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: preserving explicit needs-maintainer-review hold; no worker issue created" >>"$LOGFILE"
		return 3
		;;
	1) ;;
	*)
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: live maintainer-review hold state unavailable; failing closed" >>"$LOGFILE"
		return 1
		;;
	esac
	if [[ "${DRY_RUN:-0}" == "1" ]]; then
		echo "[pulse-dependabot-intake] DRY-RUN: authentic PR #${pr_number} in ${repo_slug} would route ${reason} to a worker issue" >>"$LOGFILE"
		return 0
	fi
	if ! _pulse_dependabot_acquire_intake_lock "$pr_number" "$repo_slug" lock_dir; then
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: worker intake lock unavailable" >>"$LOGFILE"
		return 1
	fi
	existing_url=$(_pulse_dependabot_existing_intake_issue "$pr_number" "$repo_slug" "$marker") || {
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		return 1
	}
	if [[ -n "$existing_url" ]]; then
		_pulse_dependabot_release_intake_lock "$lock_dir" || return 1
		_pulse_dependabot_preserve_existing_intake "$pr_number" "$repo_slug" "$marker" "$existing_url"
		return 0
	fi
	scope_lines=$(_pulse_dependabot_intake_scope_lines \
		"$pr_number" "$repo_slug" "$expected_head_sha" "$reason") || {
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: exact-head Files Scope unavailable; failing before issue creation" >>"$LOGFILE"
		return 1
	}

	temp_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	mkdir -p "$temp_dir" 2>/dev/null || {
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		return 1
	}
	body_file=$(mktemp "${temp_dir}/dependabot-intake.XXXXXX") || {
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		return 1
	}
	_pulse_dependabot_intake_body "$pr_number" "$repo_slug" "$expected_head_sha" "$reason" "$marker" "$scope_lines" >"$body_file" || {
		rm -f "$body_file"
		_pulse_dependabot_release_intake_lock "$lock_dir" || true
		return 1
	}
	issue_output=$(_pulse_dependabot_create_intake_issue \
		"$pr_number" "$repo_slug" "$body_file" "$lock_dir") || return $?
	rm -f "$body_file"
	_pulse_dependabot_release_intake_lock "$lock_dir" || return 1
	_pulse_dependabot_reconcile_after_create "$pr_number" "$repo_slug" "$marker"
	echo "[pulse-dependabot-intake] PR #${pr_number} in ${repo_slug}: routed ${reason} to ${issue_output}" >>"$LOGFILE"
	return 0
}
