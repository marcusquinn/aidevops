#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Sealed-generation recovery. Removal always delegates to the archive-backed
# helper (including its fresh process/ownership checks); never force removal.
# Also fences reuse of a candidate whose commits a closed PR rejected (GH#38355).

_DLW_SEALED_HELPER_ERROR_REASON="guarded_retirement_helper_error"
_DLW_SEALED_UNKNOWN_VALUE="${AIDEVOPS_UNKNOWN_VERSION:-unknown}"

# GH#38355: a candidate whose committed head belongs to a PR closed without
# merging (and with no open PR on its branch) holds rejected work. Resuming it
# reopened the same draft and checkpointed again, stripping auto-dispatch.
# The candidate is skipped, never reset or removed, so dirty or extra commits
# stay preserved (GH#27138) and a fresh branch starts from the default.
# Only clean-or-dirty trees ahead of the default spend the one GitHub read;
# zero-ahead trees already restart from the default branch.
# Args: $1=worktree path, $2=branch, $3=repo slug
# Sets _DLW_REJECTED_HEAD_PR. Returns 0 rejected; 1 not rejected or unproven
# (unproven keeps the existing reuse decision and is logged).
_dlw_reuse_head_rejected() {
	local path="$1" branch="$2" repo="$3"
	local base=""
	local ahead=""
	local head=""
	local prs="" rows="" pr="" sha=""
	_DLW_REJECTED_HEAD_PR=""
	[[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && -n "$branch" ]] || return 1
	base=$(git -C "$path" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null) || return 1
	ahead=$(git -C "$path" rev-list --count "${base}..HEAD" 2>/dev/null) || return 1
	[[ "$ahead" =~ ^[1-9][0-9]*$ ]] || return 1
	head=$(git -C "$path" rev-parse HEAD 2>/dev/null) || return 1
	if ! prs=$(gh api "repos/${repo}/pulls?state=all&head=${repo%%/*}:${branch}&per_page=100" 2>/dev/null) ||
		! rows=$(jq -r --arg slug "$repo" --arg ref "$branch" '
			if type != "array" then error("unreadable PR list") else . end
			| [.[] | select(.head.ref == $ref and .head.repo.full_name? == $slug)]
			| if any(.[]; .state == "open") then "open"
			else (sort_by(.number) | reverse | .[]
				| select(.state == "closed" and .merged_at == null and (.head.sha | type) == "string")
				| "\(.number) \(.head.sha)") end
		' <<<"$prs" 2>/dev/null); then
		echo "[dispatch_worker_launch] reuse_rejected_head_unverified branch_ahead=${ahead}; keeping existing reuse decision" >>"${LOGFILE:-/dev/null}"
		return 1
	fi
	[[ "$rows" != open ]] || return 1
	while read -r pr sha; do
		[[ "$pr" =~ ^[0-9]+$ && "$sha" =~ ^[0-9a-f]{40,64}$ ]] || continue
		if [[ "$sha" == "$head" ]] || git -C "$path" merge-base --is-ancestor "$sha" HEAD 2>/dev/null; then
			_DLW_REJECTED_HEAD_PR="$pr"
			return 0
		fi
	done <<<"$rows"
	return 1
}

_dlw_classify_sealed_candidate() {
	local path="$1" issue="$2" repo="$3"
	local record="" rc=0 branch="" enrollment=""
	record=$(python3 "$(_dlw_lifetime_helper)" status "$path" 2>/dev/null) || rc=$?
	if [[ "$rc" == 3 ]]; then
		# Lifecycle-only generations have no old managed enrollment. Preserve
		# legacy branch identity, tightened to an explicit terminal issue suffix.
		branch=$(git -C "$path" symbolic-ref --short HEAD) || return 1
		[[ "$branch" =~ (^|[/_-])gh-?${issue}$ ]] && printf 'sealed\n'
		return 0
	fi
	[[ "$rc" == 0 ]] || return 1
	# Branch names only nominate enrolled candidates. Never retire a generation
	# with a missing/different enrolled task, even if its Git tree is empty.
	# Only an unreadable or malformed record is missing evidence (return 1).
	enrollment=$(jq -r '
		if type != "object" then "invalid"
		elif .task == null then "unenrolled"
		elif (.task | type) != "object" then "invalid"
		elif .task.issue == null or .task.repo == null then "unenrolled"
		else "enrolled" end
	' <<<"$record" 2>/dev/null) || return 1
	case "$enrollment" in
	enrolled) ;;
	unenrolled)
		# GH#42771: a readable record without task identity (for example a
		# worker-created secondary worktree) positively says this generation is
		# not enrolled for this task. Exclude it like a different enrolled task:
		# preserved intact, never retired, and no longer refusing every launch.
		echo "[dispatch_worker_launch] WORKTREE_REUSE_UNENROLLED_SEALED issue=#${issue} action=exclude_from_reuse" >>"${LOGFILE:-/dev/null}"
		return 0
		;;
	*) return 1 ;;
	esac
	if jq -e --arg issue "$issue" --arg repo "$repo" \
		'.task.issue == $issue and .task.repo == $repo' <<<"$record" >/dev/null; then
		printf 'sealed\n'
	fi
	return 0
}

