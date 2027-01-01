#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Manual single-issue dispatch CLI (t2835, GH#20882)
# =============================================================================
# Dispatches a single GitHub issue as a headless worker without going through
# the full pulse cycle. Useful for:
#   - Smoke-testing newly-filed issues
#   - Debugging dispatch failures (model selection, dedup, prompt shape)
#   - Validating brief worker-readiness before committing pulse capacity
#
# Subcommands:
#   dispatch <issue_number> <owner/repo> [--model <id>] [--dry-run] [--no-ceremony]
#   Normal routing uses the issue's tier:simple, tier:standard, or tier:thinking
#   label. --model is an advanced compatibility override for exact model IDs.
#   status <issue_number> <owner/repo>
#   help
#
# Design choice: this helper does NOT call dispatch_with_dedup directly.
# Instead, it duplicates the launch logic with a subset of the safety gates
# (is-assigned + has-open-pr + parent-task + state checks). Rationale:
#   1. dispatch_with_dedup runs 9+ gates including post-claim infrastructure
#      (claim comments, large-file gate, predispatch validators). For a
#      smoke-test those gates are over-the-top and harder to debug.
#   2. Sourcing pulse-dispatch-core.sh pulls in 20+ transitive dependencies.
#      A self-contained CLI is faster to invoke and easier to reason about.
#   3. Acceptable duplication: the worker prompt is intentionally minimal
#      (`/full-loop Implement issue #N (<url>)`) — the headless-runtime-lib
#      automatically appends HEADLESS_CONTINUATION_CONTRACT_V6 when it sees
#      `/full-loop` in the prompt, so the contract stays in sync without
#      duplicating the template here.
#
# Exit codes:
#   0  Worker dispatched (or skipped: already claimed / clear dry-run)
#   1  Validation failure (issue not found, parent-task, unregistered or
#      missing canonical repo path, existing worker/protected draft or other
#      linked PR evidence — also under --dry-run, etc.)
#   2  Invalid subcommand or missing required arg
#   75 Dedup or PR-evidence guard is uncertain; recovery checkpoint persisted
#
# Part of aidevops framework: https://aidevops.sh

set -euo pipefail

# Resolve script dir (canonicalise symlinks) — same pattern as pulse-wrapper.sh
_DSI_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source dependencies (order matters: shared-constants first, then GH wrappers).
# shared-constants.sh also sources shared-worktree-registry.sh when present,
# which defines register_worktree for the manual dispatch precreated worktree.
# NOTE: dispatch-dedup-helper.sh is NOT sourced — it has no source guard and
# would execute its main() with our $@. We invoke it as an external command
# instead via _DSI_DEDUP_HELPER below.
# shellcheck source=./shared-constants.sh
# shellcheck disable=SC1091
source "${_DSI_SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=./shared-gh-wrappers.sh
# shellcheck disable=SC1091
source "${_DSI_SCRIPT_DIR}/shared-gh-wrappers.sh"
# shellcheck source=./pulse-dispatch-core.sh
# shellcheck disable=SC1091
source "${_DSI_SCRIPT_DIR}/pulse-dispatch-core.sh"
# shellcheck source=./runner-capability-helper.sh
# shellcheck disable=SC1091
source "${_DSI_SCRIPT_DIR}/runner-capability-helper.sh"

# Paths
_DSI_LOG_DIR="${HOME}/.aidevops/logs"
_DSI_HEADLESS="${_DSI_SCRIPT_DIR}/headless-runtime-helper.sh"
_DSI_LEDGER_HELPER="${_DSI_SCRIPT_DIR}/dispatch-ledger-helper.sh"
_DSI_WORKTREE_HELPER="${_DSI_SCRIPT_DIR}/worktree-helper.sh"
_DSI_DEDUP_HELPER="${_DSI_SCRIPT_DIR}/dispatch-dedup-helper.sh"
_DSI_CLAIM_HELPER="${_DSI_SCRIPT_DIR}/dispatch-claim-helper.sh"
_DSI_VALIDATOR_HELPER="${_DSI_SCRIPT_DIR}/pre-dispatch-validator-helper.sh"
_DSI_BACKOFF_HELPER="${_DSI_SCRIPT_DIR}/dispatch-backoff-helper.sh"
_DSI_APPROVAL_HELPER="${_DSI_SCRIPT_DIR}/approval-helper.sh"
_DSI_TOKEN_HELPER="${_DSI_SCRIPT_DIR}/worker-token-helper.sh"
_DSI_ASKPASS_HELPER="${_DSI_SCRIPT_DIR}/github-auth-askpass.sh"
_DSI_DISPATCH_BASE_BRANCH=""
_DSI_STATE_RECOVERING="recovering"
_DSI_STATE_BLOCKED="blocked"
_DSI_STATE_CLEAR="clear"
_DSI_STATE_ERROR="error"
_DSI_UNKNOWN_VALUE="<unknown>"
_DSI_JSON_TRUE="true"
_DSI_VERIFIED="VERIFIED"
_DSI_DEFAULT_CANARY_TIMEOUT_SECONDS=180
_DSI_READY_PREPARATION_ALLOWANCE_SECONDS=60
# Manual preparation before launch: worktree, credentials, conversation lock.
_DSI_PRELAUNCH_PREPARATION_SECONDS=600
# Claim/lease marker field carrying the dispatch lease identity (GH#34901).
_DSI_LEASE_FIELD="lease_token"
_DSI_LEASE_ID=""
_DSI_LEASE_DEVICE=""
# One canonical attempt per manual dispatch, shared by the prelaunch lease and
# the worker's ready/terminal leases (GH#36005; mirrors _dlw_begin_prelaunch).
_DSI_ATTEMPT_ID=""
_DSI_CLAIM_WON=0
_DSI_PRELAUNCH_CLEANUP_ARMED=0
_DSI_PRELAUNCH_ISSUE=""
_DSI_PRELAUNCH_REPO=""
_DSI_PRELAUNCH_LOGIN=""
_DSI_RESUME_MODE=0
# 1 when the worktree is an enrolled managed generation (GH#35295).
_DSI_MANAGED_WORKTREE=0
_DSI_RESUME_SESSION=""
_DSI_RESUME_REQUEST=""
# Last shared PR-evidence lookup (GH#35616): clear|blocked|recovering|error|skipped.
_DSI_PR_EVIDENCE_STATE="skipped"
_DSI_PR_EVIDENCE_RC=0
_DSI_PR_EVIDENCE_RESULT=""

_dsi_gh_read() {
	local rc=0
	if declare -F _gh_with_timeout >/dev/null 2>&1; then
		_gh_with_timeout read "$@" || rc=$?
	else
		"$@" || rc=$?
	fi
	return "$rc"
}
_DSI_CLAIM_COMMENT_ID=""
_DSI_TARGET_JSON=""
_DSI_GIT_AUTH_TOKEN_FILE=""
_DSI_GIT_AUTH_EXPECTED_ORIGIN=""
_DSI_GIT_AUTHOR_NAME=""
_DSI_GIT_AUTHOR_EMAIL=""
_DSI_LAST_LAUNCH_LOG=""
_DSI_LAST_LAUNCH_PID=""
_DSI_LAST_DETACHED_WORKER_PID=""

# Colors (guarded — don't collide with shared-constants)
[[ -z "${_DSI_GREEN+x}" ]] && _DSI_GREEN='\033[0;32m'
[[ -z "${_DSI_BLUE+x}" ]] && _DSI_BLUE='\033[0;34m'
[[ -z "${_DSI_YELLOW+x}" ]] && _DSI_YELLOW='\033[1;33m'
[[ -z "${_DSI_RED+x}" ]] && _DSI_RED='\033[0;31m'
[[ -z "${_DSI_NC+x}" ]] && _DSI_NC='\033[0m'

_dsi_info() {
	local _msg="$1"
	printf '%b[INFO]%b %s\n' "$_DSI_BLUE" "$_DSI_NC" "$_msg"
	return 0
}

_dsi_ok() {
	local _msg="$1"
	printf '%b[OK]%b %s\n' "$_DSI_GREEN" "$_DSI_NC" "$_msg"
	return 0
}

_dsi_warn() {
	local _msg="$1"
	printf '%b[WARN]%b %s\n' "$_DSI_YELLOW" "$_DSI_NC" "$_msg" >&2
	return 0
}

_dsi_err() {
	local _msg="$1"
	printf '%b[ERROR]%b %s\n' "$_DSI_RED" "$_DSI_NC" "$_msg" >&2
	return 0
}

# Issue validation and signed permission gates share the CLI's initialized state.
# shellcheck source=./dispatch-single-issue-policy.sh
# shellcheck disable=SC1091 # sibling library resolved at runtime
source "${_DSI_SCRIPT_DIR}/dispatch-single-issue-policy.sh"

#######################################
# Resolve model + tier for dispatch.
# Priority order (mirrors pulse-model-routing.sh::resolve_dispatch_model_for_labels):
#   1. Explicit --model CLI flag (operator intent, always wins)
#   2. Tier labels: tier:thinking, tier:standard, tier:simple
#   3. Default tier: standard
#
# Runtime routing maps the selected workload tier to an available model and
# provider reasoning level. Labels never pin a concrete model.
#
# Args:
#   $1 - labels CSV
#   $2 - --model override (may be empty)
# Sets: _DSI_TIER (simple|standard|thinking), _DSI_SELECTED_MODEL (full model id or empty)
#######################################
_dsi_resolve_model() {
	local labels_csv="$1"
	local model_override="$2"

	# Explicit --model CLI flag takes highest priority (operator intent).
	# Infer tier from the model string for display purposes only.
	if [[ -n "$model_override" ]]; then
		_DSI_SELECTED_MODEL="$model_override"
		case "$model_override" in
		*opus*) _DSI_TIER="thinking" ;;
		*haiku* | *terra*) _DSI_TIER="simple" ;;
		*) _DSI_TIER="standard" ;;
		esac
		return 0
	fi

	# Default tier: standard. Labels below may override.
	_DSI_TIER="standard"
	_DSI_SELECTED_MODEL=""

	# Normalise labels to lowercase for case-insensitive matching
	# (mirrors _resolve_worker_tier in pulse-dispatch-core.sh).
	local labels_lower
	labels_lower=$(printf '%s' "$labels_csv" | tr '[:upper:]' '[:lower:]')
	local needle=",${labels_lower},"

	if [[ "$needle" == *",tier:thinking,"* ]]; then
		_DSI_TIER="thinking"
		return 0
	fi

	# Remaining tier labels (standard is already the default; only simple changes it)
	if [[ "$needle" == *",tier:simple,"* ]]; then
		_DSI_TIER="simple"
	fi

	return 0
}

#######################################
# Pre-create the worker worktree. Sets _DSI_WORKTREE_PATH and _DSI_WORKTREE_BRANCH.
# Args:
#   $1 - issue number, $2 - repo slug
# Returns: 0 success, 1 failure (worktree creation failed after all retries)
#######################################
_dsi_create_worktree() {
	local issue_number="$1"
	local repo_slug="$2"
	local repo_path
	repo_path=$(_dsi_repo_path_for_slug "$repo_slug") || repo_path=""
	if [[ -z "$repo_path" || ! -d "$repo_path" ]]; then
		_dsi_err "Cannot resolve local repo path for ${repo_slug}; check ~/.config/aidevops/repos.json"
		return 1
	fi
	local ts
	ts=$(date -u +%Y%m%d-%H%M%S)
	local branch="feature/auto-${ts}-gh${issue_number}"
	local dispatch_base_ref=""
	dispatch_base_ref=$(_dsi_dispatch_base_ref "$repo_slug" "$repo_path")
	_DSI_DISPATCH_BASE_BRANCH=$(_dsi_branch_from_ref "$dispatch_base_ref")

	local attempt max_attempts
	max_attempts=3
	# GH#35295: select the lifetime backend before creating the generation,
	# exactly as Pulse does; systemd hosts enroll a managed generation.
	_dsi_set_launch_provenance "$issue_number" "$repo_slug"
	_dlw_managed_creation_env || return 1

	# Retry loop: handles .git/config lock contention under concurrent creation
	# (GH#21469). git cleans up partial state on a failed add, so retrying the
	# same branch name is safe. Backoff: 0.5s after attempt 1, 1s after attempt 2.
	for attempt in 1 2 3; do
		# worktree-helper.sh add: outputs creation messages to stderr; the
		# branch name is what we passed in.
		if (cd "$repo_path" && AIDEVOPS_SKIP_AUTO_CLAIM=1 env "${_DLW_MANAGED_CREATE_ENV[@]}" "$_DSI_WORKTREE_HELPER" add "$branch" \
			--base "$dispatch_base_ref" --issue "$issue_number") >&2; then
			# Query git for the actual worktree path. worktree-helper.sh uses its
			# own slug logic (lowercases, parent dir from get_repo_root) — recomputing
			# that here is fragile. Read it back from `git worktree list` instead.
			# Awk inlined to one line to avoid tripping the positional-ratchet (its
			# single-quote-strip is line-local; multi-line awk scripts get false-positives).
			_DSI_WORKTREE_PATH=$(git -C "$repo_path" worktree list --porcelain | awk -v b="$branch" '/^worktree / {p=$0;sub(/^worktree /,"",p)} !found && $0 == "branch refs/heads/" b {print p; found=1}')
			_DSI_WORKTREE_BRANCH="$branch"
			if [[ -n "$_DSI_WORKTREE_PATH" && -d "$_DSI_WORKTREE_PATH" ]]; then
				if declare -F register_worktree >/dev/null; then
					# GH#43068: transient pre-creation hold; launch admits the worker run.
					if ! register_worktree "$_DSI_WORKTREE_PATH" "$_DSI_WORKTREE_BRANCH" \
						--task "$issue_number" \
						--session "dispatch-precreate-${issue_number}" --no-lifecycle-admit; then
						_dsi_err "Worktree ownership registration failed; dispatch is unsafe"
						return 1
					fi
				else
					_dsi_err "Worktree registry helper unavailable; dispatch is unsafe"
					return 1
				fi
				local bind_mode="created-legacy"
				[[ -z "$_DLW_MANAGED_CREATE_MODE" ]] || bind_mode="created-managed"
				_dsi_bind_worktree_lifetime "$issue_number" "$repo_slug" "$bind_mode"
				return $?
			fi
			_dsi_warn "Worktree path unresolvable after add (attempt ${attempt}/${max_attempts}, branch=${branch})"
		else
			_dsi_warn "worktree-helper.sh add failed (attempt ${attempt}/${max_attempts}, possible .git/config lock, branch=${branch})"
		fi
		if [[ "$attempt" -eq 1 ]]; then sleep 0.5
		elif [[ "$attempt" -eq 2 ]]; then sleep 1
		fi
	done

	_dsi_err "Failed to create worktree for branch ${branch} after ${max_attempts} attempts"
	_dsi_info "  Inspect: git worktree list --porcelain | grep -A1 ${branch}"
	return 1
}

