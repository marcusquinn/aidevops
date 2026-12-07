#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Sync Workflows -- Template resolution and classification
# =============================================================================
# Canonical template lookup, rendering, ref/runner drift detection and actionable-repo listing.
#
# Sourced by sync-workflows-helper.sh; not intended for direct execution.
# Relies on constants and globals defined by the orchestrator.
#
# Part of aidevops framework: https://aidevops.sh
# pipe-early-exit-check:disable -- pure move of legacy code (GH#41812); fix pipes in a separate change

# Include guard
[[ -n "${_SYNC_WORKFLOWS_CLASSIFY_LIB_LOADED:-}" ]] && return 0
_SYNC_WORKFLOWS_CLASSIFY_LIB_LOADED=1

# ─── Template Resolution ────────────────────────────────────────────────────

# _resolve_canonical_template <template_filename>
# e.g. _resolve_canonical_template "review-bot-gate-caller.yml"
_resolve_canonical_template() {
	local _template_filename="$1"
	local _candidates=(
		"$HOME/.aidevops/agents/templates/workflows/${_template_filename}"
		"$SELF_DIR/../templates/workflows/${_template_filename}"
	)
	local _path
	for _path in "${_candidates[@]}"; do
		if [[ -f "$_path" ]]; then
			printf '%s\n' "$_path"
			return 0
		fi
	done
	return 1
}

_resolve_contributing_policy_template() {
	local _candidates=(
		"$HOME/.aidevops/agents/templates/${CONTRIBUTING_POLICY_TEMPLATE_NAME}"
		"$SELF_DIR/../templates/${CONTRIBUTING_POLICY_TEMPLATE_NAME}"
	)
	local _path
	for _path in "${_candidates[@]}"; do
		if [[ -f "$_path" ]]; then
			printf '%s\n' "$_path"
			return 0
		fi
	done
	return 1
}

# Extract the @ref token from a caller YAML's `uses:` line, e.g. "@main",
# "@v3.9.0", "@<sha>". Empty on failure. Only executable lines count:
# templates carry commented pinning examples (`#   uses: ...@<40-char-sha>`)
# that must never be mistaken for the live caller ref (GH#34268).
_extract_ref_pin() {
	local _file="$1"
	[[ -f "$_file" ]] || return 0
	grep -oE '^[[:space:]]*uses:[[:space:]]*[^[:space:]]+@[^[:space:]]+' "$_file" 2>/dev/null |
		head -1 | sed -E 's|.*@([^[:space:]]+)$|@\1|'
	return 0
}

# Return success only for reusable workflows that fetch framework helpers from
# the configured aidevops repository. Self-contained workflows must not inherit
# helper provenance inputs merely because they expose an aidevops_ref input for
# API consistency.
_workflow_fetches_framework_helpers() {
	local _workflow_name="$1"
	case "$_workflow_name" in
	issue-sync | review-bot-gate | review-bot-gate-fork-review | loc-badge | issue-triage-gate) return 0 ;;
	*) return 1 ;;
	esac
}

