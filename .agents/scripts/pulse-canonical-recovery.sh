#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-canonical-recovery.sh — diagnose canonical worktree conflicts.
#
# Pulse may observe two canonical states that require human review:
#
#   1. Unmerged files: `error: Pulling is not possible because you have
#      unmerged files` — usually leftover `UU` state from a prior crash or
#      an interrupted human Git operation.
#   2. Local uncommitted changes, including human work or stale generated
#      metadata from an older writer.
#
# Recovery is diagnostic-only for human canonical checkouts. It never changes
# HEAD, refs, the index, tracked files, untracked files, or stashes. On dirty
# state, write a LOCAL advisory file
# (`~/.aidevops/advisories/canonical-recovery-<basename>.advisory`) with
# the exact remediation commands the user can run. The local file is
# surfaced in the session-start greeting via aidevops-update-check.sh —
# we never file GitHub issues for canonical-recovery failures because
# the advisory describes user-local state and would leak filesystem paths
# (username, drive topology) into the public maintainer tracker (t2871).
#
# Scope:
#   - Canonical repo paths only (`~/Git/<repo>/`). Worktrees have separate
#     ownership rules and are out of scope.
#   - Idempotency: per-repo attempt counting in a hot window prevents loops.
#   - Audit log: every action is recorded via `audit-log-helper.sh log`
#     using the `operation.verify` event type.
#
# Usage (standalone):
#   pulse-canonical-recovery.sh [--dry-run] <repo-path>
#   pulse-canonical-recovery.sh --help
#
# Usage (module, sourced by pulse-wrapper.sh):
#   Call `pulse_canonical_recover <repo-path>`. Returns 0 on no-recovery-needed
#   or successful recovery, 1 on persistent failure (advisory filed).

# Include guard — prevent double-sourcing when another module pulls us in.
[[ -n "${_PULSE_CANONICAL_RECOVERY_LOADED:-}" ]] && return 0 2>/dev/null || true
_PULSE_CANONICAL_RECOVERY_LOADED=1

# Resolve script directory so we can source shared-constants.sh when executed
# standalone. When sourced by pulse-wrapper.sh, SCRIPT_DIR is already defined
# and shared-constants.sh has already been sourced — source is idempotent via
# its own include guard.
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	# shellcheck disable=SC2155
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# shellcheck source=shared-constants.sh
# shellcheck disable=SC1091
source "${SCRIPT_DIR}/shared-constants.sh" || true
init_log_file 2>/dev/null || true

# shared-gh-wrappers.sh was previously sourced here so `_pcr_file_advisory`
# could call `gh_create_issue`. Removed in t2871: advisories now write to
# the local channel (`~/.aidevops/advisories/`) and never touch GitHub.
# Reintroduce the source line ONLY if a future feature in this module needs
# a real `gh` call.

# -----------------------------------------------------------------------------
# Configuration constants
# -----------------------------------------------------------------------------

# Hot-loop guard — if this many recovery attempts fire on the same repo within
# the window, stop trying and file an advisory.
PULSE_CANONICAL_RECOVERY_HOT_WINDOW="${PULSE_CANONICAL_RECOVERY_HOT_WINDOW:-3600}"          # 1h
PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS="${PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS:-3}"

# State file for attempt timestamps. JSON: {"<repo_path>": [ts1, ts2, ...]}.
PULSE_CANONICAL_RECOVERY_STATE="${PULSE_CANONICAL_RECOVERY_STATE:-${HOME}/.aidevops/.agent-workspace/supervisor/canonical-recovery-state.json}"

# Local advisory directory — surfaced in session greeting via
# aidevops-update-check.sh::_check_advisories.  This is the canonical channel
# for user-actionable warnings about local-machine state.  Filing a GitHub
# issue here would leak `${repo_path}` (username, drive topology, possibly
# private repo names) into a public maintainer tracker — only the affected
# user can act on canonical-recovery failures, so cloud filing has zero
# diagnostic value to maintainers and a non-trivial privacy cost (t2871).
PULSE_CANONICAL_RECOVERY_ADVISORY_DIR="${PULSE_CANONICAL_RECOVERY_ADVISORY_DIR:-${HOME}/.aidevops/advisories}"

# The audit-log-helper's event-type allowlist is closed. `operation.verify`
# is the closest fit for "pulse took a verified deterministic action".
readonly _CANONICAL_RECOVERY_AUDIT_EVENT="operation.verify"