#######################################
# Classify this launcher's trigger for managed provenance (GH#35295). Only an
# interactive terminal outside headless/unit contexts counts as a manual
# trigger; automated callers of this CLI record unknown, never a human.
# No actor identity is recorded. Args: $1 issue, $2 repo slug
#######################################
_dsi_set_launch_provenance() {
	local issue_number="$1"
	local repo_slug="$2"
	_DLW_LAUNCH_ENTRYPOINT="dispatch-single-issue"
	_DLW_LAUNCH_TASK="$issue_number"
	_DLW_LAUNCH_REPO="$repo_slug"
	_DLW_LAUNCH_TRIGGER="unknown"
	_DLW_LAUNCH_TRIGGER_EVIDENCE="none"
	if [[ -t 0 && -t 2 && -z "${HEADLESS:-}${FULL_LOOP_HEADLESS:-}${INVOCATION_ID:-}${CI:-}" &&
		"${AIDEVOPS_HEADLESS:-false}" != "$_DSI_JSON_TRUE" && "${AIDEVOPS_SESSION_ORIGIN:-}" != "worker" ]]; then
		_DLW_LAUNCH_TRIGGER="manual"
		_DLW_LAUNCH_TRIGGER_EVIDENCE="interactive-terminal"
	fi
	return 0
}

#######################################
# Bind the prepared worktree to its lifetime contract before launch.
# Args: $1 issue, $2 repo slug,
#       $3 created-managed | created-legacy | resume
# Sets _DSI_MANAGED_WORKTREE and _DLW_WORKTREE_GENERATION.
# Returns 0 when launch may proceed; 1 refuses. A managed generation is never
# downgraded to an unmanaged launch, and a sealed one is never reopened.
#######################################
_dsi_bind_worktree_lifetime() {
	local issue_number="$1"
	local repo_slug="$2"
	local mode="$3"
	local class="" backend=""
	_DSI_MANAGED_WORKTREE=0
	_DLW_WORKTREE_GENERATION=""
	# The backend chose legacy before creation: nothing was enrolled.
	[[ "$mode" != "created-legacy" ]] || return 0
	if ! class=$(_dlw_classify_reuse_candidate "$_DSI_WORKTREE_PATH" "$issue_number" "$repo_slug"); then
		_dsi_err "Managed lifetime evidence unavailable for ${_DSI_WORKTREE_PATH}; refusing launch (source retained)"
		return 1
	fi
	case "$class" in
	managed\ *)
		backend=$(_dlw_select_worker_backend) || backend=""
		if [[ "$backend" != "systemd" ]]; then
			_dsi_err "Enrolled managed worktree requires the systemd worker backend; refusing unmanaged launch"
			return 1
		fi
		_DLW_WORKTREE_GENERATION="${class#managed }"
		_DSI_MANAGED_WORKTREE=1
		return 0
		;;
	legacy)
		if [[ "$mode" == "created-managed" ]]; then
			_dsi_err "Managed enrollment missing for new worktree ${_DSI_WORKTREE_PATH}; refusing unmanaged launch (source retained)"
			return 1
		fi
		_dsi_info "Legacy unenrolled worktree: using the legacy detached backend (no managed lifetime receipt)"
		return 0
		;;
	sealed) _dsi_err "Worktree generation is sealed and never reopened; let cleanup archive it, then dispatch a new generation" ;;
	*) _dsi_err "Worktree is enrolled for a different task; refusing reuse" ;;
	esac
	return 1
}

#######################################
# Launch through the shared managed launcher (reserve -> systemd service ->
# bind-exec), the same admission path Pulse uses. Never falls back to nohup.
# Args: $1 worker_log, $2 issue, $3 worktree, $4.. worker command (no --detach)
# Stdout: worker PID (the unit's MainPID)
#######################################
_dsi_launch_managed_worker() {
	local worker_log="$1"
	local issue_number="$2"
	local worktree_path="$3"
	shift 3
	local worker_pid=""
	# Shared launcher diagnostics land beside the worker output.
	local LOGFILE="$worker_log"
	# Readiness contract shared with headless --detach: this file is the
	# runtime log because the service appends worker output here.
	printf '[INFO] Detaching worker (log: %s)\n' "$worker_log" >>"$worker_log"
	if ! worker_pid=$(_DLW_MANAGED_WORKTREE=1 _DLW_WORKTREE_PATH="$worktree_path" \
		_dlw_launch_systemd_worker "$worker_log" "$issue_number" "$@"); then
		_dsi_err "Managed worker admission failed; no unmanaged fallback was started"
		_dsi_info "  Launcher log: ${worker_log}"
		return 1
	fi
	printf '[INFO] Dispatched PID: %s backend=systemd-managed\n' "$worker_pid" >>"$worker_log"
	printf '%s\n' "$worker_pid"
	return 0
}

#######################################
# Return the branch component from a local/remote ref.
# Args: $1 - branch or ref (develop, origin/develop, refs/heads/develop)
# Outputs: branch name
#######################################
_dsi_branch_from_ref() {
	local ref="$1"
	ref="${ref#refs/remotes/origin/}"
	ref="${ref#refs/heads/}"
	ref="${ref#origin/}"
	printf '%s' "$ref"
	return 0
}

#######################################
# Resolve the branch that should seed manual dispatch worktrees.
# Prefers explicit env overrides and repo integration-branch policy, then
# falls back to origin/HEAD through _dsi_default_branch.
# Args: $1 - repo slug, $2 - local repo path
# Outputs: branch name
#######################################
_dsi_dispatch_base_branch() {
	local repo_slug="$1"
	local repo_path="$2"
	local base_branch="${AIDEVOPS_DISPATCH_BASE_BRANCH:-${DISPATCH_REPO_PR_BASE_BRANCH:-${AIDEVOPS_PR_BASE_BRANCH:-}}}"

	if [[ -z "$base_branch" && -n "$repo_path" && -f "${repo_path}/.aidevops.json" ]] && command -v jq >/dev/null 2>&1; then
		base_branch=$(jq -r '.dispatch_base_branch // .dispatch_base // .pr_base_branch // .pr_target_branch // .base_branch // empty' \
			"${repo_path}/.aidevops.json" 2>/dev/null | sed -n '1p') || base_branch=""
	fi

	local repos_json="${AIDEVOPS_REPOS_FILE:-${HOME}/.config/aidevops/repos.json}"
	if [[ -z "$base_branch" && -n "$repo_slug" && -f "$repos_json" ]] && command -v jq >/dev/null 2>&1; then
		base_branch=$(jq -r --arg slug "$repo_slug" '
			.initialized_repos[]?
			| select((.slug // "") == $slug and (.local_only // false) == false)
			| .dispatch_base_branch // .dispatch_base // .pr_base_branch // .pr_target_branch // .base_branch // empty
		' "$repos_json" 2>/dev/null | sed -n '1p') || base_branch=""
	fi

	if [[ -z "$base_branch" ]]; then
		base_branch=$(_dsi_default_branch "$repo_path")
	fi

	_dsi_branch_from_ref "$base_branch"
	return 0
}

#######################################
# Resolve the exact base ref passed to worktree-helper.sh add --base.
# Args: $1 - repo slug, $2 - local repo path
# Outputs: git ref suitable for git worktree add
#######################################
_dsi_dispatch_base_ref() {
	local repo_slug="$1"
	local repo_path="$2"
	local base_ref="${AIDEVOPS_DISPATCH_BASE_REF:-${AIDEVOPS_WORKTREE_BASE:-}}"

	if [[ -n "$base_ref" ]]; then
		printf '%s' "$base_ref"
		return 0
	fi

	printf 'origin/%s' "$(_dsi_dispatch_base_branch "$repo_slug" "$repo_path")"
	return 0
}

#######################################
# Resolve repo's default branch (cached per call). Falls back to "main".
#######################################
_dsi_default_branch() {
	local repo_path="$1"
	local b
	b=$(git -C "$repo_path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@' || true)
	echo "${b:-main}"
	return 0
}

#######################################
# Resolve a repo slug to its registered canonical local path.
# Args: $1 - repo slug (owner/repo)
# Outputs: canonical path, if registered
#######################################
_dsi_repo_path_for_slug() {
	local repo_slug="$1"
	local repos_file="${AIDEVOPS_REPOS_FILE:-$HOME/.config/aidevops/repos.json}"
	[[ -n "$repo_slug" && -f "$repos_file" ]] || return 1
	jq -r --arg slug "$repo_slug" '
		.initialized_repos[]?
		| select((.slug // "") == $slug and (.local_only // false) == false)
		| .path
	' "$repos_file" 2>/dev/null | sed -n '1p'
	return 0
}

#######################################
# Classify the registered canonical path prerequisite (GH#34003). Kept distinct
# from fresh issue-metadata failures so an unregistered or moved checkout is
# never reported as metadata_unreadable. Never registers or mutates anything.
# Args: $1 - resolved repo path (may be empty)
# Outputs: repo_unregistered | repo_path_missing (only when unmet)
# Returns: 0 when the path is an existing directory, 1 otherwise
#######################################
_dsi_repo_path_prerequisite() {
	local repo_path="$1"
	if [[ -z "$repo_path" ]]; then
		printf 'repo_unregistered\n'
		return 1
	fi
	if [[ ! -d "$repo_path" ]]; then
		printf 'repo_path_missing\n'
		return 1
	fi
	return 0
}

#######################################
# Print the operator action for an unmet repo path prerequisite (GH#34003).
# Args: $1 - reason, $2 - repo slug
#######################################
_dsi_repo_path_hint() {
	local reason="$1"
	local repo_slug="$2"
	case "$reason" in
	repo_unregistered)
		printf 'No dispatchable repos.json entry for %s; run aidevops init in its canonical checkout first (dispatch never registers repositories)\n' "$repo_slug"
		;;
	repo_path_missing)
		printf 'Registered canonical path for %s is not a directory; restore the checkout or correct its repos.json path\n' "$repo_slug"
		;;
	*)
		_dsi_origin_identity_hint "$reason" "$repo_slug"
		;;
	esac
	return 0
}

#######################################
# Apply the pre-launch dispatch ceremony — pulse-parity ownership claim.
# Mirrors `pulse-dispatch-worker-launch.sh::_dlw_assign_and_label` exactly:
#
#   1. Atomic transition to status:queued (clears sibling status:* labels
#      via set_issue_status).
#   2. Preserve origin:* labels as immutable creation provenance.
#   3. Add runner as assignee; remove any prior assignees so dedup layer 6
#      sees a clean single-owner state.
#
# Why pre-launch (not post-launch): closes the race window where the next
# pulse cycle could see the issue in its prior state (e.g. status:available
# with no assignee) and dispatch a duplicate worker on top of the running
# one. This was the canonical failure mode observed during the 2026-04-27
# GitHub-search degradation incident on #21406/#21407/#21408.
#
# Required for normal issue-backed dispatch. If the ownership mutation fails,
# dispatch stops before worktree creation or worker launch and releases its
# consensus claim. Launching without a verifiable owner would make the worker's
# fail-closed ownership fence reject the same dispatch later.
#
# Args:
#   $1 - issue_number, $2 - repo_slug, $3 - self_login (runner GH login),
#   $4 - issue_meta_json (.assignees[].login parsed for normalization)
# Returns: 0 success, 1 gh edit failed (error emitted)
#######################################
_dsi_apply_dispatch_ceremony() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local issue_meta_json="$4"

	if [[ -z "$self_login" ]]; then
		_dsi_warn "Cannot resolve runner login — skipping dispatch ceremony"
		return 1
	fi

	# Assignee normalization: add self, remove any prior assignees (e.g. the
	# issue creator) so dedup is unambiguous.
	local -a _extra_flags=(--add-assignee "$self_login")
	local _prev_login
	while IFS= read -r _prev_login; do
		[[ -n "$_prev_login" && "$_prev_login" != "$self_login" ]] \
			&& _extra_flags+=(--remove-assignee "$_prev_login")
	done < <(printf '%s' "$issue_meta_json" | jq -r '.assignees[].login // ""')

	if ! set_issue_status "$issue_number" "$repo_slug" "queued" "${_extra_flags[@]}" >/dev/null 2>&1; then
		_dsi_err "Dispatch ceremony failed — refusing to launch without a verified issue owner"
		return 1
	fi

	_dsi_info "Ceremony applied — status:queued, assignee=${self_login}"
	return 0
}

#######################################
# Register the dispatch in the ledger with the real worker PID.
# Best-effort — non-fatal if it fails. Note: dispatch-ledger-helper.sh
# register accepts --session-key, --issue, --repo, --pid only — there is
# no --launched-by flag (the field is informational, not part of the
# helper's interface).
# Args:
#   $1 - issue_number, $2 - repo_slug, $3 - session_key, $4 - worker_pid
#######################################
_dsi_register_ledger() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="$3"
	local worker_pid="$4"
	local -a lease_args=()

	# GH#34901: the worker registered this session with its lease identity;
	# the same identity keeps this registration idempotent instead of
	# appending an unleased prelaunch row over the worker's ready lease.
	if [[ -n "$_DSI_LEASE_ID" ]]; then
		lease_args=(--lease-token "$_DSI_LEASE_ID" --device-id "$_DSI_LEASE_DEVICE")
	fi
	"$_DSI_LEDGER_HELPER" register \
		--session-key "$session_key" \
		--issue "$issue_number" \
		--repo "$repo_slug" \
		--pid "$worker_pid" \
		--worktree "${_DSI_WORKTREE_PATH:-}" \
		${lease_args[@]+"${lease_args[@]}"} \
		>/dev/null 2>&1 || _dsi_warn "Dispatch ledger registration failed (non-fatal)"
	return 0
}

# Worker tracking and readiness remain available to dispatch and status callers.
# shellcheck source=./dispatch-single-issue-tracking.sh
# shellcheck disable=SC1091 # sibling library resolved at runtime
source "${_DSI_SCRIPT_DIR}/dispatch-single-issue-tracking.sh"
# shellcheck disable=SC1091 # sibling library resolved at runtime
source "${_DSI_SCRIPT_DIR}/dispatch-single-issue-origin.sh"

#######################################
# Build the worker prompt.  Headless-runtime-lib auto-appends
# HEADLESS_CONTINUATION_CONTRACT_V6 when it sees "/full-loop" — see
# headless-runtime-lib.sh:437-509.
# Args: $1 - issue_number, $2 - issue_url
# Stdout: prompt text
#######################################
_dsi_build_prompt() {
	local issue_number="$1"
	local issue_url="$2"
	local prompt="/full-loop Implement issue #${issue_number}"
	if [[ -n "$issue_url" ]]; then
		prompt="${prompt} (${issue_url})"
	fi
	printf '%s' "$prompt"
	return 0
}

_dsi_normalize_github_https_origin() {
	local origin="$1"
	origin="${origin%.git}"
	[[ "$origin" =~ ^https://github\.com/([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)$ ]] || return 1
	printf 'https://github.com/%s/%s' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"
	return 0
}

_dsi_clear_launch_tracking() {
	_DSI_LAST_LAUNCH_LOG=""
	_DSI_LAST_LAUNCH_PID=""
	_DSI_LAST_DETACHED_WORKER_PID=""
	return 0
}

_dsi_sanitize_token_validation_detail() {
	# #aidevops:trust-boundary — closed allowlist of fixed literal validation
	# reasons; never log token bytes, paths, or metadata values.
	local raw_output="${1:-}"
	local candidate="" line=""
	while IFS= read -r line; do
		case "$line" in
		token_validation_failed\ reason=*)
			candidate="${line#token_validation_failed reason=}"
			;;
		esac
	done <<<"$raw_output"
	case "$candidate" in
	missing | path | meta_missing | uid | mode | meta_shape | repo | expiry | api_rejected | helper_error)
		printf '%s' "$candidate"
		;;
	*)
		printf '%s' "helper_error"
		;;
	esac
	return 0
}

