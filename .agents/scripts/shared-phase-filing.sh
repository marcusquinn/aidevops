#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared Phase Filing Helpers (t2740 — Gap C)
# =============================================================================
# Sequential phase auto-filing for parent-task issues. When a phase child PR
# merges and its linked child issue is closed, this module inspects the parent
# issue's ## Phases section and auto-files the next phase as a new child issue.
#
# Public API:
#   - auto_file_next_phase <child_issue> <repo_slug>
#       Finds the parent-task issue for the closed child, parses its ## Phases
#       section, and files the next unfiled phase marked [auto-fire:on-prior-merge].
#       Best-effort; failures are logged but never propagate.
#   - auto_file_next_unfiled_parent_phase <parent_issue> <repo_slug>
#       Bootstraps phase-only parent-task issues that have planned phases but
#       zero filed children by filing the first unfiled phase as a child issue.
#
# Feature flag:
#   AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=0|1 (default 1, ON since t2787)
#   When 0, auto_file_next_phase is a no-op. Defaults to 1 (enabled).
#
# Phase line format in parent issue body's ## Phases section:
#   - Phase <N> - <description> [auto-fire:on-prior-merge] [#<child_issue>]
#   - **Phase <N> — <description>** [#<child_issue>]
#   - Phase <N> - <description> [requires-decision]
#
# The marker [auto-fire:on-prior-merge] opts a phase into auto-filing.
# The marker [requires-decision] explicitly blocks auto-filing.
# Sequential post-merge filing requires [auto-fire:on-prior-merge]. Bootstrap
# filing accepts unmarked phases unless [requires-decision] is present.
# Phases that already have a #<child_issue> reference are skipped (dedup).
#
# Parent discovery:
#   From the closed child issue body, extracts Ref #NNN, For #NNN, or
#   Parent: #NNN back-references and checks each for parent-task label.
#
# Usage: source "${SCRIPT_DIR}/shared-phase-filing.sh"
#
# Dependencies:
#   - gh CLI
#   - shared-constants.sh (for gh_create_issue, gh_issue_comment)
#   - LOGFILE env var (for logging; falls back to /dev/null)
#
# Cross-references:
#   - t2740/GH#20476 (this feature)
#   - auto-decomposer-scanner.sh (initial decomposition; this handles N→N+1)
#   - pulse-merge.sh::_handle_post_merge_actions (call site)
#   - reference/parent-task-lifecycle.md (overall lifecycle)
# =============================================================================

# Include guard — prevent double-sourcing.
[[ -n "${_SHARED_PHASE_FILING_LOADED:-}" ]] && return 0
_SHARED_PHASE_FILING_LOADED=1

_PHASE_FILING_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
# shellcheck source=shared-phase-table.sh
[[ -f "${_PHASE_FILING_DIR}/shared-phase-table.sh" ]] && source "${_PHASE_FILING_DIR}/shared-phase-table.sh"

# Feature flag: default ON since Phase 1 (parser) and Phase 2 (close guard) landed (t2787).
# Override: AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE=0 to disable.
AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE="${AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE:-1}"

# Phase marker constants — single source of truth for marker string values
# used by _parse_phases_section, _phase_marker_for_line, and auto_file_next_phase.
# Keeps the codebase DRY and satisfies the repeated-string-literal quality gate.
_PHASE_MARKER_AUTO_FIRE="auto-fire"
_PHASE_MARKER_REQUIRES_DECISION="requires-decision"
_PHASE_MARKER_NONE="none"
# Idle-parent progression mode / child trigger reason (GH#38349).
_PHASE_MODE_SEQUENTIAL="sequential"

_phase_log() {
	local _log="${LOGFILE:-/dev/null}"
	echo "[phase-filing] $*" >>"$_log"
	return 0
}

_phase_labels_has() {
	local labels_csv="$1" needle="$2"
	case ",${labels_csv}," in
	*,"${needle}",*) return 0 ;;
	esac
	return 1
}

#######################################
# Find the parent-task issue for a child issue by scanning the child's
# body for back-references (Ref #NNN, For #NNN, Parent: #NNN) and
# checking each referenced issue for the parent-task label.
#
# Args: $1=child_issue, $2=repo_slug
# Output: parent issue number on stdout (empty if none found)
# Returns: 0 always
#######################################
_find_parent_task_for_child() {
	local child_issue="$1"
	local repo_slug="$2"
	local child_api="repos/${repo_slug}/issues/${child_issue}"

	# Read child issue body and title in a single API call
	local child_body child_title
	local _child_json
	_child_json=$(gh api "$child_api" \
		--jq '{body: (.body // ""), title: (.title // "")}' 2>/dev/null) || _child_json=""
	[[ -n "$_child_json" ]] || return 0
	child_body=$(printf '%s' "$_child_json" | jq -r '.body // ""')
	child_title=$(printf '%s' "$_child_json" | jq -r '.title // ""')
	[[ -n "$child_body" ]] || return 0

	# Extract issue references from body: Ref #NNN, For #NNN, Parent: #NNN
	# Also match "parent-task #NNN" and "parent #NNN" patterns
	local refs
	refs=$(printf '%s\n%s' "$child_body" "$child_title" \
		| grep -ioE '(Ref|For|Parent:?|parent-task)\s*#[0-9]+' \
		| grep -oE '[0-9]+' \
		| sort -un)
	[[ -n "$refs" ]] || return 0

	# Check each referenced issue for parent-task label
	local ref_num
	while IFS= read -r ref_num; do
		[[ -n "$ref_num" ]] || continue
		local ref_labels
		ref_labels=$(gh api "repos/${repo_slug}/issues/${ref_num}" \
			--jq '[.labels[].name] | join(",")' 2>/dev/null) || ref_labels=""
		if [[ ",${ref_labels}," == *",parent-task,"* ]]; then
			printf '%s' "$ref_num"
			return 0
		fi
	done <<< "$refs"

	return 0
}

#######################################
# Determine the marker for a phase line. Shared by list-form and bold-form
# parsers. Explicit inline markers take precedence; otherwise the fallback
# is used (caller supplies 'none' for list form, or the global-opt-in value
# for bold form so <!-- phase-auto-fire:on --> can flip narrative phases).
#
# Args: $1=line, $2=fallback_marker
# Output: marker on stdout (auto-fire|requires-decision|none|<fallback>)
# Returns: 0 always
#######################################
_phase_marker_for_line() {
	local line="$1" fallback="${2:-$_PHASE_MARKER_NONE}"
	if grep -qiF '[auto-fire:on-prior-merge]' <<<"$line"; then
		printf '%s' "$_PHASE_MARKER_AUTO_FIRE"
	elif grep -qiF '[requires-decision]' <<<"$line"; then
		printf '%s' "$_PHASE_MARKER_REQUIRES_DECISION"
	else
		printf '%s' "$fallback"
	fi
	return 0
}

