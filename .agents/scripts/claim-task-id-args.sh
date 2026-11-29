#!/usr/bin/env bash
# shellcheck disable=SC2154  # globals are owned by the claim-task-id.sh entrypoint that sources this module
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Claim Task ID — Config, Argument Parsing and Validation Sub-Library
# =============================================================================
# Project config loading, CLI argument parsing and pre-allocation validation
# split from claim-task-id.sh (GH#40777). Pure move; no behaviour change.
# Sourced only by claim-task-id.sh, which owns the global variables used here.
#
# Part of aidevops framework: https://aidevops.sh

# Include guard
[[ -n "${_CLAIM_TASK_ID_ARGS_LIB_LOADED:-}" ]] && return 0
_CLAIM_TASK_ID_ARGS_LIB_LOADED=1

# Load project-level config from .aidevops.json in the repo root.
# Populates REMOTE_NAME and COUNTER_BRANCH unless already set by CLI flags.
# Requires: jq (optional — silently skipped if not installed).
load_project_config() {
	local repo_path="$1"
	local config_file="${repo_path}/.aidevops.json"

	if [[ ! -f "$config_file" ]]; then
		return 0
	fi

	if ! command -v jq &>/dev/null; then
		log_warn ".aidevops.json found but jq is not installed — project config ignored"
		return 0
	fi

	log_info "Loading project config from .aidevops.json"

	local remote_val counter_branch_val default_branch_val
	remote_val=$(jq -r '.remote // empty' "$config_file" 2>/dev/null || true)
	counter_branch_val=$(jq -r '.counter_branch // empty' "$config_file" 2>/dev/null || true)
	default_branch_val=$(jq -r '.default_branch // empty' "$config_file" 2>/dev/null || true)

	# CLI flags take precedence over config file
	if [[ -n "$remote_val" ]] && [[ "$_REMOTE_NAME_SET" == "false" ]]; then
		REMOTE_NAME="$remote_val"
		log_info "remote set from .aidevops.json: $REMOTE_NAME"
	fi

	if [[ -n "$counter_branch_val" ]] && [[ "$_COUNTER_BRANCH_SET" == "false" ]]; then
		COUNTER_BRANCH="$counter_branch_val"
		_COUNTER_BRANCH_SET=true
		log_info "counter_branch set from .aidevops.json: $COUNTER_BRANCH"
	fi

	if [[ -n "$default_branch_val" ]]; then
		DEFAULT_BRANCH="$default_branch_val"
		_DEFAULT_BRANCH_SET=true
		log_info "default_branch set from .aidevops.json: $DEFAULT_BRANCH"
	fi

	return 0
}

# Extract hashtags from text and convert to comma-separated labels
extract_hashtags() {
	local text="$1"
	local tags=""

	while [[ "$text" =~ \#([a-zA-Z0-9_-]+) ]]; do
		local tag="${BASH_REMATCH[1]}"
		if [[ -n "$tags" ]]; then
			tags="${tags},${tag}"
		else
			tags="$tag"
		fi
		text="${text#*#"${tag}"}"
	done

	echo "$tags"
}

# Parse arguments
parse_args() {
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--title)
			TASK_TITLE="$2"
			shift 2
			;;
		--description)
			TASK_DESCRIPTION="$2"
			shift 2
			;;
		--labels)
			TASK_LABELS="$2"
			shift 2
			;;
		--publication-state)
			TASK_PUBLICATION_STATE="${2:-}"
			if [[ "$TASK_PUBLICATION_STATE" != "pending" && "$TASK_PUBLICATION_STATE" != "canonical" ]]; then
				log_error "--publication-state must be pending or canonical"
				exit 1
			fi
			shift 2
			;;
		--count)
			ALLOC_COUNT="$2"
			if ! [[ "$ALLOC_COUNT" =~ ^[0-9]+$ ]] || [[ "$ALLOC_COUNT" -lt 1 ]]; then
				log_error "--count must be a positive integer"
				exit 1
			fi
			shift 2
			;;
		--offline)
			OFFLINE_MODE=true
			shift
			;;
		--no-issue)
			NO_ISSUE=true
			shift
			;;
		--skip-label-validation)
			SKIP_LABEL_VALIDATION=true
			shift
			;;
		--no-blocked-by)
			NO_BLOCKED_BY=true
			shift
			;;
		--parent-issue)
			# Use ${2:-} so set -u doesn't abort before our validation
			# block can emit a friendly error for missing values.
			PARENT_ISSUE_NUM="${2:-}"
			shift 2
			;;
		--dry-run)
			DRY_RUN=true
			shift
			;;
		--repo-path)
			REPO_PATH="$2"
			shift 2
			;;
		--target-repo)
			TARGET_REPO="${2:-}"
			shift 2
			;;
		--brief-file)
			TASK_BRIEF_FILE="${2:-}"
			shift 2
			;;
		--remote)
			REMOTE_NAME="$2"
			_REMOTE_NAME_SET=true
			shift 2
			;;
		--counter-branch)
			COUNTER_BRANCH="$2"
			_COUNTER_BRANCH_SET=true
			shift 2
			;;
		--sync-counter-branch)
			SYNC_COUNTER_BRANCH=true
			shift
			;;
		--repair-counter-branch)
			REPAIR_COUNTER_BRANCH=true
			shift
			;;
		--help)
			grep '^#' "$0" | grep -v '#!/usr/bin/env' | sed 's/^# //' | sed 's/^#//'
			exit 0
			;;
		*)
			log_error "Unknown option: $1"
			exit 1
			;;
		esac
	done

	_validate_and_normalize_args
}

