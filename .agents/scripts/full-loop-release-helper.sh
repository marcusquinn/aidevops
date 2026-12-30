#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
# Re-exec under modern Bash before creating a PID-named control worktree:
# exec preserves $$ but does not run the EXIT cleanup trap.
# shellcheck source=./shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=./full-loop-release-worktree-lib.sh
source "${SCRIPT_DIR}/full-loop-release-worktree-lib.sh"

_full_loop_release_valid_repo_root() {
	local candidate_root="$1"
	[[ -f "$candidate_root/aidevops.sh" ]] || return 1
	[[ -f "$candidate_root/.agents/scripts/version-manager.sh" ]] || return 1
	return 0
}

_full_loop_release_resolve_repo_root() {
	local current_root=""
	local candidate=""
	local candidate_root=""
	current_root=$(git rev-parse --show-toplevel 2>/dev/null || true)
	if [[ -n "$current_root" ]] && _full_loop_release_valid_repo_root "$current_root"; then
		printf '%s\n' "$current_root"
		return 0
	fi
	for candidate in "${AIDEVOPS_REPO_PATH:-}" "${HOME}/Git/aidevops"; do
		[[ -n "$candidate" && -d "$candidate" ]] || continue
		candidate_root=$(git -C "$candidate" rev-parse --show-toplevel 2>/dev/null || true)
		[[ -n "$candidate_root" ]] && _full_loop_release_valid_repo_root "$candidate_root" || continue
		printf '%s\n' "$candidate_root"
		return 0
	done
	return 1
}

REPO_ROOT=""
_FULL_LOOP_RELEASE_PATH=""
_FULL_LOOP_RELEASE_CONTROL_PATH=""
_FULL_LOOP_RELEASE_PREPARATION_PATH=""

# Release-owned removals use _full_loop_release_remove_worktree (audited fence,
# full-loop-release-worktree-lib.sh, GH#35024).
cleanup_release_worktree() {
	local exit_status="$?"
	# GH#42820: an outliving release publisher passes its own outcome.
	local publisher_status="${1:-}"
	[[ -z "$publisher_status" ]] || exit_status="$publisher_status"
	local release_path="${_FULL_LOOP_RELEASE_PATH:-}"
	local control_path="${_FULL_LOOP_RELEASE_CONTROL_PATH:-}"
	if [[ -n "$release_path" && "$release_path" != "$control_path" && -d "$release_path" ]]; then
		if [[ "$exit_status" -eq 0 || "$release_path" != "${_FULL_LOOP_RELEASE_PREPARATION_PATH:-}" ]]; then
			_full_loop_release_remove_worktree "$release_path" release-exit || true
		else
			printf 'Release preparation retained for guarded recovery (exit %s).\n' "$exit_status" >&2
		fi
	fi
	if [[ -n "$control_path" && -d "$control_path" ]]; then
		_full_loop_release_remove_worktree "$control_path" release-control-exit || true
	fi
	return 0
}

# GH#32528: control worktrees are disposable detached snapshots named by the
# creating PID. An invocation killed by SIGKILL (tool timeouts, process-group
# teardown) never runs its EXIT trap, which leaked dozens of full checkouts per
# hour. Reclaim those whose creating process is gone and that have been idle
# for 30+ minutes before adding a new one. Failures never block the release.
# GH#37424: idleness comes from top-level entries, not the root mtime, which
# the Spotlight-marker backfill bumps in every existing tree.
_full_loop_release_reap_stale_control_worktrees() {
	local repository_root="$1"
	local worktree_base="$2"
	local stale_path=""
	local stale_pid=""

	for stale_path in "$worktree_base"/aidevops-release-control-*; do
		[[ -d "$stale_path" && ! -L "$stale_path" && -f "$stale_path/.git" ]] || continue
		stale_pid="${stale_path##*-}"
		[[ "$stale_pid" =~ ^[0-9]+$ && "$stale_pid" != "$$" ]] || continue
		kill -0 "$stale_pid" 2>/dev/null && continue
		_full_loop_release_tree_recently_active "$stale_path" 1 && continue
		# Non-force via the audited fence: a dirty or busy snapshot is preserved.
		: "$repository_root"
		_full_loop_release_remove_worktree "$stale_path" release-control-stale >&2 || true
	done
	return 0
}