# Check whether a resolved detached worker PID for the current launch is still
# alive. Re-checks the launcher log (including once after a just-exited launch
# wrapper) so prelaunch cleanup never revokes a token out from under a live
# detached worker that owns its own cleanup_headless_git_auth.
_dsi_live_detached_worker_pid() {
	local candidate_pid=""
	if [[ -n "${_DSI_LAST_LAUNCH_LOG:-}" ]]; then
		candidate_pid=$(_dsi_extract_dispatched_pid "$_DSI_LAST_LAUNCH_LOG") || candidate_pid=""
		if [[ -z "$candidate_pid" && -n "${_DSI_LAST_LAUNCH_PID:-}" ]] &&
			! kill -0 "$_DSI_LAST_LAUNCH_PID" 2>/dev/null; then
			sleep 0.1
			candidate_pid=$(_dsi_extract_dispatched_pid "$_DSI_LAST_LAUNCH_LOG") || candidate_pid=""
		fi
	fi
	if [[ -z "$candidate_pid" && -n "${_DSI_LAST_DETACHED_WORKER_PID:-}" ]]; then
		candidate_pid="$_DSI_LAST_DETACHED_WORKER_PID"
	fi
	if [[ "$candidate_pid" =~ ^[0-9]+$ ]] && kill -0 "$candidate_pid" 2>/dev/null; then
		printf '%s\n' "$candidate_pid"
		return 0
	fi
	return 1
}

_dsi_clear_worker_git_auth() {
	_DSI_GIT_AUTH_TOKEN_FILE=""
	_DSI_GIT_AUTH_EXPECTED_ORIGIN=""
	_DSI_GIT_AUTHOR_NAME=""
	_DSI_GIT_AUTHOR_EMAIL=""
	return 0
}

_dsi_revoke_worker_git_auth() {
	if [[ -n "$_DSI_GIT_AUTH_TOKEN_FILE" && -x "$_DSI_TOKEN_HELPER" ]]; then
		"$_DSI_TOKEN_HELPER" revoke --token-file "$_DSI_GIT_AUTH_TOKEN_FILE" >/dev/null 2>&1 || true
	fi
	_dsi_clear_worker_git_auth
	return 0
}