_dispatch_skip_for_sealed_generation() {
	local repo_path="$1" issue="$2" repo="$3"
	declare -F _dlw_sealed_hold_active >/dev/null 2>&1 || return 1
	_dlw_sealed_hold_active "$repo_path" "$issue" "$repo" || return 1
	_dispatch_note_cross_cycle_block "$issue" "$repo" "sealed_generation_${_DLW_SEALED_HOLD_REASON}"
	return 0
}

_dlw_sealed_hold_file() {
	local issue="$1" repo="$2"
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	printf '%s/%s--%s.json\n' "${AIDEVOPS_DISPATCH_SEALED_HOLD_DIR:-${HOME}/.aidevops/logs/dispatch-sealed-generation}" "${repo//\//--}" "$issue"
	return 0
}

# Local-only fingerprint: paths stay in the private cache, never in diagnostics.
# Include lifecycle admission so unsealing/replacing a generation wakes it too.
_dlw_sealed_snapshot() {
	local repo_path="$1" issue="$2" repo="$3"
	local line="" path="" branch="" class="" status="" head="" snapshot="" listing="" base="" ahead=""
	listing=$(git -C "$repo_path" worktree list --porcelain) || return 1
	base=$(git -C "$repo_path" rev-parse --verify refs/remotes/origin/HEAD 2>/dev/null) || base="default_unavailable"
	while IFS= read -r line; do
		case "$line" in
		"worktree "*) path="${line#worktree }"; continue ;;
		"branch refs/heads/"*) branch="${line#branch refs/heads/}" ;;
		*) continue ;;
		esac
		[[ "$branch" =~ gh-?${issue}([^0-9]|$) && -n "$path" && -d "$path" ]] || continue
		class=$(_dlw_classify_reuse_candidate "$path" "$issue" "$repo") || return 1
		status=$(git -C "$path" -c core.quotePath=false status --porcelain --ignored --untracked-files=all) || return 1
		head=$(git -C "$path" rev-parse HEAD) || return 1
		# Unrelated default-branch commits must not wake a protected checkpoint.
		# Only integration of its commits changes its ahead evidence.
		ahead=$(git -C "$path" rev-list --count "${base}..HEAD" 2>/dev/null) || ahead="default_unavailable"
		snapshot+=$'\n'"${path}|${branch}|${class}|${head}|${ahead}|${status}"
	done <<<"$listing"
	printf '%s' "$snapshot" | git -C "$repo_path" hash-object --stdin
	return "${PIPESTATUS[1]}"
}