_full_loop_release_prepare_control_worktree() {
	local repository_root="$1"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local control_path="${worktree_base}/aidevops-release-control-$$"
	local source_commit=""
	local checkout_commit=""

	[[ -d "$repository_root/.git" && -d "$worktree_base" ]] || return 1
	_full_loop_release_repo_in_cleanup_scope "$repository_root" || return 1
	_full_loop_release_reap_stale_control_worktrees "$repository_root" "$worktree_base"
	source_commit=$(git -C "$repository_root" rev-parse HEAD 2>/dev/null) || return 1
	[[ "$source_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	# GH#41921: bind the control tree lifetime to this executor, the same process
	# captured in the lane's `.executor`, not the inherited interactive session.
	AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
		worktree_create_registered "$repository_root" "$control_path" "$source_commit" --detach >/dev/null || return 1
	checkout_commit=$(git -C "$control_path" rev-parse HEAD 2>/dev/null || true)
	if [[ ! -f "$control_path/.git" || "$checkout_commit" != "$source_commit" ]]; then
		_full_loop_release_remove_worktree "$control_path" release-control-unverified || true
		return 1
	fi
	_FULL_LOOP_RELEASE_CONTROL_PATH="$control_path"
	REPO_ROOT="$control_path"
	trap 'cleanup_release_worktree' EXIT
	return 0
}

_full_loop_release_bind_repo_context() {
	local repo="${AIDEVOPS_FULL_LOOP_REPO:-}"
	if [[ -z "$repo" ]]; then
		repo=$(cd "$REPO_ROOT" && gh repo view --json nameWithOwner --jq '.nameWithOwner' 2>/dev/null) || return 1
	fi
	[[ "$repo" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || return 1
	AIDEVOPS_FULL_LOOP_REPO="$repo"
	export AIDEVOPS_FULL_LOOP_REPO
	return 0
}

source "${SCRIPT_DIR}/full-loop-helper-state.sh"
# shellcheck source=./release-lane-helper.sh
source "${SCRIPT_DIR}/release-lane-helper.sh"
# shellcheck source=./full-loop-release-reconcile.sh
source "${SCRIPT_DIR}/full-loop-release-reconcile.sh"
# shellcheck source=./full-loop-release-adopt.sh
source "${SCRIPT_DIR}/full-loop-release-adopt.sh"
# shellcheck source=./full-loop-release-aggregate-recovery.sh
source "${SCRIPT_DIR}/full-loop-release-aggregate-recovery.sh"
# shellcheck source=full-loop-release-foreign-recovery.sh
source "${SCRIPT_DIR}/full-loop-release-foreign-recovery.sh"
# shellcheck source=./full-loop-release-snapshot-migration.sh
source "${SCRIPT_DIR}/full-loop-release-snapshot-migration.sh"
# shellcheck source=./release-signing-helper.sh
source "${SCRIPT_DIR}/release-signing-helper.sh"

_FULL_LOOP_RESOLVED_SOURCE_JSON=""
_FULL_LOOP_RESOLVED_SOURCE_PR=""
_FULL_LOOP_RESOLVED_SOURCE_MERGE=""
_FULL_LOOP_RESOLVED_REQUESTED_MERGE=""
_FULL_LOOP_RESOLVED_EXPECTED_SOURCES=""
_FULL_LOOP_RELEASE_ACTION_RECONCILE="reconcile"
_FULL_LOOP_RELEASE_BOOL_TRUE="true"

_full_loop_capture_release_authorization() {
	local repo="$1"
	local source_pr="$2"
	local release_path="$3"
	local resolver="$4"
	local expected_sources="${5:-}"
	local authorization_json=""
	local expected_intent=""
	local attempt=0
	local resolver_rc=0
	local resolver_args=(resolve-authorization --snapshot --source-pr "$source_pr" --repo "$repo" --branch main)
	[[ -n "$expected_sources" ]] && resolver_args+=(--expected-sources "$expected_sources")
	# gh can fail inside the resolver with an empty JSON read, or a successful
	# resolver can emit an empty/truncated document. Neither proves authorization.
	for attempt in 1 2 3; do
		resolver_rc=0
		authorization_json=$(cd "$release_path" && bash "$resolver" "${resolver_args[@]}" 2>&1) || resolver_rc=$?
		if [[ "$resolver_rc" -eq 0 ]] && jq -e 'type == "object" and (.expected_sources | type == "array")' \
			<<<"$authorization_json" >/dev/null 2>&1; then
			break
		fi
		if [[ "$resolver_rc" -ne 0 && "$authorization_json" != *'unexpected end of JSON input'* ]]; then
			printf '%s\n' "$authorization_json" >&2
			return 1
		fi
	done
	if [[ "$attempt" -eq 3 && "$resolver_rc" -ne 0 ]] ||
		! jq -e 'type == "object" and (.expected_sources | type == "array")' \
			<<<"$authorization_json" >/dev/null 2>&1; then
		printf 'Release authorization read is indeterminate; pinned lane remains fenced.\n' >&2
		return 8
	fi
	if [[ -n "$expected_sources" ]]; then
		expected_intent=$(release_authorization_intent_json "$expected_sources") || return 1
		#aidevops:trust-boundary
		jq -e --argjson intent "$expected_intent" '
			.expected_sources as $sources
			| ($intent | map(.pr) | sort) == ($sources | map(.pr) | sort)
			and all($intent[]; . as $entry | any($sources[];
				.pr == $entry.pr and ($entry.merge == null or .merge == $entry.merge)))
		' <<<"$authorization_json" >/dev/null || return 1
	fi
	_FULL_LOOP_RESOLVED_EXPECTED_SOURCES=$(jq -er '
		.expected_sources | sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")
	' <<<"$authorization_json") || return 1
	if [[ "$(jq -r '.mode // ""' <<<"$authorization_json")" == "snapshot" ]]; then
		_full_loop_bind_snapshot_authorization "$repo" "$source_pr" "$authorization_json" \
			"$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES" || return 1
	fi
	_full_loop_persist_release_authorization "$repo" "$source_pr" "$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES"
	return $?
}

_full_loop_resolve_requested_release_source() {
	local repo="$1"
	local source_pr="$2"
	local release_path="$3"
	local resolver="$4"
	local expected_sources="${5:-}"
	local resolution_mode="${6:-snapshot}"
	local pinned_aggregate="${7:-}"
	local blocked_pr_json=""
	local blocked_merge=""
	local blocked_head=""
	[[ -x "$resolver" ]] || return 1
	local resolver_args=(resolve-source --source-pr "$source_pr" --repo "$repo" --branch main)
	case "$resolution_mode" in
	snapshot)
		[[ -z "$pinned_aggregate" ]] || return 1
		resolver_args+=(--snapshot)
		;;
	aggregate)
		# Signed-tag recovery requires the trailer resolver: exact tip by default,
		# or an explicitly pinned reviewed aggregate ancestor (GH#34710).
		[[ -z "$pinned_aggregate" ]] || resolver_args+=(--pinned-aggregate "$pinned_aggregate")
		;;
	*) return 1 ;;
	esac
	[[ -n "$expected_sources" ]] && resolver_args+=(--expected-sources "$expected_sources")
	if ! _FULL_LOOP_RESOLVED_SOURCE_JSON=$(cd "$release_path" && bash "$resolver" "${resolver_args[@]}"); then
		blocked_pr_json=$(gh pr view "$source_pr" --repo "$repo" --json state,mergedAt,mergeCommit,baseRefName 2>/dev/null || true)
		blocked_merge=$(jq -er 'select(.state == "MERGED" and .baseRefName == "main" and ((.mergedAt // "") | length > 0)) | .mergeCommit.oid' \
			<<<"$blocked_pr_json" 2>/dev/null || true)
		blocked_head=$(git -C "$release_path" rev-parse HEAD 2>/dev/null || true)
		if [[ "$blocked_merge" =~ $_FULL_LOOP_SHA40_REGEX && "$blocked_head" =~ $_FULL_LOOP_SHA40_REGEX ]] &&
			git -C "$release_path" merge-base --is-ancestor "$blocked_merge" "$blocked_head" 2>/dev/null &&
			[[ "${_FULL_LOOP_PRESERVE_PREPUBLICATION_FAILURE_EVIDENCE:-false}" != "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]] &&
			[[ "${_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION:-false}" != "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]]; then
			_full_loop_write_release_failure_evidence "$repo" "$source_pr" "$blocked_merge" "$blocked_head" || true
		fi
		return 1
	fi
	_FULL_LOOP_RESOLVED_SOURCE_PR=$(jq -er '.source_pr' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	_FULL_LOOP_RESOLVED_SOURCE_MERGE=$(jq -er '.source_merge' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	_FULL_LOOP_RESOLVED_REQUESTED_MERGE=$(jq -er --argjson pr "$source_pr" '
		if .source_pr == $pr then .source_merge else (.aggregated_sources[] | select(.pr == $pr) | .merge) end
	' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	local resolved_expected=""
	resolved_expected=$(jq -er '
		(.expected_sources // (if .mode == "direct" then [{pr:.source_pr,merge:.source_merge}] else .aggregated_sources end))
		| sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")
	' <<<"$_FULL_LOOP_RESOLVED_SOURCE_JSON") || return 1
	[[ -z "$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES" || "$resolved_expected" == "$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES" ]] || return 1
	_FULL_LOOP_RESOLVED_EXPECTED_SOURCES="$resolved_expected"
	return 0
}

_full_loop_release_validate_existing_tag_authorization() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="$3"
	local tag_name="$_FULL_LOOP_RELEASE_FOUND_TAG"
	local observed_sources=""
	local tag_object=""
	local release_commit=""
	local reason="existing immutable tag source manifest differs from persisted trusted release authorization"
	expected_sources=$(_full_loop_release_resolve_tag_expected_sources \
		"$repo" "$source_pr" "$tag_name" "$expected_sources") || return 1
	_full_loop_persist_release_authorization "$repo" "$source_pr" "$expected_sources" || return 1
	observed_sources=$(_full_loop_release_observed_sources_for_expected "$tag_name" "$expected_sources") || return 1
	if release_authorization_compare "$expected_sources" "$observed_sources"; then
		return 0
	fi
	tag_object=$(git -C "$REPO_ROOT" rev-parse "refs/tags/${tag_name}" 2>/dev/null) || return 1
	release_commit=$(git -C "$REPO_ROOT" rev-parse "refs/tags/${tag_name}^{commit}" 2>/dev/null) || return 1
	_full_loop_write_release_authorization_gap_evidence "$repo" "$source_pr" "$expected_sources" \
		"$observed_sources" "$tag_object" "$release_commit" "$reason" || return 1
	printf 'Existing tag %s does not match the trusted expected source set; publication reconciliation refused\n' \
		"$tag_name" >&2
	return 1
}

_full_loop_release_guard_existing() {
	local repo="$1"
	local source_pr="$2"
	local expected_sources="${3:-}"
	local receipt_path=""
	local release_status=""
	local existing_tag_rc=0
	local guard_started=""

	guard_started=$(_full_loop_release_timing_start release-existing-guard)
	receipt_path=$(_full_loop_release_receipt_path "$repo" "$source_pr") || return 1
	if [[ -f "$receipt_path" ]]; then
		IFS= read -r release_status <"$receipt_path" || return 1
	fi
	case "$release_status" in
	"$_FULL_LOOP_RELEASE_PUBLISHED")
		full_loop_update_cleanup_release_status "$repo" "$source_pr" "$release_status" || return 1
		printf 'release:published already recorded for PR #%s; skipping duplicate publication\n' "$source_pr"
		_full_loop_release_timing_finish release-existing-guard "$guard_started" receipt-published
		return 0
		;;
	"$_FULL_LOOP_RELEASE_SUPERSEDED")
		_full_loop_verify_superseded_release_receipt "$repo" "$source_pr" || return 1
		full_loop_update_cleanup_release_status "$repo" "$source_pr" "$release_status" || return 1
		printf 'release:superseded already recorded for PR #%s; skipping duplicate publication\n' "$source_pr"
		_full_loop_release_timing_finish release-existing-guard "$guard_started" receipt-superseded
		return 0
		;;
	"$_FULL_LOOP_RELEASE_NOT_REQUESTED")
		# No publication was requested by the originating session. A later
		# explicitly authorized release may publish this already-merged PR.
		;;
	"" | "$_FULL_LOOP_PHASE_FAILED") ;;
	*)
		printf 'Cannot replace unknown release:%s evidence for PR #%s\n' "$release_status" "$source_pr" >&2
		_full_loop_release_timing_finish release-existing-guard "$guard_started" failed
		return 1
		;;
	esac
	_full_loop_release_find_tag_for_pr "$repo" "$source_pr" || existing_tag_rc=$?
	case "$existing_tag_rc" in
	0)
		_full_loop_release_validate_existing_tag_authorization "$repo" "$source_pr" "$expected_sources" || return 1
		printf 'Existing signed release tag found for PR #%s; reconciling without another version bump\n' "$source_pr"
		_full_loop_release_timing_finish release-existing-guard "$guard_started" existing-tag
		_full_loop_release_existing_with_lane reconcile "$source_pr"
		return $?
		;;
	1)
		_full_loop_release_timing_finish release-existing-guard "$guard_started" failed
		return 1
		;;
	2)
		_full_loop_release_timing_finish release-existing-guard "$guard_started" no-tag
		return 2
		;;
	*)
		_full_loop_release_timing_finish release-existing-guard "$guard_started" failed
		return 1
		;;
	esac
}

_full_loop_release_usage() {
	cat <<'EOF'
Usage:
  aidevops release [patch|minor|major] SOURCE_PR [incremental|full] [--expected-sources PR[,PR...]]
  aidevops release status SOURCE_PR
  aidevops release sources SOURCE_PR
  aidevops release reap-stale [--limit N]
  aidevops release hold OWNER/REPO --pr N [--version vX.Y.Z] [--ttl-minutes M]
  aidevops release unhold OWNER/REPO
  aidevops release hold-status OWNER/REPO
  aidevops release owner OWNER/REPO TAG --session ID
  aidevops release owner-notify OWNER/REPO TAG [--result TEXT]
  aidevops release duplicate-check OWNER/REPO vX.Y.Z
  aidevops release reconcile SOURCE_PR
  aidevops release adopt-published SOURCE_PR --tag TAG
  aidevops release recover-reservation SOURCE_PR
  aidevops release refresh-aggregate STALE_AGGREGATION_PR
  aidevops release recover-aggregate SOURCE_PR --tag TAG --expected-sources PR[,PR...] [--aggregate-commit SHA]
  aidevops release authorization-gap SOURCE_PR --tag TAG --expected-sources PR@SHA[,PR@SHA...] --reason TEXT

Release publication is provenance-bound and normally unattended. `status` and
`sources` are read-only. `sources` prints the verified source manifest as JSON
for the locally fetched origin/main snapshot, without reserving a lane. Fetch
main and tags beforehand for a current preview; later merges can change the set.
Use expected_sources[].pr as the --expected-sources list, or include merge SHAs
to pin it. Preview is not publication authorization. `reconcile` verifies the
newest matching signed tag, queues an idempotent recovery workflow when needed,
and finalizes local release receipts
only after GitHub, npm, and Homebrew all converge. A published stale tag can be
settled only by verified post-publication supersession; it is never redispatched.
`recover-aggregate --aggregate-commit` pins the merge commit of a reviewed
aggregation PR that later ordinary merges have passed; it must remain in main
history and its immutable manifest must authorize the expected sources.
EOF
	return 0
}

# GH#33069 (t18554): the disposable release control worktree can inherit a
# shallow object store from the canonical repo (older deployed copies,
# --depth clones, or other tools). `git describe --tags` then fails inside
# _full_loop_release_prepare_new AFTER the lane has been reserved, stranding
# it for the five-minute recovery window. Self-heal in the control worktree —
# never the canonical checkout — before any lane write. Modeled on
# _check_and_handle_shallow_clone in full-loop-helper-commit.sh.
#
# Behaviour:
#   AIDEVOPS_SHALLOW_UNSHALLOW=0  → print RELEASE_SHALLOW_STORE action=disabled, return 1
#   otherwise                     → attempt `git fetch --unshallow --tags origin`
#
# Returns: 0 if REPO_ROOT is full-depth or was successfully unshallowed
#          1 if shallow and auto-unshallow is disabled or failed
_full_loop_release_ensure_full_history() {
	local is_shallow=""
	is_shallow=$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository 2>/dev/null || echo "false")
	if [[ "$is_shallow" != "true" ]]; then
		return 0
	fi

	local opt="${AIDEVOPS_SHALLOW_UNSHALLOW:-1}"
	if [[ "$opt" == "0" ]]; then
		printf 'RELEASE_SHALLOW_STORE action=disabled\n' >&2
		printf 'Run: git fetch --unshallow --tags origin\n' >&2
		printf 'See .agents/reference/git-hygiene.md for recovery steps.\n' >&2
		return 1
	fi

	if timeout_sec "${AIDEVOPS_RELEASE_UNSHALLOW_TIMEOUT_S:-600}" \
		git -C "$REPO_ROOT" fetch --unshallow --tags origin >/dev/null 2>&1; then
		is_shallow=$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository 2>/dev/null || echo "false")
		if [[ "$is_shallow" != "true" ]]; then
			printf 'RELEASE_SHALLOW_STORE action=healed\n' >&2
			return 0
		fi
	fi
	printf 'RELEASE_SHALLOW_STORE action=failed\n' >&2
	printf 'Run: git fetch --unshallow --tags origin\n' >&2
	printf 'See .agents/reference/git-hygiene.md for recovery steps.\n' >&2
	return 1
}

