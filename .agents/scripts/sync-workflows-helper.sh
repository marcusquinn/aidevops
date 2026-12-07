#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# sync-workflows-helper.sh — opt-in resync of framework workflows across registered repos.
#
# Phase 2 of workflow drift elimination (t2779, GH#20649).
# Partner to check-workflows-helper.sh (Phase 1, t2778). Reads classifications
# from the detector and, per repo, either installs or refreshes the canonical
# caller template at `.github/workflows/<name>.yml`.
#
# Currently managed workflows (synced by default):
#   - issue-sync.yml         (template: issue-sync-caller.yml)
#   - review-bot-gate.yml    (template: review-bot-gate-caller.yml, GH#20727)
#   - maintainer-gate.yml    (template: maintainer-gate-caller.yml, GH#21154)
#   - linked-issue-check.yml (template: linked-issue-check-caller.yml, GH#28844)
#   - issue-triage-gate.yml  (template: issue-triage-gate-caller.yml, GH#36905)
#
# Default mode is --dry-run. Pass --apply to actually write, commit, push, and
# open a PR in each target repo.
#
# Design invariants:
#   - Never touch the aidevops repo itself (CURRENT/SELF-CALLER is not drift).
#   - Each repo operation is isolated: its own branch, its own PR, its own
#     commit. No cross-repo atomicity assumed.
#   - Never push directly to main. Always via PR.
#   - Preserve intentional @ref pinning: if the repo's current caller pins a
#     specific ref and the new template's ref would change it, keep the repo's
#     choice unless --force-ref is set.
#   - Never mutate registered canonical checkouts. Reuse a matching caller-owned
#     linked worktree or create a fresh framework-owned linked worktree.
#   - Skip linked worktrees with uncommitted changes.
#
# Exit codes:
#   0  all targeted repos processed successfully (or no work needed)
#   1  one or more repos failed (check report for per-repo status)
#   2  config error (repos.json missing, jq unavailable, template missing,
#      check-workflows-helper.sh unavailable)

set -uo pipefail

SCRIPT_NAME="$(basename "$0")"
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=/dev/null
if [[ -f "$SELF_DIR/shared-constants.sh" ]]; then
	source "$SELF_DIR/shared-constants.sh"
fi

# shellcheck source=./scratch-worktree-helper.sh
source "$SELF_DIR/scratch-worktree-helper.sh"

# shellcheck source=./workflow-release-ref.sh
source "$SELF_DIR/workflow-release-ref.sh"

# GH#39830: the publisher and the merge gate share one exact-render decision.
# shellcheck source=./routine-pr-scope-lib.sh
source "$SELF_DIR/routine-pr-scope-lib.sh"

# shellcheck source=/dev/null
# gh wrappers inject signature footers and route around GraphQL rate limits.
# Mandatory — this script ships as part of aidevops so the wrappers are
# always available; a missing file indicates a broken install.
if [[ -f "$SELF_DIR/shared-gh-wrappers.sh" ]]; then
	source "$SELF_DIR/shared-gh-wrappers.sh"
else
	printf '[%s] WARN: shared-gh-wrappers.sh not found — PR creation will fail\n' \
		"$SCRIPT_NAME" >&2
fi

# Interpreted escapes — shared-constants.sh uses literal strings which printf
# prints verbatim. Override locally with ANSI-C quoted variants so printf
# emits actual control codes.
_C_GREEN=$'\033[0;32m'
_C_RED=$'\033[0;31m'
_C_YELLOW=$'\033[1;33m'
_C_BLUE=$'\033[0;34m'
_C_NC=$'\033[0m'

readonly REPOS_JSON="$HOME/.config/aidevops/repos.json"
readonly CHECK_HELPER="$SELF_DIR/check-workflows-helper.sh"
readonly MANAGED_BLOCK_HELPER="$SELF_DIR/managed-markdown-block-helper.py"
readonly CONTRIBUTING_POLICY_TEMPLATE_NAME="issue-first-pr-contributing.md"
readonly LINKED_ISSUE_WORKFLOW_NAME="linked-issue-check"
readonly METRICS_WORKFLOW_NAME="loc-badge"
# Workflows whose floating @main callers --pin-floating may migrate to a
# release SHA (uses: and aidevops_ref move together, GH#39416).
readonly PIN_FLOATING_WORKFLOWS="loc-badge issue-triage-gate"
# t19126: deterministic sync PRs opt into automated merge (GH#23238).
readonly SYNC_AUTO_MERGE_LABEL="allow-auto-merge"