# Advisory headline used in both the local advisory file (line 1, surfaced
# in session greeting) and the legacy GitHub-issue title-suffix constant.
# Kept under the legacy name so downstream tooling that searched for filed
# issues by title can still recognise pre-t2871 issues if any survive.
readonly _CANONICAL_RECOVERY_ADVISORY_TITLE_SUFFIX="canonical worktree conflict — manual intervention required"

# Dry-run flag — CLI `--dry-run` or env `DRY_RUN=1`. Module-local copy so we
# don't pollute the caller's environment when sourced.
_PULSE_CANONICAL_RECOVERY_DRY_RUN="${DRY_RUN:-0}"

# -----------------------------------------------------------------------------
# Logging + audit helpers
# -----------------------------------------------------------------------------

_pcr_log() {
	# Unified log line — writes to $LOGFILE when set (pulse context), otherwise
	# stderr (standalone). Never throws.
	local log_dir=""
	if [[ -n "${LOGFILE:-}" ]]; then
		log_dir=$(dirname "$LOGFILE" 2>/dev/null) || log_dir=""
	fi
	if [[ -n "${LOGFILE:-}" && -n "$log_dir" && -w "$log_dir" ]]; then
		printf '[pulse-canonical-recovery] %s\n' "$*" >>"$LOGFILE" 2>/dev/null || true
	else
		printf '[pulse-canonical-recovery] %s\n' "$*" >&2
	fi
	return 0
}

_pcr_is_dry_run() {
	[[ "$_PULSE_CANONICAL_RECOVERY_DRY_RUN" == "1" ]]
}

_pcr_audit() {
	# Record an audit-log entry. Never throws; audit-log-helper failures are
	# non-fatal so a missing helper or quota issue doesn't break the pulse.
	# `_PCR_AUDIT_HELPER` env override exists for test fixtures so they can
	# stub the helper without overriding SCRIPT_DIR (which would also break
	# shared-gh-wrappers.sh sourcing). Production callers leave it unset.
	local op="$1"
	local repo_path="$2"
	local outcome="$3"

	local helper="${_PCR_AUDIT_HELPER:-${SCRIPT_DIR}/audit-log-helper.sh}"
	[[ -x "$helper" ]] || return 0

	"$helper" log "$_CANONICAL_RECOVERY_AUDIT_EVENT" \
		"canonical-recovery: ${op} ${repo_path} — ${outcome}" \
		--detail "op=canonical-recovery.${op}" \
		--detail "repo=${repo_path}" \
		--detail "outcome=${outcome}" >/dev/null 2>&1 || true
	return 0
}

# Returns 0 when jq is available, 1 otherwise. Emits a one-shot warning the
# first time it returns 1 in the lifetime of this process so missing jq is
# loud but not log-spammy. Callers that depend on jq for correctness MUST
# treat a non-zero return as fail-closed (never fail-open) — jq is required
# for the hot-loop guard's persistence layer; without it we cannot count
# attempts across pulse cycles.
_pcr_jq_required() {
	if command -v jq >/dev/null 2>&1; then
		return 0
	fi
	if [[ -z "${_PCR_JQ_WARN_EMITTED:-}" ]]; then
		_pcr_log "jq is required for the hot-loop guard but is not installed — recovery will fail-closed (escalate to advisory) on every call. Install jq to restore loop-prevention."
		_PCR_JQ_WARN_EMITTED=1
	fi
	return 1
}

# -----------------------------------------------------------------------------
# State detection + attempt counting
# -----------------------------------------------------------------------------