_full_loop_release_prepare_new() {
	local repo="$1"
	local source_pr="$2"
	local release_path="$3"
	local resolver="$4"
	local expected_sources="$5"
	local phase_started=""
	local snapshot=""
	local base=""
	local base_tag=""
	local base_object=""
	local shallow_state=""

	phase_started=$(_full_loop_release_timing_start release-run-fetch-main)
	if ! git -C "$REPO_ROOT" fetch origin main >/dev/null; then
		_full_loop_release_timing_finish release-run-fetch-main "$phase_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-fetch-main "$phase_started" ok
	snapshot=$(jq -r '.snapshot_sha // ""' <<<"${_AIDEVOPS_RELEASE_LANE_JSON:-null}") || return 1
	if [[ -z "$snapshot" ]]; then
		snapshot=$(git -C "$REPO_ROOT" rev-parse 'origin/main^{commit}') || return 1
		if ! base_tag=$(git -C "$REPO_ROOT" describe --tags --match 'v[0-9]*' --abbrev=0 "$snapshot" 2>/dev/null); then
			shallow_state=$(git -C "$REPO_ROOT" rev-parse --is-shallow-repository 2>/dev/null || echo "unknown")
			printf 'RELEASE_BASE_TAG_UNRESOLVED snapshot=%s shallow=%s\n' "$snapshot" "$shallow_state" >&2
			printf 'Run: git fetch --unshallow --tags origin\n' >&2
			return 1
		fi
		base=$(git -C "$REPO_ROOT" rev-parse "refs/tags/${base_tag}^{commit}") || return 1
		base_object=$(git -C "$REPO_ROOT" rev-parse "refs/tags/${base_tag}") || return 1
	else
		base=$(jq -er '.snapshot_base' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		base_tag=$(jq -er '.snapshot_base_tag' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		base_object=$(jq -er '.snapshot_base_object' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
	fi
	[[ "$snapshot" =~ ^[0-9a-f]{40}$ ]] || return 1
	git -C "$REPO_ROOT" merge-base --is-ancestor "$snapshot" origin/main || return 1
	release_lane_pin_snapshot "$repo" "$source_pr" "$snapshot" "$base" "$base_tag" "$base_object" || return 1
	AIDEVOPS_RELEASE_SNAPSHOT_SHA="$snapshot"
	AIDEVOPS_RELEASE_SNAPSHOT_BASE="$base"
	AIDEVOPS_RELEASE_SNAPSHOT_BASE_TAG="$base_tag"
	AIDEVOPS_RELEASE_SNAPSHOT_BASE_OBJECT="$base_object"
	export AIDEVOPS_RELEASE_SNAPSHOT_SHA AIDEVOPS_RELEASE_SNAPSHOT_BASE
	export AIDEVOPS_RELEASE_SNAPSHOT_BASE_TAG AIDEVOPS_RELEASE_SNAPSHOT_BASE_OBJECT
	phase_started=$(_full_loop_release_timing_start release-run-worktree-add)
	# GH#41921, GH#43883: verify cleanup scope before creating registered release
	# trees even when invoked from a linked worktree, and bind lifetime to `$$`.
	_full_loop_release_repo_in_cleanup_scope "$REPO_ROOT" "create release preparation worktree" || {
		_full_loop_release_timing_finish release-run-worktree-add "$phase_started" failed
		return 1
	}
	if ! AIDEVOPS_WORKTREE_CREATE_OWNER_PID="$$" \
		worktree_create_registered "$REPO_ROOT" "$release_path" "$snapshot" --detach >/dev/null; then
		_full_loop_release_timing_finish release-run-worktree-add "$phase_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-worktree-add "$phase_started" ok
	_FULL_LOOP_RELEASE_PATH="$release_path"
	_FULL_LOOP_RELEASE_PREPARATION_PATH="$release_path"
	trap 'cleanup_release_worktree' EXIT

	phase_started=$(_full_loop_release_timing_start release-run-capture-authorization)
	local authorization_rc=0
	_full_loop_capture_release_authorization "$repo" "$source_pr" "$release_path" "$resolver" "$expected_sources" || authorization_rc=$?
	if [[ "$authorization_rc" -ne 0 ]]; then
		_full_loop_release_timing_finish release-run-capture-authorization "$phase_started" failed
		return "$authorization_rc"
	fi
	_full_loop_release_timing_finish release-run-capture-authorization "$phase_started" ok
	phase_started=$(_full_loop_release_timing_start release-run-resolve-source)
	if ! _full_loop_resolve_requested_release_source "$repo" "$source_pr" "$release_path" "$resolver" "$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES"; then
		_full_loop_release_timing_finish release-run-resolve-source "$phase_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-resolve-source "$phase_started" ok
	phase_started=$(_full_loop_release_timing_start release-run-validate-candidates)
	if ! _full_loop_validate_release_candidates "$repo" "$_FULL_LOOP_RESOLVED_SOURCE_JSON"; then
		_full_loop_release_timing_finish release-run-validate-candidates "$phase_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-validate-candidates "$phase_started" ok
	# GH#41648: defer while the lane is still an untouched reservation.
	_full_loop_release_defer_on_low_quota || return $?
	phase_started=$(_full_loop_release_timing_start release-run-lane-preparing)
	if ! release_lane_update "$repo" "$source_pr" "preparing"; then
		_full_loop_release_timing_finish release-run-lane-preparing "$phase_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-lane-preparing "$phase_started" ok
	return 0
}

# GH#41648: a release spends REST core calls on the fenced claim, signing
# preflight and failure transition. Below the floor, defer before any claim so the
# lane stays retryable. Prints "<remaining> <reset>" and returns 0 when deferral is
# required; returns 1 when quota suffices or cannot be read (non-blocking).
_full_loop_release_core_quota_low() {
	local floor="${AIDEVOPS_RELEASE_MIN_CORE_QUOTA:-500}"
	local snapshot=""
	local remaining=""
	local reset=""
	[[ "$floor" =~ ^[0-9]+$ ]] || floor=500
	snapshot=$(gh api rate_limit --jq '.resources.core | "\(.remaining) \(.reset)"' 2>/dev/null) || return 1
	remaining="${snapshot%% *}"
	reset="${snapshot##* }"
	[[ "$remaining" =~ ^[0-9]+$ && "$reset" =~ ^[0-9]+$ ]] || return 1
	[[ "$remaining" -lt "$floor" ]] || return 1
	printf '%s %s\n' "$remaining" "$reset"
	return 0
}

_full_loop_release_defer_on_low_quota() {
	local quota_snapshot=""
	quota_snapshot=$(_full_loop_release_core_quota_low) || return 0
	printf 'RELEASE_DEFERRED=core-quota remaining=%s reset=%s\n' "${quota_snapshot%% *}" "${quota_snapshot##* }"
	return 77
}

# Report a failed preparation: release an untouched reservation or print resume guidance.
_full_loop_release_report_preparation_failure() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local deployment_scope="$4"
	local expected_sources="$5"
	local preparation_rc="$6"
	local resume_command="aidevops release $release_type $source_pr $deployment_scope"
	[[ -z "$expected_sources" ]] || resume_command+=" --expected-sources $expected_sources"
	if release_lane_abandon_owned_reservation "$repo" "$source_pr"; then
		# No publication mutation occurred; normal EXIT cleanup can remove the scratch copy.
		_FULL_LOOP_RELEASE_PREPARATION_PATH=""
		if [[ "$preparation_rc" -eq 77 ]]; then
			printf 'Untouched reservation released; retry after the reset epoch:\n  %s\n' "$resume_command" >&2
		else
			printf 'Untouched reservation released; refresh reviewed sources and retry the authorized release command without waiting.\n' >&2
		fi
	elif [[ "$preparation_rc" -eq 8 ]]; then
		printf 'After the guarded dead-executor window, resume with:\n  aidevops release recover-reservation %s\n  %s\n' \
			"$source_pr" "$resume_command" >&2
	fi
	return 0
}

_full_loop_release_run_new() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local deployment_scope="$4"
	local expected_sources="$5"
	local worktree_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}"
	local release_path="${worktree_base}/aidevops-release-${source_pr}-$$"
	local resolver=""
	local version_manager=""
	local release_rc=0
	local run_started=""
	local phase_started=""
	local preparation_rc=0
	run_started=$(_full_loop_release_timing_start release-run-new)
	if [[ ! -d "$worktree_base" ]]; then
		_full_loop_release_timing_finish release-run-new "$run_started" failed
		return 1
	fi
	resolver="${AIDEVOPS_FULL_LOOP_SOURCE_RESOLVER:-$release_path/.agents/scripts/release-provenance-helper.sh}"
	_full_loop_release_prepare_new "$repo" "$source_pr" "$release_path" "$resolver" "$expected_sources" || preparation_rc=$?
	if [[ "$preparation_rc" -ne 0 ]]; then
		_full_loop_release_timing_finish release-run-new "$run_started" failed
		_full_loop_release_report_preparation_failure "$repo" "$source_pr" "$release_type" \
			"$deployment_scope" "$expected_sources" "$preparation_rc"
		return "$preparation_rc"
	fi

	_full_loop_release_prepare_version_manager "$repo" "$source_pr" "$release_path" "$release_type" || return 1
	version_manager="$_FULL_LOOP_RELEASE_VERSION_MANAGER"
	phase_started=$(_full_loop_release_timing_start release-run-version-manager)
	_full_loop_release_publish_detached "$repo" "$source_pr" "$release_type" "$deployment_scope" \
		"$release_path" "$version_manager" "$run_started" "$phase_started" || release_rc=$?
	return "$release_rc"
}