# Known managed workflows — each entry is workflow_file:template_file.
# Mirrors _KNOWN_WORKFLOWS in check-workflows-helper.sh.
# GH#20727: review-bot-gate added.
# GH#21154: maintainer-gate added (layer-1 defense-in-depth propagation).
# GH#21877: loc-badge added (runner input parity).
# GH#28844: linked-issue-check added (external contribution visibility).
# GH#36905: issue-triage-gate added (creation-time external issue trust labels).
readonly _SYNC_KNOWN_WORKFLOWS=(
	"issue-sync.yml:issue-sync-caller.yml"
	"review-bot-gate.yml:review-bot-gate-caller.yml"
	"review-bot-gate-fork-review.yml:review-bot-gate-fork-review-caller.yml"
	"maintainer-gate.yml:maintainer-gate-caller.yml"
	"loc-badge.yml:loc-badge-caller.yml"
	"linked-issue-check.yml:linked-issue-check-caller.yml"
	"release-verify.yml:release-verify-caller.yml"
	"issue-triage-gate.yml:issue-triage-gate-caller.yml"
)

# Output mode constants.
readonly _STATUS_SKIPPED="SKIPPED"
readonly _STATUS_PLANNED="PLANNED"
readonly _STATUS_APPLIED="APPLIED"
readonly _STATUS_FAILED="FAILED"

# GH#39696: per-repo routine anchor giving headless sync PRs an issue identity.
readonly _SYNC_ANCHOR_KEY="sync-workflows"
readonly _SYNC_ANCHOR_TITLE="aidevops workflow sync (routine anchor)"
# GH#39793: PRs the merge gate can re-render byte-exactly carry this marker
# instead of an anchor reference (see routine-pr-scope-lib.sh).
readonly _SYNC_ROUTINE_MARKER="<!-- aidevops:routine-pr:sync-workflows -->"
readonly _SYNC_MARKER_IDENTITY="marker"
readonly _SYNC_BRANCH_PREFIX="chore/workflow-sync-"

# Classification labels (must match check-workflows-helper.sh).
readonly _CLASS_DRIFTED='DRIFTED/CALLER'
readonly _CLASS_NEEDS_MIGRATION='NEEDS-MIGRATION'
readonly _CLASS_CURRENT_CALLER='CURRENT/CALLER'
readonly _CLASS_DRIFTED_REUSABLE='DRIFTED/REUSABLE'
readonly _CLASS_NO_WORKFLOW='NO-WORKFLOW'
readonly _CLASS_LOCAL_ONLY='LOCAL-ONLY'

readonly _DEFAULT_WORKFLOW_REUSABLE_REPO="marcusquinn/aidevops"
readonly _DEFAULT_WORKFLOW_REUSABLE_REF="main"

# Canonical default branch name used in the template and as preflight fallback.
readonly _BRANCH_DEFAULT_NAME="main"


# shellcheck source=./sync-workflows-git.sh
source "$SELF_DIR/sync-workflows-git.sh"

# shellcheck source=./sync-workflows-classify.sh
source "$SELF_DIR/sync-workflows-classify.sh"

# shellcheck source=./sync-workflows-pr.sh
source "$SELF_DIR/sync-workflows-pr.sh"