# Render the caller template with a target reusable repo/ref, writing to stdout.
_render_template_with_target() {
	local _template="$1"
	local _repo="$2"
	local _ref="$3"
	local _workflow_name="$4"
	# Escape sed replacement special chars (&, |) before interpolation.
	local _repo_escaped _ref_escaped
	_repo_escaped=$(_escape_sed_replacement "$_repo")
	_ref_escaped=$(_escape_sed_replacement "${_ref#@}")
	# Template ships with `marcusquinn/aidevops@main` by default; rewrite the
	# executable `uses:` target and any managed comment/reference path so
	# sync-generated org-owned callers are byte-comparable by check-workflows.
	# The @ref rewrite is anchored to executable `uses:` lines so commented
	# pinning examples keep their placeholders (GH#34268).
	local _rendered
	_rendered=$(sed -E \
		-e 's|^([[:space:]]*uses:[[:space:]]*)marcusquinn/aidevops(/\.github/workflows/[^@[:space:]]+)@[^[:space:]]+|\1'"$_repo_escaped"'\2@'"$_ref_escaped"'|' \
		-e 's|marcusquinn/aidevops(/\.github/workflows/[^[:space:]]+)|'"$_repo_escaped"'\1|g' \
		-e 's|^(      aidevops_ref:).*$|\1 '"$_ref_escaped"'|' \
		"$_template")
	# Helper-bearing reusable workflows must bind helper checkout provenance to
	# the configured mirror. Self-contained workflows keep their original caller
	# contract even when they expose an aidevops_ref input for API consistency.
	if [[ "$_repo" != "$_DEFAULT_WORKFLOW_REUSABLE_REPO" ]] && \
		_workflow_fetches_framework_helpers "$_workflow_name"; then
		printf '%s\n' "$_rendered" | grep -qE '^      aidevops_ref:' || return 1
		_rendered=$(printf '%s\n' "$_rendered" | sed -E \
			's|^(      aidevops_ref:.*)$|      aidevops_repository: '"$_repo_escaped"'\n\1|'
		)
		_rendered=$(_inject_mirror_read_secret "$_rendered")
	fi
	printf '%s\n' "$_rendered"
	return 0
}

_inject_mirror_read_secret() {
	local _content="$1"
	local _secret_blocks _read_tokens
	_secret_blocks=$(printf '%s\n' "$_content" | grep -cE '^    secrets:( inherit)?$' || true)
	_read_tokens=$(printf '%s\n' "$_content" | grep -cE '^      AIDEVOPS_READ_TOKEN:' || true)
	if ((_secret_blocks > 0 && _read_tokens >= _secret_blocks)); then
		printf '%s\n' "$_content"
		return 0
	fi
	if printf '%s\n' "$_content" | grep -qE '^    secrets: inherit$'; then
		printf '%s\n' "$_content" | sed -E \
			's|^    secrets: inherit$|    secrets:\
      AIDEVOPS_READ_TOKEN: ${{ secrets.AIDEVOPS_READ_TOKEN }}|'
	else
		printf '%s\n' "$_content" | sed -E \
			's|^    secrets:$|    secrets:\
      AIDEVOPS_READ_TOKEN: ${{ secrets.AIDEVOPS_READ_TOKEN }}|'
	fi
	return 0
}

_mirror_supports_helper_provenance() {
	local _repo="$1"
	local _workflow_name="$2"
	local _ref="$3"
	local _path _reusable_path _reusable_content
	local -a _reusable_paths
	# YAML release comments are display metadata, not part of the Git object name.
	_ref="${_ref%% #*}"
	_path=$(jq -r --arg s "$_repo" \
		'.initialized_repos[]? | select(.slug == $s) | .path // empty' \
		"$REPOS_JSON" 2>/dev/null | head -n 1)
	[[ -n "$_path" ]] || return 1
	git -C "$_path" rev-parse --git-dir >/dev/null 2>&1 || return 1
	_reusable_paths=(".github/workflows/${_workflow_name}-reusable.yml")
	if [[ "$_workflow_name" == "issue-sync" ]]; then
		_reusable_paths+=(".github/workflows/issue-sync-artifact-maintenance-reusable.yml")
	fi
	for _reusable_path in "${_reusable_paths[@]}"; do
		_reusable_content=$(git -C "$_path" show "${_ref#@}:${_reusable_path}" 2>/dev/null) || return 1
		grep -qE '^      aidevops_repository:' <<<"$_reusable_content" || return 1
		grep -qE '^      AIDEVOPS_READ_TOKEN:' <<<"$_reusable_content" || return 1
	done
	return 0
}

# Rewrite `branches: [main]` → `branches: [<default_branch>]` in caller YAML content.
# No-op when default branch is `main`. Emits rewritten content on stdout.
# Used after preflight resolves the downstream default branch.
_rewrite_content_branch_filter() {
	local _content="$1"
	local _branch="$2"
	if [[ "$_branch" == "$_BRANCH_DEFAULT_NAME" ]]; then
		printf '%s\n' "$_content"
		return 0
	fi
	local _branch_escaped
	_branch_escaped=$(printf '%s' "$_branch" | sed 's/[&|/]/\\&/g')
	printf '%s\n' "$_content" | \
		sed -E "s|^([[:space:]]+branches:) \[${_BRANCH_DEFAULT_NAME}\]$|\1 [${_branch_escaped}]|"
	return 0
}