_dsi_prepare_worker_git_auth() {
	local repo_slug="$1"
	local worktree_path="$2"
	local fallback_login="$3"
	local origin="" normalized_origin="" token_file="" meta_file=""
	local strategy="" app_slug=""
	_dsi_clear_worker_git_auth
	_DSI_GIT_AUTH_FAILURE_REASON="worker_git_auth_failed"

	[[ "${WORKER_SCOPED_TOKENS:-true}" == "true" ]] || return 0
	[[ -x "$_DSI_TOKEN_HELPER" && -x "$_DSI_ASKPASS_HELPER" ]] || return 0
	origin=$(git -C "$worktree_path" remote get-url origin 2>/dev/null || true)
	normalized_origin=$(_dsi_normalize_github_https_origin "$origin") || return 0
	[[ "$normalized_origin" == "https://github.com/${repo_slug}" ]] || {
		# GH#33629: a prerequisite (normally caught before claim), not an auth fault.
		_DSI_GIT_AUTH_FAILURE_REASON="repository_origin_mismatch"
		_dsi_err "Worker Git origin does not match the dispatch repository"
		_dsi_info "  $(_dsi_origin_identity_hint repository_origin_mismatch "$repo_slug")" >&2
		return 1
	}

	token_file=$("$_DSI_TOKEN_HELPER" create --repo "$repo_slug" 2>/dev/null) || {
		_dsi_info "Scoped Git credential unavailable; preserving native Git/gh authentication"
		return 0
	}
	[[ -n "$token_file" ]] || return 0
	local validate_out="" validate_detail=""
	if ! validate_out=$("$_DSI_TOKEN_HELPER" validate --token-file "$token_file" --repo "$repo_slug" 2>/dev/null); then
		validate_detail=$(_dsi_sanitize_token_validation_detail "$validate_out")
		_DSI_GIT_AUTH_TOKEN_FILE="$token_file"
		_dsi_revoke_worker_git_auth
		_dsi_err "Scoped Git credential failed repository-bound validation (detail=${validate_detail})"
		return 1
	fi
	meta_file="${token_file%.token}.meta"
	strategy=$(jq -r '.strategy // empty' "$meta_file" 2>/dev/null)
	app_slug=$(jq -r '.app_slug // empty' "$meta_file" 2>/dev/null)
	case "$strategy" in
	github-app)
		[[ "$app_slug" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || {
			_DSI_GIT_AUTH_TOKEN_FILE="$token_file"
			_dsi_revoke_worker_git_auth
			_dsi_err "GitHub App token metadata lacks a valid App slug"
			return 1
		}
		_DSI_GIT_AUTHOR_NAME="${app_slug}[bot]"
		_DSI_GIT_AUTHOR_EMAIL="${app_slug}[bot]@users.noreply.github.com"
		;;
	delegated)
		[[ "$fallback_login" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || {
			_DSI_GIT_AUTH_TOKEN_FILE="$token_file"
			_dsi_revoke_worker_git_auth
			return 1
		}
		_DSI_GIT_AUTHOR_NAME="$fallback_login"
		_DSI_GIT_AUTHOR_EMAIL="${fallback_login}@users.noreply.github.com"
		;;
	*)
		_DSI_GIT_AUTH_TOKEN_FILE="$token_file"
		_dsi_revoke_worker_git_auth
		return 1
		;;
	esac
	_DSI_GIT_AUTH_TOKEN_FILE="$token_file"
	_DSI_GIT_AUTH_EXPECTED_ORIGIN="$normalized_origin"
	_dsi_info "Prepared repository-bound process-scoped Git authentication"
	return 0
}

# GH#43332: forward AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE (from caller env or a safe
# non-executing parse of credentials.sh) and GH#34901 claim-lease env to the worker.
_dsi_append_worker_policy_env() {
	local issue_number="$1"
	local flag_value="${AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE:-}"
	if [[ -z "$flag_value" ]] && declare -F _aidevops_credential_file_value >/dev/null 2>&1; then
		flag_value=$(_aidevops_credential_file_value "AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE" 2>/dev/null) || flag_value=""
	fi
	if [[ -n "$flag_value" ]]; then
		cmd+=(AIDEVOPS_WORKER_BRIEFED_AUTO_MERGE="$flag_value")
	fi
	# GH#34901: hand the claim lease to the worker exactly as pulse does. The
	# claim records session=issue-N while the runtime session is manual-cli-*,
	# so lease transitions use the claim's session explicitly.
	if [[ -n "$_DSI_LEASE_ID" ]]; then
		local lease_env_name="AIDEVOPS_DISPATCH_LEASE_TOKEN"
		cmd+=(
			"${lease_env_name}=${_DSI_LEASE_ID}"
			AIDEVOPS_DISPATCH_LEASE_DEVICE="$_DSI_LEASE_DEVICE"
			AIDEVOPS_DISPATCH_LEASE_SESSION="issue-${issue_number}"
		)
	fi
	return 0
}

#######################################
# Launch the worker via headless-runtime-helper.sh in detached mode.
# Args:
#   $1 - session_key
#   $2 - worktree_path
#   $3 - title
#   $4 - prompt
#   $5 - tier
#   $6 - selected_model (may be empty for auto-select)
#   $7 - agent_name
#   $8 - worker_log path
#   $9 - issue_number
#   $10 - repo_slug
#   $11 - self_login (dispatching GitHub login)
# Stdout (on success): worker PID (single line)
# Returns: 0 launched, 1 failed
#######################################
_dsi_launch_worker() {
	local session_key="$1"
	local worktree_path="$2"
	local title="$3"
	local prompt="$4"
	local tier="$5"
	local selected_model="$6"
	local agent_name="$7"
	local worker_log="$8"
	local issue_number="$9"
	local repo_slug="${10:-}"
	local self_login="${11:-}"

	# Manual dispatch may inherit interactive/non-headless markers and V1
	# OAuth-pool tokens (GH#43943). Strip pool-injected provider keys so V2
	# workers activate their own pool seats while preserving explicit static keys.
	local -a env_unsets=(-u AIDEVOPS_ATTEMPT_STARTED_AT)
	local _p="" _key_var="" _src_var=""
	for _p in ANTHROPIC OPENAI XAI; do
		_key_var="${_p}_API_KEY"
		_src_var="AIDEVOPS_${_p}_API_KEY_SOURCE"
		if [[ "${!_src_var:-}" == "oauth-pool" || "${!_key_var:-}" == "aidevops-oauth-pool" ]]; then
			env_unsets+=(-u "$_key_var" -u "$_src_var")
		fi
	done
	local -a cmd=(
		env "${env_unsets[@]}"
		HEADLESS=1
		FULL_LOOP_HEADLESS=true
		AIDEVOPS_SESSION_ORIGIN=worker
		AIDEVOPS_HEADLESS=true
		AIDEVOPS_ATTEMPT_ID="$_DSI_ATTEMPT_ID"
		WORKER_ISSUE_NUMBER="$issue_number"
		WORKER_GITHUB_LOGIN="$self_login"
		WORKER_WORKTREE_PATH="$worktree_path"
		WORKER_REPO_SLUG="$repo_slug"
		WORKER_PR_BASE_BRANCH="$_DSI_DISPATCH_BASE_BRANCH"
		GITHUB_REPOSITORY="$repo_slug"
		AIDEVOPS_ALLOW_WORKER_WORKTREE_OWNER_TRANSFER=1
	)
	_dsi_append_worker_policy_env "$issue_number"
	if [[ -n "$_DSI_GIT_AUTH_TOKEN_FILE" ]]; then
		cmd+=(
			AIDEVOPS_GIT_AUTH_TOKEN_FILE="$_DSI_GIT_AUTH_TOKEN_FILE"
			AIDEVOPS_GIT_AUTH_EXPECTED_ORIGIN="$_DSI_GIT_AUTH_EXPECTED_ORIGIN"
			GIT_ASKPASS="$_DSI_ASKPASS_HELPER"
			GIT_TERMINAL_PROMPT=0
			GIT_AUTHOR_NAME="$_DSI_GIT_AUTHOR_NAME"
			GIT_AUTHOR_EMAIL="$_DSI_GIT_AUTHOR_EMAIL"
			GIT_COMMITTER_NAME="$_DSI_GIT_AUTHOR_NAME"
			GIT_COMMITTER_EMAIL="$_DSI_GIT_AUTHOR_EMAIL"
		)
	fi
	cmd+=(
		"$_DSI_HEADLESS" run
		--role worker
		--session-key "$session_key"
		--dir "$worktree_path"
		--tier "$tier"
		--title "$title"
		--prompt "$prompt"
	)
	# A managed unit owns the worker process itself; only the legacy backend
	# asks the runtime to detach (GH#35295).
	[[ "${_DSI_MANAGED_WORKTREE:-0}" == "1" ]] || cmd+=(--detach)
	if [[ -n "$selected_model" ]]; then
		cmd+=(--model "$selected_model")
	fi
	if [[ -n "$agent_name" ]]; then
		cmd+=(--agent "$agent_name")
	fi

	# Validate the exact producer envelope synchronously in the same runtime
	# entrypoint. A known local rejection must not create another detached child.
	# The preflight flag is command-local, never inherited by the real launch.
	mkdir -p "$_DSI_LOG_DIR"
	if ! AIDEVOPS_GIT_AUTH_PREFLIGHT_ONLY=1 "${cmd[@]}" >>"$worker_log" 2>&1; then
		_dsi_err "Worker Git authentication preflight rejected; evidence retained in launcher log"
		return 1
	fi
	if [[ "${_DSI_MANAGED_WORKTREE:-0}" == "1" ]]; then
		_dsi_launch_managed_worker "$worker_log" "$issue_number" "$worktree_path" "${cmd[@]}"
		return $?
	fi

	# Legacy backend only (explicitly selected before creation, or an
	# unenrolled resume). Run in background, redirect stdout/stderr to worker_log so caller
	# doesn't block. Capture launch PID (the env wrapper, which then
	# exec's the helper).
	nohup "${cmd[@]}" >>"$worker_log" 2>&1 &
	local pid=$!
	disown "$pid" 2>/dev/null || true

	if [[ -z "$pid" ]] || ! kill -0 "$pid" 2>/dev/null; then
		_dsi_err "Worker launch failed — process did not start"
		return 1
	fi

	echo "$pid"
	return 0
}

#######################################
# Parse + validate dispatch args. Sets globals:
#   _DSI_ARG_ISSUE, _DSI_ARG_REPO, _DSI_ARG_MODEL, _DSI_ARG_DRYRUN,
#   _DSI_ARG_NO_CEREMONY, _DSI_ARG_AGENT
# Returns: 0 ok, 2 invalid usage (caller should propagate)
#######################################
_dsi_parse_dispatch_args() {
	_DSI_ARG_ISSUE=""
	_DSI_ARG_REPO=""
	_DSI_ARG_MODEL=""
	_DSI_ARG_AGENT="Build+"
	_DSI_ARG_DRYRUN=0
	_DSI_ARG_NO_CEREMONY=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--model)
			# Guard: --model requires a value, and that value must not look
			# like another flag (covers `--model --dry-run` typo). The
			# ${...} braced form keeps the positional-parameter ratchet
			# (which matches bare \$[1-9]) happy.
			if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
				_dsi_err "--model requires an exact model id; prefer a tier:simple, tier:standard, or tier:thinking issue label for normal routing"
				return 2
			fi
			_DSI_ARG_MODEL="${2}"
			shift 2
			;;
		--agent)
			if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
				_dsi_err "--agent requires an agent name (default: Build+)"
				return 2
			fi
			_DSI_ARG_AGENT="${2}"
			shift 2
			;;
		--base)
			if [[ $# -lt 2 || -z "${2:-}" || "${2:-}" == --* ]]; then
				_dsi_err "--base requires a branch or ref (e.g. develop or origin/develop)"
				return 2
			fi
			AIDEVOPS_DISPATCH_BASE_REF="${2}"
			export AIDEVOPS_DISPATCH_BASE_REF
			shift 2
			;;
		--dry-run)
			_DSI_ARG_DRYRUN=1
			shift
			;;
		--no-ceremony)
			# Skip the pre-launch dispatch ceremony (status:queued + assignee
			# normalization). Default: ceremony is ON. Use only when
			# you intentionally want to bypass dedup-visibility — e.g., when
			# debugging a stuck worker by re-launching without disturbing
			# the existing label/assignee state.
			_DSI_ARG_NO_CEREMONY=1
			shift
			;;
		-h | --help)
			_dispatch_usage
			return 100 # special: caller exits 0
			;;
		--*)
			_dsi_err "Unknown flag for dispatch: $arg"
			return 2
			;;
		*)
			if [[ -z "$_DSI_ARG_ISSUE" ]]; then
				_DSI_ARG_ISSUE="$arg"
			elif [[ -z "$_DSI_ARG_REPO" ]]; then
				_DSI_ARG_REPO="$arg"
			else
				_dsi_err "Unexpected positional arg: $arg"
				return 2
			fi
			shift
			;;
		esac
	done
	if [[ -z "$_DSI_ARG_ISSUE" || -z "$_DSI_ARG_REPO" ]]; then
		_dsi_err "dispatch requires <issue_number> and <owner/repo>"
		_dispatch_usage
		return 2
	fi
	if [[ ! "$_DSI_ARG_ISSUE" =~ ^[0-9]+$ ]]; then
		_dsi_err "Issue number must be numeric: ${_DSI_ARG_ISSUE}"
		return 2
	fi
	if [[ ! "$_DSI_ARG_REPO" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then
		_dsi_err "Repo slug must be owner/repo format: ${_DSI_ARG_REPO}"
		return 2
	fi
	return 0
}

#######################################
# Print dry-run plan. Caller has already loaded metadata + resolved model.
# Args:
#   $1 issue_number, $2 repo_slug, $3 session_key
#   $4 dedup_state (blocked|clear|recovering|error), $5 dedup_rc, $6 dedup_result
# Reads: _DSI_PR_EVIDENCE_STATE/_RC/_RESULT (GH#35616; "skipped" when unchecked)
# Returns: 1 when real dispatch would refuse on PR evidence (ownership block
#   or helper failure, GH#35616) or an unmet local repo-path prerequisite
#   (GH#34003), 0 otherwise. Read-only either way.
#######################################
_dsi_print_dryrun() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="$3"
	local dedup_state="$4"
	local dedup_rc="$5"
	local dedup_result="$6"
	local repo_path="" prerequisite=""
	repo_path=$(_dsi_repo_path_for_slug "$repo_slug" 2>/dev/null || true)
	prerequisite=$(_dsi_runner_local_prerequisite "$repo_path" "$repo_slug") || true
	local base_ref=""
	base_ref=$(_dsi_dispatch_base_ref "$repo_slug" "$repo_path")
	_dsi_info "DRY RUN — would dispatch:"
	_dsi_info "  Issue:        #${issue_number} (${repo_slug})"
	_dsi_info "  Title:        ${_DSI_ISSUE_TITLE}"
	_dsi_info "  Labels:       ${_DSI_ISSUE_LABELS}"
	_dsi_info "  Tier:         ${_DSI_TIER}"
	_dsi_info "  Model:        ${_DSI_SELECTED_MODEL:-<auto>}"
	_dsi_info "  Agent:        ${_DSI_ARG_AGENT}"
	_dsi_info "  Session key:  ${session_key}"
	_dsi_info "  Prompt:       $(_dsi_build_prompt "$issue_number" "$_DSI_ISSUE_URL")"
	_dsi_info "  Base ref:     ${base_ref}"
	_dsi_info "  Lifetime:     $([[ "$(_dlw_select_worker_backend 2>/dev/null)" == systemd ]] && printf 'managed systemd generation (shared Pulse launcher)' || printf 'legacy detached backend')"
	if [[ "$prerequisite" == repository_* ]]; then
		_dsi_info "  Repo path:    ${repo_path}"
		_dsi_warn "  Origin:       UNMET (reason=${prerequisite}) — real dispatch would refuse before claim"
		_dsi_warn "                $(_dsi_repo_path_hint "$prerequisite" "$repo_slug")"
	elif [[ -n "$prerequisite" ]]; then
		_dsi_warn "  Repo path:    UNRESOLVED (reason=${prerequisite}) — real dispatch would refuse before claim"
		_dsi_warn "                $(_dsi_repo_path_hint "$prerequisite" "$repo_slug")"
	else
		_dsi_info "  Repo path:    ${repo_path}"
	fi
	if [[ "$_DSI_RESUME_MODE" -eq 1 ]]; then
		_dsi_info "  Worktree:     reuse ${_DSI_WORKTREE_PATH}"
	else
		_dsi_info "  Worktree:     would create auto-<ts>-gh${issue_number}"
	fi
	if [[ "$_DSI_ARG_NO_CEREMONY" -eq 1 ]]; then
		_dsi_info "  Ceremony:     SKIPPED (--no-ceremony) — labels and assignee unchanged"
	else
		_dsi_info "  Ceremony:     would set status:queued + assignee=self (pulse-parity)"
	fi
	case "$dedup_state" in
	blocked) _dsi_warn "  Dedup:        WOULD BLOCK — ${dedup_result}" ;;
	clear) _dsi_info "  Dedup:        clear (no active claim)" ;;
	"$_DSI_STATE_RECOVERING") _dsi_warn "  Dedup:        RECOVERING — dispatch remains unsafe: ${dedup_result}" ;;
	error) _dsi_err "  Dedup:        ERROR (exit ${dedup_rc}) — would refuse to dispatch: ${dedup_result}" ;;
	esac
	local pr_state="${_DSI_PR_EVIDENCE_STATE:-skipped}"
	case "$pr_state" in
	clear) _dsi_info "  PR evidence:  clear (no linked PR ownership)" ;;
	blocked) _dsi_warn "  PR evidence:  WOULD BLOCK — ${_DSI_PR_EVIDENCE_RESULT}" ;;
	"$_DSI_STATE_RECOVERING") _dsi_warn "  PR evidence:  UNCERTAIN — real dispatch would refuse: ${_DSI_PR_EVIDENCE_RESULT}" ;;
	error) _dsi_err "  PR evidence:  ERROR (exit ${_DSI_PR_EVIDENCE_RC:-unknown}) — would refuse to dispatch: ${_DSI_PR_EVIDENCE_RESULT}" ;;
	*)
		if [[ "$_DSI_RESUME_MODE" -eq 1 ]]; then
			_dsi_info "  PR evidence:  not applicable (signed resume continues its preserved binding)"
		else
			_dsi_info "  PR evidence:  not checked (dedup is not clear)"
		fi
		;;
	esac
	if [[ "$dedup_state" == "$_DSI_STATE_RECOVERING" || "$pr_state" == "$_DSI_STATE_RECOVERING" ]]; then
		_dsi_warn "Dry-run stopped at recoverable safety state (no worker launched)"
	elif [[ "$pr_state" == "$_DSI_STATE_BLOCKED" || "$pr_state" == "$_DSI_STATE_ERROR" ]]; then
		_dsi_warn "Dry-run stopped: real dispatch would refuse on PR evidence (no worker launched)"
		return 1
	elif [[ -n "$prerequisite" ]]; then
		_dsi_warn "Dry-run stopped: runner_capability_unmet reason=${prerequisite} (no worker launched)"
		return 1
	else
		_dsi_ok "Dry-run complete (no worker launched)"
	fi
	return 0
}

