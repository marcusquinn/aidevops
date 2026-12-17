#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-dispatch-large-file-gate.sh — Large-file simplification gate — blocks dispatch when issue targets files exceeding LARGE_FILE_LINE_THRESHOLD and creates file-size-debt issues.
#
# Extracted from pulse-dispatch-core.sh (GH#18832) to bring that file
# below the 2000-line simplification gate.
#
# This module is sourced by pulse-dispatch-core.sh. Depends on
# shared-constants.sh and worker-lifecycle-common.sh being sourced first.
#
# Functions in this module (in source order):
#   - _large_file_gate_precheck_labels
#   - _large_file_gate_extract_paths
#   - _large_file_gate_evaluate_target
#   - _large_file_gate_create_debt_issue
#   - _large_file_gate_apply
#   - _large_file_gate_clear_stale_label
#   - _large_file_gate_issue_labels
#   - _issue_targets_large_files

[[ -n "${_PULSE_DISPATCH_LARGE_FILE_GATE_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_LARGE_FILE_GATE_LOADED=1

# Directory of this module, for lazily sourcing sibling libraries.
_LFG_SCRIPT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_LFG_SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || _LFG_SCRIPT_DIR="."

# Module-level skip pattern used by the large-file gate — files that are
# large by nature and can't/shouldn't be "simplified" (lockfiles, generated
# data, JSON/YAML configs, binary-adjacent formats). GH#17897: also skips
# data files (.json/.yaml/.yml/.toml/.xml/.csv) which are config, not code.
_LFG_SKIP_PATTERN='(package-lock\.json|yarn\.lock|pnpm-lock\.yaml|composer\.lock|Cargo\.lock|Gemfile\.lock|poetry\.lock|simplification-state\.json|\.min\.(js|css)$|\.json$|\.yaml$|\.yml$|\.toml$|\.xml$|\.csv$)'

# t2713: Module-level return variable for _large_file_gate_check_surgical_brief.
# Holds a comma-separated list of exempted file basenames when the surgical-brief
# exemption fires; reset to "" at the start of each call.
_LFG_SURGICAL_EXEMPTED_FILES=""

# Module-level return variables for _large_file_gate_collect_large_files.
# These avoid fragile delimiter parsing for path lists while keeping
# _issue_targets_large_files() as a thin orchestrator.
_LFG_FOUND_LARGE=false
_LFG_LARGE_FILES=""
_LFG_LARGE_FILE_PATHS=""
# Pinned measurement source, populated only after all lagging-mirror targets
# have been verified. Reset per candidate so another repository cannot reuse it.
_LFG_REMOTE_MEASUREMENT_SHA=""
# GH#38785: Git directory holding the pinned commit objects: the canonical
# checkout, or the pulse-owned sidecar object cache. Reset with the SHA.
_LFG_REMOTE_OBJECT_SOURCE=""
# GH#38785: specific reason for the last freshness deferral, for diagnostics.
_LFG_FRESHNESS_DEFER_CAUSE=""

# t19177: split headroom target for file-size-debt briefs, as a percentage of
# LARGE_FILE_LINE_THRESHOLD (default in pulse-wrapper-defaults.sh). This is the
# brief's acceptance criterion only; the gate still closes and reopens debt
# issues against LARGE_FILE_LINE_THRESHOLD itself.
LARGE_FILE_SPLIT_TARGET_PERCENT="${LARGE_FILE_SPLIT_TARGET_PERCENT:-60}"

#######################################
# Label-based early-exit precheck for the large-file gate.
# Handles GH#18042 self-simplification auto-clear, force_recheck bypass,
# already-labeled short-circuit, already-dispatched skips, and origin:worker
# race-window guard.
#
# Arguments: issue_number, repo_slug, issue_labels (comma-joined), force_recheck
# Exit codes:
#   0 - continue to path extraction
#   1 - caller should `return 1` (no gate, don't re-check)
#   2 - caller should `return 0` (gate already applied, short-circuit)
#######################################
_large_file_gate_precheck_labels() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_labels="$3"
	local force_recheck="$4"
	local labels_tokenized=",${issue_labels},"
	local simplification_label_token=",needs-"
	simplification_label_token+="simplification,"

	# GH#18042: Never gate simplification tasks behind the large-file gate.
	# Issues tagged "simplification", "file-size-debt", or "function-complexity-debt"
	# exist to reduce the file — blocking them creates a deadlock where the file
	# can never be simplified because the simplification issue is held by the gate.
	# "simplification-debt" kept for backward compat during label migration.
	# If the label was already applied (e.g., before this fix), auto-clear it.
	if [[ "$labels_tokenized" == *",simplification,"* ]] ||
		[[ "$labels_tokenized" == *",file-size-debt,"* ]] ||
		[[ "$labels_tokenized" == *",function-complexity-debt,"* ]] ||
		[[ "$labels_tokenized" == *",simplification-debt,"* ]]; then
		if [[ "$labels_tokenized" == *"$simplification_label_token"* ]]; then
			if gh issue edit "$issue_number" --repo "$repo_slug" \
				--remove-label "needs-simplification" >/dev/null 2>&1; then
				echo "[pulse-wrapper] Simplification gate auto-cleared for #${issue_number} (${repo_slug}) — issue is itself a simplification task (GH#18042)" >>"$LOGFILE"
			else
				echo "[pulse-wrapper] WARN: failed to remove needs-simplification label from #${issue_number} (${repo_slug}); will retry next cycle (GH#18042)" >>"$LOGFILE"
			fi
		fi
		# Always return 1 (don't gate) — the issue IS simplification work
		# regardless of whether the label removal succeeded.
		return 1
	fi

	# t2088: Parent-task/meta issues are blocked independently of file size by
	# _is_assigned_check_parent_task() in dispatch-dedup-helper.sh (t1986).
	# Gating them only creates misleading needs-simplification label churn.
	# GH#35623: Consolidation tasks only rewrite the parent issue body, not
	# its referenced source files. Gating them can deadlock file-size-debt
	# parents waiting for consolidation before simplification can dispatch.
	# If the label was already applied (e.g., before this fix), auto-clear it.
	if [[ "$labels_tokenized" == *",parent-task,"* ]] ||
		[[ "$labels_tokenized" == *",meta,"* ]] ||
		[[ "$labels_tokenized" == *",consolidation-task,"* ]]; then
		if [[ "$labels_tokenized" == *"$simplification_label_token"* ]]; then
			if gh issue edit "$issue_number" --repo "$repo_slug" \
				--remove-label "needs-simplification" >/dev/null 2>&1; then
				echo "[pulse-wrapper] Simplification gate auto-cleared for #${issue_number} (${repo_slug}) — issue is a parent-task/meta or issue-body-only consolidation-task (t2088/GH#35623)" >>"$LOGFILE"
			else
				echo "[pulse-wrapper] WARN: failed to remove needs-simplification label from #${issue_number} (${repo_slug}); will retry next cycle (t2088)" >>"$LOGFILE"
			fi
		fi
		# Always return 1 (don't gate) — these issues don't edit source files,
		# regardless of whether the label removal succeeded.
		return 1
	fi

	# Skip if already labeled (avoid re-checking every cycle).
	# EXCEPTION (t1998): when called from _reevaluate_simplification_labels,
	# force_recheck is "true" and we bypass this short-circuit. Without the
	# bypass, the re-eval path can never clear a stale label because it
	# always sees an immediate return 0 on labeled issues. This made
	# #18346 and any similar stale issue impossible to unstick even after
	# the target file had been simplified below threshold.
	if [[ "$force_recheck" != "true" ]] &&
		[[ "$labels_tokenized" == *"$simplification_label_token"* ]]; then
		return 2
	fi
	# Skip if simplification was already done
	if [[ "$labels_tokenized" == *",simplified,"* ]]; then
		return 1
	fi

	# GH#17958/GH#31678: Skip if issue is already dispatched (worker actively
	# running). During forced re-evaluation, an existing simplification label
	# must remain a gate result rather than a generic "no gate" result. The
	# triage caller interprets return 1 as proof that the label was cleared; using
	# that result while a claim is in flight posts a false CLEARED comment and
	# leaves the still-present label orphaning later dispatch cycles.
	if [[ "$labels_tokenized" == *",status:queued,"* ]] ||
		[[ "$labels_tokenized" == *",status:in-progress,"* ]]; then
		if [[ "$force_recheck" == "true" ]] &&
			[[ "$labels_tokenized" == *"$simplification_label_token"* ]]; then
			return 2
		fi
		return 1
	fi
	# Also skip if assigned with origin:worker — worker was dispatched even if
	# status label hasn't been applied yet (race window between assign and label).
	if [[ "$labels_tokenized" == *",origin:worker,"* ]]; then
		local assignee_count
		assignee_count=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
			--json assignees --jq '.assignees | length' 2>/dev/null) || assignee_count="0"
		if [[ "$assignee_count" -gt 0 ]]; then
			# GH#33883: preserve the GH#31678 gate contract before status labeling.
			[[ "$force_recheck" == "true" && "$labels_tokenized" == *"$simplification_label_token"* ]] && return 2
			return 1
		fi
	fi

	return 0
}