_usage() {
	cat <<'EOF'

sync-workflows-helper.sh — resync drifted framework workflows (t2779, GH#20649)

Reads classifications from check-workflows-helper.sh and, per repo × workflow,
installs or refreshes the canonical caller template. Managed workflows include
issue-sync.yml, review-bot-gate.yml, maintainer-gate.yml, loc-badge.yml,
linked-issue-check.yml, release-verify.yml, and issue-triage-gate.yml.

Default is --dry-run. Pass --apply to write, commit, push, and open PRs.

Usage:
  sync-workflows-helper.sh [--apply] [--repo OWNER/REPO] [--workflow NAME]
                           [--install-missing] [--issue NUMBER]
                           [--force-ref | --pin-floating] [--ref REF] [--branch NAME] [--json]
  sync-workflows-helper.sh --help

Options:
  --apply           Actually perform the migration. Without this, only prints
                    what would happen (dry-run is the default for safety).
  --repo SLUG       Limit to a single repo. Example: --repo owner/repo.
  --workflow NAME   Limit to a single managed workflow.
  --install-missing Include NO-WORKFLOW rows. Requires --workflow and filters
                    out local-only, external-upstream, archived, inaccessible,
                    and non-ADMIN/non-MAINTAIN repositories.
  --issue NUMBER    Rollout task number for commit/PR traceability.
  --force-ref       Overwrite existing @ref pinning with the target ref (--ref,
                    else the repo's configured/default ref). Also selects
                    CURRENT callers whose pin differs, e.g. to bump @v3.9.0
                    after an upgrade. Without this, existing pins (@v3.9.0,
                    @<sha>) are preserved.
  --ref REF         Explicit @ref for new installs (default: the latest release
                    SHA with its tag as a comment, unless repos.json configures
                    workflow_reusable_ref).
  --pin-floating    Migrate only existing loc-badge / issue-triage-gate @main callers to the latest
                    release SHA. Requires --workflow loc-badge or issue-triage-gate. Preserves real
                    pins and registry workflow_reusable_ref overrides.
  --branch NAME     Branch name prefix (default: chore/workflow-sync-YYYYMMDD).
  --json            Emit one JSON object per repo × workflow describing outcome.
  -h, --help        Show this help.

Exit codes:
  0  no work needed OR all targets succeeded
  1  one or more repos failed
  2  config error

Examples:
  # See what would happen across all repos (all workflows):
  sync-workflows-helper.sh

  # Migrate review-bot-gate only for one repo:
  sync-workflows-helper.sh --apply --repo exampleorg/examplerepo --workflow review-bot-gate

  # Safely install one missing workflow across eligible managed repositories:
  sync-workflows-helper.sh --workflow linked-issue-check --install-missing

  # Migrate all drifted/needs-migration repos, pin to v3.9.0:
  sync-workflows-helper.sh --apply --ref @v3.9.0

  # Bump an existing issue-sync pin after an upgrade (dry-run first):
  sync-workflows-helper.sh --workflow issue-sync --force-ref --ref @v3.38.35

  # Migrate legacy metrics callers, preview first, then repeat with --apply:
  sync-workflows-helper.sh --workflow loc-badge --pin-floating

  # Post-release maintenance: resolve a release SHA and tag using
  # workflow_release_ref from workflow-release-ref.sh, then preview the bump:
  # sync-workflows-helper.sh --workflow loc-badge --force-ref --ref "$release_ref"
  # Review the plan (including intentional pins), then repeat with --apply.
  # This explicit operation avoids silently advancing operator-owned pins.

EOF
	return 0
}


# _render_sync_target <template> <target-repo> <effective-ref> <slug> <workflow-name> <workflow-file>
_render_sync_target() {
	local _template="$1"
	local _target_repo="$2"
	local _effective_ref="$3"
	local _slug="$4"
	local _workflow_name="$5"
	local _workflow_file="$6"
	local _content
	_content=$(_render_template_with_target \
		"$_template" "$_target_repo" "$_effective_ref" "$_workflow_name") || return 1
	local _runner_override
	_runner_override=$(_read_runner_field "$_slug")
	if [[ -z "$_runner_override" ]]; then
		_runner_override=$(_read_runner_from_file "$_workflow_file")
	fi
	if [[ -n "$_runner_override" ]]; then
		_content=$(_inject_runner_in_content "$_content" "$_runner_override")
	fi
	printf '%s\n' "$_content"
	return 0
}

# Resolve whether the refreshed checkout still needs a write. Emits the
# effective pre-write classification on success, or a complete result row when
# returning 1 (failure) or 2 (successful skip).
_resolve_refreshed_sync_status() {
	local _slug="$1"
	local _path="$2"
	local _prior_status="$3"
	local _workflow="$4"
	local _refreshed_status="$5"
	local _sync_contributing="$6"
	# Discovery can be stale: preserve a pin installed since initial inspection.
	if [[ "${_OPT_PIN_FLOATING:-0}" -eq 1 ]] && ! _is_floating_caller "$_slug" "$_workflow"; then
		printf '%s\t%s\t%s\trefreshed caller is not floating; no changes\n' \
			"$_slug" "$_refreshed_status" "$_STATUS_SKIPPED"
		return 2
	fi
	case "$_refreshed_status" in
	"$_CLASS_DRIFTED" | "$_CLASS_NEEDS_MIGRATION")
		printf '%s\n' "$_refreshed_status"
		return 0
		;;
	"$_CLASS_NO_WORKFLOW")
		if [[ "${_OPT_INSTALL_MISSING:-0}" -eq 1 ]]; then
			printf '%s\n' "$_refreshed_status"
			return 0
		fi
		printf '%s\t%s\t%s\tmissing workflow requires --install-missing\n' \
			"$_slug" "$_prior_status" "$_STATUS_SKIPPED"
		return 2
		;;
	"$_CLASS_CURRENT_CALLER")
		local _needs_sync=0
		_needs_runner_sync "$_slug" "$_workflow" && _needs_sync=1
		_needs_ref_bump "$_slug" "$_workflow" && _needs_sync=1
		if [[ "$_sync_contributing" -eq 1 ]]; then
			_contributing_policy_needs_sync "$_path"
			local _policy_check_rc=$?
			case "$_policy_check_rc" in
			0) _needs_sync=1 ;;
			1) ;;
			*)
				printf '%s\t%s\t%s\tCONTRIBUTING.md managed markers are malformed\n' \
					"$_slug" "$_prior_status" "$_STATUS_FAILED"
				return 1
				;;
			esac
		fi
		if [[ "$_needs_sync" -eq 1 ]]; then
			printf '%s\n' "$_refreshed_status"
			return 0
		fi
		printf '%s\t%s\t%s\trefreshed checkout is CURRENT/CALLER; no changes\n' \
			"$_slug" "$_prior_status" "$_STATUS_SKIPPED"
		# Defer this skip until workflow-only PR reconciliation has run.
		[[ "$_sync_contributing" -eq 0 ]] && return 3
		return 2
		;;
	*)
		printf '%s\t%s\t%s\tpost-refresh classification is %s; no workflow write attempted\n' \
			"$_slug" "$_prior_status" "$_STATUS_SKIPPED" "$_refreshed_status"
		return 2
		;;
	esac
}

