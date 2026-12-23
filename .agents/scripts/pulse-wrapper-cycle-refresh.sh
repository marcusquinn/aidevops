#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Pulse Wrapper Cycle -- Repo Refresh
# =============================================================================
# Default-branch refresh, tip-object caching and pulse state-file epoch helpers.
# Split from pulse-wrapper-cycle.sh (GH#43654); function bodies moved verbatim.
#
# Usage: source "${SCRIPT_DIR}/pulse-wrapper-cycle-refresh.sh"
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_PULSE_WRAPPER_CYCLE_REFRESH_LIB_LOADED:-}" ]] && return 0
_PULSE_WRAPPER_CYCLE_REFRESH_LIB_LOADED=1

#######################################
# Run one unattended Git network read in a subshell that owns the GitHub
# credential isolation (GH#34511), so an inherited OS helper never prompts and
# the process-scoped configuration does not leak to the caller.
# Arguments: git arguments
# Returns: git exit status; 1 when isolation is unavailable (fails closed)
#######################################
_pulse_unattended_git() {
	local git_rc=0
	(
		declare -F _ptsw_isolate_github_git_auth >/dev/null 2>&1 || exit 1
		_ptsw_isolate_github_git_auth || exit 1
		git "$@"
	) || git_rc=$?
	return "$git_rc"
}