#######################################
# Run the external dedup guard and retry only evidenced transient uncertainty.
# Sets _DSI_DEDUP_RESULT, _DSI_DEDUP_RC, _DSI_DEDUP_STATE, _DSI_DEDUP_ATTEMPTS.
# Args: $1 issue number, $2 repo slug, $3 current login
#######################################
_dsi_run_dedup_check() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local retry_number=0
	local classification=""
	local retry_delay=""
	local hydration_waited=0
	local hydration_wait=""

	_DSI_DEDUP_ATTEMPTS=0
	while ((_DSI_DEDUP_ATTEMPTS < 3)); do
		_DSI_DEDUP_ATTEMPTS=$((_DSI_DEDUP_ATTEMPTS + 1))
		_DSI_DEDUP_RC=0
		_DSI_DEDUP_RESULT=$(ISSUE_META_JSON="$_DSI_ISSUE_META_JSON" \
			"$_DSI_DEDUP_HELPER" is-assigned "$issue_number" "$repo_slug" "$self_login" 2>&1) || _DSI_DEDUP_RC=$?

		if [[ "$_DSI_DEDUP_RC" -eq 0 && "$_DSI_DEDUP_RESULT" == GUARD_UNCERTAIN* ]]; then
			_DSI_DEDUP_STATE="$_DSI_STATE_RECOVERING"
		elif [[ "$_DSI_DEDUP_RC" -eq 0 ]]; then
			_DSI_DEDUP_STATE="$_DSI_STATE_BLOCKED"
		elif [[ "$_DSI_DEDUP_RC" -eq 1 ]]; then
			_DSI_DEDUP_STATE="$_DSI_STATE_CLEAR"
		else
			_DSI_DEDUP_STATE="$_DSI_STATE_ERROR"
		fi

		# GH#34922: a fresh issue inside the label-hydration window is not owned
		# by anyone. A real dispatch waits out the remainder once and re-checks
		# with refreshed metadata, so the operator's first attempt succeeds.
		if [[ "$_DSI_DEDUP_STATE" == "$_DSI_STATE_BLOCKED" && "$hydration_waited" -eq 0 && "${_DSI_ARG_DRYRUN:-0}" -ne 1 ]] &&
			hydration_wait=$(_dsi_hydration_wait_seconds "$_DSI_DEDUP_RESULT"); then
			hydration_waited=1
			_dsi_info "Issue #${issue_number} is inside the label-hydration window; waiting ${hydration_wait}s for creation-time labels"
			sleep "$hydration_wait"
			if ! _dsi_load_issue_meta "$issue_number" "$repo_slug"; then
				_DSI_DEDUP_RESULT="${_DSI_DEDUP_RESULT} metadata-refresh-failed"
				return 0
			fi
			_DSI_DEDUP_ATTEMPTS=$((_DSI_DEDUP_ATTEMPTS - 1))
			continue
		fi
		[[ "$_DSI_DEDUP_STATE" == "$_DSI_STATE_RECOVERING" ]] || return 0
		((_DSI_DEDUP_ATTEMPTS < 3)) || return 0
		classification=$("$_DSI_BACKOFF_HELPER" classify-lookup-failure "$_DSI_DEDUP_RESULT" 2>/dev/null || printf 'unknown')
		[[ "$classification" == "transient" ]] || return 0
		retry_number=$((retry_number + 1))
		retry_delay=$("$_DSI_BACKOFF_HELPER" lookup-retry-delay "$_DSI_DEDUP_RESULT" "$retry_number" 2>/dev/null) || return 0
		_dsi_warn "Dedup lookup uncertain with transient evidence; retry ${retry_number}/2 after ${retry_delay}s"
		sleep "$retry_delay"
		# Change the lookup conditions before retrying: refresh the authoritative
		# metadata rather than repeating the same prefetched payload immediately.
		if ! _dsi_load_issue_meta "$issue_number" "$repo_slug"; then
			_DSI_DEDUP_RESULT="${_DSI_DEDUP_RESULT} metadata-refresh-failed"
			return 0
		fi
	done
	return 0
}

#######################################
# GH#35616: shared PR-evidence lookup for ordinary manual dispatch. Reuses the
# public `dispatch-dedup-helper.sh has-open-pr` interface (Pulse Layer 4), so
# strict issue linkage, the seed-PR exception and fail-closed uncertainty stay
# owned by the shared module: worker drafts, protected drafts and other linked
# PR evidence block a fresh implementation worker; bare prose mentions do not.
# Sets _DSI_PR_EVIDENCE_STATE (clear|blocked|recovering|error),
#      _DSI_PR_EVIDENCE_RC and _DSI_PR_EVIDENCE_RESULT. Read-only.
# Args: $1 issue number, $2 repo slug, $3 issue title (optional)
#######################################
_dsi_run_pr_evidence_check() {
	local issue_number="$1"
	local repo_slug="$2"
	local issue_title="${3:-}"

	_DSI_PR_EVIDENCE_RC=0
	_DSI_PR_EVIDENCE_RESULT=""
	if [[ ! -x "$_DSI_DEDUP_HELPER" ]]; then
		_DSI_PR_EVIDENCE_STATE="$_DSI_STATE_ERROR"
		_DSI_PR_EVIDENCE_RC=127
		_DSI_PR_EVIDENCE_RESULT="dedup helper is not executable: ${_DSI_DEDUP_HELPER}"
		return 0
	fi
	_DSI_PR_EVIDENCE_RESULT=$("$_DSI_DEDUP_HELPER" has-open-pr "$issue_number" "$repo_slug" "$issue_title" 2>&1) ||
		_DSI_PR_EVIDENCE_RC=$?
	# Uncertainty takes precedence over every exit code: a partial view can
	# neither prove ownership nor prove its absence.
	if [[ "$_DSI_PR_EVIDENCE_RESULT" == *"PR_LOOKUP_RESULT=uncertain"* ]]; then
		_DSI_PR_EVIDENCE_STATE="$_DSI_STATE_RECOVERING"
	elif [[ "$_DSI_PR_EVIDENCE_RC" -eq 0 ]]; then
		_DSI_PR_EVIDENCE_STATE="$_DSI_STATE_BLOCKED"
		[[ -n "$_DSI_PR_EVIDENCE_RESULT" ]] ||
			_DSI_PR_EVIDENCE_RESULT="PR evidence exists for issue #${issue_number} (no detail returned)"
	elif [[ "$_DSI_PR_EVIDENCE_RC" -eq 1 ]]; then
		_DSI_PR_EVIDENCE_STATE="$_DSI_STATE_CLEAR"
	else
		_DSI_PR_EVIDENCE_STATE="$_DSI_STATE_ERROR"
	fi
	return 0
}

#######################################
# Refuse ordinary dispatch unless the last PR-evidence lookup was clear.
# Args: $1 issue number, $2 repo slug
# Returns: 0 clear, 1 ownership block or helper failure, 75 lookup uncertain
#   (recovery checkpoint persisted).
#######################################
_dsi_enforce_pr_evidence() {
	local issue_number="$1"
	local repo_slug="$2"

	case "${_DSI_PR_EVIDENCE_STATE:-error}" in
	clear) return 0 ;;
	blocked)
		_dsi_warn "Skipped: existing PR evidence owns issue #${issue_number}; refusing a fresh implementation worker"
		_dsi_info "  Reason: ${_DSI_PR_EVIDENCE_RESULT}"
		if [[ "$_DSI_PR_EVIDENCE_RESULT" == WORKER_DRAFT_CHECKPOINT:* ]]; then
			_dsi_info "  The preserved worker draft is continued or escalated by Pulse checkpoint recovery, never replaced by manual dispatch."
		elif [[ "$_DSI_PR_EVIDENCE_RESULT" == *"draft PR #"* ]]; then
			_dsi_info "  Protected drafts (interactive, held or review-gated) stay untouched; resolve that draft first."
		else
			_dsi_info "  Finish, close or unlink the existing PR before dispatching a replacement worker."
		fi
		return 1
		;;
	"$_DSI_STATE_RECOVERING")
		_dsi_err "PR evidence lookup is uncertain — failing closed, refusing to dispatch"
		_dsi_info "  Trigger: ${_DSI_PR_EVIDENCE_RESULT}"
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" "$_DSI_PR_EVIDENCE_RESULT" 1 || true
		return 75
		;;
	*)
		_dsi_err "PR evidence check failed (exit ${_DSI_PR_EVIDENCE_RC:-unknown}) — failing closed, refusing to dispatch"
		_dsi_info "  Output: ${_DSI_PR_EVIDENCE_RESULT}"
		_dsi_info "  Diagnose with: $_DSI_DEDUP_HELPER has-open-pr $issue_number $repo_slug"
		return 1
		;;
	esac
}

#######################################
# Ordinary dispatch must not replace existing PR ownership. A signed
# permission resume continues its exact preserved worker binding (session,
# branch, worktree) rather than launching a fresh worker, so it is exempt.
# Args: $1 issue number, $2 repo slug
# Returns: as _dsi_enforce_pr_evidence
#######################################
_dsi_guard_pr_evidence() {
	local issue_number="$1"
	local repo_slug="$2"

	[[ "$_DSI_RESUME_MODE" -eq 1 ]] && return 0
	_dsi_run_pr_evidence_check "$issue_number" "$repo_slug" "${_DSI_ISSUE_TITLE:-}"
	_dsi_enforce_pr_evidence "$issue_number" "$repo_slug"
	return $?
}

#######################################
# One bounded PR-evidence re-read after the consensus claim win catches a PR
# opened while the claim settled. Refusal releases the claim before any
# label, assignee, ceremony or worktree effect.
# Args: $1 issue number, $2 repo slug, $3 current login
# Returns: as _dsi_enforce_pr_evidence
#######################################
_dsi_recheck_pr_evidence_after_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local guard_rc=0

	_dsi_guard_pr_evidence "$issue_number" "$repo_slug" || guard_rc=$?
	if [[ "$guard_rc" -ne 0 ]]; then
		_dsi_release_consensus_claim "$issue_number" "$repo_slug" "$self_login" "pr_evidence_after_claim" || true
		return "$guard_rc"
	fi
	return 0
}

#######################################
# Dry-run path of cmd_dispatch. With a clear assignment check (and outside a
# signed resume) it performs the same read-only PR-evidence lookup real
# dispatch enforces, so ownership blocks and uncertainty are reported exactly.
# Args: $1 issue, $2 repo, $3 session key, $4 dedup state, $5 dedup rc,
#   $6 dedup result
# Returns: 75 on dedup/PR-evidence uncertainty (checkpoint persisted), else
#   the _dsi_print_dryrun result.
#######################################
_dsi_dispatch_dryrun() {
	local issue_number="$1"
	local repo_slug="$2"
	local session_key="$3"
	local dedup_state="$4"
	local dedup_rc="$5"
	local dedup_result="$6"
	local dryrun_rc=0

	_DSI_PR_EVIDENCE_STATE="skipped"
	_DSI_PR_EVIDENCE_RESULT=""
	if [[ "$dedup_state" == "$_DSI_STATE_CLEAR" && "$_DSI_RESUME_MODE" -ne 1 ]]; then
		_dsi_run_pr_evidence_check "$issue_number" "$repo_slug" "${_DSI_ISSUE_TITLE:-}"
	fi
	_dsi_print_dryrun "$issue_number" "$repo_slug" "$session_key" "$dedup_state" "$dedup_rc" "$dedup_result" || dryrun_rc=$?
	if [[ "$dedup_state" == "$_DSI_STATE_RECOVERING" ]]; then
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" "$dedup_result" "$_DSI_DEDUP_ATTEMPTS" || true
		return 75
	fi
	if [[ "$_DSI_PR_EVIDENCE_STATE" == "$_DSI_STATE_RECOVERING" ]]; then
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" "$_DSI_PR_EVIDENCE_RESULT" 1 || true
		return 75
	fi
	return "$dryrun_rc"
}