_dlw_sealed_hold_version() {
	local version="" version_file="" module_dir=""
	if declare -F aidevops_find_version >/dev/null 2>&1; then
		version=$(aidevops_find_version 2>/dev/null || true)
	fi
	if [[ -z "$version" ]]; then
		module_dir="${_DLW_SYSTEMD_MODULE_DIR:-${BASH_SOURCE[0]%/*}}"
		for version_file in "${AIDEVOPS_VERSION_FILE:-}" "${module_dir}/../VERSION" "${module_dir}/../../VERSION"; do
			[[ -n "$version_file" && -r "$version_file" ]] || continue
			IFS= read -r version <"$version_file" || version=""
			version="${version//[[:space:]]/}"
			[[ -n "$version" ]] && break
		done
	fi
	[[ "$version" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || version="$_DLW_SEALED_UNKNOWN_VALUE"
	printf '%s\n' "$version"
	return 0
}

# GH#43957: parse only allowlisted, path-free key=value tokens from
# `[worker-lifecycle] retirement-refused ...` stderr. Classifies deterministic
# helper/preservation failures separately from transient refusals (locks,
# timeouts, live owners) so dispatch does not loop every 300s.
# Args: $1 - stderr file path. Sets _DLW_SEALED_REASON and _DLW_SEALED_HELPER_DETAIL.
_dlw_classify_retirement_refusal() {
	local err_file="$1"
	local line="" token="" key="" val="" summary=""
	local status_val="" detail_val="" helper_reason_val="" reason_val=""
	local -a tokens=()
	_DLW_SEALED_REASON="guarded_retirement_refused"
	_DLW_SEALED_HELPER_DETAIL=""
	[[ -n "$err_file" && -s "$err_file" ]] || return 0
	line=$(grep -m1 'retirement-refused' "$err_file" 2>/dev/null || true)
	[[ -n "$line" ]] || return 0
	line="${line#*retirement-refused}"
	IFS=' ' read -r -a tokens <<<"$line"
	for token in "${tokens[@]}"; do
		[[ "$token" == *=* ]] || continue
		key="${token%%=*}"
		val="${token#*=}"
		[[ "$val" =~ ^[A-Za-z0-9_.:-]{1,96}$ ]] || continue
		case "$key" in
		status) status_val="$val" ;;
		detail) detail_val="$val" ;;
		error | helper) ;;
		helper_reason) helper_reason_val="$val" ;;
		reason) reason_val="$val" ;;
		*) continue ;;
		esac
		summary+="${summary:+ }${key}=${val}"
	done
	# Transient conditions keep the 300s retry hold.
	case "${detail_val}|${reason_val}|${helper_reason_val}" in
	*git-timeout* | *database-locked* | *live-owner* | *waiting-for-runs* | \
		*runs-not-confirmed-ended* | *retry-required* | *contention*)
		return 0
		;;
	esac
	if [[ "$detail_val" == "unexpected-error" ||
		"$helper_reason_val" == git_admin:* || "$reason_val" == git_admin:* ||
		"$helper_reason_val" == untracked-payload-limit* || "$reason_val" == untracked-payload-limit* ||
		("$status_val" == "held" && -n "$reason_val") ]]; then
		_DLW_SEALED_REASON="$_DLW_SEALED_HELPER_ERROR_REASON"
		_DLW_SEALED_HELPER_DETAIL="${summary:-detail=${detail_val:-unexpected-error}}"
	fi
	return 0
}

