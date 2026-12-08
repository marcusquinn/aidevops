#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Warm worktree pool for high-volume dispatch classes (GH#41530, opt-in).
# Sourced by pulse-dispatch-worker-launch.sh; uses LOGFILE, SCRIPT_DIR and the
# _dlw_* helpers from the launch modules. Contract and failure semantics:
# .agents/worker-lifecycle/CLEANUP.md "Warm worktree pool".
#
# A class with `dispatch_classes.<class>.worktree_pool: N` keeps up to N trees
# at stable paths `<repo>-pool-<class>-<n>`. The next issue of that class reuses
# a free tree (new generation via worktree-managed-lifetime.py pool-rotate, new
# branch from the fresh base, hard reset, clean except dependency dirs) instead
# of creating and deleting a full checkout. Every refusal falls back to the
# unchanged per-issue creation path; the pool never blocks a dispatch.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

[[ -n "${_PULSE_DISPATCH_WORKER_LAUNCH_POOL_LOADED:-}" ]] && return 0
_PULSE_DISPATCH_WORKER_LAUNCH_POOL_LOADED=1

_DLW_POOL_CLASS=""
_DLW_POOL_SIZE=0
_DLW_POOL_NEW_SLOT=""
_DLWP_REPO_PATH=""
_DLW_POOL_LOCKFILES=(':(glob)**/package-lock.json' ':(glob)**/pnpm-lock.yaml' ':(glob)**/yarn.lock' ':(glob)**/bun.lock' ':(glob)**/bun.lockb')

# Resolve the pool class and size for an issue; both stay empty/0 (pool off)
# unless the issue carries a dispatch-class label whose class opts in AND the
# managed (systemd) backend is active, because rotation needs enrolled trees.
# Args: repo slug, issue meta JSON, canonical repo path. Always returns 0.
_dlwp_resolve_class() {
	local repo_slug="$1" issue_meta_json="$2" repo_path="$3"
	local labels="" class="" size=""
	_DLW_POOL_CLASS="" _DLW_POOL_SIZE=0 _DLW_POOL_NEW_SLOT=""
	declare -F _dispatch_class_worktree_pool_size >/dev/null 2>&1 || return 0
	declare -F _dispatch_class_from_labels >/dev/null 2>&1 || return 0
	labels=$(jq -r '[.labels[]?.name] | join(",")' <<<"$issue_meta_json" 2>/dev/null) || labels=""
	class=$(_dispatch_class_from_labels "$labels")
	[[ -n "$class" ]] || return 0
	size=$(_dispatch_class_worktree_pool_size "$repo_slug" "$class" "$repo_path")
	[[ "$size" =~ ^[1-9][0-9]*$ ]] || return 0
	[[ "$(_dlw_select_worker_backend 2>/dev/null)" == "${_DLW_SYSTEMD_BACKEND:-systemd}" ]] || return 0
	_DLW_POOL_CLASS="$class"
	_DLW_POOL_SIZE="$size"
	return 0
}

_dlwp_lower() {
	local value="$1"
	printf '%s' "$value" | tr '[:upper:]' '[:lower:]'
	return 0
}

# Branch a new pool slot is created on; the path slug derives from it, giving
# the stable `<repo>-pool-<class>-<n>` name. The tree leaves it immediately.
_dlwp_slot_branch() {
	local slot="$1"
	printf 'pool/%s-%s\n' "$_DLW_POOL_CLASS" "$slot"
	return 0
}