# Post-parse validation + label normalization. Extracted from parse_args
# (t2838) to keep that function under the function-complexity gate. Runs
# after the option-parser loop completes — never invoked directly.
_validate_and_normalize_args() {
	# Validate batch size
	if [[ "$ALLOC_COUNT" -lt 1 ]]; then
		log_error "Allocation count must be >= 1"
		exit 1
	fi

	# t2838: validate --parent-issue if supplied. Regex rejects 0 and
	# leading-zero forms — GitHub issue numbers are always >=1, and #0
	# resolves to null on the GraphQL side which produces confusing
	# behaviour downstream.
	if [[ -n "$PARENT_ISSUE_NUM" ]] && ! [[ "$PARENT_ISSUE_NUM" =~ ^[1-9][0-9]*$ ]]; then
		log_error "--parent-issue requires a positive integer issue number (got: '$PARENT_ISSUE_NUM')"
		exit 1
	fi

	# Maintenance actions never allocate, so do not require a task title.
	if [[ -z "$TASK_TITLE" && "$ALLOC_COUNT" -eq 1 && "$SYNC_COUNTER_BRANCH" != "true" && "$REPAIR_COUNTER_BRANCH" != "true" ]]; then
		log_error "Missing required argument: --title (or use --count N for bulk allocation)"
		exit 1
	fi

	# Auto-extract hashtags from title if no labels provided
	if [[ -n "$TASK_TITLE" ]] && [[ -z "$TASK_LABELS" ]]; then
		local extracted_tags
		extracted_tags=$(extract_hashtags "$TASK_TITLE")
		if [[ -n "$extracted_tags" ]]; then
			TASK_LABELS="$extracted_tags"
			log_info "Auto-extracted labels from title: $TASK_LABELS"
		fi
	fi

	# t2436: Normalise tag aliases via map_tags_to_labels so that callers
	# passing --labels "parent" get "parent-task" (not a bare "parent" label).
	# map_tags_to_labels is sourced from issue-sync-lib.sh at top of this file.
	# 2>/dev/null || true: silently swallows command-not-found if lib unavailable.
	if [[ -n "$TASK_LABELS" ]]; then
		local _normalised_labels=""
		_normalised_labels=$(map_tags_to_labels "$TASK_LABELS" 2>/dev/null) || true
		[[ -n "$_normalised_labels" ]] && TASK_LABELS="$_normalised_labels"
		TASK_LABELS=$(_dedupe_csv_labels "$TASK_LABELS")
	fi

	# GH#21991: advisory structural check on --description before issue creation.
	# Non-blocking by default; set AIDEVOPS_BODY_FORMAT_STRICT=1 to hard-fail.
	_validate_description_format
	if ! _validate_interactive_dispatch_scope; then
		exit 1
	fi
	return 0
}

# _warn_interactive_scope_missing_paths — GH#38978: warn (never fail) about
# literal Files Scope paths missing from the default branch and not declared
# `NEW: path`. The author can still correct a wrong path; a worker reads it as
# an instruction to create the file (GH#38966).
_warn_interactive_scope_missing_paths() {
	local body="$1"
	local missing_path="" missing_paths=""
	declare -F _brief_files_scope_missing_paths >/dev/null 2>&1 || return 0
	missing_paths=$(_brief_files_scope_missing_paths "$body" "$REPO_PATH") || missing_paths=""
	while IFS= read -r missing_path; do
		[[ -n "$missing_path" ]] || continue
		log_warn "Files Scope path not on the default branch: ${missing_path}"
		log_warn "  if intentionally new, declare \`NEW: ${missing_path}\` under ### Files to Modify; otherwise correct it"
	done <<<"$missing_paths"
	return 0
}