# Untracked OS/runtime metadata that never represents human work (t19020).
# Finder writes .DS_Store into any browsed directory, and OpenCode installs
# plugin dependencies under .opencode/ (its generated .gitignore misses npm's
# lockfile). These alone must not ask a human to review a canonical checkout;
# every tracked edit and any other untracked path still counts.
# Args: $1 - one `git status --porcelain -z --untracked-files=all` record
# (NUL-delimited, so paths are raw rather than C-quoted, and untracked
# directories are expanded to files). Returns 0 when it is noise.
_pcr_is_metadata_noise() {
	local row="$1"
	local path=""
	[[ "$row" == '?? '* ]] || return 1
	path="${row:3}"
	case "${path##*/}" in
	.DS_Store | Thumbs.db | desktop.ini) return 0 ;;
	esac
	case "$path" in
	.opencode/package-lock.json | .opencode/bun.lock | .opencode/package.json | .opencode/node_modules/*) return 0 ;;
	esac
	return 1
}

# Return 0 when repo_path is registered in repos.json (GH#43285).
_pcr_is_registered_repo() {
	local repo_path="$1"
	local config_path="${AIDEVOPS_REPOS_CONFIG:-${HOME}/.config/aidevops/repos.json}"
	local target_real="" rows="" entry_path="" entry_real=""
	[[ -f "$config_path" && -d "$repo_path" ]] || return 1
	command -v jq >/dev/null 2>&1 || return 1
	target_real=$(cd "$repo_path" 2>/dev/null && pwd -P) || return 1
	rows=$(jq -r '.initialized_repos[]? | (.path // .repo_path // "")' "$config_path" 2>/dev/null) || return 1
	while IFS= read -r entry_path; do
		[[ -n "$entry_path" ]] || continue
		case "$entry_path" in
		~/*) entry_path="${HOME}/${entry_path#~/}" ;;
		esac
		entry_real=$(cd "$entry_path" 2>/dev/null && pwd -P) || continue
		[[ "$entry_real" == "$target_real" ]] && return 0
	done <<<"$rows"
	return 1
}

# Detect repo state. Echoes one of:
#   "clean" | "unmerged" | "uncommitted" | "missing-git" | "not-a-repo"
# Unmerged wins over uncommitted, so the scan stops early only on a conflict.
_pcr_detect_state() {
	local repo_path="$1"
	local is_registered="${2:-0}"
	local row="" state="clean" skip_next=0
	if ! git -C "$repo_path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		if [[ "$is_registered" -eq 1 ]] || _pcr_is_registered_repo "$repo_path"; then
			printf 'missing-git'
		else
			printf 'not-a-repo'
		fi
		return 0
	fi
	while IFS= read -r -d '' row; do
		# A rename/copy record is followed by its source path as a bare record.
		if [[ "$skip_next" -eq 1 ]]; then
			skip_next=0
			continue
		fi
		[[ -n "$row" ]] || continue
		case "${row:0:2}" in
		UU | AA | DD | AU | UA | DU | UD)
			state="unmerged"
			break
			;;
		R? | C? | ?R | ?C) skip_next=1 ;;
		esac
		_pcr_is_metadata_noise "$row" && continue
		state="uncommitted"
	done < <(git -C "$repo_path" status --porcelain -z --untracked-files=all 2>/dev/null)
	printf '%s' "$state"
	return 0
}

# Count attempts in the hot window for this repo. Echoes integer.
# When jq is missing, returns MAX_ATTEMPTS so the caller's threshold check
# trips and we escalate straight to advisory rather than silently looping
# without a working guard. This is fail-closed by design.
_pcr_attempts_in_window() {
	local repo_path="$1"
	if ! _pcr_jq_required; then
		printf '%d' "$PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS"
		return 0
	fi
	local now cutoff
	now=$(date +%s)
	cutoff=$((now - PULSE_CANONICAL_RECOVERY_HOT_WINDOW))
	if [[ ! -f "$PULSE_CANONICAL_RECOVERY_STATE" ]]; then
		printf '0'
		return 0
	fi
	jq --arg path "$repo_path" --argjson cutoff "$cutoff" -r \
		'(.[$path] // []) | map(select(. >= $cutoff)) | length' \
		"$PULSE_CANONICAL_RECOVERY_STATE" 2>/dev/null || printf '0'
	return 0
}

# Record one attempt timestamp. Old entries outside the window are pruned.
# When jq is missing, this is a no-op — the missing-jq path in
# `_pcr_attempts_in_window` already escalates immediately, so persistence
# adds no value.
_pcr_record_attempt() {
	local repo_path="$1"
	local now cutoff state_dir
	now=$(date +%s)
	cutoff=$((now - PULSE_CANONICAL_RECOVERY_HOT_WINDOW))
	state_dir=$(dirname "$PULSE_CANONICAL_RECOVERY_STATE")
	mkdir -p "$state_dir" 2>/dev/null || true
	_pcr_jq_required || return 0

	local existing="{}"
	if [[ -f "$PULSE_CANONICAL_RECOVERY_STATE" ]]; then
		existing=$(cat "$PULSE_CANONICAL_RECOVERY_STATE" 2>/dev/null) || existing="{}"
		echo "$existing" | jq -e '.' >/dev/null 2>&1 || existing="{}"
	fi
	local tmp="${PULSE_CANONICAL_RECOVERY_STATE}.tmp.$$"
	if echo "$existing" | jq --arg path "$repo_path" --argjson now "$now" --argjson cutoff "$cutoff" \
		'.[$path] = ((.[$path] // []) + [$now] | map(select(. >= $cutoff)))' \
		>"$tmp" 2>/dev/null; then
		mv "$tmp" "$PULSE_CANONICAL_RECOVERY_STATE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
	else
		rm -f "$tmp" 2>/dev/null
	fi
	return 0
}

# -----------------------------------------------------------------------------
# Advisory filing
# -----------------------------------------------------------------------------
#
# Channel design (t2871 — privacy fix):
#
# Canonical-recovery failures describe the affected user's local machine state
# (their worktree, their stash, their merge conflicts). Only the affected user
# can run the remediation commands; maintainers cannot act on these reports.
#
# We therefore write to the LOCAL advisory channel
# (`~/.aidevops/advisories/*.advisory`) which `aidevops-update-check.sh::
# _check_advisories` surfaces in the session-start TUI toast. This avoids
# leaking filesystem paths (username, drive topology, repo names) into the
# public framework issue tracker.
#
# Pre-t2871 behaviour filed GitHub issues against `marcusquinn/aidevops` with
# `${repo_path}` substituted verbatim — that channel was the wrong design
# (cloud-filing local advisories) AND a privacy bug. See GH#20934, #20936-
# 20941 for the leaked issues that motivated this rewrite.

# Sanitise an absolute filesystem path for any context that might be
# transmitted off the user's machine (logs, telemetry, future scanners).
# Defence-in-depth: the local advisory channel does not transmit, but if a
# log line gets shipped to OTEL or a future contribution-watch scanner picks
# up advisory text, the substitution still applies.
#
# Substitutions:
#   $HOME prefix              → ~
#   /Users/<name>/            → /Users/<user>/
#   /home/<name>/             → /home/<user>/
#   /mnt/data/<name>/         → /mnt/data/<user>/   (and similar /mnt/* roots)
#
# The original `repo_path` is NEVER stored — we recompute the basename
# separately so the advisory file name uses only the leaf repo identifier.
_pcr_sanitise_path() {
	local raw="$1"
	[[ -n "$raw" ]] || { printf ''; return 0; }

	# 1. $HOME prefix → ~ (covers macOS /Users/<me> and Linux /home/<me>
	#    when the user is the current login).
	# Strip any trailing slash so the boundary check works reliably.
	local h="${HOME%/}"
	if [[ -n "$h" && ( "$raw" == "$h" || "$raw" == "$h/"* ) ]]; then
		printf '~%s' "${raw#"$h"}"
		return 0
	fi

	# 2. Other users' home directories — strip the username segment.
	#    Bash 3.2 compatible: no =~ named captures.
	case "$raw" in
		/Users/*/*)
			# /Users/<name>/<rest> → /Users/<user>/<rest>
			local rest="${raw#/Users/}"
			rest="${rest#*/}"
			printf '/Users/<user>/%s' "$rest"
			return 0
			;;
		/home/*/*)
			local rest="${raw#/home/}"
			rest="${rest#*/}"
			printf '/home/<user>/%s' "$rest"
			return 0
			;;
		/mnt/*/*/*)
			# /mnt/<volume>/<name>/<rest> — strip the user segment but keep
			# the volume label since that's not PII (e.g. /mnt/data/<user>/Git).
			local volume="${raw#/mnt/}"
			volume="${volume%%/*}"
			local rest_after_volume="${raw#"/mnt/${volume}/"}"
			rest_after_volume="${rest_after_volume#*/}"
			printf '/mnt/%s/<user>/%s' "$volume" "$rest_after_volume"
			return 0
			;;
	esac

	# 3. Fallback — emit the basename only. We never want to emit unknown
	#    absolute paths verbatim because they may carry usernames or other
	#    PII that the cases above didn't catch.
	printf '<repo>/%s' "$(basename "$raw")"
	return 0
}