# Serialize publication across clones sharing this user's installation. Atomic
# mkdir is portable to macOS; contention (including a stale lock after SIGKILL)
# fails closed rather than risking two publishers closing each other's PRs.
# The caller's subshell owns cleanup, including on ordinary failure and signals.
_sync_acquire_publication_lock() {
	local _slug="$1" _workflow="$2" _branch="$3"
	local _prefix="${_branch%????????}" _key
	[[ "$_branch" =~ -[0-9]{8}$ ]] || _prefix="$_branch"
	_key=$(printf '%s\n%s\n%s\n' "$(printf '%s' "$_slug" | tr '[:upper:]' '[:lower:]')" "$_workflow" "$_prefix" | git hash-object --stdin) || return 1
	local _root="${HOME}/.aidevops/.agent-workspace/locks/sync-workflows"
	mkdir -p "$_root" || return 1
	_sync_lock_dir="$_root/$_key.lock"
	mkdir "$_sync_lock_dir" 2>/dev/null || return 1
	return 0
}

# _sync_one_repo <slug> <path> <status> <template_path> <target_repo> <target_ref> <force_ref> <branch_name> <apply> <workflow_relpath>
# Emits a single-line summary; returns 0 on success, 1 on failure.
# workflow_relpath — path relative to repo root e.g. .github/workflows/review-bot-gate.yml
_sync_one_repo() (
	local _slug="$1"
	local _path="$2"
	local _status="$3"
	local _template="$4"
	local _target_repo="$5"
	local _target_ref="$6"
	local _force_ref="$7"
	local _branch_name="$8"
	local _apply="$9"
	local _workflow_relpath="${10:-.github/workflows/issue-sync.yml}"

	local _workflow="$_path/$_workflow_relpath"
	local _workflow_name
	_workflow_name=$(basename "$_workflow_relpath" .yml)
	local _sync_contributing=0
	[[ "$_workflow_name" == "$LINKED_ISSUE_WORKFLOW_NAME" ]] && _sync_contributing=1
	if [[ "$_apply" -eq 0 ]]; then
		local _effective_ref
		_effective_ref=$(_resolve_effective_ref "$_status" "$_workflow" "$_target_ref" "$_force_ref")
		_sync_dryrun_emit \
			"$_slug" "$_status" "$_effective_ref" "$_workflow_relpath" "$_sync_contributing" "$_workflow" "$_path"
		return 0
	fi

	local _sync_lock_dir=""
	if ! _sync_acquire_publication_lock "$_slug" "$_workflow_relpath" "$_branch_name"; then
		printf '%s\t%s\t%s\tpublication lock unavailable; retry after the active sync exits (remove stale lock only after verifying no publisher remains)\n' "$_slug" "$_status" "$_STATUS_FAILED"
		return 1
	fi
	trap 'rmdir "$_sync_lock_dir"' EXIT
	trap 'exit 1' HUP INT TERM

	_PREFLIGHT_DEFAULT_BRANCH="" _PREFLIGHT_REMOTE=""
	local _pf_rc
	_sync_preflight "$_slug" "$_path" "$_status"
	_pf_rc=$?
	if [[ "$_pf_rc" -ne 0 ]]; then
		# 1=failed (already emitted), 2=skipped (already emitted as SKIPPED).
		[[ "$_pf_rc" -eq 2 ]] && return 0
		return 1
	fi
	local _default_branch="$_PREFLIGHT_DEFAULT_BRANCH" _remote="$_PREFLIGHT_REMOTE" _refresh_output
	if ! _refresh_output=$(_sync_refresh_checkout \
		"$_slug" "$_path" "$_status" "$_remote" "$_default_branch" "$_branch_name"); then
		printf '%s\n' "$_refresh_output"
		return 1
	fi

	local _refreshed_status
	if ! _refreshed_status=$(_classify_after_refresh "$_slug" "$_workflow_name" "$_path"); then
		printf '%s\t%s\t%s\tpost-refresh classification failed\n' \
			"$_slug" "$_status" "$_STATUS_FAILED"
		return 1
	fi
	if [[ -z "$_refreshed_status" ]]; then
		printf '%s\t%s\t%s\tpost-refresh classification returned no row\n' \
			"$_slug" "$_status" "$_STATUS_FAILED"
		return 1
	fi

	local _status_resolution _status_rc
	_status_resolution=$(_resolve_refreshed_sync_status \
		"$_slug" "$_path" "$_status" "$_workflow" \
		"$_refreshed_status" "$_sync_contributing")
	_status_rc=$?
	if [[ "$_status_rc" -eq 2 ]]; then
		printf '%s\n' "$_status_resolution"
		return 0
	fi
	if [[ "$_status_rc" -ne 0 && "$_status_rc" -ne 3 ]]; then
		printf '%s\n' "$_status_resolution"
		return 1
	fi
	if [[ "$_status_rc" -eq 0 ]]; then
		_status="$_status_resolution"
	else
		_status="$_refreshed_status"
	fi

	local _effective_ref
	_effective_ref=$(_resolve_effective_ref "$_status" "$_workflow" "$_target_ref" "$_force_ref")
	local _target_content
	if ! _target_content=$(_render_sync_target "$_template" "$_target_repo" "$_effective_ref" "$_slug" "$_workflow_name" "$_workflow"); then
		printf '%s\t%s\t%s\ttemplate render failed\n' "$_slug" "$_status" "$_STATUS_FAILED"
		return 1
	fi

	# Rewrite branch filter to match downstream default branch (e.g. develop → develop).
	if [[ "$_default_branch" != "$_BRANCH_DEFAULT_NAME" ]]; then
		_target_content=$(_rewrite_content_branch_filter "$_target_content" "$_default_branch")
	fi

	local _identical_rc=0
	_sync_report_identical_pr "$_slug" "$_status" "$_branch_name" "$_workflow_relpath" "$_target_content" "$_sync_contributing" "$_default_branch" || _identical_rc=$?
	[[ "$_identical_rc" -eq 2 ]] && return 0
	[[ "$_identical_rc" -eq 0 ]] || return 1
	if [[ "$_status_rc" -eq 3 ]]; then
		printf '%s\n' "$_status_resolution"
		return 0
	fi

	_sync_publish_rendered "$_slug" "$_path" "$_status" "$_branch_name" "$_remote" \
		"$_default_branch" "$_effective_ref" "$_target_content" "$_workflow_relpath" "$_sync_contributing"
	return $?
)