#######################################
# Extract candidate file paths from an issue body, preserving any trailing
# ":NNN" or ":START-END" line qualifiers (t2024). Combines two extractors:
#   1. "EDIT:" / "NEW:" / "File:" markers referencing agents/scripts paths.
#   2. Backtick-quoted script paths on lines that ALSO carry an
#      "EDIT:" / "NEW:" / "File:" intent prefix (t2164 — list-item
#      backtick paths without an intent prefix are context references,
#      not edit targets, and must not trigger the gate).
# Prints deduplicated, non-empty paths to stdout (one per line).
#######################################
_large_file_gate_extract_paths() {
	local issue_body="$1"

	# t2024: Preserve any trailing ":NNN" or ":START-END" line qualifier so
	# the gate loop below can distinguish scoped ranges from whole-file targets.
	# Previously this extractor stripped the qualifier via `sed 's/:.*//'`,
	# which threw away the one piece of information needed to tell "targeted
	# edit in a 30-line range" from "rewrite the whole 3000-line file".
	local file_paths
	# Explicit agents/scripts targets intentionally accept any extension.
	# shellcheck disable=SC2016  # `\s` is grep-regex escape, not shell expansion.
	file_paths=$(printf '%s' "$issue_body" | grep -oE '(EDIT|NEW|File):?\s+[`"]?\.?agents/scripts/[^`"[:space:],]+' 2>/dev/null |
		sed 's/^[A-Z]*:*[[:space:]]*//' | sed 's/^[`"]//' | sed 's/[`"]*$//' | sort -u) || file_paths=""

	# t2164: Match backtick paths only when the line carries an explicit
	# edit-intent prefix (`EDIT:` / `NEW:` / `File:`). The previous regex
	# (`^\s*[-*]\s|^(EDIT|NEW|File):`) matched ANY backtick path on a
	# `-`-list item, which conflated edit targets with context references.
	# Brief authors routinely cite related files for investigation context
	# (e.g. as `grep -rn` search targets), and those citations were tripping
	# the gate. The `EDIT:`/`NEW:`/`File:` markers are the documented
	# convention for declaring edit intent (see templates/brief-template.md);
	# the gate now trusts them rather than guessing from list-item structure.
	#
	# Forms still matched after t2164:
	#   EDIT: `pulse-triage.sh`
	#   - EDIT: `pulse-triage.sh:255-330`
	#   NEW: `tests/test-foo.sh`
	#   File: `pulse-wrapper.sh`
	#
	# Forms NO LONGER matched (correctly, these are context refs):
	#   - `pulse-triage.sh` — search target for grep
	#   * `path/to/file.sh` (mentioned in passing)
	#
	# t2024: Also preserve line qualifiers here. A list-item reference like
	#   - EDIT: `pulse-ancillary-dispatch.sh:221-253`
	# should be parsed as "file + range", not stripped to bare "file".
	# GH#33343: End the code extension at the closing backtick or numeric
	# line qualifier; otherwise .json/.jsonl match through the .js prefix.
	local backtick_paths
	# shellcheck disable=SC2016  # Backtick chars in regex are literals, not command subst.
	backtick_paths=$(printf '%s' "$issue_body" | grep -E '^\s*[-*]\s+(EDIT|NEW|File):|^(EDIT|NEW|File):' 2>/dev/null |
		grep -oE '`[^`]*\.(sh|py|js|jsx|mjs|cjs|ts|tsx)(:[0-9]+(-[0-9]+)?)?`' 2>/dev/null |
		tr -d '`' | grep -v '^#' | sort -u) || backtick_paths=""

	printf '%s\n%s' "$file_paths" "$backtick_paths" | sort -u | grep -v '^$' || true
	return 0
}

#######################################
# Evaluate one candidate target against the large-file threshold.
# Parses an optional "file:NNN" or "file:START-END" qualifier (t2024),
# applies the skip-pattern filter, resolves the path relative to the repo
# (checking bare, .agents/, and .-prefixed variants), handles single-line
# and scoped-range citations, then compares `wc -l` to LARGE_FILE_LINE_THRESHOLD.
#
# Arguments: raw_target, repo_path, issue_number, optional pinned remote commit
# Stdout: "fpath|line_count" when the file exceeds threshold (exit 0)
# Exit codes:
#   0 - file is large, output emitted on stdout
#   1 - file is under threshold
#   2 - target was skipped (invalid, missing, skip-pattern, single-line, scoped-range)
#   3 - pinned remote measurement unavailable (defer the candidate)
#######################################
_large_file_gate_evaluate_target() {
	local raw_target="$1"
	local repo_path="$2"
	local issue_number="$3"
	local remote_sha="${4:-}"
	[[ -n "$raw_target" ]] || return 2

	# t2024: Parse optional line qualifier off the end of the target.
	#   "file.sh"            → fpath="file.sh", line_spec=""
	#   "file.sh:1477"       → fpath="file.sh", line_spec="1477"
	#   "file.sh:221-253"    → fpath="file.sh", line_spec="221-253"
	# Only accept a line qualifier when it's numeric (optionally ranged).
	# Anything else (colons inside shell-safe paths, rare but possible)
	# is preserved as part of the path.
	local fpath="$raw_target"
	local line_spec=""
	if [[ "$raw_target" =~ ^(.+):([0-9]+(-[0-9]+)?)$ ]]; then
		fpath="${BASH_REMATCH[1]}"
		line_spec="${BASH_REMATCH[2]}"
	fi

	# Skip non-simplifiable files (lockfiles, generated data, configs)
	local basename_fpath
	basename_fpath=$(basename "$fpath")
	if printf '%s' "$basename_fpath" | grep -E "$_LFG_SKIP_PATTERN" >/dev/null 2>&1; then
		return 2
	fi

	# Resolve path relative to repo
	local full_path=""
	if [[ -f "${repo_path}/${fpath}" ]]; then
		full_path="${repo_path}/${fpath}"
	elif [[ -f "${repo_path}/.agents/${fpath}" ]]; then
		full_path="${repo_path}/.agents/${fpath}"
	elif [[ -f "${repo_path}/.${fpath}" ]]; then
		full_path="${repo_path}/.${fpath}"
	elif [[ -n "$remote_sha" ]]; then
		# GH#38785: a target added upstream is measured from the pinned tree.
		local remote_variant="" variant_rc=0
		remote_variant=$(_large_file_gate_remote_variant_path "${_LFG_REMOTE_OBJECT_SOURCE:-$repo_path}" "$remote_sha" "$fpath") || variant_rc=$?
		[[ "$variant_rc" -ne 2 ]] || return 2
		[[ "$variant_rc" -eq 0 && -n "$remote_variant" ]] || return 3
		full_path="${repo_path}/${remote_variant}"
	else
		return 2
	fi

	# t2024: scoped-range and single-line qualifier handling.
	#
	# 1. Single-line references (no range) are context for the human
	#    reader — they help locate the bug but do not describe an edit
	#    target. Skip them for gate evaluation entirely.
	# 2. Ranged references that fit inside SCOPED_RANGE_THRESHOLD bypass
	#    the file-size check — the worker only navigates the cited range.
	# 3. Anything else (no qualifier, or range too large) falls through
	#    to the file-size check as before.
	if [[ "$line_spec" =~ ^[0-9]+$ ]]; then
		echo "[pulse-wrapper] Large-file gate: #${issue_number} skipping ${fpath}:${line_spec} (single-line citation — context reference, not edit target)" >>"$LOGFILE"
		return 2
	fi
	if [[ "$line_spec" =~ ^([0-9]+)-([0-9]+)$ ]]; then
		local _range_start="${BASH_REMATCH[1]}"
		local _range_end="${BASH_REMATCH[2]}"
		local _range_size=$((_range_end - _range_start + 1))
		if [[ "$_range_size" -gt 0 && "$_range_size" -le "$SCOPED_RANGE_THRESHOLD" ]]; then
			echo "[pulse-wrapper] Large-file gate: #${issue_number} scoped-range pass for ${fpath}:${line_spec} (${_range_size} lines, threshold ${SCOPED_RANGE_THRESHOLD})" >>"$LOGFILE"
			return 2
		fi
	fi

	local line_count=0
	if [[ -n "$remote_sha" ]]; then
		local object_sha="" object_dir="${_LFG_REMOTE_OBJECT_SOURCE:-$repo_path}"
		object_sha=$(_large_file_gate_pinned_blob_sha "$object_dir" "$remote_sha" "${full_path#"${repo_path}/"}") || return 3
		line_count=$(set -o pipefail; git -C "$object_dir" cat-file blob "$object_sha" 2>/dev/null | wc -l | tr -d ' ') || return 3
		[[ "$line_count" =~ ^[0-9]+$ ]] || return 3
	else
		line_count=$(wc -l <"$full_path" 2>/dev/null | tr -d ' ') || line_count=0
	fi
	if [[ "$line_count" -ge "$LARGE_FILE_LINE_THRESHOLD" ]]; then
		printf '%s|%s\n' "$fpath" "$line_count"
		return 0
	fi
	return 1
}

#######################################
# t2164 helper — resolve a large-file path against the repo_path, checking
# bare, .agents/-prefixed, and .-prefixed variants (mirrors
# _large_file_gate_evaluate_target). Prints the resolved full path on stdout
# and returns 0 when found; returns 1 and prints nothing otherwise.
#######################################
_large_file_gate_resolve_full_path() {
	local lf_path="$1"
	local repo_path="$2"
	if [[ -z "$repo_path" || ! -d "$repo_path" ]]; then
		return 1
	fi
	if [[ -f "${repo_path}/${lf_path}" ]]; then
		printf '%s' "${repo_path}/${lf_path}"
		return 0
	fi
	if [[ -f "${repo_path}/.agents/${lf_path}" ]]; then
		printf '%s' "${repo_path}/.agents/${lf_path}"
		return 0
	fi
	if [[ -f "${repo_path}/.${lf_path}" ]]; then
		printf '%s' "${repo_path}/.${lf_path}"
		return 0
	fi
	return 1
}

