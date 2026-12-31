#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared GH Wrappers -- Issue/PR Creation, Comments, Parent Linking
# =============================================================================
# Functions for creating issues and PRs with origin-label awareness,
# posting comments with auto-signature, and auto-linking sub-issues
# to parent issues at creation time.
#
# Usage: source "${SCRIPT_DIR}/shared-gh-wrappers-create.sh"
#
# Dependencies:
#   - shared-constants.sh (print_info, print_warning, etc.)
#   - shared-gh-wrappers-session.sh (detect_session_origin, session_origin_label,
#     _gh_wrapper_args_have_assignee, _gh_wrapper_args_have_label,
#     _gh_wrapper_auto_assignee, _gh_wrapper_auto_sig)
#   - shared-gh-wrappers-rest-fallback.sh (_rest_should_fallback,
#     _rest_issue_create, _rest_pr_create, _rest_issue_comment,
#     _rest_pr_comment)
#   - _gh_validate_edit_args, _gh_edit_audit_rejection (from orchestrator)
#   - gh CLI, jq
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_SHARED_GH_WRAPPERS_CREATE_LIB_LOADED:-}" ]] && return 0
_SHARED_GH_WRAPPERS_CREATE_LIB_LOADED=1
_GH_CREATE_AUTO_DISPATCH_LABEL="auto-dispatch"

# Resolve this module's directory rather than trusting a caller-owned
# SCRIPT_DIR. Recovery shells commonly export SCRIPT_DIR for their own helper.
_GH_WRAPPERS_CREATE_SOURCE="${BASH_SOURCE[0]:-${0:-}}"
_GH_WRAPPERS_CREATE_DIR="$(cd "$(dirname "${_GH_WRAPPERS_CREATE_SOURCE}")" 2>/dev/null && pwd)" || _GH_WRAPPERS_CREATE_DIR=""
if [[ -z "${_GH_WRAPPERS_CREATE_DIR}" || ! -f "${_GH_WRAPPERS_CREATE_DIR}/privacy-guard-helper.sh" ]]; then
	printf 'shared-gh-wrappers-create: cannot load privacy-guard-helper.sh from this module directory\n' >&2
	return 1
fi

if ! command -v privacy_guard_public_write >/dev/null 2>&1; then
	# shellcheck source=privacy-guard-helper.sh
	# shellcheck disable=SC1091  # resolved from this module's directory at runtime
	source "${_GH_WRAPPERS_CREATE_DIR}/privacy-guard-helper.sh"
fi
if ! command -v privacy_guard_public_write >/dev/null 2>&1; then
	printf 'shared-gh-wrappers-create: privacy_guard_public_write did not load\n' >&2
	return 1
fi
if ! command -v _gh_resolve_target_repo >/dev/null 2>&1; then
	# shellcheck source=gh-closing-reference-lib.sh
	# shellcheck disable=SC1091  # resolved from this module's directory at runtime
	source "${_GH_WRAPPERS_CREATE_DIR}/gh-closing-reference-lib.sh" || return 1
fi
# shellcheck source=shared-gh-wrappers-comment-selector.sh
# shellcheck disable=SC1091  # resolved from this module's directory at runtime
source "${_GH_WRAPPERS_CREATE_DIR}/shared-gh-wrappers-comment-selector.sh" || return 1

# shellcheck source=full-loop-helper-subject.sh
source "${_GH_WRAPPERS_CREATE_DIR}/full-loop-helper-subject.sh" || return 1

#######################################
# Explain why a write target could not be resolved (GH#39801).
# Arguments: $1=operation label, $2=_gh_resolve_target_repo exit code
#######################################
_gh_target_repo_block() {
	local operation="$1"
	local rc="$2"
	local reason="no target repository: pass --repo OWNER/REPO, an issue/PR URL, or run from a checkout with a github.com remote"
	case "$rc" in
	2) reason="-R/--repo needs an OWNER/REPO value" ;;
	3) reason="the issue/PR URL and -R/--repo name different repositories; pass one target" ;;
	esac
	printf '[aidevops][gh-wrapper][BLOCK] %s: %s.\n' "$operation" "$reason" >&2
	return 0
}

#######################################
# Resolve the write target once and pin it as --repo when it came from GH_REPO
# or the checkout, so the privacy guard, native transport, REST fallback,
# recovery and label helpers all act on the repository native gh would use
# (GH#39801). URL targets are left as given; every stage already parses them.
# Arguments: $1=operation label, remaining=gh arguments
# Sets: _GH_WRAPPER_TARGET_ARGS
# Returns: 0 resolved; 1 blocked with a target-specific diagnostic
#######################################
_GH_WRAPPER_TARGET_ARGS=()
_gh_wrapper_pin_target_repo() {
	local operation="$1"
	shift
	local rc=0
	_GH_WRAPPER_TARGET_ARGS=("$@")
	_gh_resolve_target_repo "$@" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		_gh_target_repo_block "$operation" "$rc"
		_gh_edit_audit_rejection "$operation" "target repository unresolved (rc=${rc})" "$@"
		return 1
	fi
	case "$_GH_TARGET_REPO_SOURCE" in
	env | checkout) _GH_WRAPPER_TARGET_ARGS+=(--repo "$_GH_TARGET_REPO") ;;
	esac
	return 0
}

#######################################
# Shared create/comment prologue: buffer a stdin body, validate title/body
# (GH#19857), then resolve and pin the write target (GH#39801).
# Arguments: $1=operation label, remaining=gh arguments
# Sets: _GH_WRAPPER_TARGET_ARGS (the final argv)
# Returns: 0 ready; 1 rejected (diagnostic and audit already emitted)
#######################################
_gh_wrapper_prepare_write_args() {
	local operation="$1"
	shift
	if ! _gh_wrapper_normalize_stdin_body_file "$@"; then
		_gh_edit_audit_rejection "$operation" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	set -- ${_GH_WRAPPER_BODY_FILE_ARGS[@]+"${_GH_WRAPPER_BODY_FILE_ARGS[@]}"}
	if ! _gh_validate_edit_args "$@"; then
		_gh_edit_audit_rejection "$operation" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	_gh_wrapper_pin_target_repo "$operation" "$@" || return 1
	return 0
}

#######################################
# Scan normalized GitHub write arguments before public transport.
# Private targets remain untouched; unknown targets fail closed.
#######################################
_gh_guard_public_write_args() {
	local repo="" text="" body_text="" expect="" arg body_file rc=0
	_gh_resolve_target_repo "$@" || rc=$?
	if [[ "$rc" -ne 0 ]]; then
		_gh_target_repo_block "public write" "$rc"
		return 1
	fi
	repo="$_GH_TARGET_REPO"
	for arg in "$@"; do
		if [[ -n "$expect" ]]; then
			case "$expect" in
			repo) ;;
			text) text+=$'\n'"$arg" ;;
			body) body_text+=$'\n'"$arg" ;;
			body-file)
				body_file="$arg"
				[[ -r "$body_file" ]] || return 1
				body_text+=$'\n'"$(<"$body_file")"
				;;
			esac
			expect=""
			continue
		fi
		case "$arg" in
		--repo | -R) expect="repo" ;;
		--title | -t | --comment | -c) expect="text" ;;
		--body | -b) expect="body" ;;
		--title=* | --comment=* | -c=*) text+=$'\n'"${arg#*=}" ;;
		--body=*) body_text+=$'\n'"${arg#*=}" ;;
		--body-file | -F) expect="body-file" ;;
		--body-file=*)
			body_file="${arg#--body-file=}"
			[[ -r "$body_file" ]] || return 1
			body_text+=$'\n'"$(<"$body_file")"
			;;
		esac
	done
	# GH#41040: a body edit scans only lines its live public body does not
	# already contain; titles and comments stay fully scanned. Unset means a
	# full scan. Filtering applies only when the complete text is free of
	# secret material, so unchanged PEM delimiters cannot hide new key lines;
	# otherwise the full scan below blocks with the standard diagnostic.
	# #aidevops:trust-boundary — only _gh_guard_load_body_baseline may set the
	# baseline, from its own write-time fetch. Never seed it from a caller's
	# copy of the body: that copy can hold text a maintainer has since removed.
	local scope="full" new_lines=""
	if [[ "${_GH_GUARD_BASELINE_SET:-0}" == "1" && -n "$body_text" ]] &&
		privacy_scan_secret_material_text "$text"$'\n'"$body_text" >/dev/null 2>&1 &&
		new_lines="$(_gh_guard_new_body_lines "$body_text" "${_GH_GUARD_BASELINE_BODY:-}")"; then
		body_text="$new_lines"
		scope="new-lines"
	fi
	# Keep a separator: filtering can drop the body's leading newline, and a
	# title fused to the first new line would hide a private basename.
	text+=$'\n'"$body_text"
	if ! privacy_guard_public_write "$repo" "$text"; then
		_gh_edit_audit_rejection "public write" "privacy guard blocked write (scope=${scope})" --repo "$repo"
		return 1
	fi
	return 0
}

# _gh_guard_new_body_lines lives in gh-closing-reference-lib.sh, shared with
# the gh shim so both layers apply one edit-baseline policy (GH#41040).

# t2436: Extract the tNNN task ID from a --title "tNNN: ..." argument.
# Also accepts an explicit --todo-task-id tNNN flag (callers that know the ID).
# Returns the task ID (e.g., "t2436") or empty string on stdout. Non-blocking.
#
# t2688: Uses module-level globals instead of `local -n` namerefs for
# compatibility with bash 3.2 AND zsh. Namerefs (bash 4.3+) fail with
# `local:2: bad option: -n` under zsh, and are unavailable on macOS system
# bash 3.2 in the rare case the re-exec guard in shared-constants.sh cannot
# fire (e.g., file sourced directly into a zsh interactive shell via a
# user's .zshrc chain). Canonical pattern: claim-task-id.sh:643,757.
_GH_WRAPPER_EXTRACT_TODO=""
_GH_WRAPPER_EXTRACT_TITLE=""
_gh_wrapper_extract_task_id_from_title() {
	# Reset the module-level globals before each call.
	_GH_WRAPPER_EXTRACT_TODO=""
	_GH_WRAPPER_EXTRACT_TITLE=""
	local _prev="" _a
	for _a in "$@"; do
		_gh_wrapper_extract_task_id_from_title_step "$_a" "$_prev"
		_prev="$_a"
	done
	echo "${_GH_WRAPPER_EXTRACT_TODO:-$_GH_WRAPPER_EXTRACT_TITLE}"
	return 0
}

# Helper for _gh_wrapper_extract_task_id_from_title: process one arg/prev pair.
# Writes to module-level globals _GH_WRAPPER_EXTRACT_TODO and
# _GH_WRAPPER_EXTRACT_TITLE. The caller initialises both globals to ""
# before the loop. Bash 3.2 / zsh compatible (no nameref / no `local -n`).
_gh_wrapper_extract_task_id_from_title_step() {
	local _cur="$1" _prev="$2"
	if [[ "$_prev" == "--todo-task-id" ]]; then
		_GH_WRAPPER_EXTRACT_TODO="$_cur"
	elif [[ "$_prev" == "--title" && "$_cur" =~ ^(t[0-9]+): ]]; then
		_GH_WRAPPER_EXTRACT_TITLE="${BASH_REMATCH[1]}"
	elif [[ "$_cur" =~ ^--title=(t[0-9]+): ]]; then
		_GH_WRAPPER_EXTRACT_TITLE="${BASH_REMATCH[1]}"
	fi
	return 0
}