# GH#43957: post at most one sanitized, path-free notice on the issue when a
# sealed generation cannot be retired due to a deterministic helper error.
# Never emits raw stderr or local paths. Returns 0 when posted.
_dlw_post_sealed_helper_error_notice() {
	local issue="$1" repo="$2" helper_detail="$3" version="$4"
	local body_file="" posted=1
	[[ "${AIDEVOPS_SEALED_HELPER_NOTICE_ENABLED:-1}" != "0" ]] || return 1
	[[ "$issue" =~ ^[0-9]+$ && "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	[[ -n "$helper_detail" ]] || return 1
	command -v gh >/dev/null 2>&1 || declare -F gh_issue_comment >/dev/null 2>&1 || return 1
	body_file=$(mktemp "${TMPDIR:-/tmp}/dlw-sealed-notice.XXXXXX") || return 1
	{
		printf '<!-- ops:start — workers: skip this comment, it is audit trail not implementation context -->\n'
		printf '<!-- sealed-retirement-helper-error -->\n'
		printf '## Dispatch paused: sealed worktree retirement helper error\n\n'
		printf 'A sealed worktree for this issue could not be retired because the lifecycle helper failed (`%s`, aidevops `%s`). Automatic dispatch is holding this issue without posting claims until the worktree state changes or aidevops is updated.\n\n' \
			"$helper_detail" "$version"
		# shellcheck disable=SC2016 # Markdown backticks are intentional literals.
		printf 'Inspect runner `pulse.log` for `worktree_reuse_sealed_generation issue=#%s` and run `worktree-helper.sh remove <worktree>` locally to inspect or clear the worktree.\n' "$issue"
		printf '<!-- ops:end -->\n'
	} >"$body_file"
	if declare -F gh_issue_comment >/dev/null 2>&1; then
		gh_issue_comment "$issue" --repo "$repo" --body-file "$body_file" >/dev/null 2>&1 && posted=0
	else
		gh issue comment "$issue" --repo "$repo" --body-file "$body_file" >/dev/null 2>&1 && posted=0
	fi
	rm -f "$body_file"
	return "$posted"
}

_dlw_sealed_hold_active() {
	local repo_path="$1" issue="$2" repo="$3"
	local file="" fingerprint="" saved="" stamp="" reason="" saved_version="" current_version="" now=""
	_DLW_SEALED_HOLD_REASON=""
	file=$(_dlw_sealed_hold_file "$issue" "$repo") || return 1
	[[ -f "$file" ]] || return 1
	IFS='|' read -r saved stamp reason saved_version < <(jq -er '[.fingerprint,.stamp,.reason,(.version // "")] | join("|")' "$file" 2>/dev/null)
	[[ "$stamp" =~ ^[0-9]+$ ]] || return 1
	# Unavailable APIs/process evidence can recover without a Git change.
	case "$reason" in
	dirty | unpublished_commits)
		now=$(date +%s); [[ $((now - stamp)) -lt 86400 ]] || return 1 ;;
	"$_DLW_SEALED_HELPER_ERROR_REASON")
		# GH#43957: hold for 24h on deterministic helper errors, but wake
		# immediately once aidevops updates to a newer version.
		current_version=$(_dlw_sealed_hold_version)
		if [[ -n "$saved_version" && "$saved_version" != "$_DLW_SEALED_UNKNOWN_VALUE" &&
			"$current_version" != "$_DLW_SEALED_UNKNOWN_VALUE" && "$saved_version" != "$current_version" ]]; then
			return 1
		fi
		now=$(date +%s); [[ $((now - stamp)) -lt 86400 ]] || return 1 ;;
	*) now=$(date +%s); [[ $((now - stamp)) -lt 300 ]] || return 1 ;;
	esac
	fingerprint=$(_dlw_sealed_snapshot "$repo_path" "$issue" "$repo") || return 1
	[[ "$fingerprint" == "$saved" ]] || return 1
	# Report only a reason token from the same snapshot we validated (GH#43323).
	[[ "$reason" =~ ^[a-z_]{1,64}$ ]] || reason="$_DLW_SEALED_UNKNOWN_VALUE"
	_DLW_SEALED_HOLD_REASON="$reason"
	return 0
}