#######################################
# Capture the lease identity from a winning CLAIM_WON line (GH#34901).
# Pulse hands the same identity to its worker, which publishes the
# DISPATCH_LEASE phase=ready transition that remote stale recovery honours.
# Only the exact CLAIM_WON line is trusted; malformed values are dropped and
# dispatch falls back to the legacy unleased launch.
# Args: $1 - claim helper output
#######################################
_dsi_capture_claim_lease() {
	local claim_output="$1"
	local won_line="" word="" key="" value="" lease_id="" device=""
	local -a words=()
	won_line=$(printf '%s\n' "$claim_output" | awk '/^CLAIM_WON: / && !f {print; f=1}' || true)
	read -r -a words <<<"$won_line"
	for word in "${words[@]}"; do
		key="${word%%=*}"
		value="${word#*=}"
		case "$key" in
		"$_DSI_LEASE_FIELD") lease_id="$value" ;;
		device) device="$value" ;;
		esac
	done
	if [[ "$lease_id" =~ ^[A-Za-z0-9._:-]{1,128}$ && "$device" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
		_DSI_LEASE_ID="$lease_id"
		_DSI_LEASE_DEVICE="$device"
		return 0
	fi
	_dsi_warn "Claim output carried no usable lease identity; worker will run without a dispatch lease"
	return 0
}

#######################################
# GH#34922: extract the claim helper's outcome reason (the last
# `CLAIM_<STATE>:` line: LOST, BLOCKED, SKIPPED, STALE_SELF, REVOKED, ERROR).
# Output is reduced to printable characters and bounded; the claim helper
# emits only logins, issue/comment ids, timestamps and reason codes.
# Args: $1 - claim helper output (stdout+stderr)
# Output: reason line, or empty when none was emitted
#######################################
_dsi_claim_reason_line() {
	local claim_output="$1"
	local reason=""
	reason=$(printf '%s\n' "$claim_output" | awk '/^CLAIM_[A-Z_]+: / {line=$0} END {print line}' || true)
	reason=$(printf '%s' "$reason" | tr -cd '[:print:]' | cut -c1-400)
	if [[ "$reason" == CLAIM_LOST:* ]] && [[ "$claim_output" == *own_claim_not_visible* ]]; then
		reason="${reason} (own claim not yet visible on re-read)"
	fi
	printf '%s' "$reason"
	return 0
}

#######################################
# GH#34922: seconds to wait out the issue-age label-hydration window
# (dispatch-dedup-assignment.sh HYDRATION_WINDOW signal) before retrying.
# A brand-new issue is refused for DISPATCH_HYDRATION_WINDOW_S seconds so
# creation-time labels (parent-task, no-auto-dispatch, ...) can land first.
# Manual dispatch waits for the remainder instead of failing; waits longer
# than AIDEVOPS_DSI_HYDRATION_MAX_WAIT (default 60s) are not attempted.
# Args: $1 - guard/claim output text
# Output: wait seconds on stdout
# Returns: 0 when a bounded wait applies, 1 otherwise
#######################################
_dsi_hydration_wait_seconds() {
	local signal_text="$1"
	local max_wait="${AIDEVOPS_DSI_HYDRATION_MAX_WAIT:-60}"
	local pattern='HYDRATION_WINDOW \(issue=[^ ]* repo=[^ ]* age=(-?[0-9]+)s window=([0-9]+)s'
	local age="" window="" wait_s=0
	[[ "$max_wait" =~ ^[0-9]+$ ]] || max_wait=60
	[[ "$signal_text" =~ $pattern ]] || return 1
	age="${BASH_REMATCH[1]}"
	window="${BASH_REMATCH[2]}"
	wait_s=$((window - age + 1))
	[[ "$wait_s" -ge 1 ]] || wait_s=1
	[[ "$wait_s" -le "$max_wait" ]] || return 1
	printf '%s\n' "$wait_s"
	return 0
}

#######################################
# Allocate this dispatch's canonical attempt ID once. Never reuse an inherited
# AIDEVOPS_ATTEMPT_ID: that belongs to the calling session, not this worker.
# Returns: 0 always
#######################################
_dsi_ensure_attempt_id() {
	[[ -n "$_DSI_ATTEMPT_ID" ]] || _DSI_ATTEMPT_ID=$(aidevops_generate_execution_id "attempt")
	return 0
}

#######################################
# Extend the claim's prelaunch lease to cover manual preparation (worktree,
# credentials, conversation lock, canary) before the worker renews it and
# publishes phase=ready. The claim helper never shortens an existing lease.
# Args: $1 - issue_number, $2 - repo_slug
# Returns: 0 renewed or no lease to renew, 1 renewal denied/failed
#######################################
_dsi_renew_prelaunch_lease() {
	local issue_number="$1"
	local repo_slug="$2"
	local lease_ttl="${AIDEVOPS_DSI_PRELAUNCH_LEASE_TTL:-}"
	local renew_stderr="" renew_rc=0 reason=""

	[[ -n "$_DSI_LEASE_ID" ]] || return 0
	if ! [[ "$lease_ttl" =~ ^[0-9]+$ ]]; then
		lease_ttl=$(($(_dsi_ready_timeout_seconds) + _DSI_PRELAUNCH_PREPARATION_SECONDS))
	fi
	_dsi_ensure_attempt_id
	renew_stderr=$(AIDEVOPS_DEVICE_ID="$_DSI_LEASE_DEVICE" AIDEVOPS_ATTEMPT_ID="$_DSI_ATTEMPT_ID" \
		"$_DSI_CLAIM_HELPER" transition prelaunch "$issue_number" "$repo_slug" \
		"$_DSI_LEASE_ID" "issue-${issue_number}" "$lease_ttl" 2>&1 >/dev/null) || renew_rc=$?
	if [[ "$renew_rc" -ne 0 ]]; then
		reason=$(printf '%s\n' "$renew_stderr" | sed -n 's/^DISPATCH_LEASE_TRANSITION_DENIED reason=\([a-z_]*\)$/\1/p' | tail -n 1)
		_dsi_err "Dispatch prelaunch lease renewal failed for #${issue_number} (reason=${reason:-unclassified})"
		return 1
	fi
	return 0
}

_dsi_acquire_consensus_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local claim_output=""
	local claim_rc=0

	_DSI_CLAIM_WON=0
	_DSI_CLAIM_COMMENT_ID=""
	_DSI_LEASE_ID=""
	_DSI_LEASE_DEVICE=""
	if [[ -z "$self_login" ]]; then
		_dsi_err "Cannot resolve runner login for consensus claim; refusing dispatch"
		return 1
	fi
	claim_output=$("$_DSI_DEDUP_HELPER" claim "$issue_number" "$repo_slug" "$self_login" 2>&1) || claim_rc=$?
	# GH#34922: a just-created issue is refused by the label-hydration window
	# (rc 1, no claim posted). Wait out the remainder once and claim again
	# instead of reporting a nonexistent competing runner.
	local hydration_wait=""
	if [[ "$claim_rc" -eq 1 ]] && hydration_wait=$(_dsi_hydration_wait_seconds "$claim_output"); then
		_dsi_info "Issue #${issue_number} is inside the label-hydration window; waiting ${hydration_wait}s before claiming again"
		sleep "$hydration_wait"
		claim_rc=0
		claim_output=$("$_DSI_DEDUP_HELPER" claim "$issue_number" "$repo_slug" "$self_login" 2>&1) || claim_rc=$?
	fi
	case "$claim_rc" in
	0)
		_DSI_CLAIM_WON=1
		_DSI_CLAIM_COMMENT_ID=$(printf '%s' "$claim_output" | sed -n 's/.*comment_id=\([0-9][0-9]*\).*/\1/p')
		_dsi_capture_claim_lease "$claim_output"
		_dsi_info "Consensus claim won for #${issue_number}"
		# GH#34901: keep the claim lease alive through manual preparation so
		# the worker can renew it and publish the phase=ready lease, as pulse
		# workers do. A denied renewal would fail the worker's own renewal.
		if ! _dsi_renew_prelaunch_lease "$issue_number" "$repo_slug"; then
			_dsi_release_consensus_claim "$issue_number" "$repo_slug" "$self_login" "prelaunch_lease_renewal_failed" || true
			return 1
		fi
		return 0
		;;
	1)
		local claim_reason=""
		claim_reason=$(_dsi_claim_reason_line "$claim_output")
		case "$claim_reason" in
		CLAIM_LOST:*)
			_dsi_warn "Consensus claim lost for #${issue_number}; another runner won"
			;;
		*)
			_dsi_warn "Consensus claim refused for #${issue_number}; no worker launched"
			;;
		esac
		_dsi_info "  Reason: ${claim_reason:-unclassified (claim helper gave no reason line)}"
		return 1
		;;
	*)
		_dsi_err "Consensus claim error for #${issue_number} (rc=${claim_rc}) — failing closed"
		_dsi_info "  Output: ${claim_output}"
		return 1
		;;
	esac
}

_dsi_release_consensus_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local reason="$4"
	local body=""
	[[ "$_DSI_CLAIM_WON" -eq 1 ]] || return 0
	if [[ "$_DSI_CLAIM_COMMENT_ID" =~ ^[0-9]+$ ]]; then
		if gh api "repos/${repo_slug}/issues/comments/${_DSI_CLAIM_COMMENT_ID}" \
			--method DELETE >/dev/null 2>&1; then
			_DSI_CLAIM_WON=0
			_DSI_CLAIM_COMMENT_ID=""
			return 0
		fi
		_dsi_warn "Failed to delete prelaunch claim ${_DSI_CLAIM_COMMENT_ID}; posting release marker"
	fi
	body="<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->
CLAIM_RELEASED reason=manual_dispatch_prelaunch:${reason} runner=${self_login} ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
<!-- ops:end -->"
	if ! gh api "repos/${repo_slug}/issues/${issue_number}/comments" --method POST --field body="$body" >/dev/null 2>&1; then
		_dsi_warn "Failed to post CLAIM_RELEASED for #${issue_number} after ${reason}"
		return 1
	fi
	_DSI_CLAIM_WON=0
	_DSI_CLAIM_COMMENT_ID=""
	return 0
}

_dsi_run_required_predispatch_validator() {
	local issue_number="$1"
	local repo_slug="$2"
	local validator_rc=0
	if [[ ! -x "$_DSI_VALIDATOR_HELPER" ]]; then
		_dsi_err "Pre-dispatch validator unavailable; refusing manual dispatch"
		return 1
	fi
	"$_DSI_VALIDATOR_HELPER" validate "$issue_number" "$repo_slug" >/dev/null 2>&1 || validator_rc=$?
	case "$validator_rc" in
	0) return 0 ;;
	20)
		case ",${_DSI_ISSUE_LABELS}," in
		*",review-followup,"* | *",source:review-scanner,"*)
			_dsi_err "Review-followup validation is uncertain; failing closed"
			return 1
			;;
		esac
		return 0
		;;
	10)
		_dsi_warn "Pre-dispatch validator closed or blocked #${issue_number}"
		return 1
		;;
	*)
		_dsi_err "Pre-dispatch validator returned rc=${validator_rc}; failing closed"
		return 1
		;;
	esac
}

#######################################
# Persist a machine-readable continuation checkpoint for an uncertain guard.
# Args: $1 issue, $2 repo, $3 trigger, $4 attempts
#######################################
_dsi_write_recovery_checkpoint() {
	local issue_number="$1"
	local repo_slug="$2"
	local trigger="$3"
	local attempts="$4"
	local checkpoint_dir="${AIDEVOPS_DSI_CHECKPOINT_DIR:-${HOME}/.aidevops/.agent-workspace/work/dispatch-recovery}"
	local checkpoint_file="${checkpoint_dir}/${repo_slug//\//-}-${issue_number}.json"
	local checkpoint_tmp="${checkpoint_file}.tmp.$$"
	local resume_command=""
	local recovery_owner="automation"
	local resume_condition="one authoritative metadata/dedup read returns a definitive clear or blocked result"
	local -a resume_args=("${_DSI_SCRIPT_DIR}/dispatch-single-issue-helper.sh" dispatch "$issue_number" "$repo_slug")
	if [[ "$trigger" == *"reason=commit_permission_denied"* ]]; then
		recovery_owner="human"
		resume_condition="human-owned permission repair or capability context change; otherwise guarded recheck after the 900-second repository cooldown; commit evidence must remain complete"
	elif [[ "$trigger" == *"reason=keychain_unavailable"* ]]; then
		resume_condition="restore readiness helper readability and unlock or repair keychain/gh credentials as needed, or supply GH_TOKEN/GITHUB_TOKEN securely; guarded recheck after AIDEVOPS_KEYCHAIN_BACKOFF_SECS (default 600 seconds) when a marker is active"
	fi

	[[ -n "$_DSI_ARG_MODEL" ]] && resume_args+=(--model "$_DSI_ARG_MODEL")
	[[ -n "$_DSI_ARG_AGENT" ]] && resume_args+=(--agent "$_DSI_ARG_AGENT")
	[[ -n "${AIDEVOPS_DISPATCH_BASE_REF:-}" ]] && resume_args+=(--base "$AIDEVOPS_DISPATCH_BASE_REF")
	[[ "$_DSI_ARG_NO_CEREMONY" -eq 1 ]] && resume_args+=(--no-ceremony)
	[[ "$_DSI_ARG_DRYRUN" -eq 1 ]] && resume_args+=(--dry-run)
	printf -v resume_command '%q ' "${resume_args[@]}"
	resume_command="${resume_command% }"

	mkdir -p "$checkpoint_dir"
	jq -n \
		--arg status "$_DSI_STATE_RECOVERING" \
		--arg issue "$issue_number" \
		--arg repo "$repo_slug" \
		--arg trigger "$trigger" \
		--argjson attempts "$attempts" \
		--arg resume_command "$resume_command" \
		--arg resume_condition "$resume_condition" \
		--arg recovery_owner "$recovery_owner" \
		'{status:$status, issue:$issue, repo:$repo, trigger:$trigger, dedup_attempts:$attempts,
		  completed_checks:["issue metadata loaded","target is an issue","dispatch holds checked","parent-task gate checked","dedup remained fail-closed"],
		  unsafe_route_not_to_repeat:"bypass dedup or repeat an identical lookup without changed conditions",
		  recovery_owner:$recovery_owner, resume_command:$resume_command, resume_condition:$resume_condition}' >"$checkpoint_tmp" || return 1
	mv "$checkpoint_tmp" "$checkpoint_file"
	_dsi_warn "Recovery checkpoint: ${checkpoint_file}"
	printf 'RECOVERY_CHECKPOINT_JSON='
	jq -c . "$checkpoint_file"
	return 0
}

#######################################
# Resolve the authenticated GitHub login without accepting caller-supplied
# identity. REST remains preferred; authenticated GraphQL viewer identity is
# the bounded fallback when REST is unavailable. Both transports use the same
# gh credential context, and malformed output fails closed.
#######################################
_dsi_resolve_runner_login() {
	local runner_login=""

	runner_login=$(gh api user --jq '.login // ""' 2>/dev/null || true)
	if [[ "$runner_login" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
		printf '%s\n' "$runner_login"
		return 0
	fi

	runner_login=$(_dsi_gh_read gh api graphql \
		-f 'query=query { viewer { login } }' \
		--jq '.data.viewer.login // ""' 2>/dev/null || true)
	if [[ "$runner_login" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,37}[A-Za-z0-9])?$ ]]; then
		printf '%s\n' "$runner_login"
		return 0
	fi

	return 1
}

_dsi_validate_dispatch_target() {
	local issue_number="$1"
	local repo_slug="$2"
	_dsi_load_issue_meta "$issue_number" "$repo_slug" || return 1
	local target_pr_rc=0
	_dsi_target_is_pull_request "$issue_number" "$repo_slug" || target_pr_rc=$?
	if [[ "$target_pr_rc" -eq 0 ]]; then
		_dsi_err "Target #${issue_number} in ${repo_slug} is a pull request, not a dispatchable issue (GH#22948)"
		return 1
	fi
	if [[ "$target_pr_rc" -ne 1 ]]; then
		_dsi_err "Unable to verify #${issue_number} in ${repo_slug} is not a pull request; refusing dispatch (GH#22948, rc=${target_pr_rc})"
		return 1
	fi
	_dsi_guard_no_interactive_hold "$_DSI_ISSUE_LABELS" || return 1
	_dsi_guard_no_maintainer_review_required "$_DSI_ISSUE_LABELS" "$issue_number" "$repo_slug" || return 1
	_dsi_guard_issue_author_trust "$issue_number" "$repo_slug" || return 1
	_dsi_guard_no_maintainer_permission_required "$_DSI_ISSUE_LABELS" "$issue_number" "$repo_slug" || return 1
	if [[ "$_DSI_RESUME_MODE" -eq 1 ]]; then
		_dsi_resolve_permission_resume "$issue_number" "$repo_slug" || return 1
	else
		_dsi_guard_permission_history_verified "$issue_number" "$repo_slug" || return 1
	fi
	_dsi_check_parent_task "$_DSI_ISSUE_LABELS" || return 1
	return 0
}