# GH#42820: the version manager is the fenced publication critical section
# (sign the tag, stage the tag ref, push the protected branch, open the release
# PR). It runs in a publisher subshell that ignores HUP, INT and TERM (inherited
# by every child), so the death of this launcher, a terminal hangup, Ctrl-C or a
# bounded operation's SIGTERM cannot strand the lane in publication-committing.
# Only SIGKILL stops it; an OpenCode bounded operation sends that after its
# kill_grace_seconds. Publisher exit: 0 published, 8 queued, other values failed.
_full_loop_release_publish_detached() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local deployment_scope="$4"
	local release_path="$5"
	local version_manager="$6"
	local run_started="$7"
	local phase_started="$8"
	local state_dir="" publisher_pid="" publisher_rc=0 git_dir=""
	local saved_release="$_FULL_LOOP_RELEASE_PATH"
	local saved_control="$_FULL_LOOP_RELEASE_CONTROL_PATH"
	local saved_preparation="$_FULL_LOOP_RELEASE_PREPARATION_PATH"
	# Private logs live in the worktree's Git metadata: the version manager
	# never sees them, and retiring the worktree removes them.
	git_dir=$(env -u GIT_DIR -u GIT_WORK_TREE -u GIT_COMMON_DIR \
		git -C "$release_path" rev-parse --absolute-git-dir 2>/dev/null) || git_dir=""
	if [[ "$git_dir" == /* && -d "$git_dir" ]]; then
		state_dir=$(mktemp -d "$git_dir/aidevops-publisher.XXXXXX") || state_dir=""
	fi
	if [[ -z "$state_dir" ]]; then
		printf 'RELEASE_PUBLISHER=unavailable (no private publisher log); the version manager was not started\n' >&2
		_full_loop_release_finish_publication "$repo" "$source_pr" "$release_type" "$release_path" 1 \
			"$run_started" "$phase_started"
		return $?
	fi
	(
		trap - EXIT
		trap '' HUP INT TERM
		exec </dev/null >>"$state_dir/stdout.log" 2>>"$state_dir/stderr.log"
		publisher_exit=0
		_full_loop_release_publisher_run "$repo" "$source_pr" "$release_type" "$deployment_scope" \
			"$release_path" "$version_manager" "$run_started" "$phase_started" "$state_dir" "$$" ||
			publisher_exit=$?
		exit "$publisher_exit"
	) &
	publisher_pid=$!
	# Whichever process outlives the other cleans up: this launcher's EXIT trap
	# must never retire worktrees that a running publisher still uses.
	_FULL_LOOP_RELEASE_PATH=""
	_FULL_LOOP_RELEASE_CONTROL_PATH=""
	_FULL_LOOP_RELEASE_PREPARATION_PATH=""
	# A bounded operation grants kill_grace_seconds only while its command (this
	# launcher, exec'd by `aidevops release`) lives: defer HUP/INT/TERM here too.
	_FULL_LOOP_RELEASE_DEFERRED_SIGNAL=""
	trap '_FULL_LOOP_RELEASE_DEFERRED_SIGNAL=HUP' HUP
	trap '_FULL_LOOP_RELEASE_DEFERRED_SIGNAL=INT' INT
	trap '_FULL_LOOP_RELEASE_DEFERRED_SIGNAL=TERM' TERM
	_full_loop_release_open_publisher_gate "$repo" "$source_pr" "$state_dir" "$publisher_pid" ||
		: >"$state_dir/abort"
	_full_loop_release_relay_publisher "$state_dir" "$publisher_pid" || true
	while :; do
		publisher_rc=0
		wait "$publisher_pid" || publisher_rc=$?
		# A deferred signal interrupts wait with a status above 128.
		[[ "$publisher_rc" -gt 128 ]] && kill -0 "$publisher_pid" 2>/dev/null && continue
		break
	done
	trap - HUP INT TERM
	[[ -z "$_FULL_LOOP_RELEASE_DEFERRED_SIGNAL" ]] ||
		printf 'RELEASE_PUBLISHER deferred SIG%s until the publication critical section finished\n' \
			"$_FULL_LOOP_RELEASE_DEFERRED_SIGNAL" >&2 || true
	_FULL_LOOP_RELEASE_PATH="$saved_release"
	_FULL_LOOP_RELEASE_CONTROL_PATH="$saved_control"
	_FULL_LOOP_RELEASE_PREPARATION_PATH="$saved_preparation"
	if [[ ! -e "$state_dir/vm-exit" ]]; then
		# The version manager never returned: it was refused, never started, or
		# was killed. Record the failure exactly as a failed version manager.
		_full_loop_release_finish_publication "$repo" "$source_pr" "$release_type" "$release_path" 1 \
			"$run_started" "$phase_started"
		return $?
	fi
	case "$publisher_rc" in
	0 | 8) return "$publisher_rc" ;;
	esac
	return 1
}

# Wait until the publisher ignores signals, bind its identity to the fenced
# lane, then let it run. Returns 1 (and the caller aborts it) on any refusal.
#aidevops:trust-boundary
_full_loop_release_open_publisher_gate() {
	local repo="$1"
	local source_pr="$2"
	local state_dir="$3"
	local publisher_pid="$4"
	local waited=0 publisher=""
	until [[ -e "$state_dir/ready" ]]; do
		kill -0 "$publisher_pid" 2>/dev/null || return 1
		[[ "$waited" -lt 300 ]] || return 1
		sleep 0.1
		waited=$((waited + 1))
	done
	if publisher=$(_release_lane_process_capture "$publisher_pid"); then
		if ! release_lane_bind_publisher "$repo" "$source_pr" "$publisher"; then
			printf 'RELEASE_PUBLISHER=refused (the fenced lane changed before the publisher identity was recorded)\n' >&2
			return 1
		fi
		printf 'RELEASE_PUBLISHER pid=%s state=signal-immune\n' "$publisher_pid"
	else
		printf 'RELEASE_PUBLISHER pid=%s identity=unrecorded; liveness reports only this launcher\n' "$publisher_pid" >&2
	fi
	: >"$state_dir/go"
	return 0
}

# Runs inside the signal-immune publisher subshell.
_full_loop_release_publisher_run() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local deployment_scope="$4"
	local release_path="$5"
	local version_manager="$6"
	local run_started="$7"
	local phase_started="$8"
	local state_dir="$9"
	local launcher_pid="${10}"
	local release_rc=0 finish_rc=0
	: >"$state_dir/ready" || return 1
	while [[ ! -e "$state_dir/go" ]]; do
		[[ ! -e "$state_dir/abort" ]] || return 1
		if ! kill -0 "$launcher_pid" 2>/dev/null && [[ ! -e "$state_dir/go" ]]; then
			# The launcher died before binding this publisher to the lane:
			# nothing was published, and the dead executor stays recoverable.
			cleanup_release_worktree 1
			return 1
		fi
		sleep 0.1
	done
	(
		cd "$release_path" || exit 1
		AIDEVOPS_RELEASE_INTENT_TRUSTED=1 \
			AIDEVOPS_RELEASE_SNAPSHOT_SHA="$_FULL_LOOP_RESOLVED_SOURCE_MERGE" \
			AIDEVOPS_TRUSTED_ISSUE_PRIORITY="${AIDEVOPS_TRUSTED_ISSUE_PRIORITY:-}" \
			AIDEVOPS_RELEASE_DEPLOY_SCOPE="$deployment_scope" \
			bash "$version_manager" release "$release_type" --source-pr "$source_pr" \
			--expected-sources "$_FULL_LOOP_RESOLVED_EXPECTED_SOURCES"
	) || release_rc=$?
	printf '%s\n' "$release_rc" >"$state_dir/vm-exit" || true
	_full_loop_release_finish_publication "$repo" "$source_pr" "$release_type" "$release_path" \
		"$release_rc" "$run_started" "$phase_started" || finish_rc=$?
	# A live launcher relays the last output, then cleans up as before.
	kill -0 "$launcher_pid" 2>/dev/null || cleanup_release_worktree "$finish_rc"
	return "$finish_rc"
}

# Relay the publisher's private logs until it exits; the last pass follows exit.
_full_loop_release_relay_publisher() {
	local state_dir="$1"
	local publisher_pid="$2"
	local out_offset=0 err_offset=0 running=true
	while [[ "$running" == true ]]; do
		kill -0 "$publisher_pid" 2>/dev/null || running=false
		_full_loop_release_relay_log "$state_dir/stdout.log" "$out_offset"
		out_offset="$_FULL_LOOP_RELEASE_RELAY_OFFSET"
		_full_loop_release_relay_log "$state_dir/stderr.log" "$err_offset" >&2
		err_offset="$_FULL_LOOP_RELEASE_RELAY_OFFSET"
		[[ "$running" == false ]] || sleep 1
	done
	return 0
}

_FULL_LOOP_RELEASE_RELAY_OFFSET=0
_full_loop_release_relay_log() {
	local log_file="$1"
	local offset="$2"
	local size=""
	_FULL_LOOP_RELEASE_RELAY_OFFSET="$offset"
	[[ -f "$log_file" ]] || return 0
	size=$(wc -c <"$log_file" | tr -d '[:space:]') || return 0
	[[ "$size" =~ ^[0-9]+$ && "$size" -gt "$offset" ]] || return 0
	# head bounds the read to the measured size; tail consumes all of it.
	head -c "$size" "$log_file" | tail -c "+$((offset + 1))" || true
	_FULL_LOOP_RELEASE_RELAY_OFFSET="$size"
	return 0
}

# Lane transition and evidence for one version-manager outcome. The publisher
# runs this itself, so it completes even after the launcher has died.
_full_loop_release_finish_publication() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local release_path="$4"
	local release_rc="$5"
	local run_started="$6"
	local phase_started="$7"
	local attempted_tag=""
	local evidence_release_type=""
	if [[ "$release_rc" -eq 8 ]]; then
		_full_loop_release_timing_finish release-run-version-manager "$phase_started" queued
		local queued_tag=""
		[[ -r "$release_path/VERSION" ]] && queued_tag="v$(tr -d '[:space:]' <"$release_path/VERSION")"
		release_lane_update "$repo" "$source_pr" "remote-publication" "$queued_tag" || return 1
		printf 'release:queued for PR #%s; publication continues remotely\n' "$source_pr"
		printf 'Resume with: aidevops release reconcile %s\n' "$source_pr"
		_full_loop_release_timing_finish release-run-new "$run_started" queued
		return 8
	fi
	if [[ "$release_rc" -ne 0 ]]; then
		_full_loop_release_timing_finish release-run-version-manager "$phase_started" failed
		if ! release_lane_update "$repo" "$source_pr" "reconcile-required"; then
			# GH#41643: the failure evidence below lets a same-source retry on this
			# host replay the lost write; otherwise the claim looks like a crash.
			printf 'RELEASE_LANE_FAILURE_TRANSITION=unrecorded; if reconcile finds no tag, retry on this host after any GitHub cooldown: aidevops release %s %s incremental\n' \
				"$release_type" "$source_pr" >&2
		fi
		attempted_tag=$(_full_loop_release_expected_tag_at_commit \
			"$_FULL_LOOP_RESOLVED_SOURCE_MERGE" "$release_type" 2>/dev/null || true)
		[[ -z "$attempted_tag" ]] || evidence_release_type="$release_type"
		_full_loop_write_release_failure_evidence "$repo" "$source_pr" "$_FULL_LOOP_RESOLVED_REQUESTED_MERGE" \
			"$_FULL_LOOP_RESOLVED_SOURCE_MERGE" "$_FULL_LOOP_RESOLVED_SOURCE_PR" \
			"$attempted_tag" "$evidence_release_type" || true
		printf 'Publication may still be durable or queued. Reconcile without another version bump:\n' >&2
		printf '  aidevops release status %s\n' "$source_pr" >&2
		printf '  aidevops release reconcile %s\n' "$source_pr" >&2
		_full_loop_release_timing_finish release-run-new "$run_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-version-manager "$phase_started" ok
	phase_started=$(_full_loop_release_timing_start release-run-persist-success)
	_full_loop_persist_release_success "$repo" "$release_path" "$_FULL_LOOP_RESOLVED_SOURCE_JSON" \
		"$_FULL_LOOP_RESOLVED_SOURCE_PR" "$_FULL_LOOP_RESOLVED_SOURCE_MERGE" || {
		_full_loop_release_timing_finish release-run-persist-success "$phase_started" failed
		_full_loop_release_timing_finish release-run-new "$run_started" failed
		return 1
	}
	if ! release_lane_finalize "$repo" "$source_pr" "published"; then
		_full_loop_release_timing_finish release-run-persist-success "$phase_started" failed
		_full_loop_release_timing_finish release-run-new "$run_started" failed
		return 1
	fi
	_full_loop_release_timing_finish release-run-persist-success "$phase_started" ok
	_full_loop_release_timing_finish release-run-new "$run_started" published
	return 0
}

_full_loop_release_existing_with_lane() {
	local release_type="$1"
	local source_pr="$2"
	local existing_repo=""
	local existing_rc=0
	local lane_read_rc=0
	local lane_owned=false
	local lane_phase=""
	existing_repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	if [[ "$release_type" == "recover-reservation" ]]; then
		_full_loop_release_recover_foreign_preparing "$existing_repo" "$source_pr" || existing_rc=$?
		[[ "$existing_rc" -eq 3 ]] || return "$existing_rc"
		release_lane_recover_reservation "$existing_repo" "$source_pr"
		return $?
	fi
	release_lane_read "$existing_repo" || lane_read_rc=$?
	case "$lane_read_rc" in
	0)
		printf 'RELEASE_LANE=%s\n' "$(jq -c '{active,source_pr,phase,tag,updated_at,terminal_receipt}' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
		release_lane_liveness_report "$_AIDEVOPS_RELEASE_LANE_JSON"
		if jq -e --argjson source_pr "$source_pr" '.active == true and .source_pr == $source_pr' \
			<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
			lane_owned=true
			lane_phase=$(jq -er '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
			_AIDEVOPS_RELEASE_LANE_TOKEN=$(jq -r '.operation_token' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || return 1
		fi
		if [[ "$release_type" == "$_FULL_LOOP_RELEASE_ACTION_RECONCILE" ]] &&
			! jq -e --argjson source_pr "$source_pr" '.active != true or .source_pr == $source_pr' \
				<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
			printf 'A different source owns the active release lane\n' >&2
			release_lane_owner_session_hint "$_AIDEVOPS_RELEASE_LANE_JSON" >&2
			return 75
		fi
		;;
	2) ;;
	76) return 76 ;; # Quota diagnostic is already emitted by release_lane_read.
	*)
		printf 'Cannot verify repository release lane\n' >&2
		return "$lane_read_rc"
		;;
	esac
	if [[ "$release_type" == "$_FULL_LOOP_RELEASE_ACTION_RECONCILE" &&
		"$lane_owned" == "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]]; then
		case "$lane_phase" in
		"$_FULL_LOOP_AGGREGATE_RECOVERY_PHASE" | "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" | "$_FULL_LOOP_AGGREGATE_COMMIT_PHASE")
			printf 'Aggregate recovery transaction remains fenced in phase %s; rerun recover-aggregate to resume it\n' "$lane_phase"
			return 8
			;;
		esac
	fi
	_full_loop_release_existing_command "$release_type" "$source_pr" || existing_rc=$?
	if [[ "$release_type" == "$_FULL_LOOP_RELEASE_ACTION_RECONCILE" &&
		"$lane_owned" == "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]]; then
		if [[ "$existing_rc" -eq 0 ]]; then
			local receipt_path=""
			local receipt_status=""
			receipt_path=$(_full_loop_release_receipt_path "$existing_repo" "$source_pr") || return 1
			[[ -f "$receipt_path" ]] && IFS= read -r receipt_status <"$receipt_path" || true
			case "$receipt_status" in
			"$_FULL_LOOP_RELEASE_PUBLISHED" | "$_FULL_LOOP_RELEASE_SUPERSEDED") ;;
			*) return 1 ;;
			esac
			release_lane_finalize "$existing_repo" "$source_pr" "$receipt_status" || return 1
		elif [[ "$existing_rc" -eq 8 ]]; then
			case "$lane_phase" in
			"$_FULL_LOOP_AGGREGATE_RECOVERY_PHASE" | "$_AIDEVOPS_RELEASE_LANE_PHASE_AGGREGATION_REFRESH" | "$_FULL_LOOP_AGGREGATE_COMMIT_PHASE")
				printf 'Aggregate recovery transaction remains fenced in phase %s\n' "$lane_phase"
				;;
			*) release_lane_update "$existing_repo" "$source_pr" "remote-publication" "${_FULL_LOOP_RELEASE_FOUND_TAG:-}" || return 1 ;;
			esac
		fi
	fi
	return "$existing_rc"
}

#aidevops:trust-boundary
# GH#42046: a competing start may advance or finalize a dead post-preparation
# lane, but only through the persisted source authorization, signed tag
# provenance, and CAS-protected reconcile path. Never touch live/unknown
# executors or reserved/preparing lanes.
_full_loop_release_finalize_published_competing_lane() {
	local repo="$1"
	local state_json="$2"
	local lane_pr=""
	local lane_tag=""
	local observation=""
	local reconcile_rc=0
	jq -e '.active == true and (.source_pr | type == "number") and .source_pr > 0
		and (.tag | type == "string" and test("^v[0-9]+\\.[0-9]+\\.[0-9]+$"))
		and .terminal_receipt == null
		and (.phase == "remote-publication" or .phase == "exact-tag-deployment" or .phase == "reconcile-required")' \
		<<<"$state_json" >/dev/null || return 1
	observation=$(_release_lane_executor_observe "$state_json") || return 1
	[[ "$(jq -r '.state // "unknown"' <<<"$observation")" == "dead" ]] || return 1
	lane_pr=$(jq -r '.source_pr' <<<"$state_json") || return 1
	lane_tag=$(jq -r '.tag' <<<"$state_json") || return 1
	# Reconcile revalidates the lane's persisted authorization and tag provenance.
	_full_loop_release_existing_with_lane reconcile "$lane_pr" || reconcile_rc=$?
	release_lane_read "$repo" || return 1
	if jq -e --argjson pr "$lane_pr" --arg tag "$lane_tag" '.active == false and .source_pr == $pr and .tag == $tag
		and (.terminal_receipt == "published" or .terminal_receipt == "superseded")' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		printf 'RELEASE_LANE_FINALIZED source_pr=%s tag=%s receipt=%s\n' \
			"$lane_pr" "$lane_tag" "$(jq -r '.terminal_receipt' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
		return 0
	fi
	if [[ "$reconcile_rc" -eq 8 ]]; then
		printf 'RELEASE_LANE_ADVANCED source_pr=%s phase=%s tag=%s\n' \
			"$lane_pr" \
			"$(jq -r '.phase // "unknown"' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" \
			"$(jq -r '.tag // "pending"' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
	fi
	return 1
}

_full_loop_release_guard_competing_lane() {
	local repo="$1"
	local source_pr="$2"
	local lane_read_rc=0
	release_lane_read "$repo" || lane_read_rc=$?
	case "$lane_read_rc" in
	2) return 0 ;;
	0) ;;
	*) return "$lane_read_rc" ;;
	esac
	if jq -e --argjson source_pr "$source_pr" '.active == true and .source_pr != $source_pr' \
		<<<"$_AIDEVOPS_RELEASE_LANE_JSON" >/dev/null; then
		if _release_lane_abandoned_reservation "$_AIDEVOPS_RELEASE_LANE_JSON"; then
			release_lane_recover_reservation "$repo" "$(jq -r '.source_pr' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" "$_AIDEVOPS_RELEASE_LANE_HEAD"
			return $?
		fi
		if _full_loop_release_finalize_published_competing_lane "$repo" "$_AIDEVOPS_RELEASE_LANE_JSON"; then
			return 0
		fi
		# A failed or deferred reconcile may have changed the lane. Report the
		# latest state when possible, but never allow this start to reserve it.
		release_lane_read "$repo" || true
		printf 'ACTIVE_RELEASE_LANE source_pr=%s phase=%s tag=%s\n' \
			"$(jq -r '.source_pr' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" \
			"$(jq -r '.phase' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" \
			"$(jq -r '.tag // "pending"' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")"
		release_lane_liveness_report "$_AIDEVOPS_RELEASE_LANE_JSON"
		return 75
	fi
	return 0
}

_FULL_LOOP_RESERVED_RECOVERY_EXPECTED=""
_FULL_LOOP_RESERVED_RECOVERY_COMPLETED=false

_full_loop_release_resolve_persisted_intent() {
	local repo="$1"
	local source_pr="$2"
	local requested_sources="$3"
	local persisted_sources="$4"
	local release_type="${5:-patch}"
	local retry_assertion="$requested_sources"
	local persisted_prs=""
	local requested_prs=""
	local transaction_rc=0
	_FULL_LOOP_RESERVED_RECOVERY_EXPECTED="$requested_sources"
	_FULL_LOOP_RESERVED_RECOVERY_COMPLETED=false
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION=false
	if [[ -z "$requested_sources" ]]; then
		requested_sources="$persisted_sources"
		_FULL_LOOP_RESERVED_RECOVERY_EXPECTED="$persisted_sources"
	fi
	requested_prs=$(release_authorization_intent_json "$requested_sources" | jq -c 'map(.pr)') || return 1
	persisted_prs=$(release_authorization_intent_json "$persisted_sources" | jq -c 'map(.pr)') || return 1
	if [[ "$requested_prs" == "$persisted_prs" ]]; then
		requested_sources=$(_full_loop_recovery_resolve_lane_authorization \
			"$requested_sources" "$persisted_sources") || {
			printf 'Release retry for PR #%s refused: the requested sources cannot be reconciled with the persisted authorization\n' "$source_pr" >&2
			return 1
		}
		_FULL_LOOP_RESERVED_RECOVERY_EXPECTED="$requested_sources"
		_full_loop_recovery_lane_requires_prepublication_transaction "$repo" "$source_pr" \
			"$persisted_sources" || transaction_rc=$?
		case "$transaction_rc" in
		0) ;;
		1) return 0 ;;
		*)
			printf 'Release retry for PR #%s refused: the release lane could not be read or has no valid expected sources\n' "$source_pr" >&2
			return 1
			;;
		esac
	fi
	_full_loop_recovery_expand_reserved_authorization "$repo" "$source_pr" "$requested_sources" \
		"$release_type" "$retry_assertion" || return $?
	_FULL_LOOP_RESERVED_RECOVERY_EXPECTED="$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED"
	_FULL_LOOP_RESERVED_RECOVERY_COMPLETED=true
	return 0
}

# Print executor-host guidance when an adopted lane is tagless and its
# authorization file is absent on this host (the failed-pre-publication recovery
# only runs where that file exists). Advisory only; never changes the exit code.
_full_loop_release_print_foreign_host_hint() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local lane_host=""
	local lane_tag=""
	release_lane_read "$repo" >/dev/null 2>&1 || return 0
	lane_tag=$(jq -r '.tag // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null) || return 0
	[[ -z "$lane_tag" ]] || return 0
	_full_loop_read_release_authorization "$repo" "$source_pr" >/dev/null 2>&1 && return 0
	lane_host=$(jq -r '.executor.host_id // ""' <<<"$_AIDEVOPS_RELEASE_LANE_JSON" 2>/dev/null) || return 0
	printf 'Lane has no tag and no release authorization exists on this host (executor host_id: %s).\n' "${lane_host:-unknown}"
	printf 'Recovery of a failed pre-publication lane only works on the executor host; run there: aidevops release %s %s incremental\n' \
		"${release_type:-patch}" "$source_pr"
	return 0
}

_full_loop_release_publisher_preflight() {
	local repo="$1"
	local settings_helper="${AIDEVOPS_RELEASE_SETTINGS_HELPER:-${SCRIPT_DIR}/release-publication-settings-helper.sh}"
	if ! bash "$settings_helper" verify-publisher --repo "$repo" --repo-root "$REPO_ROOT" >/dev/null; then
		printf 'Release refused before lane reservation: run from the release-author account on a host that trusts its signer. See .agents/workflows/release.md Troubleshooting.\n' >&2
		return 1
	fi
	return 0
}

_full_loop_release_start_new() {
	local repo="$1"
	local source_pr="$2"
	local release_type="$3"
	local deployment_scope="$4"
	local expected_sources="$5"
	local existing_state_rc=0
	local persisted_expected=""
	local preparing_recovery_rc=0
	local snapshot_retry_head=""
	local authorization_rc=0
	# GH#37339: reclaim leaked release checkouts before taking a new lane.
	_full_loop_release_reap_with_lane "$repo" "${AIDEVOPS_RELEASE_REAP_LIMIT:-10}" || true
	# Before history recovery or any lane write, prove this host can produce a
	# GitHub-verifiable signature. Existing-tag reconciliation does not use this path.
	release_signing_preflight "$REPO_ROOT" || return 1
	# Same boundary: this account must be able to create the protected v* tag and
	# this host must trust its own signer, or the lane would be left reserved.
	_full_loop_release_publisher_preflight "$repo" || return 1
	_FULL_LOOP_RESERVED_RECOVERY_COMPLETED=false
	_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION=false
	_full_loop_release_ensure_full_history || return 1
	_full_loop_release_guard_competing_lane "$repo" "$source_pr" || return $?
	_full_loop_recovery_replay_lost_failure_transition "$repo" "$source_pr" || return $?
	# A snapshot retry must not turn an implicit legacy subset into a new exact
	# CLI assertion. The verified capture migrates compatible prior evidence.
	persisted_expected=$(_full_loop_read_release_authorization "$repo" "$source_pr") || authorization_rc=$?
	case "$authorization_rc" in 0 | 2) ;; *) return 1 ;; esac
	if _full_loop_snapshot_retry_eligible "$repo" "$source_pr"; then
		if [[ "$(jq -r '.active' <<<"$_AIDEVOPS_RELEASE_LANE_JSON")" != "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]]; then
			snapshot_retry_head="$_AIDEVOPS_RELEASE_LANE_HEAD"
			# Acquisition preserves the exact lane manifest and pin, never main's tip.
			expected_sources=$(_full_loop_snapshot_abandoned_retry_manifest \
				"$persisted_expected" "$expected_sources") || return 1
		else
			# Active retries retain the existing exact-assertion semantics.
			expected_sources="${expected_sources:-$persisted_expected}"
		fi
	elif [[ "$authorization_rc" -eq 0 ]]; then
		_full_loop_release_resolve_persisted_intent "$repo" "$source_pr" "$expected_sources" \
			"$persisted_expected" "$release_type" || return $?
		expected_sources="$_FULL_LOOP_RESERVED_RECOVERY_EXPECTED"
	fi
	_full_loop_release_guard_existing "$repo" "$source_pr" "$expected_sources" || existing_state_rc=$?
	case "$existing_state_rc" in
	0) return 0 ;;
	2) ;;
	*) return "$existing_state_rc" ;;
	esac
	_full_loop_recovery_dead_preparing "$repo" "$source_pr" "$expected_sources" "$release_type" || preparing_recovery_rc=$?
	case "$preparing_recovery_rc" in
	0)
		_full_loop_release_run_new "$repo" "$source_pr" "$release_type" "$deployment_scope" "$expected_sources"
		return $?
		;;
	2) ;;
	*) return "$preparing_recovery_rc" ;;
	esac
	if [[ "$_FULL_LOOP_RESERVED_RECOVERY_COMPLETED" == "$_FULL_LOOP_RELEASE_BOOL_TRUE" ]]; then
		local recovered_run_rc=0
		_full_loop_release_run_new "$repo" "$source_pr" "$release_type" "$deployment_scope" "$expected_sources" || recovered_run_rc=$?
		# Exit 8 is the queued remote-publication success path; it already
		# prints its own reconcile command and must not be reported as failed.
		if [[ "$recovered_run_rc" -ne 0 && "$recovered_run_rc" -ne 8 ]]; then
			# GH#41597: never leave a recovered reservation failing without a pointer.
			printf 'Release retry for PR #%s failed (exit %s) after the reserved lane was recovered; inspect with: aidevops release status %s\n' \
				"$source_pr" "$recovered_run_rc" "$source_pr" >&2
		fi
		return "$recovered_run_rc"
	fi
	release_lane_acquire "$repo" "$source_pr" "${expected_sources:-$source_pr}" "$snapshot_retry_head" || return $?
	if [[ "$_AIDEVOPS_RELEASE_LANE_RESULT" == "adopted" ]]; then
		printf 'Release lane already belongs to PR #%s; reconcile instead of creating another version bump\n' "$source_pr"
		_full_loop_release_print_foreign_host_hint "$repo" "$source_pr" "$release_type"
		return 8
	fi
	_full_loop_release_run_new "$repo" "$source_pr" "$release_type" "$deployment_scope" \
		"$expected_sources"
	return $?
}

_full_loop_release_preview_sources() {
	local source_pr="$1"
	local tag_name="$2"
	local gap_reason="$3"
	local expected_sources="$4"
	[[ "$source_pr" =~ ^[0-9]+$ && -z "$tag_name" && -z "$gap_reason" && -z "$expected_sources" ]] || return 1
	_full_loop_release_bind_repo_context || return 1
	(
		cd "$REPO_ROOT" || exit 1
		bash "${SCRIPT_DIR}/release-provenance-helper.sh" preview-sources \
			--source-pr "$source_pr" --repo "$AIDEVOPS_FULL_LOOP_REPO" --branch main
	)
	return $?
}

_full_loop_release_cmd_recover_aggregate() {
	local source_pr="$1"
	local tag_name="$2"
	local expected_sources="$3"
	local aggregate_commit="$4"
	local recovery_repo=""
	[[ "$source_pr" =~ ^[0-9]+$ && "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && -n "$expected_sources" ]] || {
		_full_loop_release_usage >&2
		return 1
	}
	_full_loop_release_bind_repo_context || return 1
	recovery_repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	_FULL_LOOP_AGGREGATE_RECOVERY_PIN="$aggregate_commit"
	_full_loop_release_recover_aggregate "$recovery_repo" "$source_pr" "$tag_name" "$expected_sources"
	return $?
}

_full_loop_release_cmd_authorization_gap() {
	local source_pr="$1"
	local tag_name="$2"
	local expected_sources="$3"
	local gap_reason="$4"
	local gap_repo=""
	[[ "$source_pr" =~ ^[0-9]+$ && -n "$tag_name" && -n "$expected_sources" && -n "$gap_reason" ]] || {
		_full_loop_release_usage >&2
		return 1
	}
	_full_loop_release_bind_repo_context || return 1
	gap_repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	_full_loop_release_record_authorization_gap "$gap_repo" "$source_pr" "$tag_name" "$expected_sources" "$gap_reason"
	return $?
}

_full_loop_release_cmd_reap_stale() {
	local limit="50"
	local reap_repo=""
	local -a reap_args=("${@:2}")
	local idx=0
	while [[ "$idx" -lt "${#reap_args[@]}" ]]; do
		case "${reap_args[$idx]}" in
		--limit)
			limit="${reap_args[$((idx + 1))]:-}"
			idx=$((idx + 2))
			;;
		*)
			_full_loop_release_usage >&2
			return 1
			;;
		esac
	done
	[[ "$limit" =~ ^[0-9]+$ ]] || {
		_full_loop_release_usage >&2
		return 1
	}
	_full_loop_release_repo_in_cleanup_scope "$REPO_ROOT" "reap stale release worktrees" || return 1
	_full_loop_release_bind_repo_context || return 1
	reap_repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	_full_loop_release_reap_with_lane "$reap_repo" "$limit"
	return $?
}

_full_loop_release_is_manual_hold_command() {
	local command_name="${1:-}"
	case "$command_name" in
	hold | unhold | hold-status | owner | owner-notify | duplicate-check) return 0 ;;
	esac
	return 1
}

_full_loop_release_cmd_refresh_aggregate() {
	local source_pr="$1"
	local successor_repo=""
	[[ "$source_pr" =~ ^[0-9]+$ ]] || { _full_loop_release_usage >&2; return 1; }
	_full_loop_release_bind_repo_context || return 1
	successor_repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	_full_loop_release_refresh_aggregate "$successor_repo" "$source_pr"
	return $?
}

main() {
	if _full_loop_release_is_manual_hold_command "${1:-}"; then
		"${SCRIPT_DIR}/manual-release-hold-helper.sh" "$@"
		return $?
	fi
	if [[ "${1:-}" == "reap-stale" ]]; then
		_full_loop_release_cmd_reap_stale "$@"
		return $?
	fi
	local release_type="${1:-patch}"
	local source_pr="${2:-}"
	local deployment_scope="incremental"
	local expected_sources="${AIDEVOPS_RELEASE_EXPECTED_SOURCES:-}"
	local tag_name=""
	local gap_reason=""
	local aggregate_commit=""
	if [[ $# -ge 2 ]]; then
		shift 2
	else
		shift "$#"
	fi
	while [[ $# -gt 0 ]]; do
		case "$1" in
		incremental | full)
			deployment_scope="$1"
			shift
			;;
		--expected-sources)
			expected_sources="${2:-}"
			[[ -n "$expected_sources" ]] || return 1
			shift 2
			;;
		--tag)
			tag_name="${2:-}"
			[[ -n "$tag_name" ]] || return 1
			shift 2
			;;
		--reason)
			gap_reason="${2:-}"
			[[ -n "$gap_reason" ]] || return 1
			shift 2
			;;
		--aggregate-commit)
			aggregate_commit="${2:-}"
			[[ "$aggregate_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
			shift 2
			;;
		*) return 1 ;;
		esac
	done
	[[ -z "$aggregate_commit" || "$release_type" == "recover-aggregate" ]] || return 1
	case "$release_type" in
	help | --help | -h)
		_full_loop_release_usage
		return 0
		;;
	sources)
		_full_loop_release_preview_sources "$source_pr" "$tag_name" "$gap_reason" "$expected_sources"
		return $?
		;;
	status | reconcile | recover-reservation)
		[[ "$source_pr" =~ ^[0-9]+$ ]] || {
			_full_loop_release_usage >&2
			return 1
		}
		[[ "$release_type" != "recover-reservation" || (-z "$tag_name" && -z "$gap_reason" && -z "$expected_sources") ]] || return 1
		_full_loop_release_bind_repo_context || return 1
		_full_loop_release_existing_with_lane "$release_type" "$source_pr"
		return $?
		;;
	refresh-aggregate)
		_full_loop_release_cmd_refresh_aggregate "$source_pr"
		return $?
		;;
	recover-aggregate)
		_full_loop_release_cmd_recover_aggregate "$source_pr" "$tag_name" "$expected_sources" "$aggregate_commit"
		return $?
		;;
	adopt-published)
		[[ -z "$expected_sources" && -z "$gap_reason" ]] || return 1
		_full_loop_release_cmd_adopt_published "$source_pr" "$tag_name"
		return $?
		;;
	authorization-gap)
		_full_loop_release_cmd_authorization_gap "$source_pr" "$tag_name" "$expected_sources" "$gap_reason"
		return $?
		;;
	esac
	case "$release_type" in patch | minor | major) ;; *) return 1 ;; esac
	[[ -z "$tag_name" && -z "$gap_reason" ]] || return 1
	case "$deployment_scope" in incremental | full) ;; *) return 1 ;; esac
	[[ "$source_pr" =~ ^[0-9]+$ ]] || return 1
	_full_loop_release_bind_repo_context || return 1
	local repo=""
	repo=$(_full_loop_resolve_repo "${AIDEVOPS_FULL_LOOP_REPO:-}") || return 1
	_full_loop_release_start_new "$repo" "$source_pr" "$release_type" "$deployment_scope" "$expected_sources"
	return $?
}

# Shape-only checks for `hold` (OWNER/REPO --pr N ...) and `reap-stale`
# (--limit N); the delegated handlers stay authoritative.
_full_loop_release_valid_hold_argv() {
	local repo="${2:-}"
	local has_pr=0
	[[ -n "$repo" && "$repo" != --* ]] || return 1
	shift 2
	while [[ $# -gt 0 ]]; do
		local flag="${1:-}"
		case "$flag" in
		--pr)
			[[ "${2:-}" =~ ^[0-9]+$ ]] || return 1
			has_pr=1
			shift 2
			;;
		--version | --ttl-minutes)
			[[ -n "${2:-}" ]] || return 1
			shift 2
			;;
		*) return 1 ;;
		esac
	done
	[[ "$has_pr" -eq 1 ]] || return 1
	return 0
}

_full_loop_release_valid_reap_argv() {
	shift
	while [[ $# -gt 0 ]]; do
		local flag="${1:-}"
		[[ "$flag" == --limit && "${2:-}" =~ ^[0-9]+$ ]] || return 1
		shift 2
	done
	return 0
}

# Check argv before resolving a repository or creating a control checkout. The
# command handlers remain authoritative for semantic and runtime validation.
_full_loop_release_valid_argv() {
	local command_name="${1:-patch}"
	local source_pr="${2:-}"
	local tag_name="" reason="" aggregate=""
	local expected="${AIDEVOPS_RELEASE_EXPECTED_SOURCES:-}"
	case "$command_name" in
	hold)
		_full_loop_release_valid_hold_argv "$@"
		return $?
		;;
	reap-stale)
		_full_loop_release_valid_reap_argv "$@"
		return $?
		;;
	esac
	_full_loop_release_is_manual_hold_command "$command_name" && return 0
	[[ "$source_pr" =~ ^[0-9]+$ ]] || return 1
	shift 2
	while [[ $# -gt 0 ]]; do
		local argument="$1"
		local value="${2:-}"
		case "$argument" in
		incremental | full) shift ;;
		--expected-sources | --tag | --reason | --aggregate-commit)
			[[ -n "$value" ]] || return 1
			case "$argument" in
			--expected-sources) expected="$value" ;;
			--tag) tag_name="$value" ;;
			--reason) reason="$value" ;;
			--aggregate-commit)
				[[ "$value" =~ ^[0-9a-f]{40}$ ]] || return 1
				aggregate="$value"
				;;
			esac
			shift 2 ;;
		*) return 1 ;;
		esac
	done
	[[ -z "$aggregate" || ("$command_name" == recover-aggregate && "$aggregate" =~ ^[0-9a-f]{40}$) ]] || return 1
	case "$command_name" in
	sources | recover-reservation) [[ -z "$tag_name$reason$expected" ]] || return 1 ;;
	status | reconcile | refresh-aggregate) ;;
	recover-aggregate) [[ "$tag_name" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ && -n "$expected" ]] || return 1 ;;
	adopt-published) [[ -n "$tag_name" && -z "$expected$reason" ]] || return 1 ;;
	authorization-gap) [[ -n "$tag_name" && -n "$expected" && -n "$reason" ]] || return 1 ;;
	patch | minor | major) [[ -z "$tag_name$reason" ]] || return 1 ;;
	*) return 1 ;;
	esac
	return 0
}

if [[ $# -eq 1 && ( "${1:-}" == help || "${1:-}" == --help || "${1:-}" == -h ) ]]; then
	_full_loop_release_usage
	# GH#39344: `source full-loop-release-helper.sh help` loads the function
	# library; exiting here ended the sourcing shell. Like the executable path
	# it binds the repository and lifecycle owner, but creates no checkout.
	if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
		REPO_ROOT=$(_full_loop_release_resolve_repo_root) || REPO_ROOT=""
		_full_loop_release_declare_lifecycle_owner
		return 0
	fi
	exit 0
fi
if ! _full_loop_release_valid_argv "$@"; then
	_full_loop_release_usage >&2
	exit 1
fi
REPO_ROOT=$(_full_loop_release_resolve_repo_root) || {
	printf 'Cannot locate the canonical aidevops repository. Set AIDEVOPS_REPO_PATH.\n' >&2
	exit 1
}
# Every release-owned tree below is created in this process (GH#37365).
_full_loop_release_declare_lifecycle_owner
# GH#38741: read-only commands (sources, status) never need a control checkout;
# status reads git refs/objects from REPO_ROOT. reap-stale reaps by itself.
if [[ "${1:-}" != "sources" && "${1:-}" != "status" && "${1:-}" != "reap-stale" ]]; then
	if [[ -d "$REPO_ROOT/.git" ]]; then
		if ! _full_loop_release_prepare_control_worktree "$REPO_ROOT"; then
			printf 'Cannot prepare a linked release control worktree.\n' >&2
			exit 1
		fi
	elif [[ -f "$REPO_ROOT/.git" ]] && ! _full_loop_release_is_manual_hold_command "${1:-}"; then
		_full_loop_release_repo_in_cleanup_scope "$REPO_ROOT" || exit 1
	fi
fi
main "$@"