_dlw_sealed_hold_record() {
	local repo_path="$1" issue="$2" repo="$3" reason="$4" expected="$5" helper_detail="${6:-${_DLW_SEALED_HELPER_DETAIL:-}}"
	local file="" fingerprint="" temporary="" unchanged=0 version="" prev_notified="" notified_key="" target_key=""
	file=$(_dlw_sealed_hold_file "$issue" "$repo") || return 1
	fingerprint=$(_dlw_sealed_snapshot "$repo_path" "$issue" "$repo") || return 1
	# Refusal evidence must describe this snapshot, not a state that changed
	# between the dirt/ahead probe and persistence (which could hold an empty tree).
	[[ -n "$expected" && "$fingerprint" == "$expected" ]] || return 1
	version=$(_dlw_sealed_hold_version)
	if [[ "$reason" != "$_DLW_SEALED_HELPER_ERROR_REASON" ]]; then
		helper_detail=""
	fi
	if [[ -f "$file" ]]; then
		prev_notified=$(jq -r '.notified_key // ""' "$file" 2>/dev/null || true)
		if jq -e --arg fingerprint "$fingerprint" --arg reason "$reason" --arg version "$version" --arg detail "$helper_detail" \
			'.fingerprint == $fingerprint and .reason == $reason and (.version // "") == $version and (.helper_detail // "") == $detail' \
			"$file" >/dev/null 2>&1; then
			unchanged=1
		fi
	fi
	notified_key="$prev_notified"
	if [[ "$reason" == "$_DLW_SEALED_HELPER_ERROR_REASON" && -n "$helper_detail" ]]; then
		target_key="${fingerprint}|${helper_detail}|${version}"
		if [[ "$prev_notified" != "$target_key" ]]; then
			if _dlw_post_sealed_helper_error_notice "$issue" "$repo" "$helper_detail" "$version"; then
				notified_key="$target_key"
			fi
		fi
	fi
	mkdir -p "${file%/*}" || return 1
	temporary=$(mktemp "${file}.XXXXXX") || return 1
	jq -cn --arg fingerprint "$fingerprint" --arg reason "$reason" --argjson stamp "$(date +%s)" \
		--arg version "$version" --arg helper_detail "$helper_detail" --arg notified_key "$notified_key" \
		'{fingerprint:$fingerprint,reason:$reason,stamp:$stamp,version:$version,helper_detail:$helper_detail,notified_key:$notified_key}' \
		>"$temporary" && mv "$temporary" "$file" || return 1
	if [[ "$unchanged" == 0 ]]; then
		if [[ "$reason" == "$_DLW_SEALED_HELPER_ERROR_REASON" && -n "$helper_detail" ]]; then
			echo "[dispatch_worker_launch] worktree_reuse_sealed_generation issue=#${issue} path_class=sealed_issue_generation reason=${reason} detail='${helper_detail}' action=hold_until_state_or_version_changes no_wave_slot_spent=true" >>"${LOGFILE:-/dev/null}"
		else
			echo "[dispatch_worker_launch] worktree_reuse_sealed_generation issue=#${issue} path_class=sealed_issue_generation reason=${reason} action=hold_until_state_changes no_wave_slot_spent=true" >>"${LOGFILE:-/dev/null}"
		fi
	fi
	return 0
}

# Ignored runtime artifacts that never represent task work (GH#41335, GH#41350,
# GH#42650). OpenCode installs plugin dependencies under .opencode/ in every
# worktree it runs in (generated .gitignore, package files, node_modules).
# Workers also run the project's dependency install or test/lint tools, leaving
# regenerable dependency/build caches (JS/Node: node_modules/, .turbo/, .next/,
# .wxt/, .source/, playwright-report/, test-results/, generated .husky/_/;
# Python/uv: .venv/, __pycache__/, .pytest_cache/, .mypy_cache/, .ruff_cache/,
# <pkg>.egg-info/, and gitignored-only uv.lock) at the root or under any
# package. Only ignored (`!! `) entries qualify, and directory caches must be a
# directory component (a bare file named node_modules or .venv is not one).
# Untracked entries and every other ignored path (.env*, scratch output) stay
# dirty. Nested `.reclaim-trash/` entries are never noise here; see GH#43111
# `_dlw_relocate_nested_trash` for their verified relocation.
# The .opencode list mirrors `_pcr_is_metadata_noise` in
# pulse-canonical-recovery.sh (untracked canonical-checkout noise); the cache
# list is specific to ignored entries in worker worktrees and is not shared.
# GH#43194: repo-specific ignored caches under any `.cache/` directory (for
# example a worktree-prepare install cache) are noise too; untracked `.cache`
# content stays dirty. With $2, the framework's deferred-cleanup marker is also
# noise once its recorded owner is dead (`_dlw_is_dead_cleanup_marker`).
# Args: $1 - one `git status --porcelain --ignored` entry, $2 - optional
# worktree path (required for the marker). Returns 0 when noise.
_dlw_is_ignored_runtime_artifact() {
	local entry="$1" path="${2:-}"
	if [[ "$entry" == '!! .agents/.full-loop-cleanup-deferred' || "$entry" == '?? .agents/.full-loop-cleanup-deferred' ]]; then
		[[ -n "$path" ]] || return 1
		_dlw_is_dead_cleanup_marker "$path"
		return $?
	fi
	[[ "$entry" == '!! '* ]] || return 1
	case "${entry:3}" in
	.metadata_never_index | \
		.opencode/.gitignore | .opencode/package.json | .opencode/package-lock.json | \
		.opencode/bun.lock | .opencode/node_modules/*) return 0 ;;
	esac
	# The leading slash lets root-level and nested directories share one pattern.
	case "/${entry:3}" in
	*/node_modules/* | */.turbo/* | */.cache/* | */.next/* | */.wxt/* | */.source/* | \
		*/playwright-report/* | */test-results/* | */.husky/_/* | \
		*/.venv/* | */__pycache__/* | */.pytest_cache/* | */.mypy_cache/* | \
		*/.ruff_cache/* | */uv.lock) return 0 ;;
	esac
	# Match <pkg>.egg-info/ directories without crossing slashes or accepting bare `.egg-info/`.
	[[ "/${entry:3}" =~ /[^/]+\.egg-info/ ]] && return 0
	return 1
}