#######################################
# Read the cited file's line count from the repository's current default
# branch. This is the authoritative fallback when a runner's local checkout
# may still predate a merged simplification PR.
# Arguments: repo_slug, lf_path
# Stdout: non-negative line count
# Returns: 0 when verified, 1 when remote content is unavailable
#######################################
_large_file_gate_remote_default_line_count() {
	local repo_slug="$1"
	local lf_path="$2"
	local default_branch="${3:-}"
	local content_json=""
	local line_count=""

	[[ "$repo_slug" == */* && -n "$lf_path" ]] || return 1
	if [[ -z "$default_branch" ]]; then
		default_branch=$(gh api "repos/${repo_slug}" --jq '.default_branch // empty' 2>/dev/null) || return 1
	fi
	[[ -n "$default_branch" ]] || return 1
	content_json=$(gh api --method GET "repos/${repo_slug}/contents/${lf_path}" \
		-f "ref=${default_branch}" 2>/dev/null) || return 1
	line_count=$(printf '%s' "$content_json" | jq -er '
		select(.type == "file" and .encoding == "base64" and (.content | type) == "string")
		| (.content | gsub("\\s"; "") | @base64d) as $text
		| if ($text | length) == 0 then 0
		  else (($text | split("\n") | length) - (if ($text | endswith("\n")) then 1 else 0 end))
		  end
	' 2>/dev/null) || return 1
	[[ "$line_count" =~ ^[0-9]+$ ]] || return 1
	printf '%s' "$line_count"
	return 0
}

#######################################
# Read one exact repo-relative path from the pinned remote tree.
# Arguments: object Git directory (checkout or sidecar cache), remote_sha,
#   relative_path
# Stdout: blob SHA (exit 0)
# Returns: 0 regular blob present locally; 2 absent at the pinned commit;
#   1 non-blob, ambiguous, missing object, or unreadable tree
#######################################
_large_file_gate_pinned_blob_sha() {
	local repo_path="$1"
	local remote_sha="$2"
	local relative_path="$3"
	local entry="" mode="" object_type="" object_sha="" entry_path=""

	entry=$(git -C "$repo_path" --literal-pathspecs ls-tree "$remote_sha" -- "$relative_path" 2>/dev/null) || return 1
	[[ -n "$entry" ]] || return 2
	[[ "$entry" != *$'\n'* ]] || return 1
	read -r mode object_type object_sha entry_path <<<"$entry"
	[[ "$mode" == "100644" || "$mode" == "100755" ]] || return 1
	[[ "$object_type" == "blob" && -n "$object_sha" && -n "$entry_path" ]] || return 1
	git -C "$repo_path" cat-file -e "${object_sha}^{blob}" 2>/dev/null || return 1
	printf '%s' "$object_sha"
	return 0
}

#######################################
# GH#38785: Resolve a locally missing target against the pinned remote tree,
# using the same bare, .agents/- and .-prefixed variants as the local resolver.
# Arguments: object Git directory, remote_sha, target (no line qualifier)
# Stdout: the single matching repo-relative path (exit 0)
# Returns: 0 exactly one variant is a present regular blob; 2 no variant
#   exists at the pinned commit; 1 ambiguous, non-blob, or unreadable
#######################################
_large_file_gate_remote_variant_path() {
	local repo_path="$1"
	local remote_sha="$2"
	local target="$3"
	local candidate="" match="" match_count=0 blob_rc=0

	[[ -n "$repo_path" && -n "$remote_sha" && -n "$target" ]] || return 1
	for candidate in "$target" ".agents/$target" ".$target"; do
		blob_rc=0
		_large_file_gate_pinned_blob_sha "$repo_path" "$remote_sha" "$candidate" >/dev/null || blob_rc=$?
		[[ "$blob_rc" -ne 2 ]] || continue
		[[ "$blob_rc" -eq 0 ]] || return 1
		match="$candidate"
		match_count=$((match_count + 1))
	done
	[[ "$match_count" -gt 0 ]] || return 2
	[[ "$match_count" -eq 1 ]] || return 1
	printf '%s' "$match"
	return 0
}

#######################################
# GH#38785: Locate a Git directory holding the pinned commit: the canonical
# checkout itself, else the pulse-owned sidecar object cache that
# _pulse_refresh_repo populates (canonical objects stay read-only).
# Arguments: repo_path, remote_sha
# Stdout: Git directory to read pinned objects from (exit 0)
# Returns: 0 found; 1 the pinned commit is not available locally
#######################################
_large_file_gate_pinned_object_source() {
	local repo_path="$1"
	local remote_sha="$2"
	local cache_dir=""

	if git -C "$repo_path" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
		printf '%s' "$repo_path"
		return 0
	fi
	declare -F _pulse_tip_object_cache_dir >/dev/null 2>&1 || return 1
	cache_dir=$(_pulse_tip_object_cache_dir "$repo_path") || return 1
	[[ -d "$cache_dir" ]] || return 1
	git -C "$cache_dir" cat-file -e "${remote_sha}^{commit}" 2>/dev/null || return 1
	printf '%s' "$cache_dir"
	return 0
}

#######################################
# Verify that measurements from a lagging mirror can use target blobs
# from the pinned remote commit. This reads existing objects only: it neither
# fetches per candidate nor modifies a checkout to recover dispatch capacity.
# _pulse_refresh_repo fetches the tip objects once per repo beforehand into a
# sidecar cache (GH#38785); on success _LFG_REMOTE_OBJECT_SOURCE names the
# object source, on failure _LFG_FRESHNESS_DEFER_CAUSE records the reason.
#######################################
_large_file_gate_targets_match_remote_default() {
	local repo_path="$1"
	local remote_sha="$2"
	local targets="$3"
	local target="" full_path="" relative_path="" variant_rc=0 object_dir=""
	_LFG_REMOTE_OBJECT_SOURCE=""
	[[ -n "$targets" ]] || return 1
	if ! object_dir=$(_large_file_gate_pinned_object_source "$repo_path" "$remote_sha"); then
		_LFG_FRESHNESS_DEFER_CAUSE="remote tip objects ${remote_sha} are not in the local or pulse object cache"
		return 1
	fi
	_LFG_FRESHNESS_DEFER_CAUSE="a target is not verifiable at pinned remote commit ${remote_sha}"
	while IFS= read -r target; do
		[[ -n "$target" ]] || continue
		if [[ "$target" =~ ^(.+):([0-9]+(-[0-9]+)?)$ ]]; then
			target="${BASH_REMATCH[1]}"
		fi
		if ! full_path=$(_large_file_gate_resolve_full_path "$target" "$repo_path"); then
			# GH#38785: missing locally is measurable when every resolver variant
			# is absent at the pinned commit, or exactly one is a regular blob
			# there (an upstream addition). Ambiguous or non-blob entries defer.
			variant_rc=0
			_large_file_gate_remote_variant_path "$object_dir" "$remote_sha" "$target" >/dev/null || variant_rc=$?
			[[ "$variant_rc" -eq 0 || "$variant_rc" -eq 2 ]] || return 1
			continue
		fi
		relative_path="${full_path#"${repo_path}/"}"
		_large_file_gate_pinned_blob_sha "$object_dir" "$remote_sha" "$relative_path" >/dev/null || return 1
	done <<<"$targets"
	_LFG_FRESHNESS_DEFER_CAUSE=""
	_LFG_REMOTE_OBJECT_SOURCE="$object_dir"
	return 0
}

#######################################
# Verify the remote default commit or, for a lagging mirror, every target's
# pinned blob. Record the commit for measurement without changing mirror state.
# Arguments: repo_path, optional newline-separated targets
# Returns: 0 when measurements are current, 1 when stale or unverifiable
#######################################
_large_file_gate_repo_matches_remote_default() {
	local repo_path="$1"
	local targets="${2:-}"
	local default_branch=""
	local current_branch=""
	local local_sha=""
	local remote_line=""
	local remote_sha=""
	_LFG_REMOTE_MEASUREMENT_SHA=""
	_LFG_REMOTE_OBJECT_SOURCE=""
	_LFG_FRESHNESS_DEFER_CAUSE="canonical branch or remote default commit is unverifiable"

	[[ -n "$repo_path" ]] || return 1
	# GH#41243: read the full refname. `--short` prints `remotes/origin/<b>` when a
	# stray local `refs/heads/origin/<b>` makes the short name ambiguous.
	default_branch=$(git -C "$repo_path" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || return 1
	[[ "$default_branch" == refs/remotes/origin/* ]] || return 1
	default_branch="${default_branch#refs/remotes/origin/}"
	[[ -n "$default_branch" ]] || return 1
	current_branch=$(git -C "$repo_path" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
	[[ "$current_branch" == "$default_branch" ]] || return 1
	local_sha=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null) || return 1
	remote_line=$(git -C "$repo_path" ls-remote --heads origin "refs/heads/${default_branch}" 2>/dev/null) || return 1
	[[ -n "$remote_line" && "$remote_line" != *$'\n'* ]] || return 1
	remote_sha="${remote_line%%[[:space:]]*}"
	[[ "$remote_sha" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
	if [[ "$local_sha" == "$remote_sha" ]]; then
		_LFG_FRESHNESS_DEFER_CAUSE=""
		return 0
	fi
	_large_file_gate_targets_match_remote_default "$repo_path" "$remote_sha" "$targets" || return 1
	_LFG_REMOTE_MEASUREMENT_SHA="$remote_sha"
	return 0
}

#######################################
# t2164 — verify whether a closed file-size-debt issue's PR actually
# reduced the file below threshold. Returns:
#   0 — "continuation is valid" (current default branch is under threshold OR
#       authoritative measurement is unavailable; caller should not reopen)
#   1 — current default branch is still over threshold; caller should reopen
#       the canonical debt issue, and this helper logged the decision
#
# t2169: When the issue carries the `simplification-incomplete` label
# (applied by the Simplification Outcome Check workflow when a merged PR
# left the file over threshold), short-circuit immediately with return 1
# without running wc -l. The label is definitive evidence of an incomplete
# simplification — the wc -l would reach the same conclusion but this
# path is faster and avoids a disk read on every gate evaluation.
#
# Arguments: existing_issue_num, lf_path, repo_path, repo_slug (optional)
#######################################
_large_file_gate_verify_prior_reduced_size() {
	local existing_issue="$1"
	local lf_path="$2"
	local repo_path="$3"
	local repo_slug="${4:-}"

	# t2169: short-circuit on simplification-incomplete label — definitive
	# evidence that the prior merged PR did not reduce the file below threshold.
	# Skip wc -l entirely when the label is present.
	if [[ -n "$repo_slug" && -n "$existing_issue" ]]; then
		local _sc_labels=""
		_sc_labels=$(gh_issue_view "$existing_issue" --repo "$repo_slug" \
			--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || _sc_labels=""
		if [[ ",$_sc_labels," == *",simplification-incomplete,"* ]]; then
			echo "[pulse-wrapper] Large-file gate: prior issue #${existing_issue} has simplification-incomplete label; reopening canonical debt issue (outcome-check short-circuit)" >>"$LOGFILE"
			return 1
		fi
	fi

	local _verify_full_path
	_verify_full_path=$(_large_file_gate_resolve_full_path "$lf_path" "$repo_path") || _verify_full_path=""

	if [[ -z "$_verify_full_path" ]]; then
		# Couldn't resolve path — preserve pre-t2164 behaviour: trust the
		# closed-issue signal (safer than creating noisy duplicates when
		# measurement is unavailable, e.g. running outside a checkout).
		return 0
	fi

	local _verify_lines=0
	_verify_lines=$(wc -l <"$_verify_full_path" 2>/dev/null | tr -d ' ') || _verify_lines=0

	if [[ "$_verify_lines" -gt 0 && "$_verify_lines" -lt "$LARGE_FILE_LINE_THRESHOLD" ]]; then
		# Prior PR genuinely reduced the file below threshold.
		return 0
	fi
	if [[ "$_verify_lines" -ge "$LARGE_FILE_LINE_THRESHOLD" ]]; then
		# A local checkout can lag a just-merged simplification PR even after the
		# best-effort canonical refresh. Never reopen a solved debt issue from
		# stale disk state: verify the current remote default-branch blob first.
		local _remote_lines=""
		_remote_lines=$(_large_file_gate_remote_default_line_count "$repo_slug" "$lf_path") || _remote_lines=""
		if [[ -z "$_remote_lines" ]]; then
			echo "[pulse-wrapper] Large-file gate: local ${lf_path} is ${_verify_lines} lines but current remote content could not be verified; deferring canonical debt reopen for #${existing_issue}" >>"$LOGFILE"
			return 0
		fi
		if [[ "$_remote_lines" -lt "$LARGE_FILE_LINE_THRESHOLD" ]]; then
			echo "[pulse-wrapper] Large-file gate: stale local checkout reports ${lf_path} at ${_verify_lines} lines; remote default branch is ${_remote_lines} lines, so solved debt #${existing_issue} stays closed" >>"$LOGFILE"
			return 0
		fi
		# Current remote content is still over threshold — preserve one durable
		# issue per path and reopen only from this authoritative evidence.
		echo "[pulse-wrapper] Large-file gate: prior file-size-debt #${existing_issue} closed but remote ${lf_path} still ${_remote_lines} lines (threshold ${LARGE_FILE_LINE_THRESHOLD}); reopening canonical debt issue" >>"$LOGFILE"
		return 1
	fi
	# wc -l returned 0 (empty file / read error) — treat same as unavailable.
	return 0
}

#######################################
# t2164 / t2995 helper — find an open or recently-closed file-size-debt
# issue carrying the exact generated `cited_file` marker. Prints
# "<state>:<number>" on stdout
# when found (state is "open" or "closed"); prints nothing otherwise.
#
# State is emitted as a stdout prefix instead of via `printf -v` because the
# caller invokes this helper in a command substitution `$(…)`, which runs in
# a subshell — `printf -v` in the subshell cannot reach the caller's scope.
# Encoding both values in stdout sidesteps the subshell boundary entirely.
#
# t2995: distinguish three outcomes via exit code so the caller can defer
# instead of duplicating on a transient lookup failure (the historical bug
# where a 15s gh wall-clock timeout was swallowed by `|| _open=""` and
# treated as "no match", causing the gate to file a duplicate on every
# scanner cycle that timed out — observed 7 duplicates for worktree-helper.sh
# alone over 30 days).
#
# Arguments: repo_slug, lf_path
# Stdout: "open:12345", "closed:18706", or empty
# Exit codes:
#   0 — match found (stdout populated)
#   1 — no match (stdout empty, lookup succeeded)
#   2 — lookup failed (timeout, network error, gh non-zero) — caller should
#       defer. The next pulse cycle will retry.
#######################################
_large_file_gate_find_existing_debt_issue() {
	local repo_slug="$1"
	local lf_path="$2"
	local _marker="generator=large-file-simplification-gate cited_file=${lf_path} "
	local _server_query="\"${lf_path}\" large-file-simplification-gate in:body sort:created-asc"

	# Query both states together so the oldest issue remains canonical even
	# when it is closed and a newer duplicate is open. One retry with 2s
	# backoff covers GitHub search
	# index lag (typically 1-3s after issue creation) — t2995 investigation
	# step 4. We only retry when the call SUCCEEDED but returned empty;
	# retrying a real failure would just hit the same timeout twice.
	local _match _match_json _match_rc=0
	_match_json=$(gh_issue_list --repo "$repo_slug" --state all \
		--label "file-size-debt" --search "$_server_query" \
		--json number,body,state --limit 100) || _match_rc=$?
	if [[ $_match_rc -eq 0 ]]; then
		_match=$(printf '%s' "$_match_json" | jq -r --arg marker "$_marker" \
			'[.[] | select((.body // "") | contains($marker))] | sort_by(.number) | .[0] | if . then "\(.state | ascii_downcase):\(.number)" else empty end') || _match_rc=$?
	fi
	if [[ $_match_rc -eq 0 && -z "$_match" ]]; then
		sleep 2
		_match_json=$(gh_issue_list --repo "$repo_slug" --state all \
			--label "file-size-debt" --search "$_server_query" \
			--json number,body,state --limit 100) || _match_rc=$?
		if [[ $_match_rc -eq 0 ]]; then
			_match=$(printf '%s' "$_match_json" | jq -r --arg marker "$_marker" \
				'[.[] | select((.body // "") | contains($marker))] | sort_by(.number) | .[0] | if . then "\(.state | ascii_downcase):\(.number)" else empty end') || _match_rc=$?
		fi
	fi
	if [[ $_match_rc -ne 0 ]]; then
		echo "[pulse-wrapper] WARN: file-size-debt dedup all-state search failed for ${lf_path} (rc=${_match_rc}); deferring (t2995)" >>"$LOGFILE"
		return 2
	fi
	if [[ -n "$_match" ]]; then
		printf '%s' "$_match"
		return 0
	fi
	return 1
}

#######################################
# Return 0 when an already-open debt issue carries an active lifecycle status or
# explicit hold (or live labels cannot be verified — fail closed) so the gate
# never clobbers in-progress/in-review work or lifts a hold back to available.
# Arguments: issue_number, repo_slug
#######################################
_large_file_gate_open_debt_preserves_state() {
	local issue_number="$1"
	local repo_slug="$2"
	local labels_json="" held_label=""

	labels_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" --json labels 2>/dev/null) || {
		echo "[pulse-wrapper] large-file-gate: live labels unreadable for open debt #${issue_number} in ${repo_slug}; preserving current state" >>"${LOGFILE:-/dev/null}"
		return 0
	}
	if ! printf '%s' "$labels_json" | jq -e 'type == "object" and (.labels | type == "array")' >/dev/null 2>&1; then
		echo "[pulse-wrapper] large-file-gate: invalid label payload for open debt #${issue_number} in ${repo_slug}; preserving current state" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	held_label=$(printf '%s' "$labels_json" | jq -r '
		[.labels[]? | (.name? // .) | select(
			. == "status:queued"
			or . == "status:in-progress"
			or . == "status:in-review"
			or . == "status:claimed"
			or . == "hold-for-review"
			or . == "needs-maintainer-review"
			or . == "no-auto-dispatch"
			or test("^review:[0-9]{4}-[0-9]{2}-[0-9]{2}$")
		)] | first // ""
	' 2>/dev/null) || {
		echo "[pulse-wrapper] large-file-gate: label inspection failed for open debt #${issue_number} in ${repo_slug}; preserving current state" >>"${LOGFILE:-/dev/null}"
		return 0
	}
	if [[ -n "$held_label" ]]; then
		echo "[pulse-wrapper] large-file-gate: preserving ${held_label} on open debt #${issue_number} in ${repo_slug}" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	return 1
}

#######################################
# Restore the labels required for an active canonical debt issue.
# Arguments: issue_number, repo_slug, [issue_state: reopen|open]
#######################################
_large_file_gate_normalize_debt_issue() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_state="${3:-reopen}"

	# Already-open canonical debt issues may be queued, in-progress, in-review
	# (with an open PR), claimed, or held. Never reset them to available +
	# auto-dispatch on subsequent pulse cycles (GH#42606).
	if [[ "$issue_state" == open ]] &&
		_large_file_gate_open_debt_preserves_state "$issue_number" "$repo_slug"; then
		return 0
	fi

	# The simplification gate runs independently of dispatch and must not
	# undo a brief-owner hold for the same body on each pulse cycle.
	if declare -F issue_brief_hold_blocks_auto_release >/dev/null 2>&1 &&
		issue_brief_hold_blocks_auto_release "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] large-file-gate: preserving brief hold for #${issue_number} in ${repo_slug}" >>"${LOGFILE:-/dev/null}"
		return 0
	fi
	# Route the complete transition through the canonical lifecycle helper so
	# sibling status labels converge atomically and repeated calls are no-ops.
	# The canonical debt issue is the active record for the next split, not an
	# archival consolidation source: strip consolidation lifecycle labels so the
	# consolidated management-label dispatch gate cannot skip it forever (GH#39315).
	# Exception: never release a consolidation lock another runner still holds.
	# A live `consolidation-lock:runner=` marker keeps `consolidation-in-progress`
	# in place; it is stripped on a later pass once the lock marker is gone.
	# Fail closed: an API error also preserves the label.
	local lock_count="" keep_in_progress=0
	lock_count=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments" --paginate \
		--jq '[.[] | select(.body | test("^<!-- consolidation-lock:runner=[A-Za-z0-9_-]+ ts="))] | length' 2>/dev/null | paste -sd+ - | bc 2>/dev/null) || lock_count=""
	if [[ -z "$lock_count" || "$lock_count" != "0" ]]; then
		keep_in_progress=1
	fi
	local -a in_progress_args=()
	if [[ "$keep_in_progress" -eq 0 ]]; then
		in_progress_args=(--remove-label "consolidation-in-progress")
	fi
	set_issue_status "$issue_number" "$repo_slug" "available" \
		--add-label "file-size-debt" \
		--add-label "auto-dispatch" \
		--remove-label "not-planned" \
		--remove-label "simplification-incomplete" \
		--remove-label "duplicate" \
		--remove-label "already-fixed" \
		--remove-label "wontfix" \
		--remove-label "solved:worker" \
		--remove-label "solved:interactive" \
		--remove-label "consolidated" \
		--remove-label "needs-consolidation" \
		${in_progress_args[@]+"${in_progress_args[@]}"} >/dev/null 2>&1
	return $?
}

#######################################
# Close all open exact-marker matches except the canonical oldest issue.
# This is retried whenever the canonical issue is encountered, so a transient
# close failure cannot leave a duplicate permanently active.
# Arguments: repo_slug, lf_path, canonical_issue
#######################################
_large_file_gate_close_duplicate_debt_issues() {
	local repo_slug="$1"
	local lf_path="$2"
	local canonical_issue="$3"
	local _marker="generator=large-file-simplification-gate cited_file=${lf_path} "
	local _json="" _duplicate="" _failed=0

	_json=$(gh_issue_list --repo "$repo_slug" --state open --label "file-size-debt" \
		--search "\"${lf_path}\" large-file-simplification-gate in:body sort:created-asc" \
		--json number,body --limit 100 2>/dev/null) || return 1
	while IFS= read -r _duplicate; do
		[[ -n "$_duplicate" && "$_duplicate" != "$canonical_issue" ]] || continue
		if ! gh issue close "$_duplicate" --repo "$repo_slug" --reason "not planned" \
			--comment "Superseded by canonical file-size-debt #${canonical_issue}; closed by duplicate reconciliation." >/dev/null 2>&1; then
			_failed=1
		fi
	done < <(printf '%s' "$_json" | jq -r --arg marker "$_marker" \
		'.[] | select((.body // "") | contains($marker)) | .number' 2>/dev/null)
	[[ "$_failed" -eq 0 ]]
	return $?
}

#######################################
# Close resolved exact-marker debt issues before their simplification exemption
# allows dispatch. Never infer resolution from a local checkout or a missing file.
# Arguments: issue_number, repo_slug, issue_body
# Returns: 0 only when the current candidate was closed (block its dispatch).
#######################################
_large_file_gate_close_resolved_debt_issues() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body="$3"
	local lf_path="" marker="" branch="" sha="" count="" matches="" numbers=""
	local debt_issue="" current_closed=false extra=""
	[[ "$issue_body" =~ generator=large-file-simplification-gate\ cited_file=([^[:space:]]+)\  ]] || return 1
	lf_path="${BASH_REMATCH[1]}"
	marker="generator=large-file-simplification-gate"
	marker+=" cited_file=${lf_path} "
	branch=$(gh api "repos/${repo_slug}" --jq '.default_branch // empty' 2>/dev/null) || return 1
	[[ -n "$branch" ]] || return 1
	sha=$(gh api "repos/${repo_slug}/commits/${branch}" --jq '.sha // empty' 2>/dev/null) || return 1
	[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	count=$(_large_file_gate_remote_default_line_count "$repo_slug" "$lf_path" "$sha") || return 1
	[[ "$count" =~ ^[0-9]+$ && "$count" -lt "$LARGE_FILE_LINE_THRESHOLD" ]] || return 1
	# The current issue is closed from its validated marker and measurement,
	# independent of search (which may lag or return []). Search only adds duplicates.
	numbers="$issue_number"
	if matches=$(gh_issue_list --repo "$repo_slug" --state open --label "file-size-debt" \
		--search "\"${lf_path}\" large-file-simplification-gate in:body sort:created-asc" \
		--json number,body --limit 100 2>/dev/null); then
		extra=$(printf '%s' "$matches" | jq -r --arg marker "$marker" \
			'[.[] | select((.body // "") | contains($marker)) | .number
			| select(type == "number" and . > 0 and . == floor)] | .[]' 2>/dev/null) || extra=""
		[[ -z "$extra" ]] || numbers+=$'\n'"$extra"
	fi
	numbers=$(printf '%s\n' "$numbers" | awk 'NF && !seen[$0]++')
	while IFS= read -r debt_issue; do
		if gh issue close "$debt_issue" --repo "$repo_slug" --reason completed \
			--comment "Resolved file-size debt: ${lf_path} has ${count} lines (below ${LARGE_FILE_LINE_THRESHOLD}) on default branch ${branch} at commit ${sha}. Verified from the pinned remote file content." >/dev/null 2>&1; then
			[[ "$debt_issue" != "$issue_number" ]] || current_closed=true
		fi
	done <<<"$numbers"
	[[ "$current_closed" == true ]] || return 1
	return 0
}

#######################################
# Reopen the canonical debt issue when its cited file remains oversized.
# Reusing the durable issue identity prevents close/create/auto-dispatch loops.
# Arguments: issue_number, lf_path, repo_slug, parent_issue (optional; names
#   the held issue when an outdated body is refreshed)
#######################################
_large_file_gate_reopen_debt_issue() {
	local issue_number="$1"
	local lf_path="$2"
	local repo_slug="$3"
	local parent_issue="${4:-}"

	if ! gh issue reopen "$issue_number" --repo "$repo_slug" >/dev/null 2>&1; then
		echo "[pulse-wrapper] WARN: failed to reopen canonical file-size-debt #${issue_number} for ${lf_path}; deferring" >>"$LOGFILE"
		return 1
	fi
	if ! _large_file_gate_normalize_debt_issue "$issue_number" "$repo_slug"; then
		echo "[pulse-wrapper] WARN: reopened file-size-debt #${issue_number} but failed to normalize labels; next pulse will retry" >>"$LOGFILE"
		return 1
	fi
	# A failed refresh leaves the old body; the next pass retries (GH#37989).
	if ! _large_file_gate_refresh_debt_issue_body "$issue_number" "$lf_path" "$repo_slug" "$parent_issue"; then
		echo "[pulse-wrapper] WARN: reopened file-size-debt #${issue_number} but failed to refresh its body; next pulse will retry" >>"$LOGFILE"
	fi
	echo "[pulse-wrapper] Reopened canonical file-size-debt issue #${issue_number} for ${lf_path}" >>"$LOGFILE"
	printf '#%s (reopened)' "$issue_number"
	return 0
}

#######################################
# Print the validated split headroom percentage (t19177). Accepts an integer
# 1-100 from LARGE_FILE_SPLIT_TARGET_PERCENT; anything else falls back to 60.
# Leading zeros are rejected so bash arithmetic never reads them as octal.
#######################################
_large_file_gate_split_target_percent() {
	local percent="${LARGE_FILE_SPLIT_TARGET_PERCENT:-60}"
	if [[ ! "$percent" =~ ^[1-9][0-9]{0,2}$ ]] || ((percent > 100)); then
		percent=60
	fi
	printf '%s' "$percent"
	return 0
}

# Classify a cited path so file-size-debt briefs emit language-appropriate
# split mechanics, verification, and precedents (GH#43149).
_large_file_gate_lang_class() {
	local lf_path="$1"
	case "$lf_path" in
	*.sh | *.bash | *.zsh) printf 'shell' ;;
	*.ts | *.tsx | *.js | *.jsx | *.mjs | *.cjs) printf 'ts_js' ;;
	*) printf 'other' ;;
	esac
	return 0
}

#######################################
# Print the current file-size-debt issue body template. Pure: no GitHub calls.
# New issues and refreshed reused issues share this one template (GH#37989).
# Arguments: lf_path, parent_issue, prior_attempt_issue (optional)
#######################################
_large_file_gate_debt_issue_body() {
	local lf_path="$1"
	local parent_issue="$2"
	local prior_attempt_issue="${3:-}"

	# t19177: ask for headroom, not just a result under the threshold.
	local _lfg_split_percent=""
	_lfg_split_percent=$(_large_file_gate_split_target_percent)
	local _lfg_split_target=$((LARGE_FILE_LINE_THRESHOLD * _lfg_split_percent / 100))

	local _prior_attempt_ref=""
	if [[ -n "$prior_attempt_issue" ]]; then
		_prior_attempt_ref="

**Prior attempt:** #${prior_attempt_issue} closed without reducing file size below the ${LARGE_FILE_LINE_THRESHOLD}-line threshold (current size verified by gate). This issue is the file-size follow-up."
	fi

	# A split creates sibling modules, so the scope must admit them up front;
	# otherwise the worker stops on files_scope_excluded. Drop a -helper suffix
	# to follow the helper/lib precedent (issue-sync-helper.sh -> issue-sync-lib.sh).
	local _split_scope_line=""
	if [[ "${lf_path##*/}" == *.* ]]; then
		local _lf_stem="${lf_path%.*}"
		_split_scope_line="
- NEW: \`${_lf_stem%-helper}-*.${lf_path##*.}\`"
	fi

	local _lang_class="" _orchestrator_step="" _verify_step="" _footer_guidance=""
	_lang_class=$(_large_file_gate_lang_class "$lf_path")
	case "$_lang_class" in
	shell)
		_orchestrator_step="- Keep a thin orchestrator in the original file that sources the extracted modules"
		_verify_step="- Verify: \`python3 ~/.aidevops/agents/scripts/file-split-verify.py --base origin/main --head HEAD\` exits 0 (pure move: \`removed-only=0 review=0 gated=0\`); paste its summary line into the PR body (playbook section 7.5)"
		_footer_guidance="
**Reference pattern:** \`.agents/reference/large-file-split.md\` (playbook for file splits — covers identity-key preservation, CI false-positives, and PR body template).

**Precedent in this repo:** \`issue-sync-helper.sh\` + \`issue-sync-lib.sh\` (simple split) and \`headless-runtime-lib.sh\` + sub-libraries (complex split). For shell scripts, copy the include-guard and SCRIPT_DIR-fallback pattern from the simple precedent.

**Expected CI gate overrides:** This PR will likely trigger a complexity regression from the file-split identity-key change. Apply the \`complexity-bump-ok\` label AND include a \`## Complexity Bump Justification\` section in the PR body citing scanner evidence. See the playbook section 4 (Known CI False-Positive Classes)."
		;;
	ts_js)
		_orchestrator_step="- Keep a thin orchestrator/barrel in the original file that imports and re-exports the extracted modules"
		_verify_step="- Verify: \`python3 ~/.aidevops/agents/scripts/file-split-verify.py --base origin/main --head HEAD\` exits 0 (pure move: \`removed-only=0 review=0 gated=0\`; TS/JS import/export wiring counts as \`residue\`); paste its summary line into the PR body
- Verify: run the repository's typecheck, lint, and unit tests to confirm zero behavioural changes"
		_footer_guidance="
**Reference pattern:** Keep extracted modules behaviour-preserving (verbatim moves plus import/export wiring). See \`~/.aidevops/agents/reference/large-file-split.md\` section 7.5 for \`file-split-verify.py\` usage."
		;;
	*)
		_orchestrator_step="- Keep a thin orchestrator in the original file that imports and delegates to the extracted modules"
		_verify_step="- Verify: \`python3 ~/.aidevops/agents/scripts/file-split-verify.py --base origin/main --head HEAD\` reports \`removed-only=0 gated=0\`; enumerate any language-specific module-wiring lines listed under \`REVIEW\` in the PR body and paste the summary line
- Verify: run the repository's lint, typecheck, and unit tests to confirm zero behavioural changes"
		_footer_guidance="
**Reference pattern:** Keep extracted modules behaviour-preserving (verbatim moves plus minimal module import/export wiring). See \`~/.aidevops/agents/reference/large-file-split.md\` section 7.5 for \`file-split-verify.py\` usage."
		;;
	esac

	local _create_body
	_create_body="<!-- aidevops:generator=large-file-simplification-gate cited_file=${lf_path} threshold=${LARGE_FILE_LINE_THRESHOLD} -->

## What
Simplify \`${lf_path}\` — currently over ${LARGE_FILE_LINE_THRESHOLD} lines. Break into smaller, focused modules.

## Why
Issue #${parent_issue} is blocked by the large-file gate. Workers dispatched against this file spend most of their context budget reading it, leaving insufficient capacity for implementation.${_prior_attempt_ref}

### Files Scope

- EDIT: \`${lf_path}\`${_split_scope_line}

## How
- Extract cohesive function groups into separate files
${_orchestrator_step}
- Verify: \`wc -l ${lf_path}\` is ${_lfg_split_target} lines or fewer, and so is every new module (headroom target: ${_lfg_split_percent}% of the ${LARGE_FILE_LINE_THRESHOLD}-line threshold)
- Why headroom: hot files regrow, so a split that only just clears ${LARGE_FILE_LINE_THRESHOLD} lines is back over it within days. Put frequently changed function groups in their own modules; find them with \`git log --since=30.days --format= --name-only -- ${lf_path}\` and recent commit subjects (\`git log --since=30.days --format=%s -- ${lf_path}\`)
${_verify_step}
${_footer_guidance}

_Created by large-file simplification gate (pulse-dispatch-core.sh)_"
	printf '%s' "$_create_body"
	return 0
}

#######################################
# Return 0 when a body carries a non-empty canonical Files Scope. Uses the
# pre-dispatch validator's rule so the gate and the validator never disagree;
# falls back to the same heading + literal-path rule if the library is absent.
# Arguments: issue_body
#######################################
_large_file_gate_body_has_scope_path() {
	local issue_body="$1"
	local scope_lib="${_LFG_SCRIPT_DIR}/pre-dispatch-validator-lib-brief-scope.sh"

	if ! declare -F _brief_files_scope_has_path >/dev/null 2>&1 && [[ -f "$scope_lib" ]]; then
		# shellcheck source=./pre-dispatch-validator-lib-brief-scope.sh
		# shellcheck disable=SC1091
		source "$scope_lib" >/dev/null 2>&1 || true
	fi
	if declare -F _brief_files_scope_has_path >/dev/null 2>&1; then
		_brief_files_scope_has_path "$issue_body"
		return $?
	fi
	# shellcheck disable=SC2016 # literal Markdown backticks and regex anchors
	printf '%s' "$issue_body" | awk '
		/^## Files Scope[[:space:]]*$/ { found=1; level=2; next }
		/^### Files Scope[[:space:]]*$/ { found=1; level=3; next }
		found && level == 2 && /^## / { found=0 }
		found && level == 3 && (/^# / || /^## / || /^### /) { found=0 }
		found { print }
	' | grep -E '^[[:space:]]*-[[:space:]]*((EDIT|NEW):[[:space:]]*)?`?[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*`?[[:space:]]*$' >/dev/null
	return $?
}

#######################################
# Bring a reused debt issue's body up to the current template when it carries
# this gate's exact marker for the path but no canonical Files Scope path.
# Bodies written before the template gained `### Files Scope` fail the
# pre-dispatch validator on every pass, so the debt issue is never worked and
# the issue it holds stays held (GH#37989). Bodies without the marker, or that
# already declare a scope (a maintainer may have edited them), are left alone.
# aidevops:trust-boundary — only file-size-debt issues with the exact marker
# that duplicate/closure reconciliation already trusts are rewritten.
# Arguments: issue_number, lf_path, repo_slug, parent_issue
# Returns: 0 when no write is needed or the refresh succeeded; 1 on failure.
#######################################
_large_file_gate_refresh_debt_issue_body() {
	local issue_number="$1"
	local lf_path="$2"
	local repo_slug="$3"
	local parent_issue="${4:-}"
	local marker="generator=large-file-simplification-gate"
	local issue_json="" body="" has_label="" new_body="" body_file=""
	marker+=" cited_file=${lf_path} "

	# The template names the held issue; without one there is nothing to write.
	[[ "$parent_issue" =~ ^[0-9]+$ ]] || return 0
	# Same rule as label normalization: never rewrite a body an owner holds.
	if declare -F issue_brief_hold_blocks_auto_release >/dev/null 2>&1 &&
		issue_brief_hold_blocks_auto_release "$issue_number" "$repo_slug"; then
		return 0
	fi
	issue_json=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
		--json body,labels 2>/dev/null) || return 1
	body=$(printf '%s' "$issue_json" | jq -r '.body // ""' 2>/dev/null) || return 1
	has_label=$(printf '%s' "$issue_json" |
		jq -r 'any((.labels // [])[]; .name == "file-size-debt")' 2>/dev/null) || return 1
	[[ "$has_label" == "true" ]] || return 0
	[[ "$body" == *"$marker"* ]] || return 0
	_large_file_gate_body_has_scope_path "$body" && return 0

	new_body=$(_large_file_gate_debt_issue_body "$lf_path" "$parent_issue" "")
	body_file=$(mktemp) || return 1
	printf '%s\n' "$new_body" >"$body_file"
	if ! gh_issue_edit_safe "$issue_number" --repo "$repo_slug" \
		--body-file "$body_file" >/dev/null 2>&1; then
		rm -f "$body_file"
		return 1
	fi
	rm -f "$body_file"
	echo "[pulse-wrapper] Refreshed file-size-debt #${issue_number} body to the current template for ${lf_path} (holding #${parent_issue}; GH#37989)" >>"${LOGFILE:-/dev/null}"
	return 0
}

#######################################
# t2164 helper — create a fresh file-size-debt issue via gh_create_issue.
# Prints "#NNN (new)" on success and empty on failure (gh failure is logged).
# Accepts an optional `prior_attempt_issue` for the body's "Prior attempt"
# footnote (t2164 phantom-continuation audit trail).
#######################################
_large_file_gate_file_new_debt_issue() {
	local lf_path="$1"
	local parent_issue="$2"
	local repo_slug="$3"
	local prior_attempt_issue="${4:-}"

	# GH#18644: ensure the `file-size-debt` label exists before creation.
	gh label create "file-size-debt" \
		--repo "$repo_slug" \
		--description "Target file exceeds the line-count threshold and needs splitting before implementation can proceed" \
		--color "D93F0B" \
		--force 2>/dev/null || true

	local _new_num="" _create_body="" _create_combined=""
	_create_body=$(_large_file_gate_debt_issue_body "$lf_path" "$parent_issue" "$prior_attempt_issue")
	# t2115: Use gh_create_issue wrapper for origin label + signature auto-append.
	_create_combined=$(gh_create_issue --repo "$repo_slug" \
		--title "file-size-debt: ${lf_path} exceeds ${LARGE_FILE_LINE_THRESHOLD} lines" \
		--label "file-size-debt,auto-dispatch,origin:worker" \
		--body "$_create_body" 2>&1) || true
	_new_num=$(printf '%s' "$_create_combined" |
		grep -oE 'https://github\.com/[^ ]+/issues/[0-9]+' |
		head -1 |
		grep -oE '[0-9]+$' || true)
	if [[ -n "$_new_num" ]]; then
		# Reconcile concurrent search-then-create races after GitHub's search
		# index has had time to expose both issues. The oldest exact-marker
		# match is canonical; any later issue created by this caller is closed.
		sleep 3
		local _canonical_combined _canonical_num="" _reconcile_rc=0
		_canonical_combined=$(_large_file_gate_find_existing_debt_issue "$repo_slug" "$lf_path") || _reconcile_rc=$?
		if [[ "$_reconcile_rc" -eq 0 && "$_canonical_combined" == open:* ]]; then
			_canonical_num="${_canonical_combined#open:}"
		fi
		if [[ -n "$_canonical_num" && "$_canonical_num" != "$_new_num" ]]; then
			if ! _large_file_gate_close_duplicate_debt_issues "$repo_slug" "$lf_path" "$_canonical_num"; then
				echo "[pulse-wrapper] WARN: failed to close one or more duplicate file-size-debt issues for ${lf_path}; next pulse will retry" >>"$LOGFILE"
			fi
			printf '#%s (existing)' "$_canonical_num"
			return 0
		fi
		printf '#%s (new)' "$_new_num"
		echo "[pulse-wrapper] Created file-size-debt issue #${_new_num} for ${lf_path} (blocking #${parent_issue})" >>"$LOGFILE"
	else
		# Log the gh failure so the next cycle's operator can see why
		# the gate "created" nothing. 200-char truncation matches
		# issue-sync-helper.sh style.
		echo "[pulse-wrapper] WARN: failed to create file-size-debt issue for ${lf_path} (blocking #${parent_issue}): ${_create_combined:0:200}" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Create a file-size-debt issue for one large-file target. Idempotent:
# if an open file-size-debt issue already mentions the file, emit a
# reference to it instead of creating a new one.
#
# t2021: `gh issue create` does NOT support --json; the issue number is
# parsed from the issue URL on stdout. The `|| true` on the $() guards
# against gh non-zero exits (label application failing server-side while
# the issue still creates — see issue-sync-helper.sh:441-464, GH#15234).
#
# GH#18644: the `file-size-debt` label is created idempotently so
# first-use in a fresh repo doesn't fail.
#
# t2164: `repo_path` parameter added so the recently-closed continuation
# branch (GH#18960) can verify the prior PR actually reduced the file
# below threshold before declaring continuation. Without this check, a
# closed file-size-debt issue whose PR did not shrink the file
# (or even grew it) gets cited as "in flight" continuation, and the
# parent stays held by the gate forever (or until the 30-day window
# expires) with no real work scheduled.
#
# Arguments: lf_path, parent_issue, repo_slug, repo_path
# Stdout: "#NNN (existing)" or "#NNN (new)" or
#         "#NNN (reopened)", "#NNN (recently-closed — continuation)", or
#         "pending (lookup deferred)"; empty on other failures
# Exit: 0 always (non-fatal; failure is logged)
#######################################
_large_file_gate_create_debt_issue() {
	local lf_path="$1"
	local parent_issue="$2"
	local repo_slug="$3"
	local repo_path="${4:-}"
	# t2164: helper encodes state in stdout as "<state>:<number>" — subshell
	# boundary prevents `printf -v` from crossing the command substitution.
	# t2995: helper now returns 2 when lookup fails (timeout / gh failure),
	# distinct from 1 = no match. On lookup failure we MUST NOT fall through
	# to filing a fresh issue — that's the duplicate-creation bug. Defer to
	# the next pulse cycle.
	local _existing_combined _existing _existing_state _lookup_rc=0
	_existing_combined=$(_large_file_gate_find_existing_debt_issue "$repo_slug" "$lf_path") || _lookup_rc=$?
	if [[ "$_lookup_rc" -eq 2 ]]; then
		echo "[pulse-wrapper] file-size-debt dedup lookup failed for ${lf_path} (parent #${parent_issue}); deferring filing to next cycle (t2995)" >>"$LOGFILE"
		printf 'pending (lookup deferred)'
		return 0
	fi
	if [[ -n "$_existing_combined" && "$_existing_combined" == *:* ]]; then
		_existing_state="${_existing_combined%%:*}"
		_existing="${_existing_combined#*:}"
	else
		_existing_state=""
		_existing=""
	fi

	if [[ "$_existing_state" == "open" ]]; then
		if ! _large_file_gate_close_duplicate_debt_issues "$repo_slug" "$lf_path" "$_existing"; then
			echo "[pulse-wrapper] WARN: duplicate reconciliation incomplete for canonical file-size-debt #${_existing}; next pulse will retry" >>"$LOGFILE"
		fi
		if ! _large_file_gate_normalize_debt_issue "$_existing" "$repo_slug" "$_existing_state"; then
			echo "[pulse-wrapper] WARN: failed to normalize canonical file-size-debt #${_existing}; deferring" >>"$LOGFILE"
			return 0
		fi
		if ! _large_file_gate_refresh_debt_issue_body "$_existing" "$lf_path" "$repo_slug" "$parent_issue"; then
			echo "[pulse-wrapper] WARN: failed to refresh canonical file-size-debt #${_existing} body; next pulse will retry" >>"$LOGFILE"
		fi
		printf '#%s (existing)' "$_existing"
		return 0
	fi

	if [[ "$_existing_state" == "closed" ]]; then
		# t2164: verify the prior PR actually reduced file size before
		# declaring continuation. Helper logs the skip when it fires.
		# t2169: pass repo_slug so the helper can short-circuit on the
		# simplification-incomplete label (set by Simplification Outcome
		# Check workflow) without needing a wc -l measurement.
		if _large_file_gate_verify_prior_reduced_size "$_existing" "$lf_path" "$repo_path" "$repo_slug"; then
			printf '#%s (recently-closed — continuation)' "$_existing"
			return 0
		fi
		# The file remains oversized. Reopen the durable per-path issue instead
		# of creating a successor that can feed an unbounded dispatch loop.
		# The helper emits the reopened reference on success.
		_large_file_gate_reopen_debt_issue "$_existing" "$lf_path" "$repo_slug" "$parent_issue" || true
		return 0
	fi

	_large_file_gate_file_new_debt_issue "$lf_path" "$parent_issue" "$repo_slug" ""
	return 0
}

#######################################
# Repair an unresolved gate comment during forced re-evaluation. Preserve
# the original body/footer and edit only its debt references. Fail closed
# on comment lookup errors; the next re-evaluation can retry safely.
# Arguments: issue_number, repo_slug, debt_refs
#######################################
_large_file_gate_refresh_debt_comment() {
	local issue_number="$1"
	local repo_slug="$2"
	local debt_refs="$3"
	local comments="" comment_id="" updated_body="" body_file=""
	comments=$(gh api "repos/${repo_slug}/issues/${issue_number}/comments?per_page=100" \
		--paginate --slurp) || return 1
	# Only repair framework gate comments from trusted repository writers.
	# aidevops:trust-boundary
	# Inspect the debt line, not unrelated #NNN references elsewhere in the body.
	comment_id=$(printf '%s' "$comments" | jq -r '
		flatten | .[]
		| select(.author_association == "OWNER" or .author_association == "MEMBER" or .author_association == "COLLABORATOR")
		| select((.body // "") | startswith("## Large File Simplification Gate"))
		| select((.body | split("\n") | map(select(startswith("**Simplification issues:**"))) | join("\n"))
			| (test("#[0-9]+") | not) or contains("pending"))
		| .id') || return 1
	# Multiple legacy comments may exist; never pass multiple IDs to PATCH.
	local id
	while IFS= read -r id; do
		[[ "$id" =~ ^[0-9]+$ ]] || continue
		updated_body=$(printf '%s' "$comments" | jq -r --arg id "$id" --arg refs "$debt_refs" '
			flatten | .[] | select((.id | tostring) == $id) | .body
			| select((split("\n") | map(select(startswith("**Simplification issues:**"))) | join("\n"))
				!= "**Simplification issues:** " + $refs)
			| split("\n") | map(if startswith("**Simplification issues:**")
				then "**Simplification issues:** " + $refs else . end) | join("\n")') || return 1
		[[ -n "$updated_body" ]] || continue
		body_file=$(mktemp) || return 1
		printf '%s' "$updated_body" >"$body_file"
		if ! gh api "repos/${repo_slug}/issues/comments/${id}" --method PATCH \
			-F "body=@${body_file}" >/dev/null; then
			rm -f "$body_file"
			return 1
		fi
		rm -f "$body_file"
	done <<<"$comment_id"
	return 0
}

#######################################
# Apply the large-file gate: add `needs-simplification` label to the parent
# issue, create one file-size-debt issue per large file (dedup-aware),
# and post the gate comment on the parent issue.
#
# t2164: `repo_path` parameter added so the per-file debt-issue creator can
# verify the prior PR actually reduced the file size before declaring
# "recently-closed continuation".
#
# Arguments:
#   $1 - issue_number (parent, being gated)
#   $2 - repo_slug
#   $3 - large_files_display ("path (N lines), " comma-trailed display string)
#   $4 - large_file_paths (newline-separated paths, may contain \n escapes)
#   $5 - repo_path (filesystem path to repo for wc -l verification, optional)
#   $6 - force_recheck (optional; refresh unresolved debt references)
#######################################
_large_file_gate_apply() {
	local issue_number="$1"
	local repo_slug="$2"
	local large_files_display="$3"
	local large_file_paths="$4"
	local repo_path="${5:-}"
	local force_recheck="${6:-false}"

	# Add label to hold dispatch
	gh label create "needs-simplification" \
		--repo "$repo_slug" \
		--description "Issue targets large file(s) needing simplification first" \
		--color "D93F0B" \
		--force 2>/dev/null || true
	gh issue edit "$issue_number" --repo "$repo_slug" \
		--add-label "needs-simplification" 2>/dev/null || true

	large_files_display="${large_files_display%, }"

	# Create file-size-debt issues for each large file immediately
	# (don't wait for the daily complexity scan). Dedup: skip if an open
	# file-size-debt issue already mentions this file.
	local _created_issues=""
	local _lf_path _debt_ref
	while IFS= read -r _lf_path; do
		[[ -z "$_lf_path" ]] && continue
		_debt_ref=$(_large_file_gate_create_debt_issue "$_lf_path" "$issue_number" "$repo_slug" "$repo_path")
		_created_issues="${_created_issues}${_debt_ref:-pending (link unavailable)}, "
	done < <(printf '%b' "$large_file_paths")

	_created_issues="${_created_issues%, }"
	local simplification_body="## Large File Simplification Gate

This issue references file(s) exceeding ${LARGE_FILE_LINE_THRESHOLD} lines: ${large_files_display}.

Workers dispatched against large files spend most of their context budget reading the file, leaving insufficient capacity for implementation.

**Simplification issues:** ${_created_issues:-none created}

**Status:** Held from dispatch until simplification completes. The \`needs-simplification\` label will be removed automatically when the target file(s) are below threshold.

_Automated by \`_issue_targets_large_files()\` in pulse-wrapper.sh_"

	if [[ "$force_recheck" == "true" ]]; then
		_large_file_gate_refresh_debt_comment "$issue_number" "$repo_slug" \
			"${_created_issues:-pending (link unavailable)}" || return 0
	fi

	_gh_idempotent_comment "$issue_number" "$repo_slug" \
		"## Large File Simplification Gate" "$simplification_body"

	echo "[pulse-wrapper] Large-file gate: #${issue_number} in ${repo_slug} targets ${large_files_display}" >>"$LOGFILE"
	return 0
}

#######################################
# Clear a stale `needs-simplification` label when no large files remain
# (e.g., all targets now excluded by skip pattern or simplified below
# threshold). Posts a follow-up "CLEARED" comment via the triage helper
# so the original "Held from dispatch" comment doesn't mislead readers (t2042).
#
# Arguments: issue_number, repo_slug
# Returns: 0=label removal confirmed, 1=removal failed or could not be verified
#######################################
_large_file_gate_clear_stale_label() {
	local issue_number="$1"
	local repo_slug="$2"
	local current_labels=""
	if ! gh issue edit "$issue_number" --repo "$repo_slug" \
		--remove-label "needs-simplification" >/dev/null 2>&1; then
		echo "[pulse-wrapper] WARN: failed to clear stale needs-simplification label for #${issue_number} (${repo_slug}); gate remains applied for retry" >>"$LOGFILE"
		return 1
	fi
	if ! current_labels=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
		--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null); then
		echo "[pulse-wrapper] WARN: could not verify stale needs-simplification label removal for #${issue_number} (${repo_slug}); gate remains applied for retry" >>"$LOGFILE"
		return 1
	fi
	if [[ ",$current_labels," == *",needs-simplification,"* ]]; then
		echo "[pulse-wrapper] WARN: stale needs-simplification label still present after removal for #${issue_number} (${repo_slug}); gate remains applied for retry" >>"$LOGFILE"
		return 1
	fi
	echo "[pulse-wrapper] Simplification gate cleared for #${issue_number} (${repo_slug}) — no large files after exclusion filter" >>"$LOGFILE"
	# t2042: post follow-up "CLEARED" comment so the original
	# "Held from dispatch" comment doesn't mislead readers. Helper
	# is defined in pulse-triage.sh which is sourced before this
	# file (see pulse-wrapper.sh:169-172).
	if declare -F _post_simplification_gate_cleared_comment >/dev/null 2>&1; then
		_post_simplification_gate_cleared_comment "$issue_number" "$repo_slug"
	fi
	return 0
}

#######################################
# t2713: Surgical-brief exemption precheck for the large-file gate.
# When the issue title encodes a task ID (^tNNN:) and the task's brief
# cites an explicit line range for EVERY path returned by
# _large_file_gate_extract_paths, the edits are surgical and do not
# require whole-file context budget. Returns 0 (exemption applies) when
# all paths are covered; returns 1 otherwise.
#
# Sets module-level global _LFG_SURGICAL_EXEMPTED_FILES to a comma-separated
# list of exempted file basenames when returning 0.
#
# Three accepted line-range forms in the brief (any one form per file counts):
#   a) basename:NNN-NNN            (direct citation, e.g. "auto-update-helper.sh:1320-1345")
#   b) basename ... (line NNN-NNN) (narrative parenthetical)
#   c) basename ... LNNN-LNNN      (GitHub URL / notebook-style)
#
# Conservative fail-open: missing task ID, missing brief, or unmatched
# path all fall through to the normal per-target evaluation loop.
#
# Arguments:
#   $1 - issue_title  (e.g. "t2706: fix deployed-sha drift")
#   $2 - all_paths    (newline-separated, from _large_file_gate_extract_paths)
#   $3 - repo_path    (absolute path to the repo checkout)
# Exit codes:
#   0 - exemption applies (all paths have ≥1 line-range ref in brief)
#   1 - no exemption (no task ID, brief missing, empty paths, ≥1 uncovered)
#######################################
_large_file_gate_check_surgical_brief() {
	local issue_title="$1"
	local all_paths="$2"
	local repo_path="$3"

	_LFG_SURGICAL_EXEMPTED_FILES=""

	# 1. Extract task ID from issue title (must begin with tNNN:).
	local task_id=""
	if [[ "$issue_title" =~ ^(t[0-9]+): ]]; then
		task_id="${BASH_REMATCH[1]}"
	fi
	[[ -n "$task_id" ]] || return 1

	# 2. Locate the task brief — fall through conservatively when missing.
	local brief_path="${repo_path}/todo/tasks/${task_id}-brief.md"
	[[ -f "$brief_path" ]] || return 1

	# 3. For each extracted path, verify ≥1 line-range reference exists in the
	#    brief. ALL paths must be covered for the exemption to fire.
	local covered_all=true
	local covered_files=""
	local raw_target
	while IFS= read -r raw_target; do
		[[ -z "$raw_target" ]] && continue

		# Strip any line qualifier already embedded in the extracted path
		# (mirrors the stripping in _large_file_gate_evaluate_target).
		local fpath="$raw_target"
		if [[ "$raw_target" =~ ^(.+):([0-9]+(-[0-9]+)?)$ ]]; then
			fpath="${BASH_REMATCH[1]}"
		fi
		local bname
		bname=$(basename "$fpath")

		# Pattern a: basename:NNN-NNN (most common — "Relevant Files" sections)
		# Pattern b: basename ... (line NNN-NNN) (narrative parenthetical in prose)
		# Pattern c: basename ... LNNN-LNNN (GitHub URL / notebook reference)
		if grep -qE "${bname}:[0-9]+-[0-9]+" "$brief_path" 2>/dev/null ||
			grep -qE "${bname}.*\(lines?[[:space:]]+[0-9]+-[0-9]+\)" "$brief_path" 2>/dev/null ||
			grep -qE "${bname}.*L[0-9]+-L?[0-9]+" "$brief_path" 2>/dev/null; then
			covered_files="${covered_files}${bname}, "
		else
			covered_all=false
			break
		fi
	done <<<"$all_paths"

	if [[ "$covered_all" == true && -n "$covered_files" ]]; then
		_LFG_SURGICAL_EXEMPTED_FILES="${covered_files%, }"
		return 0
	fi
	return 1
}

#######################################
# Return the issue title from an optional pre-fetched bundle, falling back to gh.
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
#   $3 - pre_fetched_json (optional)
# Stdout: issue title, or empty string on failure
#######################################
_large_file_gate_issue_title() {
	local issue_number="$1"
	local repo_slug="$2"
	local pre_fetched_json="$3"

	if [[ -n "$pre_fetched_json" ]] \
		&& printf '%s' "$pre_fetched_json" | jq -e '.title' >/dev/null 2>&1; then
		printf '%s' "$pre_fetched_json" | jq -r '.title // ""' 2>/dev/null || true
		return 0
	fi

	gh_issue_view "$issue_number" --repo "$repo_slug" \
		--json title --jq '.title // ""' 2>/dev/null || true
	return 0
}

#######################################
# Evaluate extracted issue targets and collect any large files.
#
# Sets module-level globals:
#   _LFG_FOUND_LARGE, _LFG_LARGE_FILES, _LFG_LARGE_FILE_PATHS
#
# Arguments:
#   $1 - all_paths (newline-separated, from _large_file_gate_extract_paths)
#   $2 - repo_path
#   $3 - issue_number
#   $4 - optional pinned remote commit
#######################################
_large_file_gate_collect_large_files() {
	local all_paths="$1"
	local repo_path="$2"
	local issue_number="$3"
	local remote_sha="${4:-}"

	_LFG_FOUND_LARGE=false
	_LFG_LARGE_FILES=""
	_LFG_LARGE_FILE_PATHS=""

	local raw_target eval_output eval_rc
	while IFS= read -r raw_target; do
		[[ -z "$raw_target" ]] && continue
		eval_rc=0
		eval_output=$(_large_file_gate_evaluate_target "$raw_target" "$repo_path" "$issue_number" "$remote_sha") || eval_rc=$?
		[[ "$eval_rc" -ne 3 ]] || return 1
		if [[ "$eval_rc" -eq 0 && -n "$eval_output" ]]; then
			local _f="${eval_output%|*}" _c="${eval_output##*|}"
			_LFG_FOUND_LARGE=true
			_LFG_LARGE_FILES="${_LFG_LARGE_FILES}${_f} (${_c} lines), "
			# shellcheck disable=SC2129  # two appends to _LFG_LARGE_FILE_PATHS is clearer as separate statements
			_LFG_LARGE_FILE_PATHS="${_LFG_LARGE_FILE_PATHS}${_f}\n"
		fi
	done <<<"$all_paths"

	return 0
}

#######################################
# Resolve current issue labels while allowing callers to reuse prefetched
# issue JSON. A prefetched positive gate is volatile, so refresh it before
# dispatch and retain it fail-closed when GitHub cannot provide a snapshot.
#
# Arguments: issue_number, repo_slug, pre_fetched_json
# Outputs: comma-joined issue labels
#######################################
_large_file_gate_issue_labels() {
	local issue_number="$1"
	local repo_slug="$2"
	local pre_fetched_json="$3"
	local issue_labels=""
	local fresh_issue_labels=""

	if [[ -n "$pre_fetched_json" ]] \
		&& printf '%s' "$pre_fetched_json" | jq -e '.labels' >/dev/null 2>&1; then
		issue_labels=$(printf '%s' "$pre_fetched_json" | jq -r '[.labels[].name] | join(",")' 2>/dev/null) || issue_labels=""
		if [[ ",$issue_labels," == *",needs-simplification,"* ]]; then
			if fresh_issue_labels=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
				--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null); then
				issue_labels="$fresh_issue_labels"
			else
				echo "[pulse-wrapper] WARN: could not refresh volatile simplification lifecycle for #${issue_number} (${repo_slug}); retaining prefetched gate state" >>"$LOGFILE"
			fi
		fi
	else
		issue_labels=$(gh_issue_view "$issue_number" --repo "$repo_slug" \
			--json labels --jq '[.labels[].name] | join(",")' 2>/dev/null) || issue_labels=""
	fi

	printf '%s' "$issue_labels"
	return 0
}

# Measure verified targets without changing canonical state. Pulse requires a
# current remote source; standalone callers retain local measurement behavior.
# Arguments: all_paths, repo_path, issue_number, repo_slug
# Returns: 0 when measured, 1 when safely deferred before any issue mutation
_large_file_gate_measure_verified_targets() {
	local all_paths="$1"
	local repo_path="$2"
	local issue_number="$3"
	local repo_slug="$4"
	_LFG_REMOTE_MEASUREMENT_SHA=""
	_LFG_REMOTE_OBJECT_SOURCE=""
	if declare -F _pulse_refresh_repo >/dev/null 2>&1 \
		&& ! _large_file_gate_repo_matches_remote_default "$repo_path" "$all_paths"; then
		echo "[pulse-wrapper] Large-file gate: deferring #${issue_number} (${repo_slug}); ${repo_path} is not at the verified remote default-branch commit (cause: ${_LFG_FRESHNESS_DEFER_CAUSE:-unverified})" >>"$LOGFILE"
		return 1
	fi
	if ! _large_file_gate_collect_large_files "$all_paths" "$repo_path" "$issue_number" "$_LFG_REMOTE_MEASUREMENT_SHA"; then
		echo "[pulse-wrapper] Large-file gate: deferring #${issue_number} (${repo_slug}); pinned remote target measurement unavailable" >>"$LOGFILE"
		return 1
	fi
	if [[ -n "$_LFG_REMOTE_MEASUREMENT_SHA" ]]; then
		echo "[pulse-wrapper] Large-file gate: measured #${issue_number} targets from pinned remote blob ${_LFG_REMOTE_MEASUREMENT_SHA} (canonical lagging)" >>"$LOGFILE"
	fi
	return 0
}

#######################################
# Thin orchestrator for the large-file gate. Delegates label precheck,
# path extraction, per-target evaluation, gate application, and stale-label
# cleanup to the `_large_file_gate_*` helpers above. Byte-for-byte
# behaviourally equivalent to the pre-GH#18654 monolithic implementation.
#
# Arguments:
#   $1 - issue_number
#   $2 - repo_slug
#   $3 - issue_body
#   $4 - repo_path
#   $5 - force_recheck (optional, default "false"; t1998 re-eval bypass)
#
# Exit codes:
#   0 - gate applied or safely deferred (dispatch blocked)
#   1 - gate not applied (dispatch may proceed)
#######################################
_issue_targets_large_files() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_body="$3"
	local repo_path="$4"
	# t1998: force_recheck bypasses the skip-if-already-labeled short-circuit.
	# The normal dispatch path leaves this false (perf optimisation — no need
	# to re-run wc -l on an issue we just gated). The re-evaluation path in
	# pulse-triage.sh _reevaluate_simplification_labels() passes "true" so it
	# can detect when a previously-gated file has been simplified below
	# threshold and clear the label.
	local force_recheck="${5:-false}"
	# t2996: optional pre-fetched issue JSON containing `.labels` and `.title`.
	# When `dispatch_with_dedup` invokes this gate, the canonical bundle
	# already carries both fields; threading them through skips two
	# `gh issue view` calls (labels + title) per dispatch candidate.
	# Re-evaluation paths in pulse-triage.sh that may hold stale labels
	# omit this argument and fall back to a fresh fetch.
	local pre_fetched_json="${6:-}"

	[[ -n "$issue_body" ]] || return 1
	[[ -d "$repo_path" ]] || return 1

	local issue_labels=""
	local issue_labels_tokenized=""
	local simplification_gate_label="needs-simplification"
	issue_labels=$(_large_file_gate_issue_labels "$issue_number" "$repo_slug" "$pre_fetched_json")
	issue_labels_tokenized=",${issue_labels},"

	if [[ "$issue_labels_tokenized" == *",file-size-debt,"* ]] &&
		_large_file_gate_close_resolved_debt_issues "$issue_number" "$repo_slug" "$issue_body"; then
		return 0
	fi

	local _precheck_rc=0
	_large_file_gate_precheck_labels "$issue_number" "$repo_slug" "$issue_labels" "$force_recheck" || _precheck_rc=$?
	case "$_precheck_rc" in
	1) return 1 ;;
	2) return 0 ;;
	esac

	local all_paths
	all_paths=$(_large_file_gate_extract_paths "$issue_body")
	if [[ -z "$all_paths" ]]; then
		# t2170 Fix E (primary): No paths in body — if already labeled, auto-clear
		# (stale label from pre-Fix-A gate application that matched context-ref
		# backtick paths). Closes the gap for issues where Fix A now correctly
		# returns empty but the early-return prevented reaching the auto-clear
		# at lines 682-684. Empirical evidence: GH#19415 received a CLEARED
		# comment but the label persisted; 17 min of zero label events after
		# pulse restart confirmed the extractor fix worked but the stale label
		# required human intervention to clear.
		if [[ "$issue_labels_tokenized" == *",$simplification_gate_label,"* ]]; then
			_large_file_gate_clear_stale_label "$issue_number" "$repo_slug" || return 0
		fi
		return 1
	fi

	# t2713: Surgical-brief exemption — check before the per-target evaluation
	# loop. If the issue title has a task ID and the linked brief cites line
	# ranges for every extracted path, dispatch proceeds without a split.
	# t2996: title travels in pre_fetched_json when dispatch_with_dedup is
	# the caller; only fall back to a fresh fetch when the bundle is absent
	# (re-evaluation paths from pulse-triage.sh).
	local _surgical_title
	_surgical_title=$(_large_file_gate_issue_title "$issue_number" "$repo_slug" "$pre_fetched_json") || _surgical_title=""
	if _large_file_gate_check_surgical_brief \
		"$_surgical_title" "$all_paths" "$repo_path"; then
		echo "[pulse-wrapper] Large-file gate EXEMPTED for #${issue_number} (${repo_slug}): surgical brief with line ranges for ${_LFG_SURGICAL_EXEMPTED_FILES}" >>"$LOGFILE"
		if [[ "$issue_labels_tokenized" == *",$simplification_gate_label,"* ]]; then
			_large_file_gate_clear_stale_label "$issue_number" "$repo_slug" || return 0
		fi
		return 1
	fi

	# Canonical recovery is best-effort: use verified pinned blobs when lagging,
	# or defer unverifiable measurements without labels or debt-issue mutations.
	_large_file_gate_measure_verified_targets "$all_paths" "$repo_path" "$issue_number" "$repo_slug" || return 0

	if [[ "$_LFG_FOUND_LARGE" == "true" ]]; then
		# t2164: thread repo_path through so _large_file_gate_create_debt_issue
		# can verify recently-closed continuations actually reduced the file size.
		_large_file_gate_apply "$issue_number" "$repo_slug" "$_LFG_LARGE_FILES" "$_LFG_LARGE_FILE_PATHS" "$repo_path" "$force_recheck"
		return 0
	fi

	# If was_already_labeled but no large files found (e.g., all files now
	# excluded by skip pattern or simplified below threshold), auto-clear.
	if [[ "$issue_labels_tokenized" == *",$simplification_gate_label,"* ]]; then
		_large_file_gate_clear_stale_label "$issue_number" "$repo_slug" || return 0
	fi

	return 1
}