# Compose the advisory body. The body is read by humans in their own
# terminal (via session greeting) and may also be eyeballed in the
# advisory file directly. Paths are sanitised — the user can mentally
# re-substitute their own home directory.
_pcr_advisory_body() {
	local repo_path="$1"
	local failure_mode="$2"
	local repo_basename
	repo_basename=$(basename "$repo_path")
	local sanitised
	sanitised=$(_pcr_sanitise_path "$repo_path")
	if [[ "$failure_mode" == "missing-git" ]]; then
		cat <<EOF
[CANONICAL DIAGNOSTIC] ${repo_basename} is missing .git metadata

  Pulse found a registered canonical checkout without a valid .git directory at:
      ${sanitised}

  Failure mode: ${failure_mode}
  Effect:       Diagnostic only. Pulse cannot refresh this canonical checkout
                or create linked worktrees until .git metadata is restored.

  Audited recovery (preserves leftovers and gitignored directories):

    canonical-recovery-helper.sh reclone \\
      --repo ${sanitised} \\
      --slug <OWNER/REPO> \\
      --issue <N> \\
      --confirm RECLONE_CANONICAL

  See: reference/dirty-worktree-preservation.md
  Dismiss after fixing:  aidevops security dismiss canonical-recovery-${repo_basename}
EOF
		return 0
	fi
	cat <<EOF
[CANONICAL DIAGNOSTIC] ${repo_basename} requires manual review

  Pulse found a human canonical checkout requiring review at:
      ${sanitised}

  Failure mode: ${failure_mode}
  Effect:       Diagnostic only. Pulse issue and PR processing continue, but
                this checkout is not auto-synchronized and local quality scans
                skip it until the working tree is clean.

  Inspection (run in a SEPARATE terminal, not in AI chat):

    cd ${sanitised}
    git status
    git diff
    git diff --cached
    git ls-files --others --exclude-standard

  Resolve or preserve this state manually. Pulse will not mutate this checkout.
  Audited preservation route: reference/dirty-worktree-preservation.md

  Dismiss after fixing:  aidevops security dismiss canonical-recovery-${repo_basename}
EOF
	return 0
}