#######################################
# Parse a single list-form phase line:
#   - Phase <N> - <description> [auto-fire:on-prior-merge] [#<child>]
#   - Phase <N>: <description> [requires-decision]
# Separator is `-` or `:`, flexible whitespace.
#
# Args: $1=line
# Output: tab-separated <phase_num>\t<desc>\t<marker>\t<child_ref> on stdout
#         (empty output if line doesn't match list form)
# Returns: 0 always
#######################################
_parse_phase_line_list_form() {
	local line="$1"
	grep -qE '^[[:space:]]*-[[:space:]]+[Pp]hase[[:space:]]+[0-9]+' <<<"$line" || return 0

	local phase_num description marker child_ref
	phase_num=$(printf '%s' "$line" | grep -oE '[Pp]hase[[:space:]]+[0-9]+' | grep -oE '[0-9]+')

	# Description: strip leading "- Phase N -/:", trailing child ref, then
	# trailing marker brackets (order matters — see t2755 parser notes).
	description=$(printf '%s' "$line" | sed -E \
		-e 's/^[[:space:]]*-[[:space:]]+[Pp]hase[[:space:]]+[0-9]+[[:space:]]*[-:][[:space:]]*//' \
		-e 's/[[:space:]]*#[0-9]+[[:space:]]*$//' \
		-e 's/[[:space:]]*\[(auto-fire|requires-decision)[^]]*\][[:space:]]*$//')

	marker=$(_phase_marker_for_line "$line" "$_PHASE_MARKER_NONE")

	# Child ref: accept a trailing bare #NNN or a Markdown-linked issue ref.
	# Managed planning briefs commonly render children as [#NNN](issue-url);
	# treating those as unfiled leaves completed native sub-issue graphs stuck.
	child_ref=$(printf '%s' "$line" |
		sed -E 's/\]\([^)]*\)[[:space:]]*$/]/' |
		sed -nE 's/.*#([0-9]+)\]?[[:space:]]*$/\1/p')

	printf '%s\t%s\t%s\t%s\n' "$phase_num" "$description" "$marker" "$child_ref"
	return 0
}

#######################################
# Parse a single bold-heading phase line:
#   **Phase <N> — <description>**
#   **Phase <N> - <description> [auto-fire:on-prior-merge]**
#   **Phase <N>: <description>** #<child>
#   **Phase <N> — <description> #<child>**
# Separators: em-dash, en-dash, hyphen, colon (any non-alnum leading char).
# Child ref may appear inside or outside the bold span.
#
# Args: $1=line, $2=global_auto_fire (fallback marker when none explicit)
# Output: tab-separated <phase_num>\t<desc>\t<marker>\t<child_ref> on stdout
#         (empty output if line doesn't match bold form)
# Returns: 0 always
#######################################
_parse_phase_line_bold_form() {
	local line="$1" global_auto_fire="${2:-none}"
	grep -qE '^[[:space:]]*([-*+][[:space:]]+)?\*\*[Pp]hase[[:space:]]+[0-9]+' <<<"$line" || return 0

	local phase_num description marker child_ref
	phase_num=$(printf '%s' "$line" | grep -oE '\*\*[Pp]hase[[:space:]]+[0-9]+' | grep -oE '[0-9]+')

	# Description extraction for bold form:
	#   1. Strip leading **Phase N (with trailing whitespace)
	#   2. Strip leading non-alnum separator run (em-dash/en-dash/hyphen/colon/space)
	#   3. Strip trailing child ref, closing `**`, marker brackets — in that order
	#      so #NNN appearing INSIDE the bold span (**Phase N — desc #NNN**) is
	#      matched before we lose the `**` terminator, and markers adjacent to
	#      the closing `**` (**Phase N — desc [auto-fire:on-prior-merge]**) are
	#      peeled cleanly.
	description=$(printf '%s' "$line" \
		| sed -E 's/^[[:space:]]*[-*+][[:space:]]+//' \
		| sed -E 's/^\*\*[Pp]hase[[:space:]]+[0-9]+[[:space:]]*//' \
		| sed -E 's/^[^[:alnum:]]*//' \
		| sed -E 's/[[:space:]]*#[0-9]+[[:space:]]*\*\*[[:space:]]*$//;s/[[:space:]]*#[0-9]+[[:space:]]*$//;s/\*\*[[:space:]]*:?[[:space:]]*//;s/[[:space:]]*\[(auto-fire|requires-decision)[^]]*\][[:space:]]*$//')

	marker=$(_phase_marker_for_line "$line" "$global_auto_fire")

	# Child ref: match bare or Markdown-linked #NNN either outside or inside
	# the bold span. Strip the link destination and closing `**` first so the
	# anchored tail regex finds each supported form.
	child_ref=$(printf '%s' "$line" \
		| sed -E 's/\]\([^)]*\)(\*\*)?[[:space:]]*$/]\1/' \
		| sed -E 's/\*\*[[:space:]]*$//' \
		| sed -nE 's/.*#([0-9]+)\]?[[:space:]]*$/\1/p')

	printf '%s\t%s\t%s\t%s\n' "$phase_num" "$description" "$marker" "$child_ref"
	return 0
}

#######################################
# Parse a single numbered-list phase line:
#   1. **Name.** description [#<child>]
#   2. description [requires-decision] [#<child>]
# Mirrors parent-status-helper.sh::_parse_phase_lines so both parsers accept
# the same forms.
#
# Args: $1=line
# Output: tab-separated <phase_num>\t<desc>\t<marker>\t<child_ref> on stdout
#         (empty output if line doesn't match numbered form)
# Returns: 0 always
#######################################
_parse_phase_line_numbered_form() {
	local line="$1"
	grep -qE '^[[:space:]]*[0-9]+\.[[:space:]]+' <<<"$line" || return 0

	local phase_num description marker child_ref
	phase_num=$(printf '%s' "$line" | sed -E 's/^[[:space:]]*([0-9]+)\..*/\1/')

	description=$(printf '%s' "$line" | sed -E \
		-e 's/^[[:space:]]*[0-9]+\.[[:space:]]+//' \
		-e 's/[[:space:]]*#[0-9]+[[:space:]]*$//' \
		-e 's/[[:space:]]*\[(auto-fire|requires-decision)[^]]*\][[:space:]]*$//')

	marker=$(_phase_marker_for_line "$line" "$_PHASE_MARKER_NONE")

	child_ref=$(printf '%s' "$line" |
		sed -E 's/\]\([^)]*\)[[:space:]]*$/]/' |
		sed -nE 's/.*#([0-9]+)\]?[[:space:]]*$/\1/p')

	printf '%s\t%s\t%s\t%s\n' "$phase_num" "$description" "$marker" "$child_ref"
	return 0
}