# _validate_interactive_dispatch_scope — fail before allocation when an
# interactive session files auto-dispatch work without a canonical Files Scope.
# An explicit pending hold withholds auto-dispatch from the created issue
# (GH#30325), so the gh_create_issue scope gate cannot always see the intent,
# and issue-first (GH#34232) issues dispatch immediately. The author has the
# most context, so ask now; unscoped briefs from other paths are dispatched with
# worker-owned scope discovery (GH#33243) so findings are never lost.
_validate_interactive_dispatch_scope() {
	[[ "$NO_ISSUE" == "true" || "$DRY_RUN" == "true" ]] && return 0
	[[ -n "$TASK_DESCRIPTION" ]] || return 0
	[[ "$TASK_LABELS" =~ (^|,)auto-dispatch(,|$) ]] || return 0
	[[ "$(detect_session_origin 2>/dev/null || true)" == "interactive" ]] || return 0

	local scope_lib="${SCRIPT_DIR}/pre-dispatch-validator-lib-brief-scope.sh"
	local fmt_helper="${SCRIPT_DIR}/issue-body-format-helper.sh"
	local body="$TASK_DESCRIPTION" normalized=""
	[[ -r "$scope_lib" ]] || return 0
	if [[ -n "$TASK_BRIEF_FILE" && -f "$TASK_BRIEF_FILE" && -r "$TASK_BRIEF_FILE" ]]; then
		body+=$'\n\n'"$(<"$TASK_BRIEF_FILE")"
	fi
	# shellcheck source=./pre-dispatch-validator-lib-brief-scope.sh
	# shellcheck disable=SC1091
	source "$scope_lib"
	# Normalization derives Files Scope from explicit "Files to Modify" paths.
	if [[ -x "$fmt_helper" ]]; then
		normalized=$("$fmt_helper" normalize "$body" 2>/dev/null) && body="$normalized"
	fi
	_brief_requires_files_scope "$body" 1 || return 0
	if _brief_files_scope_has_path "$body"; then
		_warn_interactive_scope_missing_paths "$body"
		return 0
	fi

	log_error "auto-dispatch brief has no canonical Files Scope; add before claiming:"
	log_error "  ### Files Scope"
	log_error "  - \`repo/relative/existing-file\`"
	log_error "  - \`repo/relative/new-file\`"
	log_error "One exact path per line: no EDIT:/NEW: prefix, no globs, nothing after it."
	log_error "Or declare \`EDIT: path[:lines]\` bullets under '### Files to Modify'; they normalize."
	log_error "Planning-only work: start the body with 'Planning-only:' instead."
	log_error "You hold the most context now; without it the worker must rediscover the scope (GH#33243)."
	return 1
}