# Read only the shared local denial cache before further admission reads. Load
# the PR library in a subshell so its symbols cannot alter this CLI's state.
_dsi_guard_cached_commit_denial() {
	local issue_number="$1"
	local repo_slug="$2"
	local cache_rc=0
	(
		# shellcheck source=./dispatch-dedup-pr.sh
		# shellcheck disable=SC1091
		source "${_DSI_SCRIPT_DIR}/dispatch-dedup-pr.sh"
		_ddpr_commit_denial_cache check "$repo_slug"
	) || cache_rc=$?
	# 0 = cached denial; 3 = keychain unavailable (no safe gh read) -> uncertain
	if [[ "$cache_rc" -eq 3 ]]; then
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" \
			'PR_LOOKUP_RESULT=uncertain reason=keychain_unavailable scope=open_commits' 0 || true
		return 75
	fi
	if [[ "$cache_rc" -eq 0 ]]; then
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" \
			'PR_LOOKUP_RESULT=uncertain reason=commit_permission_denied scope=open_commits' 0 || true
		return 75
	fi
	return 0
}

# GH#37232: check keychain readiness before any gh metadata read, so a locked
# macOS keychain cannot prompt or fail validation. Returns 75 (uncertain).
_dsi_guard_keychain_ready() {
	local issue_number="$1"
	local repo_slug="$2"
	local ready_rc=0
	if [[ -r "${_DSI_SCRIPT_DIR}/background-keychain-helper.sh" ]]; then
		(
			# shellcheck source=./background-keychain-helper.sh
			# shellcheck disable=SC1091
			source "${_DSI_SCRIPT_DIR}/background-keychain-helper.sh"
			background_keychain_gh_ready "dispatch-single-issue"
		) || ready_rc=$?
	elif [[ -z "${GH_TOKEN:-}${GITHUB_TOKEN:-}" ]]; then
		# Fail closed on macOS (or unknown OS) when readiness cannot be checked.
		local host_os=""
		host_os=$(uname -s 2>/dev/null) || host_os=""
		if [[ -z "$host_os" || "$host_os" == "Darwin" || -n "${AIDEVOPS_KEYCHAIN_FORCE_STATE:-}" ]]; then
			_dsi_warn "background-keychain-helper.sh unreadable; cannot check keychain readiness"
			ready_rc=1
		fi
	fi
	if [[ "$ready_rc" -ne 0 ]]; then
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" \
			'PR_LOOKUP_RESULT=uncertain reason=keychain_unavailable scope=dispatch_metadata' 0 || true
		return 75
	fi
	return 0
}

_dsi_check_runtime_profile_helper() {
	local helper=""
	if [[ -n "${AIDEVOPS_OPENCODE_PROFILE_HELPER:-}" && -f "${AIDEVOPS_OPENCODE_PROFILE_HELPER}" ]]; then
		helper="$AIDEVOPS_OPENCODE_PROFILE_HELPER"
	elif [[ -f "${_DSI_SCRIPT_DIR}/opencode-runtime-profile.py" ]]; then
		helper="${_DSI_SCRIPT_DIR}/opencode-runtime-profile.py"
	elif [[ -n "${AIDEVOPS_AGENTS_DIR:-}" && -f "${AIDEVOPS_AGENTS_DIR}/scripts/opencode-runtime-profile.py" ]]; then
		helper="${AIDEVOPS_AGENTS_DIR}/scripts/opencode-runtime-profile.py"
	fi
	[[ -n "$helper" ]] && command -v python3 >/dev/null 2>&1 || return 0
	local probe_out="" probe_rc=0
	probe_out=$(python3 "$helper" v2-readiness --headless 2>&1) || probe_rc=$?
	[[ "$probe_rc" -eq 0 ]] && return 0
	probe_out="${probe_out//$'\r'/ }"
	probe_out="${probe_out//$'\n'/; }"
	if [[ "$probe_rc" -ge 2 ]] || [[ "$probe_out" == *"Usage: opencode-runtime-profile.py"* ]] ||
		[[ "$probe_out" == *"Traceback (most recent call last)"* ]] ||
		[[ "$probe_out" == *"SyntaxError:"* ]] || [[ "$probe_out" == *"ImportError:"* ]] ||
		[[ "$probe_out" == *"ModuleNotFoundError:"* ]] || [[ "$probe_out" == *"can't open file"* ]]; then
		_dsi_err "Runtime profile helper incompatible (runtime_profile_helper_incompatible): ${probe_out:-exit ${probe_rc}}"
		_dsi_info "  Helper: ${helper} (CLI/agents version skew — reconcile deployed agents before launching)" >&2
		return 1
	fi
	return 0
}

_dsi_arm_prelaunch_trap() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	_DSI_PRELAUNCH_ISSUE="$issue_number"
	_DSI_PRELAUNCH_REPO="$repo_slug"
	_DSI_PRELAUNCH_LOGIN="$self_login"
	_DSI_PRELAUNCH_CLEANUP_ARMED=1
	trap '_dsi_on_prelaunch_signal TERM 143' TERM
	trap '_dsi_on_prelaunch_signal INT 130' INT
	trap '_dsi_on_prelaunch_signal HUP 129' HUP
	return 0
}

_dsi_disarm_prelaunch_trap() {
	_DSI_PRELAUNCH_CLEANUP_ARMED=0
	_DSI_PRELAUNCH_ISSUE=""
	_DSI_PRELAUNCH_REPO=""
	_DSI_PRELAUNCH_LOGIN=""
	trap - TERM INT HUP
	return 0
}

_dsi_on_prelaunch_signal() {
	local sig_name="$1"
	local exit_code="$2"
	local issue="$_DSI_PRELAUNCH_ISSUE"
	local repo="$_DSI_PRELAUNCH_REPO"
	local login="$_DSI_PRELAUNCH_LOGIN"
	local armed="$_DSI_PRELAUNCH_CLEANUP_ARMED"
	_dsi_disarm_prelaunch_trap
	if [[ "$armed" -eq 1 && -n "$issue" && -n "$repo" ]]; then
		_dsi_reset_after_prelaunch_failure "$issue" "$repo" "$login" "prelaunch_signal_${sig_name}" || true
	fi
	exit "$exit_code"
}

_dsi_check_runner_capability() {
	local issue_number="$1"
	local repo_slug="$2"
	local repo_path="" prerequisite=""
	repo_path=$(_dsi_repo_path_for_slug "$repo_slug") || repo_path=""
	# GH#34003: report the missing local prerequisite, not a metadata failure;
	# the fresh metadata read below owns metadata_unreadable. GH#33629: origin
	# identity drift is classified here, before claim, not as an auth failure.
	if ! prerequisite=$(_dsi_runner_local_prerequisite "$repo_path" "$repo_slug"); then
		_dsi_err "runner_capability_unmet source=fresh reason=${prerequisite} repo=${repo_slug}"
		_dsi_info "  $(_dsi_repo_path_hint "$prerequisite" "$repo_slug")" >&2
		return 1
	fi
	# Keep the existing secret backend and count-only diagnostics. No log file,
	# claim, or ownership mutation is needed to perform this fresh read.
	runner_capability_check_fresh "$repo_path" "$issue_number" "$repo_slug" /dev/stderr || return 1
	return 0
}

#######################################
# Subcommand: dispatch <issue> <slug> [--model M] [--dry-run]
#######################################
cmd_dispatch() {
	# GH#36343: supervisor children inherit a restricted lifecycle owner. Do not
	# acquire claims/labels only to fail native worktree creation later. The
	# deterministic wrapper outside the LLM session owns worker launches.
	if [[ "${WORKER_SESSION_KEY:-}" == "supervisor-pulse" ]]; then
		_dsi_err "supervisor_dispatch_deferred: dispatch runs in the deterministic wrapper outside the supervisor session; no claim or ceremony performed"
		return 1
	fi
	local rc=0
	_dsi_parse_dispatch_args "$@" || rc=$?
	case "$rc" in
	0) ;;
	100) return 0 ;;
	*) return "$rc" ;;
	esac
	local issue_number="$_DSI_ARG_ISSUE"
	local repo_slug="$_DSI_ARG_REPO"
	if [[ "$_DSI_RESUME_MODE" -eq 1 && ("$_DSI_ARG_NO_CEREMONY" -eq 1 || -n "${AIDEVOPS_DISPATCH_BASE_REF:-}") ]]; then
		_dsi_err "Resume requires normal ownership and its preserved worktree; --no-ceremony/--base are not supported"
		return 2
	fi

	# Step 1-2: runtime-profile compatibility + validate + load + parent-task gate
	_dsi_check_runtime_profile_helper || return 1
	_dsi_guard_keychain_ready "$issue_number" "$repo_slug" || return $?
	_dsi_validate_dispatch_target "$issue_number" "$repo_slug" || return 1
	_dsi_guard_cached_commit_denial "$issue_number" "$repo_slug" || return $?

	# Step 3: dedup check (informational under --dry-run, blocking otherwise).
	# Helper exit codes (per dispatch-dedup-helper.sh::is-assigned):
	#   0 = blocked (active claim exists)
	#   1 = free to dispatch (no claim)
	#   * = error (helper missing, network failure, malformed response, etc.)
	# Treat anything other than 0 or 1 as "fail closed" — refuse to dispatch
	# when we can't be sure of the state. The pulse has its own retry layers.
	local self_login
	self_login=$(_dsi_resolve_runner_login 2>/dev/null) || self_login=""
	_dsi_run_dedup_check "$issue_number" "$repo_slug" "$self_login"
	local dedup_result="$_DSI_DEDUP_RESULT"
	local dedup_rc="$_DSI_DEDUP_RC"
	local dedup_state="$_DSI_DEDUP_STATE"

	# Step 4: fail closed if an active manual/pulse worker already owns the
	# same repo+issue. This closes the gap where labels or ledger entries are
	# stale/missing but a live worker process is still writing in a worktree.
	if [[ "$_DSI_ARG_DRYRUN" -ne 1 ]]; then
		_dsi_guard_no_existing_dispatch "$issue_number" "$repo_slug" "${_DSI_WORKTREE_PATH:-}" || return 1
	fi

	# Step 5: resolve model
	_dsi_resolve_model "$_DSI_ISSUE_LABELS" "$_DSI_ARG_MODEL"
	local session_key
	session_key="manual-cli-${issue_number}-$(date +%s)"
	[[ "$_DSI_RESUME_MODE" -eq 1 ]] && session_key="$_DSI_RESUME_SESSION"

	# Step 6: dry-run short-circuit (read-only; reports PR evidence too)
	if [[ "$_DSI_ARG_DRYRUN" -eq 1 ]]; then
		_dsi_dispatch_dryrun "$issue_number" "$repo_slug" "$session_key" "$dedup_state" "$dedup_rc" "$dedup_result"
		return $?
	fi

	# Real dispatch: honour dedup block + fail-closed on errors
	case "$dedup_state" in
	blocked)
		_dsi_warn "Skipped: dispatch dedup check blocked"
		_dsi_info "  Reason: ${dedup_result}"
		_dsi_info "  Use a separate test issue, or release the existing claim first."
		return 1
		;;
	"$_DSI_STATE_RECOVERING")
		_dsi_err "Dedup guard is uncertain — failing closed, refusing to dispatch"
		_dsi_info "  Trigger: ${dedup_result}"
		_dsi_write_recovery_checkpoint "$issue_number" "$repo_slug" "$dedup_result" "$_DSI_DEDUP_ATTEMPTS" || true
		return 75
		;;
	error)
		_dsi_err "Dedup check failed (exit ${dedup_rc}) — failing closed, refusing to dispatch"
		_dsi_info "  Output: ${dedup_result}"
		_dsi_info "  Diagnose with: $_DSI_DEDUP_HELPER is-assigned $issue_number $repo_slug $self_login"
		return 1
		;;
	esac
	# GH#35616: preserved worker/protected drafts and other linked PR evidence
	# block a fresh worker before any claim, label, ceremony or worktree effect.
	_dsi_guard_pr_evidence "$issue_number" "$repo_slug" || return $?
	# aidevops:trust-boundary — normal dispatch and signed checkpoint resume
	# must enforce current requirements, never the prefetched issue body, before
	# the first persistent claim (including with --no-ceremony).
	_dsi_check_runner_capability "$issue_number" "$repo_slug" || return 1
	_dsi_acquire_and_validate_claim "$issue_number" "$repo_slug" "$self_login" || return $?
	_dsi_dispatch_after_dedup_clear "$issue_number" "$repo_slug" "$self_login" "$session_key"
	return $?
}

_dsi_acquire_and_validate_claim() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"

	if ! _dsi_acquire_consensus_claim "$issue_number" "$repo_slug" "$self_login"; then
		return 1
	fi
	_dsi_arm_prelaunch_trap "$issue_number" "$repo_slug" "$self_login"
	if ! _dsi_run_required_predispatch_validator "$issue_number" "$repo_slug"; then
		_dsi_disarm_prelaunch_trap
		_dsi_release_consensus_claim "$issue_number" "$repo_slug" "$self_login" "predispatch_validator_blocked" || true
		return 1
	fi
	local recheck_rc=0
	_dsi_recheck_pr_evidence_after_claim "$issue_number" "$repo_slug" "$self_login" || recheck_rc=$?
	if [[ "$recheck_rc" -ne 0 ]]; then
		_dsi_disarm_prelaunch_trap
		return "$recheck_rc"
	fi
	return 0
}