#######################################
# t2433/GH#20071: Refresh a repo from remote before the large-file gate
# measures it. Without this, stale local checkouts (post-split-PR) cause
# the gate to fire on pre-split line counts, creating spurious file-size-debt
# issues every cycle until a worker dispatch triggers a pull independently.
#
# Idempotent within a process: uses _PULSE_REFRESHED_THIS_CYCLE (associative
# array declared in pulse-wrapper-config.sh) as a cycle-scoped sentinel
# keyed by repo_path. The first call for a given path diagnoses remote drift;
# subsequent calls in the same process are no-ops. The
# array is inherited empty by every subshell (dispatch subshell,
# run_stage_with_timeout fork) so each independent context starts fresh
# — this is intentional: each context needs at most one diagnostic per repo.
#
# Canonical automation remains read-only: ls-remote compares the remote tip
# without mutating the checkout, and the audited recovery helper owns repairs.
# GH#38785: when the checkout lags, the pinned tip's objects are fetched into
# a pulse-owned sidecar object cache (the canonical refs, HEAD, index, worktree
# and object store stay untouched) so the large-file gate can measure pinned
# remote blobs instead of deferring forever.
#
# GH#17584 context preserved: the original motivation for pulling before
# worker dispatch (workers close issues as "Invalid — file does not exist"
# on stale checkouts) is covered here at the EARLIER point — before any
# gate evaluation — rather than the later worker-launch point.
#
# Arguments:
#   $1 - repo_path: absolute path to the git working tree to refresh
# Returns: always 0 (failures are logged but never fatal — callers proceed
#   with current checkout, same as the previous git pull || { warn; } pattern)
#######################################
_pulse_refresh_default_branch() {
	local repo_path="$1"
	local default_branch=""

	if declare -F _get_default_branch_for_repo >/dev/null 2>&1; then
		default_branch=$(_get_default_branch_for_repo "$repo_path" 2>/dev/null) || default_branch=""
	else
		# GH#41208: full refname; --short is ambiguous under a local origin/* ref.
		default_branch=$(git -C "$repo_path" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || default_branch=""
		[[ "$default_branch" == refs/remotes/origin/?* ]] || default_branch=""
		default_branch="${default_branch#refs/remotes/origin/}"
	fi

	[[ -n "$default_branch" ]] || return 1
	printf '%s\n' "$default_branch"
	return 0
}

_pulse_refresh_should_skip_repo() {
	local repo_path="$1"
	local default_branch=""
	local current_branch=""
	local upstream_ref=""
	local upstream_remote=""
	local upstream_branch=""

	default_branch=$(_pulse_refresh_default_branch "$repo_path") || default_branch=""

	if [[ -z "$default_branch" ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — no origin/HEAD set" >>"$LOGFILE"
		return 0
	fi
	if ! git -C "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/${default_branch}^{commit}" >/dev/null 2>&1; then
		_pulse_refresh_default_moved_advisory "$repo_path" "$default_branch" moved
		return 0
	fi
	_pulse_refresh_default_moved_advisory "$repo_path" "$default_branch" ok

	current_branch=$(git -C "$repo_path" symbolic-ref --quiet --short HEAD 2>/dev/null) || current_branch=""
	if [[ -z "$current_branch" ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — detached HEAD" >>"$LOGFILE"
		return 0
	fi

	if [[ "$current_branch" != "$default_branch" ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — on ${current_branch}, expected ${default_branch}" >>"$LOGFILE"
		return 0
	fi

	upstream_ref=$(git -C "$repo_path" rev-parse --abbrev-ref --symbolic-full-name '@{u}' 2>/dev/null) || upstream_ref=""
	if [[ -z "$upstream_ref" || "$upstream_ref" != */* ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — upstream is not configured" >>"$LOGFILE"
		return 0
	fi

	upstream_remote="${upstream_ref%%/*}"
	upstream_branch="${upstream_ref#*/}"
	if [[ "$upstream_remote" != "origin" || "$upstream_branch" != "$default_branch" ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — upstream ${upstream_ref} is not origin/${default_branch}; repair: canonical-recovery-helper.sh repair-upstream --repo ${repo_path} --issue <N> --confirm REPAIR_CANONICAL_UPSTREAM" >>"$LOGFILE"
		return 0
	fi

	local ls_remote_exit=0
	_pulse_unattended_git -C "$repo_path" ls-remote --exit-code "$upstream_remote" "refs/heads/${upstream_branch}" >/dev/null 2>&1 || ls_remote_exit=$?
	if [[ "$ls_remote_exit" -eq 2 ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: noncanonical or missing upstream for ${repo_path} — upstream ${upstream_ref} does not exist" >>"$LOGFILE"
		return 0
	fi
	if [[ "$ls_remote_exit" -ne 0 ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: refresh skipped: could not verify upstream ${upstream_ref} for ${repo_path} — git ls-remote exited ${ls_remote_exit}" >>"$LOGFILE"
		return 0
	fi

	return 1
}

#######################################
# GH#38785: Run a command with inherited repository-location variables cleared,
# so sidecar Git calls can never be redirected into another (canonical)
# repository or borrow foreign alternates. Subshell-scoped; caller env intact.
# Arguments: command and its arguments (e.g. git ..., _pulse_unattended_git ...)
# Returns: the command's exit status
#######################################
_pulse_git_isolated_env() {
	local cmd_rc=0
	(
		unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_NAMESPACE \
			GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX
		"$@"
	) || cmd_rc=$?
	return "$cmd_rc"
}

#######################################
# GH#38785: Stable per-path key "<sanitized-basename>-<cksum>" so repositories
# sharing a basename never share pulse state. Only the basename is readable.
# Arguments: key_source (path whose identity is hashed), repo_path
# Stdout: key
# Returns: 0 resolved; 1 empty basename or hash failure
#######################################
_pulse_tip_object_key() {
	local key_source="$1"
	local repo_path="$2"
	local hash="" safe_basename=""

	safe_basename=$(basename "$repo_path")
	safe_basename=$(printf '%s' "$safe_basename" | tr -c 'A-Za-z0-9._-' '_')
	[[ -n "$safe_basename" ]] || return 1
	hash=$(printf '%s' "$key_source" | cksum | awk '{print $1}') || return 1
	[[ "$hash" =~ ^[0-9]+$ ]] || return 1
	printf '%s-%s' "$safe_basename" "$hash"
	return 0
}

#######################################
# GH#38785: Path of the pulse-owned sidecar object cache for a canonical
# checkout. The canonical Git guard forbids fetching into canonical object
# stores, so tip objects go into a bare cache that borrows the canonical
# objects via objects/info/alternates. Keyed by the common Git directory.
# Arguments: repo_path
# Stdout: cache directory path (may not exist yet)
# Returns: 0 resolved; 1 not a Git checkout
#######################################
_pulse_tip_object_cache_dir() {
	local repo_path="$1"
	local common_dir="" key="" state_dir=""

	common_dir=$(_pulse_git_isolated_env git -C "$repo_path" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
	[[ -n "$common_dir" && -d "${common_dir}/objects" ]] || return 1
	key=$(_pulse_tip_object_key "$common_dir" "$repo_path") || return 1
	state_dir="${PULSE_TIP_OBJECTS_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/supervisor}"
	printf '%s/canonical-object-cache/%s.git' "$state_dir" "$key"
	return 0
}

#######################################
# GH#38785: Resolve the canonical origin URL for a fetch run from the sidecar
# cache. Git resolves a relative local URL from the checkout top level, so a
# relative path must be made absolute before running from another directory.
# Absolute paths, scheme://, and scp-style host:path URLs pass through.
# Arguments: repo_path, remote_url
# Stdout: fetchable URL
# Returns: 0 resolved; 1 relative local path that does not resolve
#######################################
_pulse_resolve_fetch_url() {
	local repo_path="$1"
	local remote_url="$2"
	local base="" resolved=""

	if [[ "$remote_url" == /* || "$remote_url" == *://* || "$remote_url" =~ ^[^/]+: ]]; then
		printf '%s' "$remote_url"
		return 0
	fi
	base=$(_pulse_git_isolated_env git -C "$repo_path" rev-parse --show-toplevel 2>/dev/null) || base="$repo_path"
	resolved=$(cd "$base" 2>/dev/null && cd "$remote_url" 2>/dev/null && pwd -P) || return 1
	[[ -n "$resolved" ]] || return 1
	printf '%s' "$resolved"
	return 0
}

#######################################
# GH#38785: Fetch the remote default-branch tip objects for a lagging
# canonical mirror into its sidecar cache. The canonical refs, HEAD, index,
# worktree and object store are never written. A destination-less refspec with
# an empty --refmap and --no-write-fetch-head stores objects only; alternates
# make the canonical refs the negotiation base, so only the missing delta
# transfers. Each fetch builds a fresh staging cache and swaps it in, so disk
# use stays bounded to one delta and readers never see a partial cache.
# Arguments: repo_path, default_branch, remote_sha (pinned by ls-remote)
# Returns: 0 when the cache holds the pinned commit afterwards, 1 otherwise
#######################################
_pulse_refresh_fetch_tip_objects() {
	local repo_path="$1"
	local default_branch="$2"
	local remote_sha="$3"
	local cache_dir="" cache_parent="" common_dir="" remote_url="" staging="" previous=""

	[[ -n "$repo_path" && -n "$default_branch" ]] || return 1
	[[ "$remote_sha" =~ ^[0-9a-fA-F]{40}$ ]] || return 1
	cache_dir=$(_pulse_tip_object_cache_dir "$repo_path") || return 1
	if [[ -d "$cache_dir" ]] && _pulse_git_isolated_env git -C "$cache_dir" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
		return 0
	fi
	common_dir=$(_pulse_git_isolated_env git -C "$repo_path" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
	remote_url=$(_pulse_git_isolated_env git -C "$repo_path" config --get remote.origin.url 2>/dev/null) || return 1
	[[ -n "$remote_url" ]] || return 1
	remote_url=$(_pulse_resolve_fetch_url "$repo_path" "$remote_url") || return 1
	cache_parent="${cache_dir%/*}"
	mkdir -p "$cache_parent" 2>/dev/null || return 1
	staging="${cache_dir}.staging.$$"
	rm -rf "$staging" 2>/dev/null || return 1
	# -C the (non-repository) cache parent so the guard never sees a canonical cwd;
	# every sidecar Git call clears inherited repository-location variables.
	if ! _pulse_git_isolated_env git -C "$cache_parent" init --quiet --bare "${staging##*/}" >/dev/null 2>&1 \
		|| ! printf '%s/objects\n' "$common_dir" >"${staging}/objects/info/alternates" \
		|| ! _pulse_git_isolated_env _pulse_unattended_git -C "$staging" -c gc.auto=0 -c maintenance.auto=false \
			fetch --quiet --no-tags --no-recurse-submodules --no-write-fetch-head \
			--refmap= "$remote_url" "refs/heads/${default_branch}" >/dev/null 2>&1 \
		|| ! _pulse_git_isolated_env git -C "$staging" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
		rm -rf "$staging" 2>/dev/null
		return 1
	fi
	previous="${cache_dir}.previous.$$"
	if [[ -d "$cache_dir" ]] && ! mv "$cache_dir" "$previous" 2>/dev/null; then
		rm -rf "$staging" 2>/dev/null
		return 1
	fi
	if ! mv "$staging" "$cache_dir" 2>/dev/null; then
		rm -rf "$staging" "$previous" 2>/dev/null
		return 1
	fi
	rm -rf "$previous" 2>/dev/null
	return 0
}

#######################################
# GH#38785: Drop the sidecar cache once the canonical checkout holds the tip.
# Arguments: repo_path
# Returns: 0 always (best-effort cleanup of pulse-owned state)
#######################################
_pulse_tip_object_cache_remove() {
	local repo_path="$1"
	local cache_dir=""

	cache_dir=$(_pulse_tip_object_cache_dir "$repo_path") || return 0
	[[ -d "$cache_dir" ]] || return 0
	rm -rf "$cache_dir" 2>/dev/null || true
	return 0
}

#######################################
# GH#38785: Escalate a persistent tip-object fetch failure through the local
# advisory channel (surfaced by the session greeting) instead of leaving the
# large-file gate in a silent benign deferral. Clears itself on success.
# Local-only by design: the advisory names the repo basename, never a path.
# Arguments: repo_path, outcome ("ok" or "failed")
# Returns: 0 always (best-effort diagnostics)
#######################################
_pulse_refresh_tip_objects_advisory() {
	local repo_path="$1"
	local outcome="$2"
	local safe_basename="" key="" state_dir="" since_file="" advisory_dir="" advisory_file=""
	local now_epoch=0 since_epoch=0 threshold="${PULSE_TIP_OBJECTS_ADVISORY_AFTER_SECONDS:-3600}"

	# Keyed by full path so same-basename repos never clear each other's timer.
	key=$(_pulse_tip_object_key "$repo_path" "$repo_path") || return 0
	safe_basename="${key%-*}"
	state_dir="${PULSE_TIP_OBJECTS_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/supervisor}"
	advisory_dir="${PULSE_CANONICAL_RECOVERY_ADVISORY_DIR:-${HOME}/.aidevops/advisories}"
	since_file="${state_dir}/canonical-tip-objects-${key}.since"
	advisory_file="${advisory_dir}/canonical-tip-objects-${key}.advisory"

	if [[ "$outcome" == "ok" ]]; then
		rm -f "$since_file" "$advisory_file" 2>/dev/null || true
		return 0
	fi
	mkdir -p "$state_dir" 2>/dev/null || return 0
	now_epoch=$(date +%s)
	if [[ -f "$since_file" ]]; then
		since_epoch=$(tr -cd '0-9' <"$since_file" 2>/dev/null) || since_epoch=0
	fi
	if [[ ! "$since_epoch" =~ ^[0-9]+$ || "$since_epoch" -le 0 ]]; then
		printf '%s\n' "$now_epoch" >"$since_file" 2>/dev/null || true
		return 0
	fi
	[[ $((now_epoch - since_epoch)) -ge "$threshold" ]] || return 0
	mkdir -p "$advisory_dir" 2>/dev/null || return 0
	printf '%s\n' \
		"[CANONICAL DIAGNOSTIC] ${safe_basename}: remote tip objects unavailable; large-file gate dispatch is deferred" \
		"" \
		"  Pulse could not fetch the remote default-branch tip objects for this" \
		"  canonical checkout for over ${threshold}s, so the large-file gate defers" \
		"  matching auto-dispatch issues every cycle. Check unattended GitHub Git" \
		"  auth (gh auth status) and network access, or synchronize the mirror:" \
		"" \
		"    canonical-recovery-helper.sh sync-mirror --repo <canonical-checkout> \\" \
		"      --issue <N> --confirm SYNCHRONIZE_CANONICAL_MIRROR" \
		"" \
		"  Clears automatically after the next successful fetch." \
		>"${advisory_file}.tmp.$$" 2>/dev/null || return 0
	mv "${advisory_file}.tmp.$$" "$advisory_file" 2>/dev/null || rm -f "${advisory_file}.tmp.$$" 2>/dev/null
	return 0
}

#######################################
# GH#41108: origin/HEAD outlived a remote default-branch rename. Pulse keeps
# human canonical checkouts diagnostic-only, so it names the audited repair
# once per TTL (log) and in a local advisory instead of logging every cycle.
# Arguments: repo_path, default_branch, outcome ("ok" or "moved")
# Returns: 0 always (best-effort diagnostics)
#######################################
_pulse_refresh_default_moved_advisory() {
	local repo_path="$1"
	local default_branch="$2"
	local outcome="$3"
	local key="" safe_basename="" state_dir="" stamp_file="" advisory_dir="" advisory_file=""
	local now_epoch=0 last_epoch=0 ttl="${PULSE_DEFAULT_MOVED_LOG_TTL_SECONDS:-3600}"

	key=$(_pulse_tip_object_key "$repo_path" "$repo_path") || return 0
	safe_basename="${key%-*}"
	state_dir="${PULSE_TIP_OBJECTS_STATE_DIR:-${HOME}/.aidevops/.agent-workspace/supervisor}"
	advisory_dir="${PULSE_CANONICAL_RECOVERY_ADVISORY_DIR:-${HOME}/.aidevops/advisories}"
	stamp_file="${state_dir}/canonical-default-moved-${key}.logged"
	advisory_file="${advisory_dir}/canonical-default-moved-${key}.advisory"

	if [[ "$outcome" == "ok" ]]; then
		[[ -e "$stamp_file" || -e "$advisory_file" ]] || return 0
		rm -f "$stamp_file" "$advisory_file" 2>/dev/null || true
		return 0
	fi
	mkdir -p "$state_dir" 2>/dev/null || return 0
	now_epoch=$(date +%s)
	if [[ -f "$stamp_file" ]]; then
		last_epoch=$(tr -cd '0-9' <"$stamp_file" 2>/dev/null) || last_epoch=0
	fi
	[[ "$last_epoch" =~ ^[0-9]+$ ]] || last_epoch=0
	[[ $((now_epoch - last_epoch)) -ge "$ttl" ]] || return 0
	printf '%s\n' "$now_epoch" >"$stamp_file" 2>/dev/null || true
	echo "[pulse-wrapper] _pulse_refresh_repo: canonical_default_branch_moved for ${repo_path} — origin/HEAD -> origin/${default_branch}, which no longer exists; repair: canonical-recovery-helper.sh follow-default --repo ${repo_path} --issue <N> --confirm FOLLOW_CANONICAL_DEFAULT" >>"$LOGFILE"
	mkdir -p "$advisory_dir" 2>/dev/null || return 0
	printf '%s\n' \
		"[CANONICAL DIAGNOSTIC] ${safe_basename}: remote default branch moved; dispatch is deferred" \
		"" \
		"  origin/HEAD still points at origin/${default_branch}, which the remote no" \
		"  longer has, so pulse refresh and the large-file gate skip this canonical" \
		"  checkout every cycle. Follow the remote default (audited; refuses a dirty" \
		"  checkout and a default change that is not a rename):" \
		"" \
		"    canonical-recovery-helper.sh follow-default --repo <canonical-checkout> \\" \
		"      --issue <N> --confirm FOLLOW_CANONICAL_DEFAULT" \
		"" \
		"  Clears automatically once origin/HEAD resolves." \
		>"${advisory_file}.tmp.$$" 2>/dev/null || return 0
	mv "${advisory_file}.tmp.$$" "$advisory_file" 2>/dev/null || rm -f "${advisory_file}.tmp.$$" 2>/dev/null
	return 0
}

#######################################
# GH#38785: Ensure the pinned remote tip commit exists locally for a lagging
# mirror, logging fetch outcomes. Arguments: repo_path, default_branch, remote_sha
# Returns: 0 always (best-effort; the gate fails closed on absent objects)
#######################################
_pulse_refresh_ensure_tip_objects() {
	local repo_path="$1"
	local default_branch="$2"
	local remote_sha="$3"

	if git -C "$repo_path" cat-file -e "${remote_sha}^{commit}" 2>/dev/null; then
		_pulse_tip_object_cache_remove "$repo_path"
		_pulse_refresh_tip_objects_advisory "$repo_path" "ok"
		return 0
	fi
	if _pulse_refresh_fetch_tip_objects "$repo_path" "$default_branch" "$remote_sha"; then
		echo "[pulse-wrapper] _pulse_refresh_repo: fetched remote tip objects ${remote_sha} for ${repo_path} into the pulse object cache; canonical checkout unchanged" >>"$LOGFILE"
		_pulse_refresh_tip_objects_advisory "$repo_path" "ok"
		return 0
	fi
	echo "[pulse-wrapper] _pulse_refresh_repo: remote tip objects unavailable for ${repo_path} (${remote_sha}); canonical checkout unchanged" >>"$LOGFILE"
	_pulse_refresh_tip_objects_advisory "$repo_path" "failed"
	return 0
}

_pulse_refresh_repo() {
	local repo_path="$1"
	[[ -n "$repo_path" ]] || return 0

	# Sentinel: already refreshed this repo in this process context.
	if [[ "${_PULSE_REFRESHED_THIS_CYCLE[$repo_path]+_}" ]]; then
		return 0
	fi
	# Mark immediately so concurrent callers in the same process don't duplicate diagnostics.
	_PULSE_REFRESHED_THIS_CYCLE[$repo_path]=1

	if ! git -C "$repo_path" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		echo "[pulse-wrapper] _pulse_refresh_repo: ${repo_path} is not a git work-tree — running canonical diagnostic" >>"$LOGFILE"
		if declare -F pulse_canonical_recover >/dev/null 2>&1; then
			pulse_canonical_recover --registered "$repo_path" >>"$LOGFILE" 2>&1 || true
		fi
		return 0
	fi
	if _pulse_refresh_should_skip_repo "$repo_path"; then
		return 0
	fi

	local default_branch="" remote_sha="" local_sha=""
	default_branch=$(_pulse_refresh_default_branch "$repo_path") || default_branch=""
	if [[ -n "$default_branch" ]]; then
		remote_sha=$(_pulse_unattended_git -C "$repo_path" ls-remote origin "refs/heads/${default_branch}" 2>/dev/null | awk 'NR == 1 {print $1}') || remote_sha=""
	fi
	local_sha=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null || true)
	if [[ -z "$remote_sha" ]]; then
		echo "[pulse-wrapper] _pulse_refresh_repo: remote diagnostic failed for ${repo_path} — canonical checkout unchanged" >>"$LOGFILE"
	else
		if [[ "$local_sha" != "$remote_sha" ]]; then
			echo "[pulse-wrapper] _pulse_refresh_repo: diagnostic: ${repo_path} differs from origin/${default_branch}; canonical checkout unchanged" >>"$LOGFILE"
		fi
		# A current checkout already has the tip, so this only clears a stale
		# advisory; a lagging one fetches the pinned objects (GH#38785).
		_pulse_refresh_ensure_tip_objects "$repo_path" "$default_branch" "$remote_sha"
	fi
	if declare -F pulse_canonical_recover >/dev/null 2>&1; then
		pulse_canonical_recover "$repo_path" >>"$LOGFILE" 2>&1 || true
	fi
	return 0
}

# Print "<generated_epoch>" for a pulse state file: header timestamp
# ("Pre-fetched Repo State (<ISO8601Z>)") first, file mtime as fallback.
_pulse_state_file_epoch() {
	local state_file="$1"
	local header_ts="" epoch="" first_line=""
	[[ -s "$state_file" ]] || return 1
	IFS= read -r first_line <"$state_file" || [[ -n "$first_line" ]] || return 1
	case "$first_line" in
	ERROR:* | "No pulse-enabled repos in schedule window"*) return 1 ;;
	esac
	header_ts=$(sed -n '1s/.*(\([0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}T[0-9:]\{8\}Z\)).*/\1/p' "$state_file" 2>/dev/null) || header_ts=""
	if [[ -n "$header_ts" ]]; then
		epoch=$(date -u -d "$header_ts" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$header_ts" +%s 2>/dev/null) || epoch=""
	fi
	if [[ ! "$epoch" =~ ^[0-9]+$ ]]; then
		if ! declare -F _file_mtime_epoch >/dev/null 2>&1; then
			# shellcheck source=portable-stat.sh
			source "${BASH_SOURCE[0]%/*}/portable-stat.sh" 2>/dev/null || true
		fi
		epoch=$(_file_mtime_epoch "$state_file" 2>/dev/null) || epoch=""
	fi
	[[ "$epoch" =~ ^[0-9]+$ && "$epoch" -gt 0 ]] || return 1
	printf '%s\n' "$epoch"
	return 0
}