# GH#43194: the legacy `.agents/.full-loop-cleanup-deferred` rollout marker
# (full-loop-helper-merge-cleanup.sh) protects a live post-merge cleanup owner.
# Mirroring `_full_loop_retire_finalized_cleanup_marker`, it is noise only as
# an untracked regular file (no symlinked marker or `.agents`) whose entire
# content is one positive PID line, and only when that PID is not alive. A live
# PID, including another user's process (kill -0 EPERM), keeps the tree held.
# Args: $1 - worktree path. Returns 0 when the marker is a dead owner's.
_dlw_is_dead_cleanup_marker() {
	local path="$1" marker="" tracked="" pid=""
	marker="${path}/.agents/.full-loop-cleanup-deferred"
	[[ -f "$marker" && ! -L "$marker" && ! -L "${path}/.agents" ]] || return 1
	tracked=$(git -C "$path" ls-files -- .agents/.full-loop-cleanup-deferred) || return 1
	[[ -z "$tracked" ]] || return 1
	IFS= read -r -n 32 pid <"$marker" || return 1
	[[ "$pid" =~ ^[1-9][0-9]*$ ]] || return 1
	cmp -s "$marker" <(printf '%s\n' "$pid") || return 1
	kill -0 "$pid" 2>/dev/null && return 1
	command -v ps >/dev/null 2>&1 || return 1
	ps -p "$pid" >/dev/null 2>&1 && return 1
	return 0
}

# GH#41350: true only when HEAD is exactly the head of a merged PR from this
# branch in this repository. A failed or malformed lookup returns 1 (hold).
# Args: $1 - repo slug, $2 - HEAD sha, $3 - branch name (without refs/heads/).
_dlw_head_is_merged_pr() {
	local repo="$1" head="$2" branch="$3" merged=""
	[[ -n "$repo" && -n "$head" && -n "$branch" ]] || return 1
	merged=$(python3 -E -s -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from worker_lifecycle.merged_pull_requests import merged_head_pull_request
repo, head, branch = sys.argv[2:]
print("merged" if merged_head_pull_request(repo, head, branch) else "")
' "${_DLW_SYSTEMD_MODULE_DIR}/../worker-lifecycle" "$repo" "$head" "refs/heads/$branch" 2>/dev/null) || return 1
	[[ "$merged" == merged ]] || return 1
	return 0
}

# GH#43111: name of the top-level entry in a pre-GH#43004 nested trash root
# (`<tree>/.reclaim-trash/<entry>`) that one status entry belongs to. Only
# unquoted untracked/ignored paths below an entry qualify; the root itself,
# quoted names and tracked changes do not. Naming is not verification: every
# entry must still pass `_dlw_relocate_nested_trash` or the tree stays dirty.
# Args: $1 - one `git status --porcelain --ignored` entry. Prints the name.
_dlw_nested_trash_entry() {
	local entry="$1" name=""
	[[ "$entry" == '?? .reclaim-trash/'* || "$entry" == '!! .reclaim-trash/'* ]] || return 1
	name="${entry:3}"
	name="${name#.reclaim-trash/}"
	name="${name%%/*}"
	[[ -n "$name" && "$name" != . && "$name" != .. ]] || return 1
	printf '%s\n' "$name"
	return 0
}

# Scan a tree's status for task work. Runtime artifacts are noise; nested
# trash entry names are collected in _DLW_NESTED_TRASH (newline-separated)
# for verification instead of being ignored. Returns 1 on any other entry.
# Args: $1 - worktree path.
_dlw_sealed_dirt_scan() {
	local path="$1" status_file="" entry="" name="" rc=0
	_DLW_NESTED_TRASH=""
	# -z: NUL-delimited, never quoted (porcelain v1 quotes paths with spaces).
	# A temp file keeps git's exit status observable. Rename/copy records carry
	# a second NUL field, which falls through to the dirt branch (fail closed).
	status_file=$(mktemp "${TMPDIR:-/tmp}/dlw-status.XXXXXX") || return 2
	git -C "$path" status --porcelain -z --ignored --untracked-files=all >"$status_file" || {
		rm -f "$status_file"
		return 2
	}
	while IFS= read -r -d '' entry; do
		case "$entry" in
		"" | "?? .metadata_never_index") continue ;;
		esac
		_dlw_is_ignored_runtime_artifact "$entry" "$path" && continue
		if name=$(_dlw_nested_trash_entry "$entry"); then
			[[ $'\n'"$_DLW_NESTED_TRASH" == *$'\n'"$name"$'\n'* ]] || _DLW_NESTED_TRASH+="${name}"$'\n'
			continue
		fi
		rc=1
		break
	done <"$status_file"
	rm -f "$status_file"
	return "$rc"
}