# File a local advisory. Idempotent — overwriting an existing advisory file
# is fine because the content is deterministic from (repo_basename,
# failure_mode) and any concurrent failure for the same repo describes the
# same condition. Honours dry-run.
#
# Advisory file naming: `canonical-recovery-<basename>.advisory`. Surfaced in
# session greeting by `aidevops-update-check.sh::_check_advisories` (line 1
# becomes the toast summary). Dismissable via
# `aidevops security dismiss canonical-recovery-<basename>`.
_pcr_file_advisory() {
	local repo_path="$1"
	local failure_mode="$2"
	local repo_basename
	repo_basename=$(basename "$repo_path")

	# Sanitise the basename for filesystem safety — strip anything that
	# isn't [A-Za-z0-9._-]. Practically all repo basenames are safe, but
	# defensive: a basename containing `/` or shell metacharacters could
	# escape the advisory directory if we trusted it raw. Bash 3.2 safe.
	local safe_basename
	safe_basename=$(printf '%s' "$repo_basename" | tr -c 'A-Za-z0-9._-' '_')
	[[ -n "$safe_basename" ]] || safe_basename="unknown"

	local advisory_file="${PULSE_CANONICAL_RECOVERY_ADVISORY_DIR}/canonical-recovery-${safe_basename}.advisory"

	if _pcr_is_dry_run; then
		_pcr_log "[dry-run] would write advisory: ${advisory_file}"
		return 0
	fi

	# Ensure the advisory directory exists. mkdir -p is a no-op if present.
	if ! mkdir -p "$PULSE_CANONICAL_RECOVERY_ADVISORY_DIR" 2>/dev/null; then
		_pcr_log "could not create advisory dir: $PULSE_CANONICAL_RECOVERY_ADVISORY_DIR"
		return 0
	fi

	# Compose body — sanitised paths only; no username/drive-topology leak.
	local body
	body=$(_pcr_advisory_body "$repo_path" "$failure_mode")

	# Atomic write via tmp+rename so a partial write never leaves a torn
	# advisory file (which would surface garbled in the session greeting).
	local tmp="${advisory_file}.tmp.$$"
	if ! printf '%s\n' "$body" >"$tmp" 2>/dev/null; then
		_pcr_log "could not write advisory tmp file: $tmp"
		rm -f "$tmp" 2>/dev/null
		return 0
	fi
	if ! mv "$tmp" "$advisory_file" 2>/dev/null; then
		_pcr_log "could not finalise advisory file: $advisory_file"
		rm -f "$tmp" 2>/dev/null
		return 0
	fi

	_pcr_log "advisory filed locally: ${advisory_file}"
	return 0
}