# Publish a rendered target, treating a no-op as success.
_sync_publish_rendered() {
	local _slug="$1" _path="$2" _status="$3" _branch_name="$4" _remote="$5"
	local _default_branch="$6" _effective_ref="$7" _target_content="$8"
	local _workflow_relpath="$9" _sync_contributing="${10}"
	local _write_output _write_rc
	# GH#39696: resolve the PR identity before pushing; a pushed branch without
	# a PR would read as already current on the next run.
	local _anchor=""
	if _sync_marker_eligible "$_slug" "$_path" "$_branch_name" "$_default_branch" \
		"$_effective_ref" "$_workflow_relpath" "$_sync_contributing" "$_target_content" "$_remote"; then
		_anchor="$_SYNC_MARKER_IDENTITY"
	else
		_anchor=$(_sync_routine_anchor "$_slug" "$_status") || {
			printf '%s\n' "$_anchor"
			return 1
		}
	fi
	_write_output=$(_sync_write_commit_push \
		"$_slug" "$_path" "$_status" "$_branch_name" \
		"$_remote" "$_default_branch" "$_effective_ref" "$_target_content" \
		"$_workflow_relpath" "$_sync_contributing")
	_write_rc=$?
	if [[ "$_write_rc" -eq 2 ]]; then
		printf '%s\n' "$_write_output"
		return 0
	fi
	if [[ "$_write_rc" -ne 0 ]]; then
		printf '%s\n' "$_write_output"
		return 1
	fi

	# GH#39830: the anchor is never retired here. Headless runs that are not
	# gate-admissible still need it, and ensure-anchor only reuses an open
	# anchor, so retiring per marker PR would create a new issue per cycle.
	_sync_open_pr_and_warn \
		"$_slug" "$_path" "$_status" "$_branch_name" \
		"$_default_branch" "$_effective_ref" "$_workflow_relpath" "$_sync_contributing" "$_target_content" \
		"$_anchor"
	return $?
}

# Open the PR, then warn (never mutate) when the installed caller needs an
# Actions event policy. Args match _sync_open_pr plus the rendered content,
# then the optional routine anchor.
_sync_open_pr_and_warn() {
	local _slug="$1"
	local _path="$2"
	local _status="$3"
	local _branch_name="$4"
	local _default_branch="$5"
	local _effective_ref="$6"
	local _workflow_relpath="$7"
	local _sync_contributing="$8"
	local _content="$9"
	local _anchor="${10:-}"
	local _open_rc=0
	_sync_open_pr "$_slug" "$_path" "$_status" "$_branch_name" "$_default_branch" \
		"$_effective_ref" "$_workflow_relpath" "$_sync_contributing" "$_anchor" || _open_rc=$?
	if [[ "$_open_rc" -eq 0 ]]; then
		_warn_event_policy_uncovered "$_slug" "$_content"
	fi
	return "$_open_rc"
}