# GH#43111: move each nested trash entry out of the tree with the GH#43004
# recovery CLI, which verifies it is a retired, unguarded, untracked linked
# worktree of this repository (stale same-repository Git link) under a managed
# outer tree, then quarantines it in a private directory. It never deletes and
# never makes the entry reapable. Any refusal stops (fail closed); entries
# already moved stay preserved in the recovery directory.
# Args: $1 - worktree path, $2 - newline-separated entry names.
_dlw_relocate_nested_trash() {
	local path="$1" names="$2" name="" output="" reason="" moved=0 rc=0
	local base=""
	if ! declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1 &&
		[[ -r "${_DLW_SYSTEMD_MODULE_DIR}/worktree-paths.sh" ]]; then
		# shellcheck source=./worktree-paths.sh
		source "${_DLW_SYSTEMD_MODULE_DIR}/worktree-paths.sh" || true
	fi
	if declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
		base=$(aidevops_worktree_base_dir_configured) || base=""
	fi
	base="${base:-${AIDEVOPS_WORKTREE_BASE_DIR:-${AIDEVOPS_WORKTREES_DIR:-${HOME:+${HOME}/Git/_worktrees}}}}"
	if [[ -n "$base" && -d "$base" ]]; then
		base=$(cd -P -- "$base" 2>/dev/null && pwd -P) || true
	fi
	local recovery="${AIDEVOPS_NESTED_TRASH_RECOVERY_DIR:-${HOME:+${HOME}/.aidevops/.agent-workspace/nested-trash-recovery}}"
	local reaper="${_DLW_SYSTEMD_MODULE_DIR}/../worker-lifecycle/worktree-trash-reap.py"
	[[ -n "$base" && -n "$recovery" && -f "$reaper" ]] || return 1
	# Create only the leaf as owner-only; an existing directory is never
	# re-permissioned, so a non-private one is refused by the recovery CLI.
	if [[ ! -d "$recovery" ]]; then
		mkdir -p "${recovery%/*}" && mkdir -m 700 "$recovery" || return 1
	fi
	while IFS= read -r name; do
		[[ -n "$name" ]] || continue
		# A refusal exits 3 but still prints its JSON receipt; keep it.
		rc=0
		output=$(python3 -E -s -B "$reaper" --base-dir "$base" --recover-nested "${path}/.reclaim-trash/${name}" \
			--recovery-dir "$recovery" 2>/dev/null) || rc=$?
		if [[ "$rc" != 0 ]] || ! jq -e '.recovered == true' <<<"$output" >/dev/null 2>&1; then
			# Only fixed refusal codes are logged; free text may carry paths.
			reason=$(jq -r '.reason // empty' <<<"$output" 2>/dev/null) || reason=""
			[[ "$reason" =~ ^[a-z0-9-]{1,64}$ ]] || reason="unclassified"
			echo "[dispatch_worker_launch] worktree_reuse_sealed_generation path_class=sealed_issue_generation reason=nested_trash_unverified refusal=${reason} relocated=${moved} action=hold" >>"${LOGFILE:-/dev/null}"
			return 1
		fi
		moved=$((moved + 1))
	done <<<"$names"
	echo "[dispatch_worker_launch] worktree_reuse_sealed_generation path_class=sealed_issue_generation reason=nested_trash_relocated relocated=${moved} action=retry_retirement" >>"${LOGFILE:-/dev/null}"
	return 0
}