_pcr_hot_loop_guard_allows_recovery() {
	local repo_path="$1"
	local state="$2"
	local attempts
	attempts=$(_pcr_attempts_in_window "$repo_path")
	if [[ "$attempts" -ge "$PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS" ]]; then
		_pcr_log "exceeded ${PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS} attempts/${PULSE_CANONICAL_RECOVERY_HOT_WINDOW}s for $repo_path (state=$state) — escalating"
		_pcr_audit "escalate" "$repo_path" "advisory:${state}"
		_pcr_file_advisory "$repo_path" "$state"
		return 1
	fi
	return 0
}

# -----------------------------------------------------------------------------
# Public entry point
# -----------------------------------------------------------------------------

# Main recovery routine. Returns 0 on clean / recovered, 1 on persistent
# failure (with advisory filed). Never throws.
pulse_canonical_recover() {
	local is_registered=0
	if [[ "${1:-}" == "--registered" ]]; then
		is_registered=1
		shift
	fi
	local repo_path="${1:-}"
	[[ -n "$repo_path" ]] || { _pcr_log "no repo_path provided"; return 1; }
	[[ -d "$repo_path" ]] || { _pcr_log "repo path missing: $repo_path"; return 0; }

	local state
	state=$(_pcr_detect_state "$repo_path" "$is_registered")

	if [[ "$state" == "not-a-repo" ]]; then
		return 0
	fi
	if [[ "$state" == "clean" ]]; then
		_pcr_is_dry_run && _pcr_log "no recovery needed: $repo_path (clean)"
		return 0
	fi

	if _pcr_is_dry_run; then
		_pcr_log "[dry-run] would report state=${state} on $repo_path"
		_pcr_audit "dry-run" "$repo_path" "state:${state}"
		return 0
	fi

	_pcr_record_attempt "$repo_path"
	_pcr_log "diagnostic-only canonical state: ${repo_path} (state=${state})"
	_pcr_audit "diagnose" "$repo_path" "advisory:${state}"
	_pcr_file_advisory "$repo_path" "$state"
	return 1
}

# -----------------------------------------------------------------------------
# Standalone CLI
# -----------------------------------------------------------------------------

_pcr_print_help() {
	cat <<'EOF'
pulse-canonical-recovery.sh — diagnose canonical worktree conflicts

Usage:
  pulse-canonical-recovery.sh [--dry-run] <repo-path>
  pulse-canonical-recovery.sh --help

Options:
  --dry-run     Detect state and log planned actions without executing them.
  --help, -h    Show this message.

Exit codes:
  0  No diagnostic needed, or dry-run completed.
  1  Canonical state needs human review; local advisory filed.
  2  Usage error (missing or extra arguments).

Environment:
  PULSE_CANONICAL_RECOVERY_HOT_WINDOW          Window (s) for attempt counting
                                                (default: 3600).
  PULSE_CANONICAL_RECOVERY_MAX_ATTEMPTS        Max attempts in window before
                                                escalating (default: 3).
  PULSE_CANONICAL_RECOVERY_STATE               State file path
                                                (default: ~/.aidevops/.agent-workspace/supervisor/canonical-recovery-state.json).
  DRY_RUN                                      Set to 1 for dry-run via env
                                                (alternative to --dry-run).
EOF
}

_pcr_main() {
	local repo_path=""
	local is_registered=0
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
			--dry-run)
				_PULSE_CANONICAL_RECOVERY_DRY_RUN=1
				shift
				;;
			--registered)
				is_registered=1
				shift
				;;
			--help | -h)
				_pcr_print_help
				return 0
				;;
			-*)
				_pcr_log "unknown option: $arg"
				_pcr_print_help >&2
				return 2
				;;
			*)
				if [[ -n "$repo_path" ]]; then
					_pcr_log "extra positional argument: $arg"
					_pcr_print_help >&2
					return 2
				fi
				repo_path="$arg"
				shift
				;;
		esac
	done

	if [[ -z "$repo_path" ]]; then
		_pcr_log "repo-path is required"
		_pcr_print_help >&2
		return 2
	fi

	if [[ "$is_registered" -eq 1 ]]; then
		pulse_canonical_recover --registered "$repo_path"
	else
		pulse_canonical_recover "$repo_path"
	fi
	return $?
}

# When executed directly (not sourced), run _pcr_main.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
	_pcr_main "$@"
	exit $?
fi