# Print "path<TAB>branch<TAB>slot" for each linked worktree whose directory
# name matches this class's pool pattern. Names only nominate: membership is
# decided by the registry (_dlwp_member_summary).
# Args: canonical repo path, class.
_dlwp_list_slots() {
	local repo_path="$1" class="$2"
	local lc="" listing="" line="" wt_path="" wt_branch="" base="" slot=""
	lc=$(_dlwp_lower "$class")
	listing=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null) || return 1
	while IFS= read -r line; do
		case "$line" in
		"worktree "*)
			wt_path="${line#worktree }"
			wt_branch=""
			continue
			;;
		"branch refs/heads/"*) wt_branch="${line#branch refs/heads/}" ;;
		*) continue ;;
		esac
		base="${wt_path##*/}"
		[[ "$base" == *"-pool-${lc}-"* ]] || continue
		slot="${base##*-pool-"${lc}"-}"
		[[ "$slot" =~ ^[1-9][0-9]{0,2}$ ]] || continue
		[[ -d "$wt_path" && "$wt_path" != "$repo_path" ]] || continue
		printf '%s\t%s\t%s\n' "$wt_path" "$wt_branch" "$slot"
	done <<<"$listing"
	return 0
}

# Registry membership summary JSON for a tree, only when the registry records
# exactly this class and slot. Returns 1 for non-members and unavailable evidence.
# Args: worktree path, class, slot.
_dlwp_member_summary() {
	local wt_path="$1" class="$2" slot="$3" out=""
	out=$(WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$(_dlw_lifetime_helper)" pool-status "$wt_path" 2>/dev/null) || return 1
	jq -e --arg c "$class" --arg s "$slot" 'select(.class == $c and (.slot | tostring) == $s)' <<<"$out" 2>/dev/null
	return $?
}

# A tree is a release candidate only after its worker was admitted (running) or
# its generation is already sealed. A `created` generation may still be waiting
# for its own launch, so it counts as free only once stale (launch never came).
# Args: summary JSON.
_dlwp_state_releasable() {
	local summary="$1" stale="${AIDEVOPS_WORKTREE_POOL_CREATED_STALE_SECONDS:-3600}"
	[[ "$stale" =~ ^[0-9]+$ ]] || stale=3600
	jq -e --argjson stale "$stale" \
		'(.state == "running" or .state == "sealed") or (.state == "created" and ((now - (.created_at // now)) > $stale))' \
		<<<"$summary" >/dev/null 2>&1
	return $?
}

# The lifecycle registry's own reuse preflight: open admission, no marker or
# generation mismatch. Closed or unavailable evidence is never reusable.
_dlwp_registry_eligible() {
	local wt_path="$1" state_dir="" out=""
	# shellcheck source=./worker-lifecycle-state.sh
	source "${_DLW_SYSTEMD_MODULE_DIR}/worker-lifecycle-state.sh" 2>/dev/null || return 1
	state_dir=$(worker_lifecycle_state_dir 2>/dev/null) || return 1
	[[ -n "$state_dir" ]] || return 1
	out=$(python3 -E -s -B "${_DLW_SYSTEMD_MODULE_DIR}/../worker-lifecycle/worker-registry.py" \
		--state-dir "$state_dir" reuse-status --path "$wt_path" 2>/dev/null) || return 1
	[[ "$(jq -er '.reuse' <<<"$out" 2>/dev/null)" == "eligible" ]]
	return $?
}

# Resolve the default-branch commit the pooled tree restarts from. Prints
# "<branch> <oid>"; the seed head (GH#34233) overrides the oid when present.
_dlwp_base() {
	local repo_path="$1" main_branch="" oid=""
	main_branch=$(git -C "$repo_path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's|refs/remotes/origin/||') || main_branch=""
	main_branch="${main_branch:-main}"
	oid=$(git -C "$repo_path" rev-parse --verify --quiet "refs/remotes/origin/${main_branch}^{commit}" 2>/dev/null) || return 1
	printf '%s %s\n' "$main_branch" "${_DLW_SEED_OID:-$oid}"
	return 0
}

# Previous work is provably preserved only when the tree is clean and its HEAD
# is either contained in the default branch or the exact head of a CLOSED
# (merged or unmerged) PR with no OPEN PR on that head. Any API or Git
# uncertainty refuses (fail closed): an open PR's tree is never reacquired.
# Args: worktree path, repo slug, default-branch oid.
_dlwp_preserved() {
	local wt_path="$1" repo_slug="$2" default_oid="$3"
	local head="" status="" prs=""
	[[ "$repo_slug" == */* ]] || return 1
	head=$(git -C "$wt_path" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null) || return 1
	status=$(git -C "$wt_path" status --porcelain --untracked-files=all 2>/dev/null) || return 1
	[[ -z "$status" ]] || return 1
	if git -C "$wt_path" merge-base --is-ancestor "$head" "$default_oid" 2>/dev/null; then
		return 0
	fi
	prs=$(gh api --paginate --slurp "repos/${repo_slug}/commits/${head}/pulls?per_page=100" 2>/dev/null) || return 1
	jq -e --arg repo "$repo_slug" --arg head "$head" '
		flatten as $p
		| ([$p[] | select(.head.sha == $head and .state == "open")] | length) == 0
		and ([$p[] | select(.head.sha == $head and .state == "closed"
			and .head.repo.full_name == $repo and .base.repo.full_name == $repo)] | length) > 0
	' <<<"$prs" >/dev/null 2>&1
	return $?
}

# Bounded external command; plain execution when the pulse timeout helper is absent.
_dlwp_run_bounded() {
	local budget="${AIDEVOPS_WORKTREE_POOL_STEP_TIMEOUT:-60}"
	[[ "$budget" =~ ^[0-9]+$ ]] || budget=60
	if declare -F timeout_sec >/dev/null 2>&1; then
		timeout_sec "$budget" "$@"
		return $?
	fi
	"$@"
	return $?
}

# Move a rotated (clean-slate) tree onto the new branch at the base commit.
# Dependency dirs survive unless a lockfile differs between the previous HEAD
# and the base, in which case the existing bounded restore rebuilds them.
# Args: worktree path, new branch, base oid, previous HEAD.
_dlwp_reset_tree() {
	local wt_path="$1" branch="$2" base_oid="$3" old_head="$4"
	local keep_deps=1 status="" head=""
	git -C "$wt_path" checkout -q -f -B "$branch" "$base_oid" 2>/dev/null || return 1
	git -C "$wt_path" reset -q --hard "$base_oid" 2>/dev/null || return 1
	git -C "$wt_path" diff --quiet "$old_head" "$base_oid" -- "${_DLW_POOL_LOCKFILES[@]}" 2>/dev/null || keep_deps=0
	if [[ "$keep_deps" -eq 1 ]]; then
		git -C "$wt_path" clean -ffdxq -e node_modules 2>/dev/null || return 1
	else
		git -C "$wt_path" clean -ffdxq 2>/dev/null || return 1
	fi
	status=$(git -C "$wt_path" status --porcelain --untracked-files=all 2>/dev/null) || return 1
	head=$(git -C "$wt_path" rev-parse HEAD 2>/dev/null) || return 1
	[[ -z "$status" && "$head" == "$base_oid" ]]
	return $?
}

# Try to turn one pool tree into the worker tree for this issue.
# Returns 0 acquired (globals set), 1 not reusable (skip reason logged).
# Args: issue, repo slug, path, slot, summary JSON, base oid, partial branch.
_dlwp_try_slot() {
	local issue_number="$1" repo_slug="$2" wt_path="$3" slot="$4" summary="$5" base_oid="$6" merged_partial_branch="$7"
	local branch="" old_head="" class="$_DLW_POOL_CLASS" reason=""
	branch="feature/auto-$(date -u +%Y%m%d-%H%M%S)-gh${issue_number}"
	if ! _dlwp_state_releasable "$summary"; then
		reason="generation_busy"
	elif [[ "$(git -C "$wt_path" config --get core.sparseCheckout 2>/dev/null)" == "true" ]]; then
		reason="sparse_tree"
	elif git -C "$wt_path" show-ref --verify --quiet "refs/heads/${branch}"; then
		reason="branch_exists"
	elif ! _dlwp_registry_eligible "$wt_path"; then
		reason="registry_not_eligible"
	elif ! _dlwp_preserved "$wt_path" "$repo_slug" "$base_oid"; then
		reason="previous_work_not_preserved"
	fi
	if [[ -n "$reason" ]]; then
		echo "[dispatch_with_dedup] WORKTREE_POOL_SKIP issue=#${issue_number} class=${class} slot=${slot} reason=${reason}" >>"$LOGFILE"
		return 1
	fi
	old_head=$(git -C "$wt_path" rev-parse HEAD 2>/dev/null) || return 1
	_dlw_managed_creation_env || return 1
	# Point of no return for the previous generation: sealing is terminal and
	# is refused while its worker is still running or draining.
	if ! WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" _dlwp_run_bounded python3 "$(_dlw_lifetime_helper)" seal "$wt_path" >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] WORKTREE_POOL_SKIP issue=#${issue_number} class=${class} slot=${slot} reason=seal_refused" >>"$LOGFILE"
		return 1
	fi
	if ! WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" env "${_DLW_MANAGED_CREATE_ENV[@]}" \
		python3 "$(_dlw_lifetime_helper)" pool-rotate "$wt_path" "$class" "$slot" >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] WORKTREE_POOL_SKIP issue=#${issue_number} class=${class} slot=${slot} reason=rotate_refused action=left_sealed_for_cleanup" >>"$LOGFILE"
		return 1
	fi
	if ! _dlwp_reset_tree "$wt_path" "$branch" "$base_oid" "$old_head"; then
		# Seal the new (never launched) generation so a half-reset tree is never launched into.
		WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$(_dlw_lifetime_helper)" seal "$wt_path" >/dev/null 2>&1 || true
		echo "[dispatch_with_dedup] WORKTREE_POOL_SKIP issue=#${issue_number} class=${class} slot=${slot} reason=reset_failed action=sealed_for_cleanup" >>"$LOGFILE"
		return 1
	fi
	_DLW_WORKTREE_PATH="$wt_path"
	_DLW_WORKTREE_BRANCH="$branch"
	_DLW_WORKTREE_REUSED=0
	if ! _dlw_require_managed_generation "$issue_number" "$repo_slug" 0 "" ||
		! _dlw_register_precreated_owner "$issue_number" "dispatch-precreate-${issue_number}"; then
		_DLW_WORKTREE_PATH="" _DLW_WORKTREE_BRANCH=""
		# The tree now belongs to this issue's new generation: stop here so the
		# next cycle resumes it through the same-issue path, never a second tree.
		echo "[dispatch_with_dedup] WORKTREE_POOL_SKIP issue=#${issue_number} class=${class} slot=${slot} reason=enrolment_or_owner_failed action=left_for_same_issue_resume" >>"$LOGFILE"
		return 2
	fi
	[[ -z "$merged_partial_branch" ]] || _DLW_PARTIAL_CONTINUATION_BRANCH="$branch"
	_dlw_restore_worktree_deps "$wt_path" "${_DLWP_REPO_PATH:-}"
	_dlw_precreate_streak_reset "$issue_number" "$repo_slug"
	echo "[dispatch_with_dedup] WORKTREE_POOL_ACQUIRED issue=#${issue_number} class=${class} slot=${slot} branch=${branch} path='${wt_path}'" >>"$LOGFILE"
	return 0
}

# Acquire a warm tree for the issue, or decide whether a new slot may be built.
# Returns 0 when a tree was acquired, 2 when a rotated tree must be resumed by
# the same-issue path next cycle (caller skips dispatch). Returns 1 otherwise; then
# _DLW_POOL_NEW_SLOT holds the slot number to create (empty = pool is full of
# busy trees, so use the normal per-issue path).
# Args: issue, canonical repo path, partial-continuation branch ("" when none).
_dlwp_acquire() {
	local issue_number="$1" repo_path="$2" merged_partial_branch="${3:-}"
	local repo_slug="${repo_slug:-}" rows="" wt_path="" wt_branch="" slot="" summary=""
	local base="" base_oid="" members=0 used=" " candidate=0 try_rc=0
	_DLW_POOL_NEW_SLOT=""
	_DLWP_REPO_PATH="$repo_path"
	[[ -n "$_DLW_POOL_CLASS" ]] || return 1
	rows=$(_dlwp_list_slots "$repo_path" "$_DLW_POOL_CLASS") || return 1
	base=$(_dlwp_base "$repo_path") || base=""
	base_oid="${base#* }"
	while IFS=$'\t' read -r wt_path wt_branch slot; do
		[[ -n "$wt_path" ]] || continue
		used+="${slot} "
		summary=$(_dlwp_member_summary "$wt_path" "$_DLW_POOL_CLASS" "$slot") || continue
		members=$((members + 1))
		[[ -n "$base_oid" && "$candidate" -lt "${AIDEVOPS_WORKTREE_POOL_MAX_CANDIDATES:-4}" ]] || continue
		candidate=$((candidate + 1))
		try_rc=0
		_dlwp_try_slot "$issue_number" "$repo_slug" "$wt_path" "$slot" "$summary" "$base_oid" "$merged_partial_branch" || try_rc=$?
		[[ "$try_rc" -ne 0 ]] || return 0
		[[ "$try_rc" -ne 2 ]] || return 2
	done <<<"$rows"
	# No free tree. Build another slot only while below the pool size and only
	# for an unused slot number, so worktrees stay <= pool size + live workers.
	if [[ "$members" -lt "$_DLW_POOL_SIZE" && -n "$base_oid" ]]; then
		local n=1
		while [[ "$n" -le "$_DLW_POOL_SIZE" ]]; do
			if [[ "$used" != *" ${n} "* ]]; then
				_dlwp_prepare_new_slot "$repo_path" "$n" && _DLW_POOL_NEW_SLOT="$n"
				break
			fi
			n=$((n + 1))
		done
	fi
	return 1
}

# A leftover local pool branch (never checked out by a listed tree) would make
# slot creation fail; it carries no unique work, so drop it. Refuse the slot
# when any tree still has it checked out.
_dlwp_prepare_new_slot() {
	local repo_path="$1" slot="$2" branch=""
	branch=$(_dlwp_slot_branch "$slot")
	git -C "$repo_path" show-ref --verify --quiet "refs/heads/${branch}" || return 0
	local listing=""
	listing=$(git -C "$repo_path" worktree list --porcelain 2>/dev/null) || return 1
	if [[ $'\n'"$listing"$'\n' == *$'\nbranch refs/heads/'"${branch}"$'\n'* ]]; then
		return 1
	fi
	git -C "$repo_path" branch -D "$branch" >/dev/null 2>&1
	return $?
}

# After a slot was created on its pool branch: switch to the issue branch at
# the same commit, join the pool in the registry and drop the pool branch.
# Args: worktree path, issue branch, pool branch, slot.
_dlwp_finalize_new_slot() {
	local wt_path="$1" issue_branch="$2" pool_branch="$3" slot="$4"
	if ! git -C "$wt_path" checkout -q -B "$issue_branch" 2>/dev/null ||
		! WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" python3 "$(_dlw_lifetime_helper)" pool-mark "$wt_path" "$_DLW_POOL_CLASS" "$slot" >/dev/null 2>&1; then
		echo "[dispatch_with_dedup] WORKTREE_POOL_SLOT_FAILED class=${_DLW_POOL_CLASS} slot=${slot} action=preserved_unpooled" >>"$LOGFILE"
		return 1
	fi
	git -C "$wt_path" branch -D "$pool_branch" >/dev/null 2>&1 || true
	echo "[dispatch_with_dedup] WORKTREE_POOL_SLOT_CREATED class=${_DLW_POOL_CLASS} slot=${slot} branch=${issue_branch} path='${wt_path}'" >>"$LOGFILE"
	return 0
}