#######################################
# Parse the ## Phases section from a parent issue body.
# Outputs one line per phase in tab-separated format:
#   phase_num\tdescription\tmarker\tchild_issue
#
# Supported phase-line forms (mixable within a single body):
#   List form:  - Phase <N> - <description> [marker] [#<child>]
#   Bold form:  **Phase <N> — <description> [marker]** [#<child>]
#   Numbered:   <N>. <description> [marker] [#<child>]
#
# marker is one of: auto-fire, requires-decision, none
# child_issue is the issue number (digits only) or empty
#
# Global opt-in: an HTML comment `<!-- phase-auto-fire:on -->` anywhere in
# the parent body flips ALL bold-form phases without explicit markers to
# `auto-fire`. List-form phases always require explicit markers (conservative
# — the legacy convention is opt-in per line).
#
# Args: $1=parent_body
# Output: phase lines on stdout
# Returns: 0 always
#######################################
_parse_phases_section() {
	local body="$1"
	[[ -n "$body" ]] || return 0

	# Global opt-in marker: flips narrative bold-form phases to auto-fire.
	local global_auto_fire="$_PHASE_MARKER_NONE"
	if grep -qF '<!-- phase-auto-fire:on -->' <<<"$body"; then
		global_auto_fire="$_PHASE_MARKER_AUTO_FIRE"
	fi

	# Extract the ## Phases section: everything between "## Phases" and the
	# next ## heading (or end of string). Use awk for multi-line extraction.
	local phases_block parsed_rows=""
	phases_block=$(awk '
		/^## Phases/ { found=1; next }
		found && /^## / { exit }
		found { print }
	' <<<"$body")
	if [[ -n "$phases_block" ]]; then
		# Dispatch each non-empty line to the appropriate per-form parser.
		# Each helper emits a parsed row on match or nothing on no-match, so a
		# simple serial call chain is sufficient — no duplicate emission risk.
		parsed_rows=$(printf '%s\n' "$phases_block" | while IFS= read -r line; do
			[[ -n "$line" ]] || continue
			_parse_phase_line_list_form "$line"
			_parse_phase_line_bold_form "$line" "$global_auto_fire"
			_parse_phase_line_numbered_form "$line"
		done)
		if [[ -n "$parsed_rows" ]]; then
			printf '%s\n' "$parsed_rows"
			return 0
		fi
	fi

	# Fallback: Markdown phase table in ## Phases or ## Children (GH#42496).
	if declare -F _parse_phase_table_in_body >/dev/null 2>&1; then
		_parse_phase_table_in_body "$body"
	fi
	return 0
}

#######################################
# Build the worker-ready issue body for a newly auto-filed phase child.
# Includes 5+ heading signals (What, Why, How, Acceptance, Session Origin)
# so brief-readiness-helper.sh skips separate brief creation (t2417).
#
# Args: $1=parent_issue, $2=parent_title, $3=phase_num, $4=phase_desc,
#       $5=repo_slug
# Output: issue body on stdout
# Returns: 0 always
#######################################
_build_phase_child_body() {
	local parent_issue="$1"
	local parent_title="$2"
	local phase_num="$3"
	local phase_desc="$4"
	local repo_slug="$5"
	local trigger_reason="${6:-post-merge}"
	local prior_desc="The prerequisite phase for Phase ${phase_num}"
	if [[ "$phase_num" =~ ^[0-9]+$ ]]; then
		prior_desc="Phase $((phase_num - 1))"
	fi
	local why_detail="This phase was auto-filed after the prior phase's PR merged successfully.
Parent task #${parent_issue} (_${parent_title}_) uses sequential phase
decomposition. ${prior_desc} has been completed and merged."
	if [[ "$trigger_reason" == "bootstrap" ]]; then
		why_detail="This phase was auto-filed because parent task #${parent_issue} (_${parent_title}_)
declares planned phases but had no worker-dispatchable child issue for the next
phase. Filing Phase ${phase_num} moves the parent out of the parent-task dispatch
block while preserving the parent as the tracker."
	elif [[ "$trigger_reason" == "$_PHASE_MODE_SEQUENTIAL" ]]; then
		why_detail="This phase was auto-filed because every previously filed phase child of
parent task #${parent_issue} (_${parent_title}_) is closed and Phase ${phase_num} is
the next declared phase without a child issue (GH#38349)."
	fi

	cat <<MD
<!-- aidevops:generator=phase-autofile parent=${parent_issue} phase=${phase_num} -->

## What

Implement Phase ${phase_num} of parent-task [#${parent_issue}](https://github.com/${repo_slug}/issues/${parent_issue}): ${phase_desc}

## Why

${why_detail}

## How

1. Read the parent issue at https://github.com/${repo_slug}/issues/${parent_issue}
   for full context on the overall task and this phase's requirements.
2. Review any prior phase PRs for patterns and conventions established.
3. Implement Phase ${phase_num}: ${phase_desc}
4. Use \`Resolves #<this-issue>\` in the PR body and \`For #${parent_issue}\`
   to reference the parent without closing it.

## Acceptance

- Phase ${phase_num} implementation complete per parent issue description
- All modified files pass linting (shellcheck for .sh, markdownlint for .md)
- Tests added or updated as appropriate

## Session Origin

Auto-filed by \`shared-phase-filing.sh\` (t2740) after prior phase merged.
Parent: #${parent_issue}. Ref #${parent_issue}.
MD
	return 0
}

#######################################
# Append " #<child>" to the first phase-<N> line inside the ## Phases
# section, in any form _parse_phases_section accepts (list, bold, numbered).
# Lines outside the section, including other numbered lists, are untouched;
# a line that already carries the ref is left as is (GH#38349).
#
# Args: $1=body, $2=phase_num, $3=child_issue_num
# Output: the (possibly unchanged) body on stdout
# Returns: 0 always
#######################################
_phase_body_with_child_ref() {
	local body="$1"
	local phase_num="$2"
	local child_issue_num="$3"
	local updated=""
	updated=$(printf '%s\n' "$body" | awk -v n="$phase_num" -v c="$child_issue_num" '
		/^## / { in_phases = ($0 ~ /^## Phases/) }
		in_phases && !filed {
			# Exactly the forms the _parse_phase_line_* parsers accept: a bare
			# list phase uses "-" only; "*"/"+" bullets count only before bold.
			end_re = "([^0-9]|$)"
			list_re = "^[[:space:]]*-[[:space:]]+[Pp]hase[[:space:]]+" n end_re
			bold_re = "^[[:space:]]*([-*+][[:space:]]+)?\\*\\*[Pp]hase[[:space:]]+" n end_re
			num_re = "^[[:space:]]*" n "\\.[[:space:]]+"
			if ($0 ~ list_re || $0 ~ bold_re || $0 ~ num_re) {
				filed = 1
				if ($0 !~ ("#" c end_re)) {
					sub(/[[:space:]]*$/, "")
					$0 = $0 " #" c
				}
			}
		}
		{ print }
	')
	if [[ "$updated" == "$body" ]] && declare -F _phase_table_body_with_child_ref >/dev/null 2>&1; then
		_phase_table_body_with_child_ref "$body" "$phase_num" "$child_issue_num"
		return 0
	fi
	printf '%s\n' "$updated"
	return 0
}

#######################################
# Update the parent issue's ## Phases section to record the newly filed
# child issue number on the appropriate phase line. Best-effort.
#
# Args: $1=parent_issue, $2=repo_slug, $3=phase_num, $4=child_issue_num
# Globals: sets _PHASE_SECTION_RECORDED=1 only when the parent body now
#          records the child on that phase (edit succeeded or already present)
# Returns: 0 always
#######################################
_update_parent_phases_section() {
	local parent_issue="$1"
	local repo_slug="$2"
	local phase_num="$3"
	local child_issue_num="$4"
	local _log="${LOGFILE:-/dev/null}"
	local parent_api="repos/${repo_slug}/issues/${parent_issue}"
	_PHASE_SECTION_RECORDED=0

	# Read current parent body
	local parent_body updated_body recorded_child=""
	parent_body=$(gh api "$parent_api" \
		--jq '.body // ""' 2>/dev/null) || parent_body=""
	[[ -n "$parent_body" ]] || return 0

	updated_body=$(_phase_body_with_child_ref "$parent_body" "$phase_num" "$child_issue_num")

	# Only update if the body actually changed
	if [[ "$updated_body" != "$parent_body" ]]; then
		# gh_issue_edit_safe is always available via shared-constants.sh
		if gh_issue_edit_safe "$parent_issue" --repo "$repo_slug" \
			--body "$updated_body" 2>>"$_log"; then
			_PHASE_SECTION_RECORDED=1
			_phase_log "Updated parent #${parent_issue} ## Phases section with child #${child_issue_num} for Phase ${phase_num}"
		else
			_phase_log "Failed to record child #${child_issue_num} on Phase ${phase_num} of parent #${parent_issue}"
		fi
		return 0
	fi
	recorded_child=$(_parse_phases_section "$parent_body" |
		awk -F'\t' -v n="$phase_num" '$1 == n { print $4; exit }')
	[[ "$recorded_child" == "$child_issue_num" ]] && _PHASE_SECTION_RECORDED=1
	return 0
}

#######################################
# Build a filesystem-safe lock key for a parent/phase pair.
#
# Args: $1=repo_slug, $2=parent_issue, $3=phase_num
# Output: sanitized lock key on stdout
# Returns: 0 always
#######################################
_phase_filing_lock_key() {
	local repo_slug="$1"
	local parent_issue="$2"
	local phase_num="$3"
	printf '%s' "${repo_slug}-parent-${parent_issue}-phase-${phase_num}" \
		| tr '/[:space:]' '---' \
		| tr -cd 'A-Za-z0-9._-'
	return 0
}

#######################################
# Acquire a local mkdir mutex for a parent/phase filing transition.
# Prevents same-host pulse/full-loop workers from both observing an unfiled
# phase and creating duplicate child issues before either updates the parent.
#
# Args: $1=repo_slug, $2=parent_issue, $3=phase_num
# Output: acquired lockdir on stdout
# Returns: 0 when acquired, 1 when another live owner holds the lock
#######################################
_phase_acquire_filing_lock() {
	local repo_slug="$1"
	local parent_issue="$2"
	local phase_num="$3"
	local lock_root="${AIDEVOPS_PHASE_FILING_LOCK_ROOT:-${HOME}/.aidevops/locks/phase-filing}"
	local lock_key
	lock_key=$(_phase_filing_lock_key "$repo_slug" "$parent_issue" "$phase_num")
	local lock_dir="${lock_root}/${lock_key}.lockdir"

	mkdir -p "$lock_root" 2>/dev/null || return 1
	if mkdir "$lock_dir" 2>/dev/null; then
		printf '%s\n' "$$" >"${lock_dir}/pid" 2>/dev/null || true
		printf '%s' "$lock_dir"
		return 0
	fi

	local owner_pid=""
	if [[ -f "${lock_dir}/pid" ]]; then
		owner_pid=$(tr -cd '0-9' <"${lock_dir}/pid" 2>/dev/null || true)
	fi
	if [[ -n "$owner_pid" ]] && kill -0 "$owner_pid" 2>/dev/null; then
		_phase_log "Parent #${parent_issue}: Phase ${phase_num} filing lock held by PID ${owner_pid} — skip duplicate filing attempt"
		return 1
	fi

	_phase_log "Parent #${parent_issue}: Phase ${phase_num} filing lock stale — reclaiming"
	rm -rf "$lock_dir" 2>/dev/null || true
	if mkdir "$lock_dir" 2>/dev/null; then
		printf '%s\n' "$$" >"${lock_dir}/pid" 2>/dev/null || true
		printf '%s' "$lock_dir"
		return 0
	fi
	_phase_log "Parent #${parent_issue}: Phase ${phase_num} filing lock race lost after stale cleanup"
	return 1
}

#######################################
# Release a phase filing lock only when still owned by this process.
#
# Args: $1=lock_dir
# Returns: 0 always
#######################################
_phase_release_filing_lock() {
	local lock_dir="$1"
	[[ -n "$lock_dir" && -d "$lock_dir" ]] || return 0
	local owner_pid=""
	if [[ -f "${lock_dir}/pid" ]]; then
		owner_pid=$(tr -cd '0-9' <"${lock_dir}/pid" 2>/dev/null || true)
	fi
	[[ -z "$owner_pid" || "$owner_pid" == "$$" ]] || return 0
	rm -rf "$lock_dir" 2>/dev/null || true
	return 0
}

#######################################
# Find an already-open child issue for the deterministic parent/phase title.
# This is a GitHub-side idempotency guard used after taking the local mutex.
#
# Args: $1=repo_slug, $2=parent_issue, $3=phase_num, $4=phase_desc,
#       $5=state (open by default; "all" also links a closed child whose ref
#       never reached the parent body, GH#38349)
# Output: issue number on stdout (empty if none found)
# Returns: 0 always
#######################################
_find_existing_phase_child_issue() {
	local repo_slug="$1"
	local parent_issue="$2"
	local phase_num="$3"
	local phase_desc="$4"
	local issue_state="${5:-open}"
	local issue_title="Phase ${phase_num} of #${parent_issue}: ${phase_desc}"
	local search_query="Phase ${phase_num} of #${parent_issue} in:title"
	local issue_num=""

	issue_num=$(gh issue list --repo "$repo_slug" \
		--state "$issue_state" \
		--search "$search_query" \
		--json number,title \
		--jq '.[] | [.number, .title] | @tsv' 2>/dev/null \
		| while IFS=$'\t' read -r candidate_num candidate_title; do
			if [[ "$candidate_title" == "$issue_title" ]]; then
				printf '%s\n' "$candidate_num"
			fi
		done \
		| sort -n \
		| sed -n '1p') || issue_num=""
	printf '%s' "$issue_num"
	return 0
}

#######################################
# Create a phase child issue under an idempotency lock, or reuse an already
# open deterministic-title child if another worker created it first.
#
# Args: $1=parent_issue, $2=parent_title, $3=phase_num, $4=phase_desc,
#       $5=repo_slug, $6=trigger_reason
# Output: child issue URL on stdout (empty on failure/lock contention)
# Returns: 0 always
#######################################
_create_or_reuse_phase_child_issue() {
	local parent_issue="$1"
	local parent_title="$2"
	local phase_num="$3"
	local phase_desc="$4"
	local repo_slug="$5"
	local trigger_reason="${6:-post-merge}"
	local parent_labels="${7:-}"
	local lock_dir=""

	lock_dir=$(_phase_acquire_filing_lock "$repo_slug" "$parent_issue" "$phase_num") || lock_dir=""
	if [[ -z "$lock_dir" ]]; then
		return 0
	fi

	local existing_issue_num search_state="open"
	[[ "$trigger_reason" == "$_PHASE_MODE_SEQUENTIAL" ]] && search_state="all"
	existing_issue_num=$(_find_existing_phase_child_issue "$repo_slug" "$parent_issue" "$phase_num" "$phase_desc" "$search_state")
	if [[ -n "$existing_issue_num" ]]; then
		_phase_log "Parent #${parent_issue}: Phase ${phase_num} already has open child #${existing_issue_num} by deterministic-title search — reuse"
		_phase_release_filing_lock "$lock_dir"
		printf 'https://github.com/%s/issues/%s' "$repo_slug" "$existing_issue_num"
		return 0
	fi

	local new_issue_url
	new_issue_url=$(_create_phase_child_issue \
		"$parent_issue" "$parent_title" "$phase_num" "$phase_desc" "$repo_slug" "$trigger_reason" "$parent_labels")
	_phase_release_filing_lock "$lock_dir"
	printf '%s' "${new_issue_url:-}"
	return 0
}

#######################################
# Identify which phase number a merged child issue belongs to.
# First tries matching by child reference in phases data.
# Falls back to matching by phase number in the child issue's title.
#
# Args: $1=child_issue, $2=repo_slug, $3=phases (tab-separated phase lines)
# Output: phase number on stdout (empty if not found)
# Returns: 0 always
#######################################
_identify_merged_phase() {
	local child_issue="$1"
	local repo_slug="$2"
	local phases="$3"
	local child_api="repos/${repo_slug}/issues/${child_issue}"
	local merged_phase_num=""

	# Try matching by child_ref recorded in phases data
	local _phase_row=""
	while IFS= read -r _phase_row; do
		[[ -n "$_phase_row" ]] || continue
		_split_phase_row "$_phase_row"
		if [[ "$_PHASE_ROW_CHILD" == "$child_issue" ]]; then
			merged_phase_num="$_PHASE_ROW_NUM"
			break
		fi
	done <<< "$phases"

	if [[ -z "$merged_phase_num" ]]; then
		# Child issue not found in any phase line — may be a non-phase child
		# or the parent's ## Phases section was not updated with the child ref.
		# Fallback: match by phase number in the child issue's title.
		local child_title
		child_title=$(gh api "$child_api" \
			--jq '.title // ""' 2>/dev/null) || child_title=""
		if [[ -n "$child_title" ]]; then
			local title_phase_num
			title_phase_num=$(printf '%s' "$child_title" \
				| grep -ioE '[Pp]hase[[:space:]]+[0-9]+[a-z]?' \
				| grep -ioE '[0-9]+[a-z]?$' \
				| tr '[:upper:]' '[:lower:]' \
				| sed -n '1p')
			if [[ -n "$title_phase_num" ]]; then
				merged_phase_num="$title_phase_num"
				_phase_log "Child #${child_issue}: matched Phase ${merged_phase_num} via title '${child_title}'"
			fi
		fi
	fi

	printf '%s' "$merged_phase_num"
	return 0
}

#######################################
# Build and create a new phase child issue on GitHub.
# Handles issue body generation, signature footer appending, and issue creation.
#
# Args: $1=parent_issue, $2=parent_title, $3=phase_num, $4=phase_desc, $5=repo_slug
# Output: new issue URL on stdout (empty on failure)
# Returns: 0 always
#######################################
_create_phase_child_issue() {
	local parent_issue="$1"
	local parent_title="$2"
	local phase_num="$3"
	local phase_desc="$4"
	local repo_slug="$5"
	local trigger_reason="${6:-post-merge}"
	local parent_labels="${7:-}"
	local _log="${LOGFILE:-/dev/null}"

	local issue_body
	issue_body=$(_build_phase_child_body \
		"$parent_issue" "$parent_title" "$phase_num" "$phase_desc" "$repo_slug" "$trigger_reason")

	# Append signature footer
	local _phase_sig=""
	local _sig_helper="${AGENTS_DIR:-${HOME}/.aidevops/agents}/scripts/gh-signature-helper.sh"
	if [[ -x "$_sig_helper" ]]; then
		_phase_sig=$("$_sig_helper" footer --no-session --tokens 0 \
			--session-type routine 2>/dev/null || true)
	fi

	local issue_title="Phase ${phase_num} of #${parent_issue}: ${phase_desc}"
	local child_tier="tier:standard"
	if _phase_labels_has "$parent_labels" "tier:thinking"; then
		child_tier="tier:thinking"
	fi
	local issue_labels="auto-dispatch,${child_tier},origin:worker"
	local new_issue_url

	# gh_create_issue is always available via shared-constants.sh (sourced
	# by pulse-wrapper.sh before this module). Handles origin labelling
	# and signature injection automatically.
	new_issue_url=$(gh_create_issue --repo "$repo_slug" \
		--title "$issue_title" \
		--label "$issue_labels" \
		--body "${issue_body}${_phase_sig}" 2>>"$_log")

	if [[ -n "${new_issue_url:-}" ]] && declare -F _phase_link_native_sub_issue >/dev/null 2>&1; then
		local created_num=""
		created_num=$(printf '%s' "$new_issue_url" | grep -oE '[0-9]+$' || true)
		[[ -n "$created_num" ]] && _phase_link_native_sub_issue "$parent_issue" "$created_num" "$repo_slug"
	fi

	printf '%s' "${new_issue_url:-}"
	return 0
}

#######################################
# File the first unfiled phase for a parent-task issue that has a ## Phases
# plan but no filed children. This is the bootstrap path used by parent-task
# reconciliation; post-merge sequencing still uses auto_file_next_phase.
#
# Mode "sequential" (GH#38349) is the idle-parent progression path: the caller
# has verified every filed child is closed. It files only the first unfiled
# phase, stops when that phase is requires-decision (a real human decision),
# and honours an existing hold-for-review instead of filing around it.
#
# Args: $1=parent_issue, $2=repo_slug, $3=mode ("" bootstrap | "sequential")
# Returns: 0 if a phase child was filed, 1 otherwise
#######################################
# Return 0 when a parent-task issue is dependency-blocked (GH#42157) so phase
# bootstrap and sequential auto-filing never spawn auto-dispatch children early.
# Fast-blocks on status:blocked or needs-dependency without API calls, delegates
# to pulse-dep-graph.sh::is_blocked_by_unresolved when loaded, and falls back to
# the native GitHub blocked_by REST endpoint (failing open if unavailable).
_phase_parent_is_dependency_blocked() {
	local parent_issue="$1"
	local repo_slug="$2"
	local labels_csv="${3:-}"
	local parent_body="${4:-}"
	local parent_title="${5:-}"

	case ",${labels_csv}," in
	*,status:blocked,*)
		_phase_log "Parent #${parent_issue}: carries status:blocked, skip phase filing"
		return 0
		;;
	*,needs-dependency,*)
		_phase_log "Parent #${parent_issue}: carries needs-dependency, skip phase filing"
		return 0
		;;
	esac

	if declare -F is_blocked_by_unresolved >/dev/null 2>&1; then
		local labels_json="[]"
		if [[ -n "$labels_csv" ]]; then
			labels_json=$(printf '%s' "$labels_csv" | jq -Rc 'split(",") | map(select(length > 0) | {name: .})' 2>/dev/null) || labels_json="[]"
		fi
		if is_blocked_by_unresolved "$parent_body" "$repo_slug" "$parent_issue" "$labels_json" "$parent_title"; then
			_phase_log "Parent #${parent_issue}: has unresolved dependency blocker, skip phase filing"
			return 0
		fi
		return 1
	fi

	local open_blockers=""
	open_blockers=$(gh api "repos/${repo_slug}/issues/${parent_issue}/dependencies/blocked_by" \
		--jq '[.[] | select((.state // "") | test("^open$"; "i")) | .number] | join(",")' 2>/dev/null) || open_blockers=""
	if [[ -n "$open_blockers" ]]; then
		_phase_log "Parent #${parent_issue}: blocked by open native dependency #${open_blockers}, skip phase filing"
		return 0
	fi
	return 1
}

_select_next_unfiled_phase() {
	local parent_issue="$1" repo_slug="$2" phases="$3" sequential="$4"
	local has_dag_gates=0 _phase_row=""
	_PHASE_SEL_NUM=""
	_PHASE_SEL_DESC=""
	_PHASE_SEL_MARKER=""
	if printf '%s\n' "$phases" | awk -F'\t' '$5 != "" { found=1; exit } END { exit !found }'; then
		has_dag_gates=1
	fi
	while IFS= read -r _phase_row; do
		[[ -n "$_phase_row" ]] || continue
		_split_phase_row "$_phase_row"
		[[ "$_PHASE_ROW_NUM" =~ ^[0-9]+[a-z]?$ && -z "$_PHASE_ROW_CHILD" ]] || continue
		if [[ "$_PHASE_ROW_MARKER" == "$_PHASE_MARKER_REQUIRES_DECISION" ]]; then
			if [[ "$sequential" -eq 1 && "$has_dag_gates" -eq 0 ]]; then
				_phase_log "Parent #${parent_issue}: Phase ${_PHASE_ROW_NUM} requires a decision, stop sequential filing"
				return 1
			fi
			continue
		fi
		if [[ -n "${_PHASE_ROW_GATES:-}" ]] && declare -F _phase_gate_deps_satisfied >/dev/null 2>&1; then
			if ! _phase_gate_deps_satisfied "$_PHASE_ROW_GATES" "$phases" "$repo_slug"; then
				_phase_log "Parent #${parent_issue}: Phase ${_PHASE_ROW_NUM} gate (${_PHASE_ROW_GATES}) not satisfied yet, skip"
				continue
			fi
		fi
		_PHASE_SEL_NUM="$_PHASE_ROW_NUM"
		_PHASE_SEL_DESC="$_PHASE_ROW_DESC"
		_PHASE_SEL_MARKER="$_PHASE_ROW_MARKER"
		return 0
	done <<< "$phases"
	return 1
}

auto_file_next_unfiled_parent_phase() {
	local parent_issue="$1"
	local repo_slug="$2"
	local mode="${3:-}"
	local sequential=0 trigger_reason="bootstrap"
	if [[ "$mode" == "$_PHASE_MODE_SEQUENTIAL" ]]; then
		sequential=1
		trigger_reason="$_PHASE_MODE_SEQUENTIAL"
	fi
	[[ "$parent_issue" =~ ^[0-9]+$ && -n "$repo_slug" ]] || return 1
	[[ "${AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE:-0}" == "1" ]] || return 1

	local parent_api="repos/${repo_slug}/issues/${parent_issue}"
	local parent_body parent_title parent_labels _parent_json
	_parent_json=$(gh api "$parent_api" \
		--jq '{body: (.body // ""), title: (.title // ""), labels: [.labels[].name]}' 2>/dev/null) || _parent_json=""
	[[ -n "$_parent_json" ]] || return 1
	parent_body=$(printf '%s' "$_parent_json" | jq -r '.body // ""')
	parent_title=$(printf '%s' "$_parent_json" | jq -r '.title // ""')
	parent_labels=$(printf '%s' "$_parent_json" | jq -r '.labels | join(",")')
	if _phase_labels_has "$parent_labels" "no-auto-dispatch"; then
		_phase_log "Parent #${parent_issue}: carries no-auto-dispatch, skip phase bootstrap"
		return 1
	fi
	if [[ "$sequential" -eq 1 ]] && _phase_labels_has "$parent_labels" "hold-for-review"; then
		_phase_log "Parent #${parent_issue}: carries hold-for-review, skip sequential phase filing"
		return 1
	fi
	if _phase_parent_is_dependency_blocked "$parent_issue" "$repo_slug" "$parent_labels" "$parent_body" "$parent_title"; then
		return 1
	fi

	local phases
	phases=$(_parse_phases_section "$parent_body")
	[[ -n "$phases" ]] || return 1
	_select_next_unfiled_phase "$parent_issue" "$repo_slug" "$phases" "$sequential" || return 1

	local next_phase_num="$_PHASE_SEL_NUM" next_desc="$_PHASE_SEL_DESC" next_marker="$_PHASE_SEL_MARKER"
	[[ -n "$next_phase_num" && -n "$next_desc" ]] || return 1

	_phase_log "Bootstrapping Phase ${next_phase_num} ('${next_desc}', marker=${next_marker}) for parent #${parent_issue}"
	local new_issue_url
	new_issue_url=$(_create_or_reuse_phase_child_issue \
		"$parent_issue" "$parent_title" "$next_phase_num" "$next_desc" "$repo_slug" "$trigger_reason" "$parent_labels")
	[[ -n "$new_issue_url" ]] || return 1

	local new_issue_num; new_issue_num=$(printf '%s' "$new_issue_url" | grep -oE '[0-9]+$')
	[[ -n "$new_issue_num" ]] || return 1
	_update_parent_phases_section "$parent_issue" "$repo_slug" "$next_phase_num" "$new_issue_num"
	if [[ "$sequential" -eq 1 && "${_PHASE_SECTION_RECORDED:-0}" != "1" ]]; then
		_phase_log "Parent #${parent_issue}: could not record #${new_issue_num} on Phase ${next_phase_num}; leave for hold"
		return 1
	fi
	local filing_note="Phase-only parent bootstrap: auto-filed"
	[[ "$sequential" -eq 1 ]] &&
		filing_note="All filed phase children are closed; sequential progression linked"
	gh_issue_comment "$parent_issue" --repo "$repo_slug" \
		--body "${filing_note} Phase ${next_phase_num} as #${new_issue_num}: ${next_desc}

_Sequential phase filing by \`shared-phase-filing.sh\` (t2740, GH#38349)._" >/dev/null 2>&1 || true
	_phase_log "Bootstrapped Phase ${next_phase_num} as #${new_issue_num} for parent #${parent_issue}"
	return 0
}

#######################################
# Post phase-transition notifications after a new child issue is filed.
# Updates the parent issue's ## Phases section with the new child reference
# and posts a completion notification comment on the parent.
#
# Args: $1=parent_issue, $2=repo_slug, $3=next_phase_num, $4=new_issue_num,
#       $5=merged_phase_num, $6=child_issue, $7=next_desc
# Returns: 0 always
#######################################
_post_phase_transition_notifications() {
	local parent_issue="$1"
	local repo_slug="$2"
	local next_phase_num="$3"
	local new_issue_num="$4"
	local merged_phase_num="$5"
	local child_issue="$6"
	local next_desc="$7"
	local _log="${LOGFILE:-/dev/null}"

	# Update parent's ## Phases section with the new child reference
	_update_parent_phases_section \
		"$parent_issue" "$repo_slug" "$next_phase_num" "$new_issue_num"

	# Post a notification comment on the parent issue
	local notify_comment="Phase ${merged_phase_num} completed (child #${child_issue} merged). Auto-filed Phase ${next_phase_num} as #${new_issue_num}: ${next_desc}

_Sequential phase auto-filing by \`shared-phase-filing.sh\` (t2740)._"

	# gh_issue_comment is always available via shared-constants.sh
	gh_issue_comment "$parent_issue" --repo "$repo_slug" \
		--body "$notify_comment" 2>>"$_log" || true

	return 0
}

#######################################
# Read parent issue metadata and ensure it is still open before it can drive
# next-phase auto-filing.
#
# Args: $1=parent_issue, $2=repo_slug
# Globals: _PHASE_PARENT_BODY, _PHASE_PARENT_TITLE
# Returns: 0 always
#######################################
_read_open_phase_parent_fields() {
	local parent_issue="$1"
	local repo_slug="$2"
	local parent_api
	local parent_state parent_labels _parent_json _parent_fields
	local _parent_state_b64 _parent_labels_b64 _parent_title_b64 _parent_body_b64
	printf -v parent_api 'repos/%s/issues/%s' "$repo_slug" "$parent_issue"

	_PHASE_PARENT_BODY=""
	_PHASE_PARENT_TITLE=""
	_PHASE_PARENT_LABELS=""
	_parent_json=$(gh api "$parent_api" \
		--jq '{body: (.body // ""), title: (.title // ""), state: (.state // ""), labels: [(.labels // [])[].name]}' 2>/dev/null) || _parent_json=""
	[[ -n "$_parent_json" ]] || return 0

	_parent_fields=$(printf '%s' "$_parent_json" | jq -r '[
		("x" + ((.state // "") | @base64)),
		("x" + (([(.labels // [])[] | if type == "object" then .name else . end] | join(",")) | @base64)),
		("x" + ((.title // "") | @base64)),
		("x" + ((.body // "") | @base64))
	] | @tsv') || _parent_fields=""
	[[ -n "$_parent_fields" ]] || return 0
	IFS=$'\t' read -r _parent_state_b64 _parent_labels_b64 _parent_title_b64 _parent_body_b64 <<<"$_parent_fields"
	parent_state=$(printf '%s' "${_parent_state_b64#x}" | base64 -d 2>/dev/null) || parent_state=""
	parent_labels=$(printf '%s' "${_parent_labels_b64#x}" | base64 -d 2>/dev/null) || parent_labels=""
	_PHASE_PARENT_TITLE=$(printf '%s' "${_parent_title_b64#x}" | base64 -d 2>/dev/null) || _PHASE_PARENT_TITLE=""
	_PHASE_PARENT_BODY=$(printf '%s' "${_parent_body_b64#x}" | base64 -d 2>/dev/null) || _PHASE_PARENT_BODY=""
	_PHASE_PARENT_LABELS="$parent_labels"
	if [[ "$parent_state" != "open" ]]; then
		_phase_log "Parent #${parent_issue}: state is '${parent_state}', not open — skip auto-file"
		_PHASE_PARENT_BODY=""
		_PHASE_PARENT_TITLE=""
		return 0
	fi
	if _phase_labels_has "$parent_labels" "no-auto-dispatch"; then
		_phase_log "Parent #${parent_issue}: carries no-auto-dispatch, skip auto-file"
		_PHASE_PARENT_BODY=""
		_PHASE_PARENT_TITLE=""
		return 0
	fi
	if _phase_parent_is_dependency_blocked "$parent_issue" "$repo_slug" "$parent_labels" "$_PHASE_PARENT_BODY" "$_PHASE_PARENT_TITLE"; then
		_PHASE_PARENT_BODY=""
		_PHASE_PARENT_TITLE=""
		return 0
	fi

	return 0
}

#######################################
# Main entry point: auto-file the next phase for a parent-task issue
# after a child phase PR merges.
#
# Called from pulse-merge.sh::_handle_post_merge_actions and
# full-loop-helper.sh::cmd_merge after a successful PR merge closes
# a child issue.
#
# Guards:
#   1. Feature flag AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE must be 1
#   2. Child issue must reference a parent-task issue
#   3. Parent issue must still be open and not carry no-auto-dispatch
#   4. Parent must have a ## Phases section
#   5. Next phase must exist, be marked [auto-fire:on-prior-merge],
#      and not already have a child issue filed
#
# Args: $1=child_issue (just closed), $2=repo_slug
# Returns: 0 always (best-effort, failures logged)
#######################################
_select_next_phase_after_merge() {
	local parent_issue="$1" phases="$2" merged_phase_num="$3" repo_slug="$4" child_issue="$5"
	local _phase_row=""
	_PHASE_SEL_NUM=""
	_PHASE_SEL_DESC=""
	_PHASE_SEL_MARKER=""
	_PHASE_SEL_CHILD=""

	while IFS= read -r _phase_row; do
		[[ -n "$_phase_row" ]] || continue
		_split_phase_row "$_phase_row"
		[[ -n "${_PHASE_ROW_GATES:-}" && -z "$_PHASE_ROW_CHILD" ]] || continue
		case ",${_PHASE_ROW_GATES}," in
		*,"${merged_phase_num}",*) ;;
		*) continue ;;
		esac
		if [[ "$_PHASE_ROW_MARKER" != "$_PHASE_MARKER_AUTO_FIRE" ]]; then
			_phase_log "Parent #${parent_issue}: Phase ${_PHASE_ROW_NUM} gated on ${merged_phase_num} has marker '${_PHASE_ROW_MARKER}', skip"
			continue
		fi
		if declare -F _phase_gate_deps_satisfied >/dev/null 2>&1 &&
			! _phase_gate_deps_satisfied "$_PHASE_ROW_GATES" "$phases" "$repo_slug" "$child_issue"; then
			_phase_log "Parent #${parent_issue}: Phase ${_PHASE_ROW_NUM} waiting on remaining gates (${_PHASE_ROW_GATES}), skip"
			continue
		fi
		_PHASE_SEL_NUM="$_PHASE_ROW_NUM"
		_PHASE_SEL_DESC="$_PHASE_ROW_DESC"
		_PHASE_SEL_MARKER="$_PHASE_ROW_MARKER"
		_PHASE_SEL_CHILD="$_PHASE_ROW_CHILD"
		return 0
	done <<< "$phases"

	if [[ "$merged_phase_num" =~ ^[0-9]+$ ]]; then
		local linear_next=$((merged_phase_num + 1))
		while IFS= read -r _phase_row; do
			[[ -n "$_phase_row" ]] || continue
			_split_phase_row "$_phase_row"
			if [[ "$_PHASE_ROW_NUM" == "$linear_next" ]]; then
				_PHASE_SEL_NUM="$linear_next"
				_PHASE_SEL_DESC="$_PHASE_ROW_DESC"
				_PHASE_SEL_MARKER="$_PHASE_ROW_MARKER"
				_PHASE_SEL_CHILD="$_PHASE_ROW_CHILD"
				return 0
			fi
		done <<< "$phases"
	fi
	return 1
}

auto_file_next_phase() {
	local child_issue="$1"
	local repo_slug="$2"
	local _log="${LOGFILE:-/dev/null}"

	if [[ "${AIDEVOPS_SEQUENTIAL_PHASE_AUTOFILE:-0}" != "1" ]]; then
		return 0
	fi
	[[ -n "$child_issue" ]] || return 0
	_phase_log "Checking child #${child_issue} in ${repo_slug} for parent-task phase auto-filing"

	local parent_issue
	parent_issue=$(_find_parent_task_for_child "$child_issue" "$repo_slug")
	if [[ -z "$parent_issue" ]]; then
		_phase_log "Child #${child_issue}: no parent-task issue found, skip"
		return 0
	fi
	_phase_log "Child #${child_issue}: found parent-task #${parent_issue}"

	local parent_body parent_title
	_read_open_phase_parent_fields "$parent_issue" "$repo_slug"
	parent_body="$_PHASE_PARENT_BODY"
	parent_title="$_PHASE_PARENT_TITLE"
	[[ -n "$parent_body" ]] || return 0

	local phases
	phases=$(_parse_phases_section "$parent_body")
	if [[ -z "$phases" ]]; then
		_phase_log "Parent #${parent_issue}: no ## Phases section found, skip"
		return 0
	fi

	local merged_phase_num
	merged_phase_num=$(_identify_merged_phase "$child_issue" "$repo_slug" "$phases")
	if [[ -z "$merged_phase_num" ]]; then
		_phase_log "Child #${child_issue}: cannot determine which phase it belongs to in parent #${parent_issue}, skip"
		return 0
	fi
	_phase_log "Child #${child_issue}: corresponds to Phase ${merged_phase_num} of parent #${parent_issue}"

	if ! _select_next_phase_after_merge "$parent_issue" "$phases" "$merged_phase_num" "$repo_slug" "$child_issue" || [[ -z "$_PHASE_SEL_DESC" ]]; then
		_phase_log "Parent #${parent_issue}: no next phase unlocked after Phase ${merged_phase_num}, all phases may be complete or gated"
		return 0
	fi
	local next_phase_num="$_PHASE_SEL_NUM" next_desc="$_PHASE_SEL_DESC" next_marker="$_PHASE_SEL_MARKER" next_child="$_PHASE_SEL_CHILD"

	if [[ "$next_marker" != "$_PHASE_MARKER_AUTO_FIRE" ]]; then
		_phase_log "Parent #${parent_issue}: Phase ${next_phase_num} marker is '${next_marker}', not ${_PHASE_MARKER_AUTO_FIRE} — skip"
		return 0
	fi
	if [[ -n "$next_child" ]]; then
		_phase_log "Parent #${parent_issue}: Phase ${next_phase_num} already has child #${next_child} — skip"
		return 0
	fi

	_phase_log "Filing Phase ${next_phase_num} ('${next_desc}') for parent #${parent_issue}"
	local new_issue_url
	new_issue_url=$(_create_or_reuse_phase_child_issue \
		"$parent_issue" "$parent_title" "$next_phase_num" "$next_desc" "$repo_slug" "post-merge" "${_PHASE_PARENT_LABELS:-}")
	if [[ -z "$new_issue_url" ]]; then
		_phase_log "Failed to create Phase ${next_phase_num} issue for parent #${parent_issue}"
		return 0
	fi

	local new_issue_num; new_issue_num=$(printf '%s' "$new_issue_url" | grep -oE '[0-9]+$')
	_phase_log "Filed Phase ${next_phase_num} as #${new_issue_num} for parent #${parent_issue}"
	_post_phase_transition_notifications \
		"$parent_issue" "$repo_slug" "$next_phase_num" "$new_issue_num" \
		"$merged_phase_num" "$child_issue" "$next_desc"
	return 0
}