# Only empty generations qualify: even pushed task commits ahead of the default
# are preserved. Unknown Git/GitHub evidence is never evidence of emptiness.
# GH#43111: residual pre-GH#43004 nested `.reclaim-trash/` entries are not
# blanket-ignored. Once every other check would retire the tree, each entry is
# verified and relocated (`_dlw_relocate_nested_trash`); an unverified entry
# keeps the generation held as dirty.
_dlw_retire_empty_sealed() {
	local path="$1" branch="$2" repo="$3"
	local base="" ahead="" prs="" output="" head="" merged_head=0 scan=0 nested=""
	_DLW_SEALED_REASON="evidence_unavailable"
	_dlw_sealed_dirt_scan "$path" || scan=$?
	[[ "$scan" != 2 ]] || return 1
	[[ "$scan" == 0 ]] || { _DLW_SEALED_REASON="dirty"; return 1; }
	nested="$_DLW_NESTED_TRASH"
	base=$(git -C "$path" symbolic-ref refs/remotes/origin/HEAD) || return 1
	[[ "$base" == refs/remotes/origin/* ]] || return 1
	ahead=$(git -C "$path" rev-list --count "${base}..HEAD") || return 1
	head=$(git -C "$path" rev-parse HEAD) || return 1
	if [[ "$ahead" != 0 ]]; then
		# GH#41350: a squash merge leaves the branch ahead of the default, so
		# only an exact match with a merged PR's head proves it was delivered.
		_DLW_SEALED_REASON="unpublished_commits"
		_dlw_head_is_merged_pr "$repo" "$head" "$branch" || return 1
		merged_head=1
	fi
	[[ -n "$repo" ]] || return 1
	# Share the lifecycle's complete fork/parent/source lookup and exact HEAD
	# matching. A failed lookup must hold, never authorize retirement.
	prs=$(python3 -E -s -B -c '
import sys
sys.path.insert(0, sys.argv[1])
from worker_lifecycle.pull_requests import open_pull_requests, matches_open_pull_request
repo, head, branch = sys.argv[2:]
print("open_pr" if matches_open_pull_request(open_pull_requests(repo), head, branch, repo) else "")
' "${_DLW_SYSTEMD_MODULE_DIR}/../worker-lifecycle" "$repo" "$head" "refs/heads/$branch" 2>/dev/null) || return 1
	[[ -z "$prs" ]] || { _DLW_SEALED_REASON="open_pr"; return 1; }
	if [[ -n "$nested" ]]; then
		# Relocate only now, when the tree is otherwise retirable, then require
		# a rescan to prove that nothing but runtime noise remains.
		_DLW_SEALED_REASON="dirty"
		_dlw_relocate_nested_trash "$path" "$nested" || return 1
		_dlw_sealed_dirt_scan "$path" || return 1
		[[ -z "$_DLW_NESTED_TRASH" ]] || return 1
	fi
	_DLW_SEALED_REASON="guarded_retirement_refused"
	_DLW_SEALED_HELPER_DETAIL=""
	local err_file="" remove_rc=0
	err_file=$(mktemp "${TMPDIR:-/tmp}/dlw-retire-err.XXXXXX") || return 1
	output=$("${SCRIPT_DIR}/worktree-helper.sh" remove "$path" 2>"$err_file") || remove_rc=$?
	if [[ "$remove_rc" -ne 0 ]]; then
		_dlw_classify_retirement_refusal "$err_file"
		rm -f "$err_file"
		return 1
	fi
	# Exit zero alone is not proof: require the guarded retirement receipt and
	# disappearance of the source before allowing a parallel fresh generation.
	if [[ -e "$path" ]] || ! jq -e '.status == "retired"' <<<"$output" >/dev/null 2>&1; then
		_dlw_classify_retirement_refusal "$err_file"
		rm -f "$err_file"
		return 1
	fi
	rm -f "$err_file"
	if [[ "$merged_head" == 1 ]]; then
		echo "[dispatch_worker_launch] worktree_reuse_sealed_generation path_class=sealed_issue_generation reason=retired_merged_head action=retired no_wave_slot_spent=true" >>"${LOGFILE:-/dev/null}"
	fi
	return 0
}