# t2436: Derive labels from TODO.md tags for a given task ID.
# Scans the current working directory's TODO.md (or the repo containing it)
# for the task entry and maps its tags to canonical GitHub labels via
# map_tags_to_labels() from issue-sync-lib.sh.
#
# This closes the race window between issue creation and the asynchronous
# issue-sync workflow trigger: protected labels like parent-task are applied
# at creation time rather than seconds later.
#
# Non-blocking: returns empty on any failure (missing TODO.md, no task found,
# lib unavailable). Never errors — callers ignore empty return value.
_gh_wrapper_derive_todo_labels() {
	local task_id="$1"
	[[ -z "$task_id" ]] && return 0

	local todo_file="${PWD}/TODO.md"
	[[ ! -f "$todo_file" ]] && return 0

	# Find the task line matching the task ID
	local task_line
	task_line=$(grep -m1 -E "^[[:space:]]*-[[:space:]]\[.\][[:space:]]*${task_id}([[:space:]]|\.|$)" \
		"$todo_file" 2>/dev/null || echo "")
	[[ -z "$task_line" ]] && return 0

	# Extract hashtags — mirrors parse_task_line() in issue-sync-lib.sh
	local tags
	tags=$(printf '%s' "$task_line" | grep -oE '#[a-z][a-z0-9-]*' | tr '\n' ',' | sed 's/,$//')
	[[ -z "$tags" ]] && return 0

	# Lazy-source issue-sync-lib.sh for map_tags_to_labels if not yet loaded.
	# Guarded with include-flag to prevent double-sourcing in scripts that
	# already have issue-sync-lib.sh in scope (e.g. claim-task-id.sh).
	if [[ "$(type -t map_tags_to_labels 2>/dev/null)" != "function" ]]; then
		local _gh_w_script_dir
		_gh_w_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || true
		local _gh_w_lib="${_gh_w_script_dir}/issue-sync-lib.sh"
		# shellcheck source=/dev/null
		[[ -f "$_gh_w_lib" ]] && source "$_gh_w_lib" 2>/dev/null || true
	fi

	if [[ "$(type -t map_tags_to_labels 2>/dev/null)" == "function" ]]; then
		local derived_labels
		derived_labels=$(map_tags_to_labels "$tags") || true
		[[ -n "$derived_labels" ]] && echo "$derived_labels"
	fi
	return 0
}

# t2436 / t3088: Prepare creation-time labels and a filtered arg list.
# Extracts --todo-task-id from args, derives labels from TODO.md tags for the
# embedded task ID, and writes the result to module-level globals so the caller
# can splice them into the gh issue create invocation. Bash-3.2 / zsh compatible
# (no nameref); pattern mirrors _gh_wrapper_extract_task_id_from_title.
#
# Outputs (set on every call):
#   _GH_CI_FILTERED_ARGS  — original args minus --todo-task-id and its value
#   _GH_CI_TODO_LABEL_ARGS — empty array, or (--label "$derived_labels")
#
# Non-blocking: every step returns silently on failure.
_GH_CI_FILTERED_ARGS=()
_GH_CI_TODO_LABEL_ARGS=()
_gh_ci_prepare_todo_labels() {
	_GH_CI_FILTERED_ARGS=()
	_GH_CI_TODO_LABEL_ARGS=()

	local _todo_task_id=""
	_todo_task_id=$(_gh_wrapper_extract_task_id_from_title "$@") || true

	# Filter --todo-task-id and its value out of the arg list
	local _gh_ci_skip_next=false
	local _gh_ci_arg
	for _gh_ci_arg in "$@"; do
		if [[ "$_gh_ci_skip_next" == "true" ]]; then
			_gh_ci_skip_next=false
			continue
		fi
		if [[ "$_gh_ci_arg" == "--todo-task-id" ]]; then
			_gh_ci_skip_next=true
			continue
		fi
		_GH_CI_FILTERED_ARGS+=("$_gh_ci_arg")
	done

	if [[ -n "$_todo_task_id" ]]; then
		local _todo_derived_labels=""
		_todo_derived_labels=$(_gh_wrapper_derive_todo_labels "$_todo_task_id") || true
		if [[ -n "$_todo_derived_labels" ]]; then
			print_info "[INFO] t2436: Derived labels from TODO.md for ${_todo_task_id}: ${_todo_derived_labels}"
			_GH_CI_TODO_LABEL_ARGS=(--label "$_todo_derived_labels")
		fi
	fi
	return 0
}

# t3099: Prepare the default issue lifecycle label. gh_create_issue already
# injects an origin label when absent; this companion default prevents newly
# created origin-labelled issues from entering the reconciler's triage-missing
# bucket when callers also omit tier/auto-dispatch metadata.
_GH_CI_STATUS_LABEL_ARGS=()

# GH#37993: long-lived non-task records (dashboards, routine logs, signed
# approval/policy issues) are never task-lifecycle subjects. They receive no
# derived status:available and no creator self-assignment.
_GH_CI_NON_TASK_CREATE_LABELS=(
	"persistent" "supervisor" "contributor" "quality-review" "routine-tracking"
	"release-approval-required" "release-standing-policy"
)
_gh_ci_args_are_non_task() {
	local label=""
	for label in "${_GH_CI_NON_TASK_CREATE_LABELS[@]}"; do
		_gh_wrapper_args_have_label "$label" "$@" && return 0
	done
	return 1
}

# t2028/t2406/GH#27929: choose an eligible auto-assignee before creation,
# but keep durable creation independent from the best-effort assignment.
# Result in _GH_CI_AUTO_ASSIGNEE (empty = no self-assignment); print_info
# diagnostics must not be captured as the assignee.
_GH_CI_AUTO_ASSIGNEE=""
_gh_ci_select_auto_assignee() {
	local target_repo="$1"
	shift
	_GH_CI_AUTO_ASSIGNEE=""
	_gh_wrapper_args_have_assignee "$@" && return 0
	if [[ "${AIDEVOPS_GH_SKIP_AUTO_ASSIGNMENT:-0}" == 1 ]]; then
		# GH#30325: pending publication withholds auto-dispatch from the
		# issue, so trusted callers pass the original ownership intent
		# separately for the shared GraphQL/REST creation path.
		print_info "[INFO] caller ownership policy skips self-assignment"
	elif _gh_wrapper_args_have_label "$_GH_CREATE_AUTO_DISPATCH_LABEL" "$@"; then
		# t2157/t2406: auto-dispatch means worker-owned; skip self-assignment.
		print_info "[INFO] auto-dispatch label present — skipping self-assignment per t2157"
	elif _gh_ci_args_are_non_task "$@"; then
		print_info "[INFO] non-task issue — skipping self-assignment per GH#37993"
	else
		_GH_CI_AUTO_ASSIGNEE=$(_gh_wrapper_auto_assignee "$target_repo")
	fi
	return 0
}

_gh_ci_prepare_status_label() {
	_GH_CI_STATUS_LABEL_ARGS=()
	_gh_ci_args_are_non_task "$@" && return 0
	if ! _gh_wrapper_args_have_label_prefix "status:" "$@"; then
		_GH_CI_STATUS_LABEL_ARGS=(--label "status:available")
	fi
	return 0
}

# GH#32880: agent sessions (interactive and headless workers) create issues
# through the `gh_create_issue` PATH shim, which sets
# AIDEVOPS_STRICT_DISPATCH_SCOPE=1. Those callers can repair a brief the moment
# creation fails but do not act on warnings. Scripted/routine callers source
# the library directly and keep warn-only, so scheduled findings are never lost.
_gh_ci_dispatch_scope_strict() {
	[[ "${AIDEVOPS_STRICT_DISPATCH_SCOPE:-0}" == "1" ]] && return 0
	return 1
}

# Fail closed at publication rather than creating a worker-owned issue whose
# first worker can only report missing_files_scope. Explicit declarations in
# legacy Files sections need author review before they become write authority.
_gh_ci_validate_dispatch_scope() {
	local body="" body_file="" expect="" arg
	_gh_wrapper_args_have_label "$_GH_CREATE_AUTO_DISPATCH_LABEL" "$@" || return 0
	for arg in "$@"; do
		if [[ -n "$expect" ]]; then
			case "$expect" in
			body) body="$arg" ;;
			file) body_file="$arg" ;;
			esac
			expect=""
			continue
		fi
		case "$arg" in
		--body) expect=body ;;
		--body-file) expect="file" ;;
		--body=*) body="${arg#--body=}" ;;
		--body-file=*) body_file="${arg#--body-file=}" ;;
		esac
	done
	if [[ -n "$body_file" ]]; then
		[[ -r "$body_file" ]] || return 1
		body=$(<"$body_file")
	fi
	if grep -Eqi '^[[:space:]]*(#{1,3}[[:space:]]*)?(planning-only|pure planning|brief-only|no code changes)(:|[[:space:]]*$)' <<<"$body"; then
		return 0
	fi
	# GH#33227: shared by both rejection paths below so the "no Files Scope
	# heading" and "heading present but no accepted path line" messages
	# describe one accepted line shape instead of contradicting each other.
	# shellcheck disable=SC2016 # literal Markdown backticks, not expansions
	local scope_hint='Add a "### Files Scope" section with one "- `repo/relative/path`" line per file (optional EDIT:/NEW: prefix, nothing after the path), then verify with pre-dispatch-validator-helper.sh scope-check <N> "<body>" 1. See workflows/brief.md section 6.'
	# Creation-time repair is limited to explicit file declarations; bodies
	# without them remain subject to the pre-claim validator. Deterministic
	# routine callers only warn here; the agent-facing shim fails closed (GH#32880).
	if ! printf '%s\n' "$body" | awk '
		/^###? (Files to Modify|Files|Relevant Files)[[:space:]]*$/ { section=1; next }
		/^# / || /^## / || /^### / { section=0 }
		section && /^[[:space:]]*-[[:space:]]*(EDIT|NEW):[[:space:]]*`?[^`[:space:]]/ { found=1 }
		END { exit !found }
	' && ! grep -Eq '^#{2,3} Files Scope[[:space:]]*$' <<<"$body"; then
		# GH#32531/GH#33243: the author has the most context to choose the scope,
		# so ask while the brief is still in hand. Without it the worker spends
		# its first step on scope discovery; the pulse no longer holds the issue.
		if _gh_ci_dispatch_scope_strict; then
			print_error "auto-dispatch issue not created: body has no canonical Files Scope. ${scope_hint} Or drop auto-dispatch / mark it planning-only."
			return 1
		fi
		print_warning "auto-dispatch issue has no canonical ### Files Scope; its worker must discover and record the scope before editing. ${scope_hint}"
		return 0
	fi
	# shellcheck source=./pre-dispatch-validator-lib-brief-scope.sh
	# shellcheck disable=SC1091
	source "${_GH_WRAPPERS_CREATE_DIR}/pre-dispatch-validator-lib-brief-scope.sh"
	if _brief_files_scope_has_path "$body"; then
		return 0
	fi
	print_error "auto-dispatch issue not created: Files Scope heading is present but no line matches the accepted shape. ${scope_hint}"
	return 1
}