# _dedupe_csv_labels — preserve first occurrence while removing duplicate labels.
# GitHub ultimately deduplicates applied labels, but keeping the argv clean avoids
# duplicate-label warnings/noise in tests and wrapper fallbacks.
_dedupe_csv_labels() {
	local labels_csv="$1"
	local result=""
	local label=""
	local trimmed=""
	local -a label_arr=()
	IFS=',' read -r -a label_arr <<<"$labels_csv"
	for label in "${label_arr[@]}"; do
		trimmed="${label#"${label%%[![:space:]]*}"}"
		trimmed="${trimmed%"${trimmed##*[![:space:]]}"}"
		[[ -z "$trimmed" ]] && continue
		if [[ ",${result}," == *",${trimmed},"* ]]; then
			continue
		fi
		if [[ -n "$result" ]]; then
			result="${result},${trimmed}"
		else
			result="$trimmed"
		fi
	done
	printf '%s\n' "$result"
	return 0
}

# _validate_description_format — run structural lint on TASK_DESCRIPTION.
# Called at the end of _validate_and_normalize_args (GH#21991).
# Advisory by default; AIDEVOPS_BODY_FORMAT_STRICT=1 hard-fails on non-dispatchable.
# Skipped when: --no-issue, --dry-run, empty description, or helper unavailable.
_validate_description_format() {
	# Skip when issue creation is not happening or description is absent
	[[ "$NO_ISSUE" == "true" || "$DRY_RUN" == "true" ]] && return 0
	[[ -z "$TASK_DESCRIPTION" ]] && return 0

	local fmt_helper="${SCRIPT_DIR}/issue-body-format-helper.sh"
	[[ ! -x "$fmt_helper" ]] && return 0

	local rc=0
	"$fmt_helper" check "$TASK_DESCRIPTION" || rc=$?

	# Exit 1 from helper = non-dispatchable body
	if [[ $rc -eq 1 && "${AIDEVOPS_BODY_FORMAT_STRICT:-0}" != "1" ]]; then
		# Advisory only — already warned via helper's log_warn calls.
		rc=0
	fi
	return $rc
}

# _validate_description_scope_before_allocation — reject bodies that issue
# composition would refuse, before advancing the CAS counter. GH#33527: run
# the exact post-allocation gates (_compose_issue_body) on the same inputs —
# description normalization and the caller brief's scope-check — so a body
# cannot pass here and then fail after an ID is spent.
_validate_description_scope_before_allocation() {
	[[ "$NO_ISSUE" == "true" || "$DRY_RUN" == "true" || "$OFFLINE_MODE" == "true" ]] && return 0

	local fmt_helper="${SCRIPT_DIR}/issue-body-format-helper.sh"
	local readiness_helper="${SCRIPT_DIR}/brief-readiness-helper.sh"

	if [[ -n "$TASK_DESCRIPTION" && -x "$fmt_helper" ]]; then
		if ! "$fmt_helper" normalize "$TASK_DESCRIPTION" >/dev/null; then
			log_error "Description body cannot be canonicalized before task-ID allocation."
			log_error "Recovery: under an existing '### Files Scope', use bare '- path/to/file' bullets."
			return 1
		fi
	fi

	if [[ -n "$TASK_BRIEF_FILE" && -f "$TASK_BRIEF_FILE" && -r "$TASK_BRIEF_FILE" && -r "$readiness_helper" ]]; then
		if ! bash "$readiness_helper" scope-check "$(<"$TASK_BRIEF_FILE")" >&2; then
			log_error "Brief file ${TASK_BRIEF_FILE} fails the Files Scope check; no task ID was allocated."
			log_error "Recovery: under '### Files Scope', list one bare '- path/to/file' (or '- \`path\`') bullet per line, with no notes."
			return 1
		fi
	fi
	return 0
}

# _validate_privacy_before_allocation — run the same public-write privacy guard
# that gh_create_issue applies, on the title, description and brief, before the
# CAS counter advances. Fail-open only when the guard library is unavailable;
# the post-allocation issue write still enforces it.
_validate_privacy_before_allocation() {
	local slug="$1"
	[[ -n "$slug" ]] || return 0
	if ! command -v privacy_guard_public_write >/dev/null 2>&1; then
		[[ -r "${SCRIPT_DIR}/privacy-guard-helper.sh" ]] || return 0
		# shellcheck source=privacy-guard-helper.sh
		source "${SCRIPT_DIR}/privacy-guard-helper.sh" || return 0
		command -v privacy_guard_public_write >/dev/null 2>&1 || return 0
	fi
	local text="$TASK_TITLE"
	[[ -n "$TASK_DESCRIPTION" ]] && text+=$'\n'"$TASK_DESCRIPTION"
	if [[ -n "$TASK_BRIEF_FILE" && -f "$TASK_BRIEF_FILE" && -r "$TASK_BRIEF_FILE" ]]; then
		text+=$'\n'"$(<"$TASK_BRIEF_FILE")"
	fi
	if ! privacy_guard_public_write "$slug" "$text"; then
		log_error "The issue title or body would be blocked by the public-write privacy guard; no task ID was allocated."
		log_error "Recovery: replace private repository names and local paths with placeholders, then retry."
		return 1
	fi
	return 0
}

# t2436: Scan TODO.md for the task entry matching task_id and derive
# creation-time labels from its tags. Closes the race window where
# parent-task (and other protected labels) would otherwise only be applied
# by the asynchronous issue-sync workflow triggered on a TODO.md push.
#
# Called after the task ID is allocated (so it is present in TODO.md when
# the maintainer pre-wrote the entry before claiming) and before issue
# creation. Non-blocking — returns empty string on any failure.
#
# Arguments:
#   $1 - task_id (e.g. t2436)
#   $2 - repo_path
# Outputs comma-separated label names on stdout. Empty if not found or no tags.
_scan_todo_labels_for_task() {
	local task_id="$1"
	local repo_path="$2"
	local todo_file="${repo_path}/TODO.md"

	[[ -z "$task_id" || ! -f "$todo_file" ]] && return 0

	# Find the task line matching the task ID (active or completed).
	# The pattern anchors to the start of the line to avoid matching
	# sub-task IDs (e.g. t2436.1) as the parent t2436.
	local task_line
	task_line=$(grep -m1 -E "^[[:space:]]*-[[:space:]]\[.\][[:space:]]*${task_id}([[:space:]]|\.|$)" \
		"$todo_file" 2>/dev/null || echo "")
	[[ -z "$task_line" ]] && return 0

	# Extract hashtags — mirrors parse_task_line() in issue-sync-lib.sh.
	local tags
	tags=$(printf '%s' "$task_line" | grep -oE '#[a-z][a-z0-9-]*' | tr '\n' ',' | sed 's/,$//')
	[[ -z "$tags" ]] && return 0

	# Convert tags to labels via the shared resolver.
	# map_tags_to_labels() is sourced from issue-sync-lib.sh at top of this file.
	# 2>/dev/null || true: silently swallows command-not-found if lib unavailable.
	local derived_labels=""
	derived_labels=$(map_tags_to_labels "$tags" 2>/dev/null) || true
	[[ -n "$derived_labels" ]] && echo "$derived_labels"
	return 0
}