# Warn-only: a caller template that uses pull_request_target stops running in
# public repositories from 2026-12-02 unless an Actions event policy allows it.
# Never mutates settings; prints the apply command for the repository owner.
_warn_event_policy_uncovered() {
	local _slug="$1"
	local _content="$2"
	local _helper="${SCRIPT_DIR:-$(dirname "${BASH_SOURCE[0]}")}/actions-event-policy-helper.sh"
	local _out="" _rc=0
	grep -q 'pull_request_target' <<<"$_content" || return 0
	[[ -x "$_helper" ]] || return 0
	_out=$("$_helper" status --repo "$_slug" 2>/dev/null) || _rc=$?
	# Not applicable (private/internal) is silent; a public repo whose caller is
	# not yet on the default branch is reported as "no workflows" and still needs
	# the policy once this PR merges.
	if [[ "$_rc" -eq 1 ]] || { [[ "$_rc" -eq 0 ]] && grep -q 'no pull_request_target workflows' <<<"$_out"; }; then
		_warn "$_slug: pull_request_target gates need an Actions event policy (blocked by default from 2026-12-02). After merge run: ${_helper} apply --repo ${_slug}"
	elif [[ "$_rc" -eq 2 ]]; then
		_warn "$_slug: could not verify the pull_request_target Actions event policy. Run: ${_helper} status --repo ${_slug}"
	fi
	return 0
}

# ─── Main ───────────────────────────────────────────────────────────────────

# ─── Arg Parsing & Output ───────────────────────────────────────────────────

# _parse_args "$@"  → sets package-level _OPT_* variables.
_parse_args() {
	_OPT_APPLY=0
	_OPT_FILTER_SLUG=""
	_OPT_FILTER_WORKFLOW=""
	_OPT_INSTALL_MISSING=0
	_OPT_ISSUE=""
	_OPT_FORCE_REF=0
	_OPT_PIN_FLOATING=0
	_OPT_TARGET_REF=""
	_OPT_BRANCH_NAME=""
	_OPT_JSON=0
	while (($# > 0)); do
		local _opt="$1"
		case "$_opt" in
		--apply) _OPT_APPLY=1; shift ;;
		--repo) _OPT_FILTER_SLUG="${2:-}"; shift 2 || _die "--repo requires an argument" ;;
		--workflow) _OPT_FILTER_WORKFLOW="${2:-}"; shift 2 || _die "--workflow requires an argument" ;;
		--install-missing) _OPT_INSTALL_MISSING=1; shift ;;
		--issue)
			_OPT_ISSUE="${2:-}"
			[[ "$_OPT_ISSUE" =~ ^[0-9]+$ ]] || _die "--issue requires a numeric issue number"
			shift 2 ;;
		--force-ref) _OPT_FORCE_REF=1; shift ;;
		--pin-floating) _OPT_PIN_FLOATING=1; shift ;;
		--ref)
			_OPT_TARGET_REF="${2:-}"
			[[ -z "$_OPT_TARGET_REF" ]] && _die "--ref requires an argument"
			[[ "$_OPT_TARGET_REF" != @* ]] && _OPT_TARGET_REF="@$_OPT_TARGET_REF"
			shift 2 ;;
		--branch) _OPT_BRANCH_NAME="${2:-}"; shift 2 || _die "--branch requires an argument" ;;
		--json) _OPT_JSON=1; shift ;;
		-h | --help) _usage; exit 0 ;;
		*) _die "unknown option: $_opt" ;;
		esac
	done
	if [[ "$_OPT_INSTALL_MISSING" -eq 1 && -z "$_OPT_FILTER_WORKFLOW" ]]; then
		_die "--install-missing requires an explicit --workflow filter"
	fi
	if [[ "$_OPT_PIN_FLOATING" -eq 1 ]]; then
		_is_pin_floating_workflow "$_OPT_FILTER_WORKFLOW" || _die "--pin-floating requires --workflow loc-badge or issue-triage-gate"
		[[ "$_OPT_FORCE_REF" -eq 0 && "$_OPT_INSTALL_MISSING" -eq 0 && -z "$_OPT_TARGET_REF" ]] ||
			_die "--pin-floating cannot be combined with --force-ref, --install-missing or --ref"
	fi
	return 0
}