_dsi_dispatch_after_dedup_clear() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local session_key="$4"
	local resume_worktree="${_DSI_WORKTREE_PATH:-}" resume_branch="${_DSI_WORKTREE_BRANCH:-}"
	local resume_request="$_DSI_RESUME_REQUEST"

	if ! _dsi_apply_prelaunch_ceremony_if_enabled "$issue_number" "$repo_slug" "$self_login"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "dispatch_ceremony_failed"
		return 1
	fi

	# Step 7: pre-create worktree
	if [[ "$_DSI_RESUME_MODE" -ne 1 ]] && ! _dsi_create_worktree "$issue_number" "$repo_slug"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "worktree_precreation_failed"
		return 1
	fi
	# Revalidate after claims/ceremony without substituting a different binding.
	if [[ "$_DSI_RESUME_MODE" -eq 1 ]]; then
		if ! _dsi_resolve_permission_resume "$issue_number" "$repo_slug" ||
			[[ "$_DSI_RESUME_SESSION" != "$session_key" || "$_DSI_RESUME_REQUEST" != "$resume_request" ||
				"$_DSI_WORKTREE_PATH" != "$resume_worktree" || "$_DSI_WORKTREE_BRANCH" != "$resume_branch" ]]; then
			_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "resume_binding_changed"
			return 1
		fi
		# Sequential resume: a managed generation needs a fresh reservation;
		# sealed or foreign generations are refused, legacy stays legacy.
		_dsi_set_launch_provenance "$issue_number" "$repo_slug"
		if ! _dsi_bind_worktree_lifetime "$issue_number" "$repo_slug" resume; then
			_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "resume_lifetime_refused"
			return 1
		fi
	fi

	# Step 7.5: re-check after worktree creation so an existing live process
	# on the same worktree cannot be joined by a second manual launch.
	if ! _dsi_guard_no_existing_dispatch "$issue_number" "$repo_slug" "$_DSI_WORKTREE_PATH"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "existing_dispatch_after_precreate"
		return 1
	fi
	# aidevops:trust-boundary — bind a short-lived credential and commit identity
	# only after the exact worktree/repository origin is known.
	if ! _dsi_prepare_worker_git_auth "$repo_slug" "$_DSI_WORKTREE_PATH" "$self_login"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "${_DSI_GIT_AUTH_FAILURE_REASON:-worker_git_auth_failed}"
		return 1
	fi

	# aidevops:trust-boundary — manual dispatch has the same immutable issue
	# instruction contract as Pulse and must fail closed before runtime launch.
	if ! lock_issue_for_worker "$issue_number" "$repo_slug"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "conversation_lock_failed"
		return 1
	fi

	# Steps 8-10 + report: launch worker, resolve real PID, register ledger,
	# print success summary. Extracted to keep cmd_dispatch under the 100-line
	# function-complexity gate (t3000).
	if ! _dsi_launch_and_report "$issue_number" "$repo_slug" "$self_login" "$session_key"; then
		_dsi_reset_after_prelaunch_failure "$issue_number" "$repo_slug" "$self_login" "worker_launch_failed"
		return 1
	fi
	_dsi_disarm_prelaunch_trap
	return 0
}

_dsi_apply_prelaunch_ceremony_if_enabled() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"

	# Step 5.5: pre-launch dispatch ceremony (t3000) — pulse-parity ownership
	# claim. Closes the race window between worker launch and the next pulse
	# cycle by transitioning status:queued + assignee=self atomically before
	# the worker spawns. Bypassed only via explicit --no-ceremony.
	if [[ "$_DSI_ARG_NO_CEREMONY" -eq 1 ]]; then
		return 0
	fi
	if ! _dsi_apply_dispatch_ceremony "$issue_number" "$repo_slug" \
		"$self_login" "$_DSI_ISSUE_META_JSON"; then
		return 1
	fi
	return 0
}

_dsi_reset_after_prelaunch_failure() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local reason="$4"
	_dsi_disarm_prelaunch_trap
	local live_worker_pid=""
	if live_worker_pid=$(_dsi_live_detached_worker_pid); then
		_dsi_warn "Detached worker PID ${live_worker_pid} is still alive; preserving repository-bound Git auth token for worker cleanup"
		_dsi_clear_worker_git_auth
	else
		_dsi_revoke_worker_git_auth
	fi
	_dsi_clear_launch_tracking

	_dsi_release_consensus_claim "$issue_number" "$repo_slug" "$self_login" "$reason" || true
	if [[ "$_DSI_ARG_NO_CEREMONY" -eq 1 ]]; then
		return 0
	fi
	_dsi_warn "Pre-launch failure (${reason}); restoring #${issue_number} to status:available"
	local -a reset_flags=()
	if [[ -n "$self_login" ]]; then
		reset_flags=(--remove-assignee "$self_login")
	fi
	set_issue_status "$issue_number" "$repo_slug" "available" \
		"${reset_flags[@]}" >/dev/null 2>&1 || true
	return 0
}

# Steps 7-9 of cmd_dispatch: launch the headless runtime, resolve the real
# worker PID from its log header, register it in the dispatch ledger with
# that PID (so liveness checks reflect the actual worker, not the wrapper),
# and emit the human-facing success summary.
# Args:
#   $1 issue_number
#   $2 repo_slug
#   $3 self_login
#   $4 session_key
# Reads: _DSI_ISSUE_URL, _DSI_LOG_DIR, _DSI_WORKTREE_PATH, _DSI_ISSUE_TITLE,
#        _DSI_TIER, _DSI_SELECTED_MODEL, _DSI_ARG_AGENT.
_dsi_launch_and_report() {
	local issue_number="$1"
	local repo_slug="$2"
	local self_login="$3"
	local session_key="$4"

	local prompt worker_log
	prompt=$(_dsi_build_prompt "$issue_number" "$_DSI_ISSUE_URL")
	worker_log="${_DSI_LOG_DIR}/manual-dispatch-${issue_number}-$(date +%Y%m%d-%H%M%S).log"
	# GH#36005: the worker argv carries this attempt (and drops any inherited
	# start marker) because a managed systemd unit does not inherit our env.
	_dsi_ensure_attempt_id
	_dsi_clear_launch_tracking
	_DSI_LAST_LAUNCH_LOG="$worker_log"
	local launch_pid
	launch_pid=$(_dsi_launch_worker \
		"$session_key" "$_DSI_WORKTREE_PATH" "$_DSI_ISSUE_TITLE" \
		"$prompt" "$_DSI_TIER" "$_DSI_SELECTED_MODEL" \
		"$_DSI_ARG_AGENT" "$worker_log" "$issue_number" "$repo_slug" "$self_login") || return 1

	_DSI_LAST_LAUNCH_PID="$launch_pid"
	local worker_pid resolved_pid=""
	worker_pid=$(_dsi_resolve_worker_pid "$worker_log" "$launch_pid")
	if resolved_pid=$(_dsi_extract_dispatched_pid "$worker_log"); then
		_DSI_LAST_DETACHED_WORKER_PID="$resolved_pid"
	fi
	_dsi_wait_for_worker_readiness "$issue_number" "$repo_slug" "$session_key" "$worker_pid" "$worker_log" || return 1
	if resolved_pid=$(_dsi_extract_dispatched_pid "$worker_log"); then
		worker_pid="$resolved_pid"
		_DSI_LAST_DETACHED_WORKER_PID="$resolved_pid"
	elif [[ -n "${_DSI_READINESS_WORKER_PID:-}" ]]; then
		worker_pid="$_DSI_READINESS_WORKER_PID"
	fi

	_dsi_register_ledger "$issue_number" "$repo_slug" "$session_key" "$worker_pid"
	_dsi_clear_launch_tracking

	_dsi_ok "Worker launched"
	_dsi_info "  Worker PID: ${worker_pid}"
	_dsi_info "  Issue:      #${issue_number} (${repo_slug})"
	_dsi_info "  Tier/model: ${_DSI_TIER} / ${_DSI_SELECTED_MODEL:-<auto>}"
	_dsi_info "  Agent:      ${_DSI_ARG_AGENT}"
	_dsi_info "  Worktree:   ${_DSI_WORKTREE_PATH}"
	_dsi_info "  Log:        ${worker_log}"
	_dsi_info "  Session:    ${session_key}"
	_dsi_info ""
	_dsi_info "Tail with:  tail -f ${worker_log}"
	return 0
}

#######################################
# Subcommand: status <issue> <slug>
# Reads the dispatch ledger for the given issue and pretty-prints the state,
# including a PID liveness check via kill -0 (same as dispatch-ledger-helper.sh
# cmd_check_issue). This ensures `status` and the pulse agree on whether a
# worker is actually running — not just recorded in the ledger.
# A live ledger PID whose identity cannot be observed is reported as
# unresolved rather than as a confident "No active dispatch" (GH#33916).
#######################################
cmd_status() {
	local issue_number="${1:-}"
	local repo_slug="${2:-}"

	if [[ -z "$issue_number" || -z "$repo_slug" ]]; then
		_dsi_err "status requires <issue_number> and <owner/repo>"
		return 2
	fi

	local record="" identity_rc=0 unresolved_record=""
	if record=$(_dsi_find_ledger_dispatch "$issue_number" "$repo_slug"); then
		_dsi_ledger_record_has_live_identity "$issue_number" "$repo_slug" "$record" || identity_rc=$?
		if [[ "$identity_rc" -eq 0 ]]; then
			_dsi_ok "Active dispatch for #${issue_number} (${repo_slug}):"
			_dsi_print_dispatch_details "$record"
			return 0
		fi
		[[ "$identity_rc" -eq 2 ]] && unresolved_record="$record"
	fi
	if record=$(_dsi_find_live_dispatch "$issue_number" "$repo_slug" ""); then
		_dsi_ok "Active dispatch for #${issue_number} (${repo_slug}) from live process evidence:"
		_dsi_print_dispatch_details "$record"
		return 0
	fi
	if [[ -n "$unresolved_record" ]]; then
		_dsi_warn "Unresolved dispatch for #${issue_number} (${repo_slug}): ledger PID is live but its worker identity could not be observed"
		_dsi_print_dispatch_details "$unresolved_record"
		return 0
	fi

	_dsi_info "No active dispatch for #${issue_number} in ${repo_slug}"
	return 0
}

_dispatch_usage() {
	cat <<'EOF'
Usage: dispatch-single-issue-helper.sh dispatch <issue_number> <owner/repo> [options]

Options:
  --model <id>    Advanced compatibility override for an exact model ID.
                  Prefer a tier:simple, tier:standard, or tier:thinking issue
                  label; runtime routing selects the preferred available
                  provider, model, and reasoning level. Default: standard.
  --agent <name>  Worker agent name. Default: Build+.
  --base <ref>    Worktree base branch/ref. Default: repo dispatch/PR base
                  policy from config, falling back to origin/HEAD.
  --dry-run       Print planned dispatch without launching.
  --no-ceremony   Skip the pre-launch ceremony (status:queued + assignee
                  normalization). Default: ceremony is ON. Use only
                  when you intentionally want to bypass dedup-visibility.
  -h, --help      Show this help.

Examples:
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --agent Build+
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --base origin/develop
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --dry-run
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --no-ceremony
EOF
	return 0
}

_usage() {
	cat <<'EOF'
Usage: dispatch-single-issue-helper.sh <command> [args]

Commands:
  dispatch <issue> <slug> [opts]   Launch a worker against a single issue.
  resume   <issue> <slug> [opts]   Resume a signed grant in its original manual worktree.
  status   <issue> <slug>          Show active dispatch state from ledger.
  repair-origin <slug> [--apply]   Realign origin after a verified same-ID
                                   repository transfer (GH#33629).
  help                             Show this help.

Examples:
  # Smoke-test a newly-filed issue
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --dry-run

  # Real dispatch (tier inferred from tier:simple, tier:standard, or tier:thinking)
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops

  # Runtime routing selects the preferred provider, model, and reasoning level
  # for that workload tier. --model remains an advanced compatibility override.

  # Force an agent name (default: Build+)
  dispatch-single-issue-helper.sh dispatch 20882 marcusquinn/aidevops --agent Build+

  # Check status
  dispatch-single-issue-helper.sh status 20882 marcusquinn/aidevops

When to use:
  - Smoke-testing a newly-filed issue without waiting for the next pulse cycle
  - Debugging dispatch failures (model selection, dedup gates, prompt shape)
  - Validating brief worker-readiness before committing pulse capacity
  - Manually retrying a failed dispatch after fixing the underlying issue

NOT a replacement for the pulse — the pulse handles capacity, throttling,
adaptive cadence, and many other concerns this CLI does NOT cover.

Exit codes:
  0  Success (worker launched, dry-run completed, or skipped: already claimed)
  1  Validation failure (issue not found, parent-task, unregistered or
     missing canonical repo path, origin identity drift/mismatch, existing
     worker/protected draft or other linked PR evidence — also under
     --dry-run, etc.)
  2  Invalid subcommand or missing required arg
  75 Dedup or PR-evidence lookup is uncertain; recovery checkpoint persisted
EOF
	return 0
}

main() {
	local _cmd="${1:-}"
	shift || true

	case "$_cmd" in
	dispatch)
		cmd_dispatch "$@"
		;;
	resume)
		cmd_resume "$@"
		;;
	status)
		cmd_status "$@"
		;;
	repair-origin)
		cmd_repair_origin "$@"
		;;
	-h | --help | help | "")
		_usage
		exit 0
		;;
	*)
		_dsi_err "Unknown command: $_cmd"
		_usage
		exit 2
		;;
	esac
}

# Only run main if executed directly (not sourced)
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	main "$@"
fi