# ─── Runner Override Injection ──────────────────────────────────────────────

_read_workflow_reusable_field() {
	local _slug="$1"
	local _field="$2"
	jq -r --arg s "$_slug" --arg f "$_field" '
		([.initialized_repos[]? | select(.slug == $s) | .[$f] // empty] | first // "") as $repo_value
		| if $repo_value != "" then $repo_value else (.[$f] // empty) end
	' "$REPOS_JSON" 2>/dev/null
	return 0
}

_workflow_reusable_repo_for_slug() {
	local _slug="$1"
	local _repo
	_repo=$(_read_workflow_reusable_field "$_slug" "workflow_reusable_repo")
	[[ -z "$_repo" ]] && _repo="$_DEFAULT_WORKFLOW_REUSABLE_REPO"
	_validate_reusable_repo "$_repo"
	printf '%s\n' "$_repo"
	return 0
}

_workflow_reusable_ref_for_slug() {
	local _slug="$1"
	local _ref
	_ref=$(_read_workflow_reusable_field "$_slug" "workflow_reusable_ref")
	[[ -z "$_ref" ]] && _ref="$_DEFAULT_WORKFLOW_REUSABLE_REF"
	_ref=$(_normalise_reusable_ref "$_ref")
	_validate_reusable_ref "$_ref"
	printf '%s\n' "$_ref"
	return 0
}

# _sync_target_ref_for_slug <slug> — the "@ref" a sync writes for this repo:
# an explicit --ref wins, otherwise the repos.json/default reusable ref.
# Fresh installs of any managed caller (and --pin-floating loc-badge
# migrations) without a configured ref pin the latest release SHA, so repos
# enforcing hash-pinned actions do not fail on a new @main caller (GH#39085).
_sync_target_ref_for_slug() {
	local _slug="$1"
	local _status="${2:-}" _workflow_name="${3:-}"
	local _ref
	if [[ -n "${_OPT_TARGET_REF:-}" ]]; then
		_ref="${_OPT_TARGET_REF#@}"
	elif [[ ( "$_status" == "NO-WORKFLOW" || ( "${_OPT_PIN_FLOATING:-0}" -eq 1 && -n "$_workflow_name" ) ) &&
		-n "$_workflow_name" && -z "$(_read_workflow_reusable_field "$_slug" "workflow_reusable_ref")" ]]; then
		local _repo
		_repo=$(_workflow_reusable_repo_for_slug "$_slug") || return 1
		_ref=$(workflow_release_ref "$_repo") || return 1
	else
		_ref=$(_workflow_reusable_ref_for_slug "$_slug") || return 1
	fi
	printf '@%s\n' "$_ref"
	return 0
}

# _is_pin_floating_workflow <name> — success when --pin-floating supports it.
_is_pin_floating_workflow() {
	local _name="$1"
	local _w
	for _w in $PIN_FLOATING_WORKFLOWS; do
		[[ "$_name" == "$_w" ]] && return 0
	done
	return 1
}

# Select only unconfigured legacy floating callers, never intentional pins.
_is_floating_caller() {
	local _slug="$1"
	local _workflow_file="$2"
	local _repo _pin _helper_ref _wf_name
	_wf_name=$(basename "$_workflow_file" .yml)
	_is_pin_floating_workflow "$_wf_name" || return 1
	[[ -z "$(_read_workflow_reusable_field "$_slug" "workflow_reusable_ref")" ]] || return 1
	[[ -f "$_workflow_file" ]] || return 1
	_repo=$(_workflow_reusable_repo_for_slug "$_slug") || return 1
	# Match the configured reusable workflow, not an unrelated job's first ref.
	_pin=$(awk -v target="${_repo}/.github/workflows/${_wf_name}-reusable.yml@" '
		$1 == "uses:" && index($2, target) == 1 {
			print substr($2, length(target) + 1)
		}
	' "$_workflow_file")
	[[ "$_pin" == "$_BRANCH_DEFAULT_NAME" ]] || return 1
	# A floating workflow must not overwrite an intentional helper pin.
	_helper_ref=$(sed -nE 's|^      aidevops_ref:[[:space:]]*([^[:space:]]+).*$|\1|p' "$_workflow_file")
	[[ "$_helper_ref" == "$_pin" ]] || return 1
	return 0
}

# _needs_ref_bump <slug> <workflow_file>
# check-workflows classifies callers modulo @ref, so a pinned caller whose
# pin lags the requested ref is CURRENT/CALLER and was never actionable
# (GH#34095). With explicit --force-ref, a pin that differs from the target
# ref makes the row actionable; without it, pins stay an operator choice.
_needs_ref_bump() {
	local _slug="$1"
	local _workflow_file="$2"
	local _pin _target
	if [[ "${_OPT_PIN_FLOATING:-0}" -eq 1 ]]; then
		_is_floating_caller "$_slug" "$_workflow_file" || return 1
		return 0
	fi
	[[ "${_OPT_FORCE_REF:-0}" -eq 1 && -f "$_workflow_file" ]] || return 1
	_pin=$(_extract_ref_pin "$_workflow_file")
	[[ -n "$_pin" ]] || return 1
	_target=$(_sync_target_ref_for_slug "$_slug") || return 1
	# Release annotations are display metadata, not part of the ref token.
	_target="${_target%%[[:space:]]*}"
	[[ "$_pin" != "$_target" ]] || return 1
	return 0
}

# _read_runner_field <slug>
# Reads the optional "runner" field for a slug from repos.json.
# Emits the runner label on stdout, or nothing if the field is absent.
_read_runner_field() {
	local _slug="$1"
	jq -r --arg s "$_slug" \
		'.initialized_repos[]? | select(.slug == $s) | .runner // empty' \
		"$REPOS_JSON" 2>/dev/null
	return 0
}

# _inject_runner_in_content <content> <runner_label>
# Injects `runner: <label>` into the caller template's `with:` block.
#   - If the template already has a `    with:` block, appends runner as the
#     first key inside it (so it survives further key additions).
#   - If no `    with:` block exists, inserts one after the `    uses:` line.
# Emits the modified content on stdout.
_inject_runner_in_content() {
	local _content="$1"
	local _runner="$2"
	local _runner_escaped
	_runner_escaped=$(printf '%s' "$_runner" | sed 's/[&|/]/\\&/g')

	# Does the template already have a `    with:` block?
	if printf '%s\n' "$_content" | grep -qE '^    with:$'; then
		# Append runner as the first entry inside the existing with: block.
		printf '%s\n' "$_content" | \
			sed -E "s|^(    with:)$|\\1\n      runner: ${_runner_escaped}|"
	else
		# No with: block — inject one after the uses: line.
		printf '%s\n' "$_content" | \
			sed -E "s|^(    uses:[[:space:]]*[^[:space:]]+/\.github/workflows/.+)$|\\1\n    with:\n      runner: ${_runner_escaped}|"
	fi
	return 0
}

# _read_runner_from_file <workflow_file>
# Extracts the existing `      runner: <value>` value from a caller workflow.
# Emits the runner string on stdout, or empty if the line is absent or the
# file is unreadable. Mirrors the 6-space indent that `_inject_runner_in_content`
# writes and that `_normalize_wf_for_compare` strips.
_read_runner_from_file() {
	local _file="$1"
	[[ -r "$_file" ]] || return 0
	sed -nE 's|^      runner: (.+)$|\1|p' "$_file" | head -n 1
	return 0
}

# _needs_runner_sync <slug> <workflow_file>
# Returns 0 (true) when the on-disk runner does not match the repos.json
# `runner` field for this slug — i.e. the runner needs to be added or changed
# by `--apply`. An absent registry runner has no opinion: keep the caller's
# choice. Returns 1 (false) when no registry override needs applying.
#
# This is the gap the comparator deliberately leaves: `_normalize_wf_for_compare`
# strips `runner:` lines before byte-comparison so a runner-only change does
# not flag a repo as DRIFTED/CALLER. Sync must detect runner drift separately
# (GH#21897); without this check, `--apply` skips repos that picked up a new
# `runner` field after the workflow was already in canonical caller shape.
_needs_runner_sync() {
	local _slug="$1"
	local _workflow_file="$2"
	local _expected _actual
	_expected=$(_read_runner_field "$_slug")
	[[ -n "$_expected" ]] || return 1
	_actual=$(_read_runner_from_file "$_workflow_file")
	if [[ "$_expected" != "$_actual" ]]; then
		return 0
	fi
	return 1
}

# Returns 0 when the issue-first managed block needs an update, 1 when current,
# and 2 when the target/template is malformed or unavailable.
_contributing_policy_needs_sync() {
	local _repo_path="$1"
	local _template
	_template=$(_resolve_contributing_policy_template) || return 2
	[[ -f "$MANAGED_BLOCK_HELPER" ]] || return 2
	command -v python3 >/dev/null 2>&1 || return 2
	python3 "$MANAGED_BLOCK_HELPER" check \
		--file "$_repo_path/CONTRIBUTING.md" \
		--template "$_template" >/dev/null 2>&1
	local _check_rc=$?
	case "$_check_rc" in
	0) return 1 ;;
	1) return 0 ;;
	*) return 2 ;;
	esac
}

# Emits an empty line for eligible repositories or a stable skip reason.
_installation_skip_reason() {
	local _slug="$1"
	local _workflow="${2:-}"
	local _path="${3:-}"
	local _registry_flags
	_registry_flags=$(jq -r --arg slug "$_slug" '
		.initialized_repos[]?
		| select(.slug == $slug)
		| [(.local_only // false), (.contributed // false), (.role // "")]
		| @tsv
	' "$REPOS_JSON" 2>/dev/null | head -n 1)
	if [[ -z "$_registry_flags" ]]; then
		printf 'registry-entry-missing\n'
		return 0
	fi

	local _local_only _contributed _role
	IFS=$'\t' read -r _local_only _contributed _role <<<"$_registry_flags"
	if [[ "$_local_only" == "true" ]]; then
		printf 'local-only\n'
		return 0
	fi
	if [[ "$_contributed" == "true" || "$_role" == "contributor" ]]; then
		printf 'external-upstream\n'
		return 0
	fi
	if [[ "$_workflow" == "$METRICS_WORKFLOW_NAME" ]] && jq -e --arg slug "$_slug" '
		.initialized_repos[]? | select(.slug == $slug)
		| (.badges == false) or ((.mirror_upstream | type) == "string")
	' "$REPOS_JSON" >/dev/null 2>&1; then
		printf 'badges-opt-out-or-upstream-mirror\n'
		return 0
	fi
	if ! command -v gh >/dev/null 2>&1; then
		printf 'inaccessible\n'
		return 0
	fi

	local _repo_json
	_repo_json=$(gh api "repos/${_slug}" 2>/dev/null) || {
		printf 'inaccessible\n'
		return 0
	}
	if ! jq -e 'type == "object"' >/dev/null 2>&1 <<<"$_repo_json"; then
		printf 'inaccessible\n'
		return 0
	fi
	if jq -e '.archived == true' >/dev/null 2>&1 <<<"$_repo_json"; then
		printf 'archived\n'
		return 0
	fi
	if jq -e '(.permissions.admin == true) or (.permissions.maintain == true)' \
		>/dev/null 2>&1 <<<"$_repo_json"; then
		if [[ "$_workflow" == "release-verify" ]]; then
			local _remote="" _remote_url=""
			_remote=$(_resolve_github_remote "$_path" "$_slug") || _remote=""
			_remote_url=$(git -C "$_path" remote get-url "$_remote" 2>/dev/null || true)
			if ! _github_slug_from_remote_url "$_remote_url" >/dev/null; then
				printf 'unsupported-forge\n'
				return 0
			fi
			local _actions_json=""
			_actions_json=$(gh api "repos/${_slug}/actions/permissions" 2>/dev/null) || {
				printf 'actions-unavailable\n'
				return 0
			}
			if ! jq -e '.enabled == true' >/dev/null 2>&1 <<<"$_actions_json"; then
				printf 'actions-disabled\n'
				return 0
			fi
		fi
		printf '\n'
		return 0
	fi
	printf 'insufficient-permission\n'
	return 0
}

# GH#36421: a stale local clone can report NO-WORKFLOW while its upstream
# already carries a floating caller. Inspect the upstream blob (existing refs
# only, no network) so --pin-floating can reach apply-time reclassification.
_upstream_is_floating_caller() {
	local _slug="$1"
	local _path="$2"
	local _workflow="$3"
	local _upstream="$4"
	local _tmp_dir="" _rc=1
	[[ -n "$_upstream" && "$_upstream" != "unknown" ]] || return 1
	_tmp_dir=$(mktemp -d) || return 1
	if git -C "$_path" show "${_upstream}:.github/workflows/${_workflow}.yml" \
		>"${_tmp_dir}/${_workflow}.yml" 2>/dev/null &&
		_is_floating_caller "$_slug" "${_tmp_dir}/${_workflow}.yml"; then
		_rc=0
	fi
	rm -rf "$_tmp_dir"
	return "$_rc"
}

_emit_actionable_row() {
	local _slug="$1"
	local _path="$2"
	local _class="$3"
	local _workflow="$4"
	local _upstream="${5:-}"
	local _skip_reason=""
	if [[ "${_OPT_PIN_FLOATING:-0}" -eq 1 ]]; then
		if [[ "$_class" == "$_CLASS_NO_WORKFLOW" ]]; then
			_upstream_is_floating_caller "$_slug" "$_path" "$_workflow" "$_upstream" || return 0
		else
			_is_floating_caller "$_slug" "$_path/.github/workflows/${_workflow}.yml" || return 0
		fi
	fi
	if [[ "${_OPT_INSTALL_MISSING:-0}" -eq 1 || "$_workflow" == "$METRICS_WORKFLOW_NAME" ]]; then
		if [[ "$_class" == "$_CLASS_LOCAL_ONLY" ]]; then
			_skip_reason="local-only"
		else
			_skip_reason=$(_installation_skip_reason "$_slug" "$_workflow" "$_path")
		fi
	fi
	printf '%s\t%s\t%s\t%s\t%s\n' \
		"$_slug" "$_path" "$_class" "$_workflow" "$_skip_reason"
	return 0
}

# ─── Classification Ingestion ───────────────────────────────────────────────

# Invoke check-workflows-helper.sh --json and filter to actionable rows.
# Emits TSV: slug\tpath\tstatus\tworkflow\tinstall-skip-reason
# _list_actionable_repos <filter_slug> [filter_workflow]
_list_actionable_repos() {
	local _filter_slug="$1"
	local _filter_workflow="${2:-}"
	local _check_args=(--json)
	[[ -n "$_filter_slug" ]] && _check_args+=(--repo "$_filter_slug")
	[[ -n "$_filter_workflow" ]] && _check_args+=(--workflow "$_filter_workflow")

	# check-workflows-helper.sh exits 1 when actionable rows exist — that is
	# precisely when we have work to do. Capture output regardless of exit.
	local _json
	_json=$("$CHECK_HELPER" "${_check_args[@]}" 2>/dev/null || true)
	if [[ -z "$_json" ]]; then
		return 1
	fi

	# Step 1 — drift and migration rows are always actionable. NO-WORKFLOW and
	# LOCAL-ONLY rows enter only through the narrow --install-missing path,
	# except that --pin-floating admits stale (behind/diverged) NO-WORKFLOW
	# rows whose upstream blob is a floating caller (GH#36421).
	local _candidate_rows
	_candidate_rows=$(printf '%s\n' "$_json" | jq -r \
		--arg drifted "$_CLASS_DRIFTED" \
		--arg needs "$_CLASS_NEEDS_MIGRATION" \
		--arg missing "$_CLASS_NO_WORKFLOW" \
		--arg local "$_CLASS_LOCAL_ONLY" \
		--argjson install "${_OPT_INSTALL_MISSING:-0}" \
		--argjson pin "${_OPT_PIN_FLOATING:-0}" \
		'select(
			(.classification == $drifted)
			or (.classification == $needs)
			or (($install == 1) and (
				(.classification == $missing) or (.classification == $local)
			))
			or (($pin == 1) and (.classification == $missing)
				and ((.evidence.freshness // "") as $f | $f == "behind" or $f == "diverged"))
		)
		| [.slug, .path, .classification, (.workflow // ""), (.evidence.upstream // "")] | @tsv' 2>/dev/null)
	local _row_slug _row_path _row_class _row_workflow _row_upstream
	while IFS=$'\t' read -r _row_slug _row_path _row_class _row_workflow _row_upstream; do
		[[ -z "$_row_slug" ]] && continue
		_emit_actionable_row "$_row_slug" "$_row_path" "$_row_class" "$_row_workflow" "$_row_upstream"
	done <<<"$_candidate_rows"

	# Step 2 — CURRENT/CALLER rows whose `runner:` value drifted from
	# `repos.json` (GH#21897). The comparator strips `runner:` before byte-
	# matching so a runner add/change/remove never raises DRIFTED, and the
	# Step 1 filter would skip these repos forever. Post-filter through
	# `_needs_runner_sync` against the on-disk file and emit only the
	# subset where the runner actually needs to change.
	local _wf_file _needs_sync
	while IFS=$'\t' read -r _row_slug _row_path _row_class _row_workflow; do
		[[ -z "$_row_slug" ]] && continue
		# `.workflow` is the short name (e.g. "issue-sync"); reconstruct path.
		_wf_file="$_row_path/.github/workflows/${_row_workflow}.yml"
		_needs_sync=0
		_needs_runner_sync "$_row_slug" "$_wf_file" && _needs_sync=1
		_needs_ref_bump "$_row_slug" "$_wf_file" && _needs_sync=1
		# Apply must revisit workflow-only callers to repair partial supersession.
		if [[ "${_OPT_APPLY:-0}" -eq 1 && "$_row_workflow" != "$LINKED_ISSUE_WORKFLOW_NAME" ]]; then
			_needs_sync=1
		fi
		if [[ "$_row_workflow" == "$LINKED_ISSUE_WORKFLOW_NAME" ]]; then
			_contributing_policy_needs_sync "$_row_path" && _needs_sync=1
			[[ "$?" -eq 2 ]] && _needs_sync=1
		fi
		if [[ "$_needs_sync" -eq 1 ]]; then
			_emit_actionable_row "$_row_slug" "$_row_path" "$_row_class" "$_row_workflow"
		fi
	done < <(printf '%s\n' "$_json" | jq -r \
		--arg current "$_CLASS_CURRENT_CALLER" \
		'select(.classification == $current)
			| [.slug, .path, .classification, (.workflow // "")] | @tsv' 2>/dev/null)

	return 0
}

# _classify_after_refresh <slug> <workflow> <worktree-path>
# Reuses check-workflows as the single classifier after apply refreshes a repo.
_classify_after_refresh() {
	local _slug="$1"
	local _workflow="$2"
	local _path="$3"
	local _json
	_json=$(AIDEVOPS_WORKFLOW_REPO_ROOT="$_path" \
		"$CHECK_HELPER" --json --repo "$_slug" --workflow "$_workflow" 2>/dev/null || true)
	if [[ -z "$_json" ]]; then
		return 1
	fi
	printf '%s\n' "$_json" | jq -r --arg slug "$_slug" \
		'select(.slug == $slug) | .classification' 2>/dev/null | head -n 1
	return 0
}