# _print_result_row <json> <target_ref> <branch> <result_tsv>
_print_result_row() {
	local _json="$1"
	local _target_ref="$2"
	local _branch_name="$3"
	local _result="$4"
	local _r_slug _r_status _r_outcome _r_detail
	IFS=$'\t' read -r _r_slug _r_status _r_outcome _r_detail <<<"$_result"
	if [[ "$_json" -eq 1 ]]; then
		jq -cn --arg slug "$_r_slug" --arg status "$_r_status" \
			--arg outcome "$_r_outcome" --arg detail "$_r_detail" \
			--arg ref "$_target_ref" --arg branch "$_branch_name" \
			'{slug:$slug, classification:$status, outcome:$outcome, detail:$detail, ref:$ref, branch:$branch}'
		return 0
	fi
	local _colour="$_C_BLUE"
	case "$_r_outcome" in
	"$_STATUS_APPLIED") _colour="$_C_GREEN" ;;
	"$_STATUS_FAILED") _colour="$_C_RED" ;;
	"$_STATUS_SKIPPED") _colour="$_C_YELLOW" ;;
	esac
	printf '  %-40s %-20s %s%-10s%s %s\n' \
		"$_r_slug" "$_r_status" "$_colour" "$_r_outcome" "$_C_NC" "$_r_detail"
	return 0
}

# _process_rows <tsv> → iterates, resolves per-workflow template, calls _sync_one_repo.
# TSV columns: slug\tpath\tstatus\tworkflow_name\tinstall_skip_reason
# Returns the number of failures (0 if all ok).
_process_rows() {
	local _tsv="$1"
	local _any_failed=0
	local _slug _path _status _workflow_name _install_skip_reason
	while IFS=$'\t' read -r _slug _path _status _workflow_name _install_skip_reason; do
		[[ -z "$_slug" ]] && continue
		# Never touch aidevops itself (defence in depth; Phase 1 also emits
		# CURRENT/SELF-CALLER).
		[[ "$_slug" == "marcusquinn/aidevops" ]] && continue
		if [[ -n "$_install_skip_reason" ]]; then
			local _skip_result="${_slug}"$'\t'"${_status}"$'\t'"${_STATUS_SKIPPED}"$'\t'"eligibility: ${_install_skip_reason}"
			_COUNT_SKIPPED=$((_COUNT_SKIPPED + 1))
			case "$_install_skip_reason" in
			local-only) _COUNT_SKIP_LOCAL=$((_COUNT_SKIP_LOCAL + 1)) ;;
			external-upstream) _COUNT_SKIP_UPSTREAM=$((_COUNT_SKIP_UPSTREAM + 1)) ;;
			archived) _COUNT_SKIP_ARCHIVED=$((_COUNT_SKIP_ARCHIVED + 1)) ;;
			inaccessible | registry-entry-missing) _COUNT_SKIP_INACCESSIBLE=$((_COUNT_SKIP_INACCESSIBLE + 1)) ;;
			insufficient-permission) _COUNT_SKIP_PERMISSION=$((_COUNT_SKIP_PERMISSION + 1)) ;;
			esac
			_print_result_row "$_OPT_JSON" "${_OPT_TARGET_REF:-@${_DEFAULT_WORKFLOW_REUSABLE_REF}}" \
				"$_OPT_BRANCH_NAME" "$_skip_result"
			continue
		fi
		if [[ "$_OPT_APPLY" -eq 1 ]]; then
			local _safe_path
			if ! _safe_path=$(_prepare_apply_worktree "$_slug" "$_path" "$_OPT_BRANCH_NAME"); then
				local _prepare_result="${_slug}"$'\t'"${_status}"$'\t'"${_STATUS_FAILED}"$'\t'"safe linked worktree preparation failed"
				_any_failed=1
				_print_result_row "$_OPT_JSON" "${_OPT_TARGET_REF:-@${_DEFAULT_WORKFLOW_REUSABLE_REF}}" \
					"$_OPT_BRANCH_NAME" "$_prepare_result"
				continue
			fi
			_path="$_safe_path"
		fi

		# Resolve the template for this workflow.
		# _workflow_name is the short name (e.g. "issue-sync" or "review-bot-gate").
		# Map it to the template filename.
		local _workflow_file="${_workflow_name}.yml"
		local _template_file="${_workflow_name}-caller.yml"
		local _workflow_relpath=".github/workflows/${_workflow_file}"
		local _template=""
		if ! _template=$(_resolve_canonical_template "$_template_file"); then
			_warn "$_slug: cannot resolve template for workflow '${_workflow_name}' — skipping"
			continue
		fi
		local _target_repo
		_target_repo=$(_workflow_reusable_repo_for_slug "$_slug")

		local _result _effective_ref _target_ref_arg
		if ! _target_ref_arg=$(_sync_target_ref_for_slug "$_slug" "$_status" "$_workflow_name"); then
			_warn "$_slug: cannot resolve target release SHA"
			_any_failed=1
			continue
		fi
		_effective_ref=$(_resolve_effective_ref \
			"$_status" "$_path/$_workflow_relpath" "$_target_ref_arg" "$_OPT_FORCE_REF")
		if [[ "$_target_repo" != "$_DEFAULT_WORKFLOW_REUSABLE_REPO" ]] && \
			_workflow_fetches_framework_helpers "$_workflow_name" && \
			! _mirror_supports_helper_provenance "$_target_repo" "$_workflow_name" "$_effective_ref"; then
			_result="${_slug}"$'\t'"${_status}"$'\t'"${_STATUS_FAILED}"$'\t'"configured mirror must be registered and updated at ${_effective_ref} before caller sync"
			_any_failed=1
			_print_result_row "$_OPT_JSON" "$_target_ref_arg" "$_OPT_BRANCH_NAME" "$_result"
			continue
		fi
		if _result=$(_sync_one_repo \
			"$_slug" "$_path" "$_status" "$_template" \
			"$_target_repo" "$_target_ref_arg" "$_OPT_FORCE_REF" "$_OPT_BRANCH_NAME" "$_OPT_APPLY" \
			"$_workflow_relpath"); then
			:
		else
			_any_failed=1
		fi

		case "$(printf '%s' "$_result" | awk -F'\t' '{print $3}')" in
		"$_STATUS_APPLIED") ((_COUNT_APPLIED++)) ;;
		"$_STATUS_PLANNED") ((_COUNT_PLANNED++)) ;;
		"$_STATUS_SKIPPED") ((_COUNT_SKIPPED++)) ;;
		esac
		_print_result_row "$_OPT_JSON" "$_target_ref_arg" "$_OPT_BRANCH_NAME" "$_result"
	done <<<"$_tsv"
	return "$_any_failed"
}