# GH#29394/GH#29408: NMR is reserved for external-author trust gates.
# Wrapper-created issues are authored by the authenticated token actor, so a
# live write-level permission check can safely remove legacy trusted-author NMR.
# The old NMR request implies dispatch intent unless a separate explicit
# hold/tracker label suppresses it. Unknown permission fails closed.
_GH_CI_TRUST_NORMALIZED_ARGS=()
_gh_ci_replace_nmr_label_csv() {
	local labels_csv="$1"
	local replacement_label="$2"
	local old_ifs="${IFS-}"
	local ifs_was_set=0
	local label=""
	local normalized=""
	local replacement_seen=0
	local -a labels=()

	[[ -n "${IFS+x}" ]] && ifs_was_set=1
	IFS=',' read -ra labels <<<"$labels_csv"
	if [[ "$ifs_was_set" -eq 1 ]]; then
		IFS="$old_ifs"
	else
		unset IFS
	fi

	for label in "${labels[@]}"; do
		if [[ "$label" == "needs-maintainer-review" ]]; then
			[[ -n "$replacement_label" ]] || continue
			label="$replacement_label"
		fi
		if [[ -n "$replacement_label" && "$label" == "$replacement_label" ]]; then
			[[ "$replacement_seen" -eq 1 ]] && continue
			replacement_seen=1
		fi
		if [[ -n "$normalized" ]]; then
			normalized="${normalized},${label}"
		else
			normalized="$label"
		fi
	done
	printf '%s\n' "$normalized"
	return 0
}

_gh_ci_prepare_trusted_nmr_labels() {
	_GH_CI_TRUST_NORMALIZED_ARGS=("$@")
	_gh_wrapper_args_have_label "needs-maintainer-review" "$@" || return 0
	# A trusted automation account can create an issue from external source
	# material. The explicit provenance label keeps that authority boundary from
	# being mistaken for a self-review hold.
	if _gh_wrapper_args_have_label "external-contributor" "$@"; then
		print_info "[INFO] GH#29394: preserving external-origin needs-maintainer-review"
		return 0
	fi
	# #aidevops:trust-boundary — throughput-throttling reports are maintainer
	# decisions by design (reference/throughput-throttling-policy.md).
	if _gh_wrapper_args_have_label "throughput-throttle-report" "$@"; then
		print_info "[INFO] preserving throughput-throttle-report needs-maintainer-review"
		return 0
	fi

	local target_repo=""
	target_repo=$(_gh_extract_repo_from_args "$@" 2>/dev/null || true)
	[[ -n "$target_repo" ]] || return 0
	declare -F _gh_current_user_allows_repo_write >/dev/null 2>&1 || return 0
	if ! _gh_current_user_allows_repo_write "$target_repo" >/dev/null 2>&1; then
		print_warning "[WARN] GH#29394: preserving needs-maintainer-review because creator write authority could not be verified (${AIDEVOPS_GH_WRITE_PERMISSION_REASON:-unknown})"
		return 0
	fi

	local infer_dispatch=1
	local replacement_label="$_GH_CREATE_AUTO_DISPATCH_LABEL"
	local explicit_suppress=0
	local suppression_label=""
	for suppression_label in \
		"hold-for-review" "no-auto-dispatch" "parent-task" "meta" \
		"persistent" "supervisor" "contributor" "quality-review" \
		"routine-tracking" "needs-credentials" "needs-maintainer-permissions" \
		"status:done" "status:resolved"; do
		if _gh_wrapper_args_have_label "$suppression_label" ${_GH_CI_TRUST_NORMALIZED_ARGS[@]+"${_GH_CI_TRUST_NORMALIZED_ARGS[@]}"}; then
			explicit_suppress=1
			infer_dispatch=0
			replacement_label=""
			break
		fi
	done
	if _gh_wrapper_args_have_label "security" ${_GH_CI_TRUST_NORMALIZED_ARGS[@]+"${_GH_CI_TRUST_NORMALIZED_ARGS[@]}"} \
		|| _gh_wrapper_args_have_label "security-review" ${_GH_CI_TRUST_NORMALIZED_ARGS[@]+"${_GH_CI_TRUST_NORMALIZED_ARGS[@]}"}; then
		infer_dispatch=0
		replacement_label="hold-for-review"
	elif [[ "$explicit_suppress" -eq 0 ]] \
		&& _gh_wrapper_args_have_label "$_GH_CREATE_AUTO_DISPATCH_LABEL" ${_GH_CI_TRUST_NORMALIZED_ARGS[@]+"${_GH_CI_TRUST_NORMALIZED_ARGS[@]}"}; then
		infer_dispatch=0
		replacement_label=""
	fi

	local i=0
	local labels_csv=""
	local original_labels=""
	local -a normalized_args=()
	while [[ "$i" -lt ${#_GH_CI_TRUST_NORMALIZED_ARGS[@]} ]]; do
		case "${_GH_CI_TRUST_NORMALIZED_ARGS[i]}" in
		--label)
			if [[ $((i + 1)) -lt ${#_GH_CI_TRUST_NORMALIZED_ARGS[@]} ]]; then
				original_labels="${_GH_CI_TRUST_NORMALIZED_ARGS[i + 1]}"
				labels_csv=$(_gh_ci_replace_nmr_label_csv "$original_labels" "$replacement_label")
				if [[ -n "$labels_csv" ]]; then
					normalized_args+=(--label "$labels_csv")
				fi
				if [[ -n "$replacement_label" && ",${original_labels}," == *",needs-maintainer-review,"* ]]; then
					replacement_label=""
				fi
				i=$((i + 2))
				continue
			fi
			normalized_args+=("${_GH_CI_TRUST_NORMALIZED_ARGS[i]}")
			;;
		--label=*)
			original_labels="${_GH_CI_TRUST_NORMALIZED_ARGS[i]#--label=}"
			labels_csv=$(_gh_ci_replace_nmr_label_csv "$original_labels" "$replacement_label")
			if [[ -n "$labels_csv" ]]; then
				normalized_args+=("--label=${labels_csv}")
			fi
			if [[ -n "$replacement_label" && ",${original_labels}," == *",needs-maintainer-review,"* ]]; then
				replacement_label=""
			fi
			;;
		*) normalized_args+=("${_GH_CI_TRUST_NORMALIZED_ARGS[i]}") ;;
		esac
		i=$((i + 1))
	done
	_GH_CI_TRUST_NORMALIZED_ARGS=(${normalized_args[@]+"${normalized_args[@]}"})
	if [[ "$infer_dispatch" -eq 1 ]]; then
		print_info "[INFO] GH#29408: translated trusted-author needs-maintainer-review to auto-dispatch"
	else
		print_info "[INFO] GH#29408: removed trusted-author needs-maintainer-review while preserving explicit lifecycle intent"
	fi
	return 0
}

_gh_ci_parse_phase_rows() {
	local body="$1" phase_lib=""
	phase_lib="$(dirname "${BASH_SOURCE[0]}")/shared-phase-filing.sh"
	[[ -r "$phase_lib" ]] || return 1
	(
		# shellcheck source=/dev/null
		source "$phase_lib" >/dev/null 2>&1 || exit 0
		_parse_phases_section "$body"
	) 2>/dev/null || true
	return 0
}

_gh_ci_resolve_parent_close_marker() {
	local body="$1" phase_rows="" children_count=0
	local marker='<!-- parent-close-contract: needs-decomposition -->'
	if grep -qE '^##[[:space:]]+Phases([[:space:]]|$)' <<<"$body"; then
		if phase_rows=$(_gh_ci_parse_phase_rows "$body"); then
			if [[ -z "$phase_rows" ]]; then
				printf '%s\n' "[WARN] ## Phases section has no parseable phase lines; not adding phase-plan close contract. Accepted forms: '- Phase N: desc #child', '**Phase N — desc** #child', 'N. desc #child', or a Markdown phase table." >&2
			else
				marker='<!-- parent-close-contract: phase-plan -->'
			fi
		else
			marker='<!-- parent-close-contract: phase-plan -->'
		fi
		printf '%s\n' "$marker"
		return 0
	fi
	if grep -qE '^[[:space:]]*\|.*\|[[:space:]]*$' <<<"$body"; then
		phase_rows=$(_gh_ci_parse_phase_rows "$body" || true)
		if [[ -n "$phase_rows" ]]; then
			printf '%s\n' '<!-- parent-close-contract: phase-plan -->'
			return 0
		fi
	fi
	children_count=$(awk '
		/^##[[:space:]]+(Children|Child Issues|Sub-issues|Sub-tasks)([[:space:]]|$)/ { in_children=1; next }
		in_children && /^##[[:space:]]/ { exit }
		in_children { print }
	' <<<"$body" | grep -oE '#[0-9]+' | sort -u | wc -l | tr -d ' ' || true)
	if [[ "$children_count" =~ ^[0-9]+$ ]] && [[ "$children_count" -gt 0 ]]; then
		marker="<!-- parent-close-contract: expected-children=${children_count} -->"
	fi
	printf '%s\n' "$marker"
	return 0
}

_GH_CI_CONTRACT_ARGS=()
_gh_ci_prepare_parent_close_contract() {
	local is_parent_task="$1"
	shift
	_GH_CI_CONTRACT_ARGS=("$@")
	[[ "$is_parent_task" -eq 1 ]] || return 0

	local i=0 body_idx=-1 body="" body_file_idx=-1 body_file=""
	local body_eq=0 body_file_eq=0
	while [[ "$i" -lt ${#_GH_CI_CONTRACT_ARGS[@]} ]]; do
		case "${_GH_CI_CONTRACT_ARGS[i]}" in
		--body)
			body_idx=$i
			body="${_GH_CI_CONTRACT_ARGS[i + 1]:-}"
			;;
		--body=*)
			body_idx=$i
			body="${_GH_CI_CONTRACT_ARGS[i]#--body=}"
			body_eq=1
			;;
		--body-file)
			body_file_idx=$i
			body_file="${_GH_CI_CONTRACT_ARGS[i + 1]:-}"
			;;
		--body-file=*)
			body_file_idx=$i
			body_file="${_GH_CI_CONTRACT_ARGS[i]#--body-file=}"
			body_file_eq=1
			;;
		esac
		i=$((i + 1))
	done
	if [[ -z "$body" && -n "$body_file" && -r "$body_file" ]]; then
		body=$(<"$body_file")
	fi
	[[ -n "$body" ]] || return 0
	[[ "$body" == *"<!-- parent-close-contract:"* ]] && return 0

	# needs-decomposition is a provisional default meaning "no decomposition
	# was declared at creation". It blocks closure only until the parent
	# declares its children (GH#37679); use keep-open for an explicit hold.
	local marker
	marker=$(_gh_ci_resolve_parent_close_marker "$body")
	local contracted_body="${body}

${marker}"

	if [[ "$body_idx" -ge 0 ]]; then
		if [[ "$body_eq" -eq 1 ]]; then
			_GH_CI_CONTRACT_ARGS[body_idx]="--body=${contracted_body}"
		else
			_GH_CI_CONTRACT_ARGS[body_idx + 1]="$contracted_body"
		fi
		return 0
	fi
	if [[ "$body_file_idx" -ge 0 ]]; then
		local contracted_body_file=""
		contracted_body_file=$(mktemp "${TMPDIR:-/tmp}/aidevops-parent-body.XXXXXX") || return 0
		push_cleanup "rm -f \"$contracted_body_file\""
		printf '%s\n' "$contracted_body" >"$contracted_body_file" || return 0
		if [[ "$body_file_eq" -eq 1 ]]; then
			_GH_CI_CONTRACT_ARGS[body_file_idx]="--body-file=${contracted_body_file}"
		else
			_GH_CI_CONTRACT_ARGS[body_file_idx + 1]="$contracted_body_file"
		fi
	fi
	return 0
}

_GH_CI_READY_ARGS=()
_gh_ci_prepare_parent_contract_and_signature() {
	local is_parent_task=0
	if _gh_wrapper_args_have_label "parent-task" "$@" ${_GH_CI_TODO_LABEL_ARGS[@]+"${_GH_CI_TODO_LABEL_ARGS[@]}"}; then
		is_parent_task=1
	fi
	_gh_ci_prepare_parent_close_contract "$is_parent_task" "$@"
	_gh_wrapper_auto_sig ${_GH_CI_CONTRACT_ARGS[@]+"${_GH_CI_CONTRACT_ARGS[@]}"}
	_GH_CI_READY_ARGS=(${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]+"${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"})
	return 0
}

_gh_lock_created_auto_dispatch_issue() {
	local issue_number="$1"
	local target_repo="$2"
	local lock_dir="${AIDEVOPS_AUTO_DISPATCH_LOCK_DIR:-${HOME}/.aidevops/cache/auto-dispatch-locks}"
	local lock_key="${target_repo//\//--}-${issue_number}"
	local locked_state=""

	# aidevops:trust-boundary — freeze worker-authorized instructions at
	# creation time instead of leaving a public comment window until spawn.
	if gh issue lock "$issue_number" --repo "$target_repo" --reason resolved >/dev/null 2>&1; then
		locked_state=$(gh api "repos/${target_repo}/issues/${issue_number}" --jq '.locked == true' 2>/dev/null) || locked_state=""
	fi
	if [[ "$locked_state" != "true" ]]; then
		print_warning "Issue #${issue_number} was created with auto-dispatch, but its conversation lock could not be verified; Pulse will fail closed before worker spawn."
		return 1
	fi
	mkdir -p "$lock_dir" 2>/dev/null || return 1
	: >"${lock_dir}/${lock_key}" 2>/dev/null || return 1
	return 0
}

_gh_finish_created_issue() {
	local issue_output="$1"
	local target_repo="$2"
	local auto_assignee="$3"
	shift 3
	local issue_number="${issue_output##*/}"
	issue_number="${issue_number%%[[:space:]]*}"

	if [[ "$issue_number" =~ ^[0-9]+$ ]] &&
		_gh_wrapper_args_have_label "$_GH_CREATE_AUTO_DISPATCH_LABEL" "$@"; then
		_gh_lock_created_auto_dispatch_issue "$issue_number" "$target_repo" || true
	fi
	if [[ -n "$auto_assignee" && "$issue_number" =~ ^[0-9]+$ ]] &&
		! gh issue edit "$issue_number" --repo "$target_repo" --add-assignee "$auto_assignee" >/dev/null 2>&1; then # aidevops-allow: raw-gh-wrapper
		print_warning "Issue #${issue_number} was created, but automatic assignment to ${auto_assignee} failed; continuing with the durable issue."
	fi
	_gh_auto_link_sub_issue "$issue_output" "$@"
	return 0
}

_gh_ci_ensure_requested_reminder_label() {
	local target_repo="$1"
	shift
	_gh_wrapper_args_have_label "continuation-reminder" "$@" || return 0
	[[ -n "$target_repo" ]] || target_repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
	if [[ -z "$target_repo" ]] || ! ensure_continuation_reminder_label_exists "$target_repo"; then
		printf 'gh_create_issue: could not ensure continuation-reminder label on target repo; issue not created\n' >&2
		return 1
	fi
	return 0
}

# GH#34003: provision the lifecycle label this wrapper derives itself
# (_gh_ci_prepare_status_label), using the canonical status-label contract.
# Caller-supplied labels are never created here. Best-effort by design: a
# converged repo costs one cached exact-label read, while customised label
# definitions, missing label permissions, or a transient read failure must not
# block creation in repos where the label already exists. When provisioning
# fails, explain the prerequisite before gh reports any missing label.
# GH#35954: when provisioning failed AND an exact read confirms the derived
# label is absent (external repo, no label permission), clear the derived
# arguments so the caller's issue is still created. An unreadable label state
# keeps the label (fail as before); caller-supplied labels are never touched.
_gh_ci_ensure_derived_status_label() {
	local target_repo="$1"
	local snapshot=""
	[[ ${#_GH_CI_STATUS_LABEL_ARGS[@]} -gt 0 ]] || return 0
	declare -F ensure_status_labels_exist >/dev/null 2>&1 || return 0
	[[ -n "$target_repo" ]] || target_repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || true)
	[[ -n "$target_repo" ]] || return 0
	ensure_status_labels_exist "$target_repo" 2>/dev/null && return 0
	if declare -F _status_labels_snapshot >/dev/null 2>&1 &&
		snapshot=$(_status_labels_snapshot "$target_repo" 2>/dev/null) &&
		! _status_label_snapshot_definition "$snapshot" "status:available" >/dev/null 2>&1; then
		_GH_CI_STATUS_LABEL_ARGS=()
		print_info "[INFO] gh_create_issue: status:available is absent on ${target_repo} and cannot be provisioned; creating without the derived status label"
		return 0
	fi
	printf 'gh_create_issue: could not verify or provision canonical status:* labels on %s (label-create permission or API failure); creation fails if derived status:available is absent — create the standard status labels or pass an existing status:* label\n' "$target_repo" >&2
	return 0
}

# GH#35954: succeed (drop the label) only when origin-label provisioning failed
# for this repo in this process and the label inventory confirms the derived
# origin label is absent. Unknown inventory state keeps the label.
_gh_ci_origin_label_unavailable() {
	local target_repo="$1"
	local origin_label="$2"
	local caller="${3:-gh_create_issue}"
	local snapshot=""
	[[ -n "$target_repo" && -n "$origin_label" ]] || return 1
	case ",${_ORIGIN_LABELS_FAILED}," in
	*",${target_repo},"*) ;;
	*) return 1 ;;
	esac
	case ",${_ORIGIN_LABELS_ENSURED}," in
	*",${target_repo},"*) return 1 ;;
	esac
	declare -F _gh_managed_label_names_snapshot >/dev/null 2>&1 || return 1
	snapshot=$(_gh_managed_label_names_snapshot "$target_repo" 2>/dev/null) || return 1
	_gh_managed_label_snapshot_has "$snapshot" "$origin_label" && return 1
	print_info "[INFO] ${caller}: ${origin_label} is absent on ${target_repo} and cannot be provisioned; creating without the derived origin label"
	return 0
}

# GH#35954: settle both wrapper-derived labels before the create argv is built.
# Clears _GH_CI_STATUS_LABEL_ARGS itself; returns 1 when the caller must drop
# its derived origin label ($2 empty means the caller supplied its own origin).
_gh_ci_settle_derived_labels() {
	local target_repo="$1"
	local origin_label="$2"
	_gh_ci_ensure_derived_status_label "$target_repo"
	if [[ -n "$origin_label" ]] && _gh_ci_origin_label_unavailable "$target_repo" "$origin_label"; then
		return 1
	fi
	return 0
}

# Capture diagnostics without mixing stderr into the durable URL on stdout.
_gh_create_capture_native() {
	local error_file="" rc=0
	_GH_CREATE_OUTPUT=""
	_GH_CREATE_ERROR=""
	error_file=$(mktemp -t aidevops-create-error.XXXXXX) || return 1
	if _GH_CREATE_OUTPUT=$("$@" 2>"$error_file"); then
		rc=0
	else
		rc=$?
	fi
	_GH_CREATE_ERROR=$(cat "$error_file")
	[[ -z "$_GH_CREATE_ERROR" ]] || printf '%s\n' "$_GH_CREATE_ERROR" >&2
	rm -f "$error_file"
	return "$rc"
}

# Reconcile ambiguous issue creation before retrying the prepared REST argv.
_gh_create_issue_retry_transient() {
	local repo="$1"
	shift
	local recovered_url="" title="" arg="" next_title=0
	for arg in "$@"; do
		if [[ "$next_title" -eq 1 ]]; then
			title="$arg"
			next_title=0
			continue
		fi
		case "$arg" in
		--title|-t) next_title=1 ;;
		--title=*) title="${arg#--title=}" ;;
		esac
	done
	recovered_url=$(_rest_recover_recent_issue "$repo" "$title") || return 1
	if [[ -n "$recovered_url" ]]; then
		printf '%s\n' "$recovered_url"
		return 0
	fi
	_rest_issue_create "$@"
	return $?
}