# _print_header_footer <phase: header|footer> <apply>
_print_header_footer() {
	local _phase="$1"
	local _apply="$2"
	if [[ "$_OPT_JSON" -eq 1 ]]; then
		return 0
	fi
	if [[ "$_phase" == "header" ]]; then
		printf '\n'
		printf '  %-40s %-20s %-10s %s\n' "REPO" "CLASSIFICATION" "ACTION" "DETAIL"
		printf '  %s\n' "──────────────────────────────────────────────────────────────────────────────────"
		return 0
	fi
	printf '\n'
	if [[ "$_apply" -eq 0 ]]; then
		_info "dry-run: $_COUNT_PLANNED planned, $_COUNT_SKIPPED skipped. Re-run with --apply to migrate."
	else
		_info "applied: $_COUNT_APPLIED; skipped: $_COUNT_SKIPPED."
	fi
	if [[ "$_OPT_INSTALL_MISSING" -eq 1 ]]; then
		_info "eligibility skips: local-only=$_COUNT_SKIP_LOCAL, external-upstream=$_COUNT_SKIP_UPSTREAM, archived=$_COUNT_SKIP_ARCHIVED, inaccessible=$_COUNT_SKIP_INACCESSIBLE, insufficient-permission=$_COUNT_SKIP_PERMISSION."
	fi
	printf '\n'
	return 0
}

main() {
	_parse_args "$@"

	# Preconditions.
	[[ -f "$REPOS_JSON" ]] || _die "repos.json not found at $REPOS_JSON — aidevops may not be initialised"
	command -v jq >/dev/null 2>&1 || _die "jq required — install via Homebrew/apt"
	[[ -x "$CHECK_HELPER" ]] || _die "check-workflows-helper.sh not found or not executable at $CHECK_HELPER"
	command -v python3 >/dev/null 2>&1 || _die "python3 required for managed CONTRIBUTING.md blocks"
	[[ -f "$MANAGED_BLOCK_HELPER" ]] || _die "managed Markdown block helper missing at $MANAGED_BLOCK_HELPER"
	_resolve_contributing_policy_template >/dev/null || \
		_die "issue-first CONTRIBUTING.md policy template is unavailable"

	if [[ -z "$_OPT_BRANCH_NAME" ]]; then
		_OPT_BRANCH_NAME="chore/workflow-sync-$(date +%Y%m%d)"
	fi

	local _tsv
	if ! _tsv=$(_list_actionable_repos "$_OPT_FILTER_SLUG" "$_OPT_FILTER_WORKFLOW"); then
		_die "check-workflows-helper.sh failed — cannot classify repos"
	fi
	if [[ -z "$_tsv" ]]; then
		_info "no actionable repos/workflows (all CURRENT or NO-WORKFLOW)."
		return 0
	fi

	_COUNT_APPLIED=0
	_COUNT_PLANNED=0
	_COUNT_SKIPPED=0
	_COUNT_SKIP_LOCAL=0
	_COUNT_SKIP_UPSTREAM=0
	_COUNT_SKIP_ARCHIVED=0
	_COUNT_SKIP_INACCESSIBLE=0
	_COUNT_SKIP_PERMISSION=0

	_print_header_footer "header" "$_OPT_APPLY"
	local _any_failed=0
	_process_rows "$_tsv" || _any_failed=1
	_print_header_footer "footer" "$_OPT_APPLY"

	return "$_any_failed"
}

main "$@"