gh_create_issue() {
	_gh_wrapper_enter_cleanup_scope
	_full_loop_prepare_create_title issue "$@" || return 1
	gh_record_call graphql gh_create_issue 2>/dev/null || true
	_gh_wrapper_prepare_write_args "gh issue create" "$@" || return 1
	set -- ${_GH_WRAPPER_TARGET_ARGS[@]+"${_GH_WRAPPER_TARGET_ARGS[@]}"}

	# t3088: inject session origin only when the caller has not supplied one.
	local -a _origin_label_args=()
	local origin_label=""
	if ! _gh_wrapper_args_have_origin_label "$@"; then
		origin_label=$(session_origin_label)
		_origin_label_args=(--label "$origin_label")
	fi
	# Ensure labels exist on the target repo (once per repo per process)
	_ensure_origin_labels_for_args "$@"

	# t2436: Derive creation-time labels from TODO.md tags + filter --todo-task-id.
	# Helper writes _GH_CI_FILTERED_ARGS and _GH_CI_TODO_LABEL_ARGS globals.
	_gh_ci_prepare_todo_labels "$@"
	if [[ ${#_GH_CI_FILTERED_ARGS[@]} -gt 0 ]]; then
		set -- ${_GH_CI_FILTERED_ARGS[@]+"${_GH_CI_FILTERED_ARGS[@]}"}
	else
		set --
	fi
	local -a _todo_label_args=()
	if [[ ${#_GH_CI_TODO_LABEL_ARGS[@]} -gt 0 ]]; then
		_todo_label_args=("${_GH_CI_TODO_LABEL_ARGS[@]}")
	fi

	# Stamp parent close contracts before the signature so it remains the footer.
	_gh_ci_prepare_parent_contract_and_signature "$@"
	set -- ${_GH_CI_READY_ARGS[@]+"${_GH_CI_READY_ARGS[@]}"}

	# Fold derived labels into one list, then normalize trusted-author NMR before
	# building either the GraphQL or REST creation command.
	if [[ ${#_todo_label_args[@]} -gt 0 ]]; then
		_gh_ci_prepare_trusted_nmr_labels "$@" "${_todo_label_args[@]}"
	else
		_gh_ci_prepare_trusted_nmr_labels "$@"
	fi
	set -- ${_GH_CI_TRUST_NORMALIZED_ARGS[@]+"${_GH_CI_TRUST_NORMALIZED_ARGS[@]}"}
	_todo_label_args=()
	_gh_ci_prepare_status_label "$@"
	_gh_ci_validate_dispatch_scope "$@" || return 1
	if ! _gh_guard_public_write_args "$@"; then
		return 1
	fi

	local issue_output rc auto_assignee="" target_repo=""
	target_repo=$(_gh_extract_repo_from_args "$@" 2>/dev/null || true)
	_gh_ci_ensure_requested_reminder_label "$target_repo" "$@" || return 1
	_gh_ci_settle_derived_labels "$target_repo" "$origin_label" || _origin_label_args=()
	# GH#43928: trusted helpers may hand over the footer of a body they pre-signed
	# in-process; consumed once and only when the wrapper generated none itself.
	local creator_footer="${_GH_WRAPPER_GENERATED_FOOTER:-}"
	if [[ -z "$creator_footer" && -n "${_GH_WRAPPER_PREGENERATED_FOOTER:-}" ]]; then
		creator_footer="$_GH_WRAPPER_PREGENERATED_FOOTER"
	fi
	unset _GH_WRAPPER_PREGENERATED_FOOTER
	managed_creator_label_args "$target_repo" "$creator_footer" \
		_gh_current_user_allows_repo_write _gh_managed_label_names_snapshot _gh_managed_label_create_runner "$@"
	set -- "$@" ${_MANAGED_CREATOR_ARGS[@]+"${_MANAGED_CREATOR_ARGS[@]}"}
	# Build command arrays safely; avoid empty-arg injection (GH#22056).
	local -a _issue_cmd=(gh issue create "$@")
	local -a _rest_args=("$@")
	if [[ ${#_GH_CI_STATUS_LABEL_ARGS[@]} -gt 0 ]]; then
		_issue_cmd+=("${_GH_CI_STATUS_LABEL_ARGS[@]}")
		_rest_args+=("${_GH_CI_STATUS_LABEL_ARGS[@]}")
	fi
	if [[ ${#_origin_label_args[@]} -gt 0 ]]; then
		_issue_cmd+=("${_origin_label_args[@]}")
		_rest_args+=("${_origin_label_args[@]}")
	fi

	_gh_ci_select_auto_assignee "$target_repo" "$@"
	auto_assignee="$_GH_CI_AUTO_ASSIGNEE"

	local create_error=""
	if _gh_create_capture_native "${_issue_cmd[@]}"; then
		rc=0
	else
		rc=$?
	fi
	issue_output="${_GH_CREATE_OUTPUT:-}"
	create_error="${_GH_CREATE_ERROR:-}"
	if [[ $rc -ne 0 ]] && _rest_create_failure_is_transient "$create_error"; then
		issue_output=$(_gh_create_issue_retry_transient "$target_repo" "${_rest_args[@]}")
		rc=$?
	elif [[ $rc -ne 0 ]] && ! _rest_create_failure_is_fatal "$create_error" && _rest_should_fallback; then
		print_info "[INFO] gh-wrapper: GraphQL exhausted, falling back to REST for issue create"
		issue_output=$(_rest_issue_create "${_rest_args[@]}")
		rc=$?
	fi
	echo "$issue_output"
	if [[ $rc -eq 0 ]]; then
		_gh_finish_created_issue "$issue_output" "$target_repo" "$auto_assignee" "$@"
	fi
	return $rc
}

# Resolve a tNNN task ID to its GitHub issue number via title prefix search.
# Used by both detection methods in _gh_auto_link_sub_issue. Echoes the issue
# number on stdout, empty string if not found. Non-blocking.
_gh_resolve_task_id_to_issue() {
	local tid="$1"
	local repo="$2"
	[[ -z "$tid" || -z "$repo" ]] && return 0
	gh_issue_list --repo "$repo" --state all \
		--search "${tid}: in:title" --json number,title --limit 5 2>/dev/null |
		jq -r --arg prefix "${tid}: " \
			'.[] | select(.title | startswith($prefix)) | .number // ""' 2>/dev/null |
		sed -n '1p'
	return 0
}

# Parse a `Parent:` line from an issue body and resolve to an issue number.
# Accepts plain, bold-markdown (`**Parent:**`), and backtick-quoted variants.
# Supports `#NNN`, `GH#NNN`, `tNNN` ref forms. `tNNN` resolves via
# `_gh_resolve_task_id_to_issue`. Echoes the issue number on stdout, empty
# string if no parent ref found. Non-blocking.
_gh_parse_parent_from_body() {
	local body="$1"
	local repo="$2"
	[[ -z "$body" ]] && return 0
	local parent_ref
	# shellcheck disable=SC2016  # sed pattern contains literal `*` and backticks
	parent_ref=$(printf '%s\n' "$body" |
		sed -nE 's/^[[:space:]]*\**Parent:\**[[:space:]]*`?(t[0-9]+|GH#[0-9]+|#[0-9]+)`?.*/\1/p' |
		sed -n '1p' || true)
	[[ -z "$parent_ref" ]] && return 0
	if [[ "$parent_ref" =~ ^#([0-9]+)$ ]]; then
		echo "${BASH_REMATCH[1]}"
	elif [[ "$parent_ref" =~ ^GH#([0-9]+)$ ]]; then
		echo "${BASH_REMATCH[1]}"
	elif [[ "$parent_ref" =~ ^(t[0-9]+)$ ]]; then
		_gh_resolve_task_id_to_issue "${BASH_REMATCH[1]}" "$repo"
	fi
	return 0
}

# Internal: detect the parent issue number using two ordered methods.
# Method 1: dot-notation in title (tNNN.M: → parent tNNN).
# Method 2: `Parent:` line in body — delegates to _gh_parse_parent_from_body.
# This consolidates the shared detection shape so _gh_auto_link_sub_issue does
# not mix inline Method-1 logic with a helper-delegated Method 2.
#
# Echoes the parent issue number on stdout, empty string if no parent found.
# Non-blocking — every detection / resolution step returns silently on failure.
#
# Arguments:
#   $1 - issue title
#   $2 - issue body
#   $3 - repo slug (owner/repo)
_gh_detect_parent_issue() {
	local title="$1"
	local body="$2"
	local repo="$3"
	local parent_num=""

	# Method 1: dot-notation in title
	if [[ "$title" =~ ^(t[0-9]+\.[0-9]+[a-z]?) ]]; then
		local _cid="${BASH_REMATCH[1]}"
		local _pid="${_cid%.*}"
		if [[ -n "$_pid" && "$_pid" != "$_cid" ]]; then
			parent_num=$(_gh_resolve_task_id_to_issue "$_pid" "$repo")
		fi
	fi

	# Method 2: `Parent:` line in body (only if method 1 did not resolve)
	[[ -z "$parent_num" ]] && parent_num=$(_gh_parse_parent_from_body "$body" "$repo")

	echo "$parent_num"
	return 0
}

# GH#18735 + GH#20473 (t2738): auto-link newly created issues as sub-issues of
# their parent at create-time. Two detection methods, in order of preference:
#
#   1. Dot-notation in title — `tNNN.M:` / `tNNN.M.K:` → parent is the dotted
#      prefix one level up. Original behaviour.
#
#   2. `Parent:` line in body — plain, bold-markdown, or backtick-quoted.
#      Supports `#NNN`, `GH#NNN`, `tNNN` refs. Delegates parsing to
#      `_gh_parse_parent_from_body`. Mirrors method 2 of
#      `_detect_parent_from_gh_state` so the detection shape stays consistent
#      across create-time and backfill-time paths.
#
# Non-blocking — every detection / resolution step returns silently on failure
# so issue creation is never affected.
#
# Arguments:
#   $1 - issue URL output from gh issue create
#   $2... - original args passed to gh issue create (to extract
#           --title, --repo, --body, --body-file and their `=` variants)
_gh_auto_link_sub_issue() {
	local issue_url="$1"
	shift

	# Extract --title, --repo, and --body (or --body-file) from the original args.
	# Whitelist-based parsing: only flags listed here consume the next positional
	# argument. Unknown flags (--assignee, --label, --project, …) are shifted
	# without consuming their value, so a flag value that happens to look like
	# --title or --repo is never mis-identified as one of our targets.
	# _a/_v capture $1/$2 into locals before use, satisfying the positional-param
	# style rule; shift-2 then consumes both the flag and its value atomically.
	local title=""
	local repo=""
	local body=""
	local _a _v _bf
	while [[ $# -gt 0 ]]; do
		_a="$1"
		_v="${2:-}"
		case "$_a" in
		--title)
			if [[ $# -gt 1 ]]; then title="$_v"; shift 2; else shift; fi
			;;
		--title=*)
			title="${_a#--title=}"; shift
			;;
		--repo | -R)
			if [[ $# -gt 1 ]]; then repo="$_v"; shift 2; else shift; fi
			;;
		--repo=*)
			repo="${_a#--repo=}"; shift
			;;
		--body)
			if [[ $# -gt 1 ]]; then body="$_v"; shift 2; else shift; fi
			;;
		--body=*)
			body="${_a#--body=}"; shift
			;;
		--body-file)
			if [[ $# -gt 1 && -r "$_v" ]]; then body=$(<"$_v"); fi
			if [[ $# -gt 1 ]]; then shift 2; else shift; fi
			;;
		--body-file=*)
			_bf="${_a#--body-file=}"
			if [[ -n "$_bf" && -r "$_bf" ]]; then body=$(<"$_bf"); fi
			shift
			;;
		*)
			shift
			;;
		esac
	done
	[[ -z "$title" ]] && return 0

	# Extract the child issue number from the URL — both detection methods need it.
	local child_num
	child_num=$(echo "$issue_url" | grep -oE '[0-9]+$' || echo "")
	[[ -z "$child_num" ]] && return 0

	# Resolve repo slug (from --repo arg or current repo)
	[[ -z "$repo" ]] && repo=$(gh repo view --json nameWithOwner -q .nameWithOwner 2>/dev/null || echo "")
	[[ -z "$repo" ]] && return 0

	local owner="${repo%%/*}" name="${repo##*/}"

	# Detect parent using both methods (dot-notation title, then Parent: body line).
	local parent_num
	parent_num=$(_gh_detect_parent_issue "$title" "$body" "$repo")
	[[ -z "$parent_num" ]] && return 0

	# Resolve both to node IDs and link
	local parent_node child_node
	# shellcheck disable=SC2016 # GraphQL variables are expanded by gh, not Bash.
	parent_node=$(gh api graphql \
		-f query='query($o:String!,$n:String!,$num:Int!){repository(owner:$o,name:$n){issue(number:$num){id}}}' \
		-f o="$owner" -f n="$name" -F num="$parent_num" \
		--jq '.data.repository.issue.id' 2>/dev/null || echo "")
	# shellcheck disable=SC2016 # GraphQL variables are expanded by gh, not Bash.
	child_node=$(gh api graphql \
		-f query='query($o:String!,$n:String!,$num:Int!){repository(owner:$o,name:$n){issue(number:$num){id}}}' \
		-f o="$owner" -f n="$name" -F num="$child_num" \
		--jq '.data.repository.issue.id' 2>/dev/null || echo "")
	[[ -z "$parent_node" || -z "$child_node" ]] && return 0

	# Fire and forget — suppress all errors
	# shellcheck disable=SC2016 # GraphQL variables are expanded by gh, not Bash.
	_gh_with_timeout write gh api graphql -f query='mutation($p:ID!,$c:ID!){addSubIssue(input:{issueId:$p,subIssueId:$c}){issue{number}}}' \
		-f p="$parent_node" -f c="$child_node" >/dev/null 2>&1 || true
	return 0
}

#######################################
# Check if argv already contains a specific flag.
# Args: $1=flag name, remaining args=argv
# Returns: 0=present, 1=absent
#######################################
_gh_wrapper_args_have_flag() {
	local needle="$1"
	shift
	while [[ $# -gt 0 ]]; do
		local cur="$1"
		case "$cur" in
		"$needle" | "$needle"=*) return 0 ;;
		esac
		shift
	done
	return 1
}

#######################################
# Decide whether gh_create_pr should default the PR to draft.
# Args: PR create argv
# Returns: 0=add --draft, 1=leave as caller requested
#######################################
_gh_create_pr_should_default_draft() {
	local origin=""
	origin=$(detect_session_origin 2>/dev/null) || origin=""
	if [[ "$origin" != "interactive" ]]; then
		return 1
	fi
	if [[ "${AIDEVOPS_PR_CREATE_READY:-0}" == "1" ]]; then
		return 1
	fi
	if _gh_wrapper_args_have_flag "--draft" "$@"; then
		return 1
	fi
	return 0
}

#######################################
# Resolve the one origin label gh_create_pr must establish.
# Args: PR create argv
# Output: origin:interactive|origin:worker|origin:worker-takeover
# Returns: 0=resolved, 2=conflicting or unsupported origin labels
#######################################
_gh_create_pr_expected_origin_label() {
	local expected=""
	while [[ $# -gt 0 ]]; do
		local cur="$1"
		local label_val=""
		case "$cur" in
		--label)
			label_val="${2:-}"
			[[ $# -gt 1 ]] && shift
			;;
		--label=*) label_val="${cur#--label=}" ;;
		esac
		if [[ -n "$label_val" ]]; then
			local saved_ifs="$IFS"
			local label_part=""
			IFS=','
			for label_part in $label_val; do
				case "$label_part" in
				origin:interactive | origin:worker | origin:worker-takeover)
					if [[ -n "$expected" && "$expected" != "$label_part" ]]; then
						IFS="$saved_ifs"
						printf '[aidevops][gh-wrapper][BLOCK] gh_create_pr requires exactly one origin label\n' >&2
						return 2
					fi
					expected="$label_part"
					;;
				esac
			done
			IFS="$saved_ifs"
		fi
		shift
	done
	[[ -n "$expected" ]] || expected=$(session_origin_label)
	case "$expected" in
	origin:interactive | origin:worker | origin:worker-takeover) ;;
	*)
		printf '[aidevops][gh-wrapper][BLOCK] gh_create_pr resolved unsupported origin label: %s\n' "$expected" >&2
		return 2
		;;
	esac
	printf '%s\n' "$expected"
	return 0
}

#######################################
# Resolve a durable PR URL, repository, and number from gh create output.
# Sets _GH_CREATE_PR_DURABLE_URL/REPO/NUMBER.
# Args: $1=create output, remaining args=PR create argv
# Returns: 0=durable identity resolved, 1=unavailable or inconsistent
#######################################
_gh_create_pr_resolve_durable_identity() {
	local output="$1"
	shift
	_GH_CREATE_PR_DURABLE_URL=""
	_GH_CREATE_PR_DURABLE_REPO=""
	_GH_CREATE_PR_DURABLE_NUMBER=""
	local line=""
	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^https://[^[:space:]]+/pull/[0-9]+$ ]]; then
			_GH_CREATE_PR_DURABLE_URL="$line"
		fi
	done <<<"$output"
	[[ -n "$_GH_CREATE_PR_DURABLE_URL" ]] || return 1

	local url_without_scheme="${_GH_CREATE_PR_DURABLE_URL#*://}"
	local url_path="${url_without_scheme#*/}"
	local url_repo="${url_path%/pull/*}"
	local repo=""
	repo=$(_gh_extract_repo_from_args "$@")
	[[ -n "$repo" ]] || repo="$url_repo"
	if [[ ! "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ || "$repo" != "$url_repo" ]]; then
		return 1
	fi
	_GH_CREATE_PR_DURABLE_REPO="$repo"
	_GH_CREATE_PR_DURABLE_NUMBER="${_GH_CREATE_PR_DURABLE_URL##*/}"
	return 0
}

#######################################
# Extract the exact --head value used for PR creation recovery.
# Args: PR create argv
# Output: head ref, or empty when unavailable
#######################################
_gh_create_pr_extract_head() {
	while [[ $# -gt 0 ]]; do
		local cur="$1"
		case "$cur" in
		--head)
			local head_value="${2:-}"
			[[ $# -gt 1 && "$head_value" != -* ]] && printf '%s\n' "$head_value"
			return 0
			;;
		--head=*)
			printf '%s\n' "${cur#--head=}"
			return 0
			;;
		esac
		shift
	done
	return 0
}

#######################################
# Recover a PR created before native gh failed a follow-up mutation.
# Sets the durable identity globals and retains an inferred head for REST retry.
# Args: diagnostics, then PR create argv
# Returns: 0=recovered, 1=no exact durable PR found
#######################################
_gh_create_pr_recover_after_mutation_failure() {
	local diagnostics="$1"
	shift
	local repo=""
	local head_ref=""
	local recovered_url=""
	_GH_CREATE_PR_RECOVERY_HEAD=""
	repo=$(_gh_extract_repo_from_args "$@")
	head_ref=$(_gh_create_pr_extract_head "$@")
	if _rest_create_failure_is_transient "$diagnostics"; then
		if [[ -z "$head_ref" ]]; then
			if ! head_ref=$(_rest_pr_push_head); then
				_GH_CREATE_PR_RECOVERY_FAILED=1
				return 1
			fi
			_GH_CREATE_PR_RECOVERY_HEAD="$head_ref"
		fi
		if ! recovered_url=$(_rest_recover_created_pr "$repo" "$head_ref"); then
			_GH_CREATE_PR_RECOVERY_FAILED=1
			return 1
		fi
	else
		[[ -n "$repo" && -n "$head_ref" ]] || return 1
		recovered_url=$(_gh_recover_pr_if_exists "$head_ref" "$repo")
	fi
	[[ -n "$recovered_url" ]] || return 1
	_gh_create_pr_resolve_durable_identity "$recovered_url" "$@" || return 1
	return 0
}

#######################################
# Complete the wrapper-added draft transition after durable recovery.
# Args: $1=repo $2=PR number
# Returns: 0=ready, 1=still draft
#######################################
_gh_create_pr_ready_recovered_draft() {
	local repo="$1"
	local pr_number="$2"
	if _gh_with_timeout write gh pr ready "$pr_number" --repo "$repo" >/dev/null 2>&1; then # aidevops-allow: raw-gh-wrapper
		printf '[aidevops][gh-wrapper][PARTIAL] recovered PR #%s and marked it ready for review\n' \
			"$pr_number" >&2
		return 0
	fi
	printf '[aidevops][gh-wrapper][PARTIAL] recovered PR #%s remains draft; run gh pr ready %s --repo %s\n' \
		"$pr_number" "$pr_number" "$repo" >&2
	return 1
}

#######################################
# Verify that a PR has exactly the expected origin label.
# Args: $1=repo $2=PR number $3=expected origin label
# Returns: 0=exact postcondition, 1=read succeeded and origin labels differ,
#          75=readback deferred by local GitHub pacing, 2=other read failure
#######################################
_gh_create_pr_origin_is_exact() {
	local repo="$1"
	local pr_number="$2"
	local expected_origin="$3"
	local origin_labels="" read_rc=0
	origin_labels=$(_gh_with_timeout read gh api "/repos/${repo}/issues/${pr_number}" \
		--jq '[.labels[].name | select(startswith("origin:"))] | join(",")' 2>/dev/null) || read_rc=$?
	if [[ "$read_rc" -eq 75 ]]; then
		return 75
	elif [[ "$read_rc" -ne 0 ]]; then
		return 2
	fi
	[[ "$origin_labels" == "$expected_origin" ]] && return 0
	return 1
}

#######################################
# Map an unverified origin readback status to an accurate failure reason.
# Args: $1=readback rc (75 deferred, 2 failed)
#######################################
_gh_create_pr_origin_readback_kind() {
	local readback_rc="$1"
	if [[ "$readback_rc" -eq 75 ]]; then
		printf '%s' "provenance readback deferred by local GitHub pacing"
	else
		printf '%s' "provenance readback failed"
	fi
	return 0
}

#######################################
# Resolve the wrapper-derived origin label args for gh_create_pr (t3088 rule:
# none when the caller already supplied an origin label).
# GH#39054: match gh_create_issue — when the derived label is confirmed absent
# and cannot be provisioned (no upstream write authority), create without it
# and defer provenance to repository triage instead of failing the create.
# Caller-supplied origins are never dropped.
# Args: PR create argv
# Sets: _GH_CREATE_PR_ORIGIN_ARGS (array), _GH_CREATE_PR_ORIGIN_DEFERRED (0|1)
#######################################
_gh_create_pr_prepare_origin_args() {
	_GH_CREATE_PR_ORIGIN_ARGS=()
	_GH_CREATE_PR_ORIGIN_DEFERRED=0
	_ensure_origin_labels_for_args "$@"
	_gh_wrapper_args_have_origin_label "$@" && return 0
	local origin_label="" target_repo=""
	origin_label=$(session_origin_label)
	target_repo=$(_gh_extract_repo_from_args "$@" 2>/dev/null || true)
	if _gh_ci_origin_label_unavailable "$target_repo" "$origin_label" gh_create_pr; then
		_GH_CREATE_PR_ORIGIN_DEFERRED=1
		return 0
	fi
	_GH_CREATE_PR_ORIGIN_ARGS=(--label "$origin_label")
	return 0
}

#######################################
# Require a verifiable durable PR identity before reporting ordinary success.
# Args: $1=create output, remaining args=PR create argv
# Returns: 0=resolved, 78=durable identity unverified
#######################################
_gh_create_pr_require_durable_identity() {
	local output="$1"
	shift
	_gh_create_pr_resolve_durable_identity "$output" "$@" && return 0
	printf '[aidevops] gh_create_pr: create returned without a verifiable durable PR identity; refusing ordinary success\n' >&2
	return "$_GH_PR_CREATE_PARTIAL_RC"
}

#######################################
# Enforce the common post-create origin invariant without recreating a PR.
# Args: $1=create output $2=expected origin, remaining args=PR create argv
# Returns: 0=verified/reconciled, 78=durable PR remains unverified
#######################################
_gh_create_pr_enforce_origin_postcondition() {
	local output="$1"
	local expected_origin="$2"
	shift 2
	_gh_create_pr_require_durable_identity "$output" "$@" || return $?
	local first_rc=0
	_gh_create_pr_origin_is_exact "$_GH_CREATE_PR_DURABLE_REPO" \
		"$_GH_CREATE_PR_DURABLE_NUMBER" "$expected_origin" || first_rc=$?
	[[ "$first_rc" -eq 0 ]] && return 0
	if [[ "$first_rc" -ne 1 && "${_GH_CREATE_PR_CREATE_RC:-1}" -eq 0 ]]; then
		# Create transport returned 0 with the origin label in its argv (this
		# postcondition runs only then); only the readback was unavailable.
		# Do not issue a redundant label write.
		printf '[aidevops] gh_create_pr: PR #%s created with %s; %s — not re-verified\n' \
			"$_GH_CREATE_PR_DURABLE_NUMBER" "$expected_origin" \
			"$(_gh_create_pr_origin_readback_kind "$first_rc")" >&2
		return 0
	fi

	local origin_name="${expected_origin#origin:}"
	local origin_error_file=""
	local origin_write_rc=127
	if declare -F set_origin_label >/dev/null 2>&1; then
		local previous_umask=""
		previous_umask=$(umask)
		umask 077
		origin_error_file=$(mktemp -t aidevops-pr-origin-error.XXXXXX 2>/dev/null) || origin_error_file=""
		umask "$previous_umask"
		if [[ -n "$origin_error_file" ]]; then
			local cleanup_cmd=""
			printf -v cleanup_cmd 'rm -f -- %q' "$origin_error_file"
			push_cleanup "$cleanup_cmd"
		fi
		origin_write_rc=0
		if [[ -n "$origin_error_file" ]]; then
			set_origin_label "$_GH_CREATE_PR_DURABLE_NUMBER" \
				"$_GH_CREATE_PR_DURABLE_REPO" "$origin_name" --pr \
				>/dev/null 2>"$origin_error_file" || origin_write_rc=$?
		else
			set_origin_label "$_GH_CREATE_PR_DURABLE_NUMBER" \
				"$_GH_CREATE_PR_DURABLE_REPO" "$origin_name" --pr \
				>/dev/null 2>&1 || origin_write_rc=$?
		fi
	fi
	# A transport can report failure after applying its mutation. Read back even
	# when set_origin_label returned non-zero before classifying partial success.
	local second_rc=0
	_gh_create_pr_origin_is_exact "$_GH_CREATE_PR_DURABLE_REPO" \
		"$_GH_CREATE_PR_DURABLE_NUMBER" "$expected_origin" || second_rc=$?
	if [[ "$second_rc" -eq 0 ]]; then
		[[ -z "$origin_error_file" ]] || rm -f "$origin_error_file"
		return 0
	fi
	local origin_failure_kind="origin-label reconciler is unavailable"
	if [[ "$origin_write_rc" -eq 0 && "$second_rc" -ne 1 ]]; then
		origin_failure_kind=$(_gh_create_pr_origin_readback_kind "$second_rc")
	elif [[ "$origin_write_rc" -eq 0 ]]; then
		origin_failure_kind="label write returned success but exact provenance readback failed"
	elif [[ "$origin_write_rc" -ne 127 ]]; then
		origin_failure_kind=$(_gh_origin_label_failure_kind "$origin_error_file" "$origin_write_rc")
	fi
	[[ -z "$origin_error_file" ]] || rm -f "$origin_error_file"
	printf '[aidevops] gh_create_pr: origin label reconciliation failed: %s\n' \
		"$origin_failure_kind" >&2
	printf '[aidevops] gh_create_pr: durable PR #%s exists but exact %s provenance is unverified; not retrying creation\n' \
		"$_GH_CREATE_PR_DURABLE_NUMBER" "$expected_origin" >&2
	return "$_GH_PR_CREATE_PARTIAL_RC"
}

# Buffer streamed bodies before deriving a task prefix from linked issues.
_gh_create_pr_prepare_title() {
	if ! _gh_wrapper_normalize_stdin_body_file "$@"; then
		_gh_edit_audit_rejection "gh pr create" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	_full_loop_prepare_create_title pr ${_GH_WRAPPER_BODY_FILE_ARGS[@]+"${_GH_WRAPPER_BODY_FILE_ARGS[@]}"} || return 1
	if command -v _gh_create_pr_validate_linked_issues >/dev/null 2>&1 &&
		! _gh_create_pr_validate_linked_issues ${_FULL_LOOP_CREATE_ARGS[@]+"${_FULL_LOOP_CREATE_ARGS[@]}"}; then
		return 1
	fi
	return 0
}

#######################################
# GH#43264: refuse a PR body that links (For/Ref/Resolves/Closes/Fixes #N) a
# number that is a pull request or does not exist in the PR's target repo.
# Includes implicit worker targets from GH_REPO or the checkout.
# Fails closed: lookup errors (rate limit, transport) also return 1 so the
# worker retries rather than creating a PR with an unverified link.
# Args: PR create argv
# Returns: 0=ok, 1=bogus or unverifiable link (message on stderr)
#######################################
_gh_create_pr_validate_linked_issues() {
	local repo="" body="" body_file="" prev="" arg=""
	[[ -n "${WORKER_REPO_SLUG:-}" ]] || return 0
	for arg in "$@"; do
		case "$prev" in
		--repo | -R) repo="$arg" ;;
		--body | -b) body="$arg" ;;
		--body-file | -F) body_file="$arg" ;;
		esac
		case "$arg" in
		--repo=*) repo="${arg#--repo=}" ;;
		--body=*) body="${arg#--body=}" ;;
		--body-file=*) body_file="${arg#--body-file=}" ;;
		-R?*) repo="${arg#-R}" ;;
		-b?*) body="${arg#-b}" ;;
		-F?*) body_file="${arg#-F}" ;;
		esac
		prev="$arg"
	done
	if [[ -z "$repo" ]]; then
		# The write prologue rejects unresolved or ambiguous targets.
		repo=$(_gh_target_repo_default) || return 0
	elif command -v _gh_target_normalize_repo >/dev/null 2>&1; then
		repo=$(_gh_target_normalize_repo "$repo") || return 0
	fi
	# Only worker sessions opening a PR outside their assigned repo (GH#43264).
	if command -v _gh_target_same_repo >/dev/null 2>&1; then
		! _gh_target_same_repo "$repo" "$WORKER_REPO_SLUG" || return 0
	else
		[[ "$repo" != "$WORKER_REPO_SLUG" ]] || return 0
	fi
	if [[ -z "$body" && -n "$body_file" && "$body_file" != "-" && -f "$body_file" ]]; then
		body=$(<"$body_file")
	fi
	[[ -n "$body" ]] || return 0
	local num="" info="" is_pr="" state=""
	# shellcheck disable=SC2016 # backticks are literal markdown code delimiters
	while IFS= read -r num; do
		[[ -n "$num" ]] || continue
		info=$(gh api "repos/${repo}/issues/${num}" --jq '[(if .pull_request then "pr" else "issue" end), .state] | @tsv' 2>&1) || {
			if [[ "$info" == *"Not Found"* || "$info" == *"404"* ]]; then
				printf '[aidevops][gh-wrapper][ERROR] PR body links #%s which does not exist in %s; create a tracking issue there first and use Resolves #<local>\n' "$num" "$repo" >&2
				return 1
			fi
			# Fail closed: an unverified link (rate limit, transport) must not bypass the check.
			printf '[aidevops][gh-wrapper][ERROR] could not verify PR body link #%s in %s (%s); retry\n' "$num" "$repo" "${info:0:200}" >&2
			return 1
		}
		is_pr="${info%%$'\t'*}"
		state="${info##*$'\t'}"
		if [[ "$is_pr" == "pr" || "$state" != "open" ]]; then
			printf '[aidevops][gh-wrapper][ERROR] PR body links #%s in %s, which is a pull request or not an open issue; create a tracking issue in %s and use Resolves #<local>\n' "$num" "$repo" "$repo" >&2
			return 1
		fi
	done < <(printf '%s\n' "$body" | awk '
		{
			line = $0
			if (match(line, /^[[:space:]]*(`{3,}|~{3,})/)) {
				m = substr(line, RSTART, RLENGTH); gsub(/^[[:space:]]+/, "", m)
				c = substr(m, 1, 1); n = length(m)
				if (!f) { f = 1; fc = c; fn = n; next }
				rest = substr(line, RSTART + RLENGTH)
				if (c == fc && n >= fn && rest ~ /^[[:space:]]*$/) { f = 0; next }
			}
			if (!f) print line
		}' | sed -E 's/`[^`]*`//g' |
		{ grep -oiE '\b(for|refs?|resolves?|resolved|closes?|closed|fix|fixes|fixed)(:[[:space:]]*|[[:space:]]+)#[0-9]+' || true; } |
		grep -oE '[0-9]+$' | sort -u)
	return 0
}

gh_create_pr() {
	local _gh_op="gh pr create"
	_gh_wrapper_enter_cleanup_scope
	_gh_create_pr_prepare_title "$@" || return 1
	set -- ${_FULL_LOOP_CREATE_ARGS[@]+"${_FULL_LOOP_CREATE_ARGS[@]}"}
	gh_record_call graphql gh_create_pr 2>/dev/null || true
	_gh_wrapper_prepare_write_args "$_gh_op" "$@" || return 1
	set -- ${_GH_WRAPPER_TARGET_ARGS[@]+"${_GH_WRAPPER_TARGET_ARGS[@]}"}
	local expected_origin_label=""
	expected_origin_label=$(_gh_create_pr_expected_origin_label "$@") || return $?
	local _GH_PR_IDENTITY_ORIGIN="$expected_origin_label"
	# GH#33539: negated closing keywords still close issues on merge.
	if command -v _gh_validate_pr_closing_keywords >/dev/null 2>&1 &&
		! _gh_validate_pr_closing_keywords "$@"; then
		_gh_edit_audit_rejection "$_gh_op" "$_GH_EDIT_REJECTION_REASON" "$@"
		return 1
	fi
	local is_help=0
	_gh_wrapper_args_have_flag "--help" "$@" && is_help=1

	# t3088: defence-in-depth — only auto-inject the session origin label when
	# the caller has NOT already specified one. Prevents the dual-origin-label
	# bug (t2200 violation) where a caller's --label "origin:X" plus the
	# wrapper's --label "$session_origin_label" produces two distinct origin
	# labels on the resulting PR. Canonical failure: PR #21825.
	_gh_create_pr_prepare_origin_args "$@"
	local -a _origin_label_args=(${_GH_CREATE_PR_ORIGIN_ARGS[@]+"${_GH_CREATE_PR_ORIGIN_ARGS[@]}"})
	local origin_deferred="$_GH_CREATE_PR_ORIGIN_DEFERRED"
	local -a _draft_args=()
	if _gh_create_pr_should_default_draft "$@"; then
		_draft_args=(--draft)
	fi

	# t2115: auto-append signature footer when body lacks one
	_gh_wrapper_auto_sig "$@"
	set -- ${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]+"${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"}
	if ! _gh_guard_public_write_args "$@"; then
		return 1
	fi

	local -a pr_cmd=(gh pr create "$@")
	if [[ ${#_draft_args[@]} -gt 0 ]]; then
		pr_cmd+=("${_draft_args[@]}")
	fi
	if [[ ${#_origin_label_args[@]} -gt 0 ]]; then
		pr_cmd+=("${_origin_label_args[@]}")
	fi

	local pr_output rc create_error="" transient_failure=0 _GH_CREATE_PR_RECOVERY_FAILED=0
	local _GH_CREATE_PR_RECOVERY_HEAD=""
	if _gh_create_capture_native "${pr_cmd[@]}"; then
		rc=0
	else
		rc=$?
	fi
	pr_output="${_GH_CREATE_OUTPUT:-}"
	create_error="${_GH_CREATE_ERROR:-}"
	_rest_create_failure_is_transient "$create_error" && transient_failure=1
	if [[ $rc -ne 0 ]] && _gh_create_pr_resolve_durable_identity "$pr_output" "$@"; then
		# Native gh can create the PR and fail during a follow-up mutation. The URL
		# proves creation; never invoke another create transport for this result.
		rc="$_GH_PR_CREATE_PARTIAL_RC"
	elif [[ $rc -ne 0 ]] && ! _rest_create_failure_is_fatal "$create_error"; then
		if _gh_create_pr_recover_after_mutation_failure "$create_error" "$@"; then
			pr_output="$_GH_CREATE_PR_DURABLE_URL"
			printf '[aidevops][gh-wrapper][PARTIAL] recovered durable PR #%s after a create-time mutation failure; not retrying creation\n' \
				"$_GH_CREATE_PR_DURABLE_NUMBER" >&2
			if [[ ${#_draft_args[@]} -gt 0 ]]; then
				_gh_create_pr_ready_recovered_draft "$_GH_CREATE_PR_DURABLE_REPO" \
					"$_GH_CREATE_PR_DURABLE_NUMBER" || true
			fi
			rc="$_GH_PR_CREATE_PARTIAL_RC"
		fi
	fi
	if [[ $rc -ne 0 && "$rc" -ne "$_GH_PR_CREATE_PARTIAL_RC" && "$_GH_CREATE_PR_RECOVERY_FAILED" -eq 0 ]] &&
		! _rest_create_failure_is_fatal "$create_error" &&
		{ [[ "$transient_failure" -eq 1 ]] || _rest_should_fallback_write; }; then
		print_info "[INFO] gh-wrapper: GraphQL exhausted or transient failure, falling back to REST for pr create"
		# Keep the exact inferred push destination used by the negative lookup.
		[[ -z "$_GH_CREATE_PR_RECOVERY_HEAD" ]] || set -- "$@" --head "$_GH_CREATE_PR_RECOVERY_HEAD"
		pr_output=$(_rest_pr_create "$@" ${_draft_args[@]+"${_draft_args[@]}"} ${_origin_label_args[@]+"${_origin_label_args[@]}"})
		rc=$?
	fi
	if [[ "$is_help" -eq 0 && ( "$rc" -eq 0 || "$rc" -eq "$_GH_PR_CREATE_PARTIAL_RC" ) ]]; then
		local postcondition_rc=0 _GH_CREATE_PR_CREATE_RC="$rc"
		if [[ "$origin_deferred" -eq 1 ]]; then
			_gh_create_pr_require_durable_identity "$pr_output" "$@" || postcondition_rc=$?
		else
			_gh_create_pr_enforce_origin_postcondition "$pr_output" "$expected_origin_label" "$@" \
				|| postcondition_rc=$?
		fi
		if [[ "$postcondition_rc" -eq 0 ]]; then
			rc=0
		else
			rc="$postcondition_rc"
		fi
	fi
	printf '%s\n' "$pr_output"
	return "$rc"
}

# t2767: Partial-success recovery for gh pr create.
# When gh pr create returns non-zero, GitHub may have successfully created the
# PR but a follow-up update call (label application, body normalisation, etc.)
# failed with a transient GraphQL error. This helper checks whether a PR already
# exists for the given branch in the repo, returning its URL if found.
#
# Usage: recovered_url=$(_gh_recover_pr_if_exists "$branch" "$repo")
# Returns: PR URL (HTTPS) or empty string. Always exits 0 (fail-open).
#
# Callers must treat a non-empty return value as the PR URL to continue with
# and log a recovery warning so operators know a transient error occurred.
_gh_recover_pr_if_exists() {
	local branch="$1" repo="${2:-}"
	[[ -z "$branch" ]] && return 0
	local url_candidate=""
	url_candidate=$(gh_pr_list --head "$branch" ${repo:+--repo "$repo"} --state open \
		--json number,url --jq '.[0].url // empty' 2>/dev/null || true)
	printf '%s\n' "${url_candidate:-}"
	return 0
}

# t2393: auto-append signature footer on all `gh issue comment` posts.
# Thin wrapper mirroring gh_create_issue/gh_create_pr — invokes
# _gh_wrapper_auto_sig on --body/--body-file before delegating to the
# underlying gh command. No origin-label or assignee logic (creation-only
# concerns); comments just need the runtime/version/model/token sig so
# operators and pulse readers can diagnose which session posted them.
# Dedup: _gh_wrapper_auto_sig skips bodies already containing the
# <!-- aidevops:sig --> marker, so callers that build their own footer
# are not double-signed.
gh_issue_comment() {
	_gh_wrapper_enter_cleanup_scope
	# Before any transport, so the REST fallback cannot turn it into a new comment.
	if gh_comment_selector_refused issue "$@"; then
		return 1
	fi
	_gh_wrapper_prepare_write_args "gh issue comment" "$@" || return 1
	set -- ${_GH_WRAPPER_TARGET_ARGS[@]+"${_GH_WRAPPER_TARGET_ARGS[@]}"}
	local ephemeral_body_file="${AIDEVOPS_GH_EPHEMERAL_BODY_FILE:-}"
	local gh_command="gh"
	if [[ -n "$ephemeral_body_file" ]]; then
		# Ephemeral comments must already carry the canonical footer. Otherwise
		# _gh_wrapper_auto_sig would create another pathname-backed temp copy.
		if [[ "$ephemeral_body_file" != /* || ! -f "$ephemeral_body_file" || \
			-L "$ephemeral_body_file" ]] || \
			! _gh_wrapper_has_rendered_sig_footer "$ephemeral_body_file"; then
			printf '[aidevops][gh-wrapper][BLOCK] Invalid pre-signed ephemeral comment body.\n' >&2
			return 1
		fi
		local wrapper_script_dir=""
		wrapper_script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 1
		gh_command="${wrapper_script_dir}/gh"
		if [[ ! -x "$gh_command" ]]; then
			printf '[aidevops][gh-wrapper][BLOCK] Ephemeral comment transport requires the aidevops gh shim.\n' >&2
			return 1
		fi
	fi
	gh_record_call graphql gh_issue_comment 2>/dev/null || true
	_gh_wrapper_auto_sig "$@"
	set -- ${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]+"${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"}
	if ! _gh_guard_public_write_args "$@"; then
		return 1
	fi
	_gh_with_timeout write "$gh_command" issue comment "$@"
	local rc=$?
	if [[ $rc -ne 0 && -z "$ephemeral_body_file" && "${_GH_WRITE_PRIVACY_BLOCKED:-0}" -ne 1 ]] && _rest_should_fallback; then
		print_info "[INFO] gh-wrapper: GraphQL exhausted, falling back to REST for issue comment"
		_rest_issue_comment "$@"
		rc=$?
	fi
	return $rc
}

gh_pr_comment() {
	_gh_wrapper_enter_cleanup_scope
	if gh_comment_selector_refused pr "$@"; then
		return 1
	fi
	_gh_wrapper_prepare_write_args "gh pr comment" "$@" || return 1
	set -- ${_GH_WRAPPER_TARGET_ARGS[@]+"${_GH_WRAPPER_TARGET_ARGS[@]}"}
	gh_record_call graphql gh_pr_comment 2>/dev/null || true
	_gh_wrapper_auto_sig "$@"
	set -- ${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]+"${_GH_WRAPPER_SIG_MODIFIED_ARGS[@]}"}
	if ! _gh_guard_public_write_args "$@"; then
		return 1
	fi
	_gh_with_timeout write gh pr comment "$@"
	local rc=$?
	if [[ $rc -ne 0 && "${_GH_WRITE_PRIVACY_BLOCKED:-0}" -ne 1 ]] && _rest_should_fallback; then
		print_info "[INFO] gh-wrapper: GraphQL exhausted, falling back to REST for pr comment"
		_rest_pr_comment "$@"
		rc=$?
	fi
	return $rc
}

# Internal: extract --repo from args and ensure labels exist (cached per repo).
# GH#35954: repos where provisioning failed are recorded separately so issue
# creation can drop a wrapper-derived origin label that is confirmed absent.
_ORIGIN_LABELS_ENSURED=""
_ORIGIN_LABELS_FAILED=""
_ensure_origin_labels_for_args() {
	local repo=""
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--repo | -R)
			repo="${2:-}"
			break
			;;
		--repo=*)
			repo="${1#--repo=}"
			break
			;;
		*) shift ;;
		esac
	done
	[[ -z "$repo" ]] && return 0
	# Skip if already ensured for this repo in this process
	case ",$_ORIGIN_LABELS_ENSURED," in
	*",$repo,"*) return 0 ;;
	esac
	if ensure_origin_labels_exist "$repo"; then
		_ORIGIN_LABELS_ENSURED="${_ORIGIN_LABELS_ENSURED:+$_ORIGIN_LABELS_ENSURED,}$repo"
	else
		_ORIGIN_LABELS_FAILED="${_ORIGIN_LABELS_FAILED:+$_ORIGIN_LABELS_FAILED,}$repo"
	fi
	return 0
}

# Ensure origin labels exist on a repo (idempotent).
# Usage: ensure_origin_labels_exist "owner/repo"
ensure_origin_labels_exist() {
	local repo="$1"
	[[ -z "$repo" ]] && return 1
	managed_labels_ensure_origin_set "$repo" \
		_gh_managed_label_names_snapshot _gh_managed_label_create_runner
	return $?
}

# Ensure hold-for-review exists before opening or labelling a held PR (GH#43812).
# Caches only verified successes so transient inventory/create failures retry.
_HOLD_FOR_REVIEW_LABEL_ENSURED=""
ensure_hold_for_review_label_exists() {
	local repo="$1"
	[[ -n "$repo" ]] || return 1
	case ",${_HOLD_FOR_REVIEW_LABEL_ENSURED:-}," in
	*",$repo,"*) return 0 ;;
	esac
	managed_labels_ensure_hold_for_review "$repo" \
		_gh_managed_label_names_snapshot _gh_managed_label_create_runner || return 1
	_HOLD_FOR_REVIEW_LABEL_ENSURED="${_HOLD_FOR_REVIEW_LABEL_ENSURED:+$_HOLD_FOR_REVIEW_LABEL_ENSURED,}$repo"
	return 0
}

_gh_managed_label_create_runner() {
	local repo="$1"
	local label_name="$2"
	local label_description="$3"
	local label_color="$4"
	AIDEVOPS_GH_ROUTE_DECISION="$_GH_MANAGED_LABEL_CREATE_ROUTE" \
		_gh_with_timeout write gh label create "$label_name" --repo "$repo" \
		--description "$label_description" --color "$label_color" 2>/dev/null
	return $?
}
