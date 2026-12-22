#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2034,SC2155
# =============================================================================
# Worktree Helper -- Path Utilities + cmd_add Sub-Library
# =============================================================================
# Worktree path resolution, trash/cleanup utilities, branch existence checks,
# remove target resolution, interactive auto-claim, and all cmd_add helpers.
#
# Usage: source "${SCRIPT_DIR}/worktree-helper-add.sh"
#
# Dependencies:
#   - shared-constants.sh (colour vars, print_*, register_worktree,
#     unregister_worktree, check_worktree_owner, is_worktree_owned_by_others,
#     prune_worktree_registry)
#   - worktree-helper-git.sh (get_repo_root, get_repo_name, get_default_branch,
#     branch_exists already defined before this file is sourced)
#   - worktree-helper-integration.sh (localdev_auto_branch,
#     preview_proxy_auto_allocate already defined before this file is sourced)
#   - canonical-guard-helper.sh (is_registered_canonical, optional)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_WORKTREE_ADD_LIB_LOADED:-}" ]] && return 0
_WORKTREE_ADD_LIB_LOADED=1
_WORKTREE_ADD_CGROUP_MANAGER="pulse-cgroup-v1"

# GH#22238: node_modules restore is useful for interactive worktrees but can
# saturate CPU when many pulse precreations run concurrently. Serialize copies
# globally, but not independent macOS clonefile restores (GH#42681).
: "${WORKTREE_NODE_MODULES_RESTORE_ENABLED:=1}"
: "${WORKTREE_NODE_MODULES_RESTORE_LOCK_TIMEOUT_S:=2}"
: "${WORKTREE_NODE_MODULES_RESTORE_MAX_DIRS:=2}"
: "${AIDEVOPS_WORKTREE_JS_BOOTSTRAP_ENABLED:=1}"

# Match only complete validator tokens, including Python's symbolic errno codes.
_WORKTREE_REJECTION_RE='^dependency-provision-rejected reason=([a-z0-9-]{1,64}|os-error-E[A-Z0-9_]{1,54})$'

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi
# shellcheck source=./task-identity-lib.sh
source "${SCRIPT_DIR}/task-identity-lib.sh"
# shellcheck source=./scratch-worktree-helper.sh
source "${SCRIPT_DIR}/scratch-worktree-helper.sh"
if [[ -f "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh" ]]; then
	# shellcheck source=./full-loop-cleanup-receipt.sh
	source "${SCRIPT_DIR}/full-loop-cleanup-receipt.sh"
fi
# GH#35602: precreate.* sub-stage timing for dispatcher pre-creation. Records
# only under an exported dispatch context; otherwise the helpers run plainly.
# Never replace a recorder the sourcing process already defined.
if ! declare -F _ds_record >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/dispatch-stage-instrument.sh" ]]; then
	# shellcheck source=./dispatch-stage-instrument.sh
	source "${SCRIPT_DIR}/dispatch-stage-instrument.sh"
fi
if ! declare -F _ds_substage_run >/dev/null 2>&1; then
	_ds_substage_start() { printf '0'; return 0; }
	_ds_substage_record() { return 0; }
	_ds_substage_run() {
		shift
		"$@"
		return $?
	}
fi

# --- Worktree Path Utilities ---

# Check if worktree has uncommitted changes (GH#3797)
# Excludes aidevops runtime directories that are safe to discard.
# Returns 0 (true) if changes exist OR if git status fails (safety-first:
# treat unknown state as "has changes" to prevent data loss on cleanup).
worktree_has_changes() {
	local worktree_path="$1"
	if [[ -d "$worktree_path" ]]; then
		local status_output
		# Capture git status; if it fails, treat as "has changes" (safety-first)
		if ! status_output=$(git -C "$worktree_path" status --porcelain 2>&1); then
			return 0
		fi
		local changes
		# Exclude aidevops runtime files: .agents/loop-state/, .agents/tmp/, .DS_Store
		# Use literal '??' (not '\?\?') to match git status untracked prefix.
		# Append '|| true' so the pipeline doesn't fail under pipefail when all lines are filtered.
		changes=$(echo "$status_output" |
			grep -v '^?? \.agents/loop-state/' |
			grep -v '^?? \.agents/tmp/' |
			grep -v '^?? \.agents/$' |
			grep -v '^?? \.DS_Store' |
			head -1 || true)
		[[ -n "$changes" ]]
	else
		return 1
	fi
}

# Move a path to the system trash instead of permanently deleting it.
# Prefers: trash (CLI utility, e.g. installed via Homebrew), gio trash (Linux), rm -rf fallback.
# Args: $1=path to trash
# Returns 0 on success, 1 on failure.
#
# t2559 Layer 2: refuses to trash a path registered as a canonical
# repository in ~/.config/aidevops/repos.json. This is the last-line
# defence against the 2026-04-20 incident where an empty main_worktree_path
# derivation caused cmd_clean to sweep canonical alongside orphan worktrees.
trash_path() {
	local target="$1"
	[[ -z "$target" ]] && return 1
	[[ ! -e "$target" ]] && return 0 # Already gone — not an error

	# t2559: never trash a registered canonical repository, no matter how
	# we got here. Fail-safe: on ambiguity (unresolvable path, malformed
	# repos.json, jq missing) the helper returns 0 for empty candidates
	# and 1 for most other "cannot confirm" cases; only a positive match
	# blocks. See canonical-guard-helper.sh for the full semantics.
	if command -v is_registered_canonical >/dev/null 2>&1; then
		if is_registered_canonical "$target"; then
			echo -e "${RED}REFUSED: '$target' is a registered canonical repository — will not trash${NC}" >&2
			return 1
		fi
	fi

	if command -v trash >/dev/null 2>&1; then
		trash "$target" 2>/dev/null && return 0
	fi
	if command -v gio >/dev/null 2>&1; then
		gio trash "$target" 2>/dev/null && return 0
	fi
	# Fallback: permanent delete
	rm -rf "$target" 2>/dev/null && return 0
	return 1
}

# Generate worktree path from branch name.
# Default pattern: ~/Git/_worktrees/{repo}-{branch-slug}
generate_worktree_path() {
	local branch="$1"
	local repo_root
	repo_root=$(get_repo_root)
	if declare -F aidevops_generate_worktree_path >/dev/null 2>&1; then
		aidevops_generate_worktree_path "$repo_root" "$branch"
		return $?
	fi

	local repo_name slug parent_dir
	repo_name=$(get_repo_name)
	slug=$(echo "$branch" | tr '/' '-' | tr '[:upper:]' '[:lower:]')
	parent_dir=$(dirname "$repo_root")
	echo "${parent_dir}/${repo_name}-${slug}"
	return 0
}

# Check if branch exists
branch_exists() {
	local branch="$1"
	git show-ref --verify --quiet "refs/heads/$branch" 2>/dev/null
}

# Check if worktree exists for branch
worktree_exists_for_branch() {
	local branch="$1"
	get_worktree_path_for_branch "$branch" >/dev/null || return 1
	return 0
}

# Get worktree path for branch
get_worktree_path_for_branch() {
	local branch="$1"
	local porcelain line worktree_path=""
	porcelain=$(git worktree list --porcelain) || return 1

	while IFS= read -r line || [[ -n "$line" ]]; do
		case "$line" in
		"worktree "*) worktree_path="${line#worktree }" ;;
		"branch refs/heads/"*)
			if [[ "$line" == "branch refs/heads/$branch" && -n "$worktree_path" ]]; then
				printf '%s\n' "$worktree_path"
				return 0
			fi
			;;
		"") worktree_path="" ;;
		esac
	done <<<"$porcelain"

	return 1
}

# --- Remove Helpers ---

# Resolve a remove target (path or branch name) to an absolute worktree path.
# Prints the resolved path on success. Returns 1 with an error message on failure.
_remove_resolve_path() {
	local target="$1"
	local resolved_path

	if [[ -d "$target" ]]; then
		echo "$target"
		return 0
	fi

	if resolved_path=$(get_worktree_path_for_branch "$target"); then
		printf '%s\n' "$resolved_path"
		return 0
	fi

	echo -e "${RED}Error: No worktree found for '$target'${NC}" >&2
	return 1
}

# Print the ownership error block for cmd_remove when another session owns the worktree.
# Args: $1=path_to_remove
_remove_show_owner_error() {
	local path_to_remove="$1"
	local owner_info
	owner_info=$(check_worktree_owner "$path_to_remove")
	local owner_pid owner_session owner_batch owner_task _
	IFS='|' read -r owner_pid owner_session owner_batch owner_task _ <<<"$owner_info"
	echo -e "${RED}Error: Worktree is owned by another active session${NC}"
	echo -e "  Owner PID:     $owner_pid"
	[[ -n "$owner_session" ]] && echo -e "  Session:       $owner_session"
	[[ -n "$owner_batch" ]] && echo -e "  Batch:         $owner_batch"
	[[ -n "$owner_task" ]] && echo -e "  Task:          $owner_task"
	echo ""
	echo "Use --force to override, or wait for the owning session to finish."
	return 0
}

# --- Interactive Auto-Claim ---

# t2057 — interactive issue auto-claim from branch name.
# When cmd_add creates a worktree whose branch encodes an issue number AND
# the session is interactive, call interactive-session-helper.sh claim. The
# helper first verifies maintainer-equivalent repo access; only managed repos
# receive status:in-review + self-assign so the pulse's dispatch-dedup guard
# blocks parallel workers while the interactive session owns the issue.
#
# Branch name patterns accepted:
#   <prefix>/gh<NNN>-<rest>       e.g., bugfix/gh18700-foo
#   <prefix>/t<NNN>-<rest>        e.g., feature/t2057-phase2-wire
#   <prefix>/gh<NNN>_<rest>       (underscore separator)
#   <prefix>/t<NNN>_<rest>
#   <prefix>/auto-*-gh<NNN>       e.g., feature/auto-20260419-061301-gh19803
#
# Issue resolution priority (t2260):
#   1. Explicit --issue NNN arg (highest precedence, unambiguous)
#   2. gh<NNN> from branch name (unambiguous)
#   3. t<NNN> from branch name → ref:GH#NNN in TODO.md entry (structured field)
#
# t2260: brief-body scanning REMOVED — greedy #NNN regex on free-form text
# grabbed historical issue references (e.g. #15114 in a Context section)
# instead of the task's intended issue. Only structured sources are used now.
#
# All failure modes are non-blocking — worktree creation proceeds regardless.
_interactive_session_auto_claim() {
	local branch="$1"
	local worktree_path="$2"
	local explicit_issue="${3:-}" # t2260: --issue NNN takes highest precedence

	# Only engage for interactive sessions — workers handle their own
	# claim flow via dispatch-dedup-helper.sh at dispatch time.
	if [[ -n "${FULL_LOOP_HEADLESS:-}" ]] || [[ -n "${AIDEVOPS_HEADLESS:-}" ]] ||
		[[ -n "${Claude_HEADLESS:-}" ]] || [[ -n "${OPENCODE_HEADLESS:-}" ]] ||
		[[ -n "${GITHUB_ACTIONS:-}" ]]; then
		return 0
	fi
	if [[ "${AIDEVOPS_SESSION_ORIGIN:-}" == "worker" ]]; then
		return 0
	fi
	# Opt-out for scripted bulk worktree operations
	if [[ -n "${AIDEVOPS_SKIP_AUTO_CLAIM:-}" ]]; then
		print_info "AIDEVOPS_SKIP_AUTO_CLAIM set — skipping worktree auto-claim (GH#20146 audit)"
		return 0
	fi

	local issue_num=""

	# t2260: Priority 1 — explicit --issue arg (unambiguous, highest precedence)
	if [[ -n "$explicit_issue" ]]; then
		issue_num="$explicit_issue"
	fi

	# Priority 2 — gh<NNN> from branch name (unambiguous)
	if [[ -z "$issue_num" ]]; then
		if [[ "$branch" =~ /gh([0-9]+)[-_] ]]; then
			issue_num="${BASH_REMATCH[1]}"
		# t2260: also match auto-dispatch branch pattern: auto-*-gh<NNN>
		elif [[ "$branch" =~ -gh([0-9]+)$ ]]; then
			issue_num="${BASH_REMATCH[1]}"
		fi
	fi

	# Priority 3 — t<NNN> from branch → structured ref:GH#NNN in TODO.md
	# t2260: ONLY reads the structured ref:GH#NNN field from the task's own
	# TODO.md line. Does NOT scan brief bodies (too weak — free-form text
	# contains historical issue references that produce false matches).
	if [[ -z "$issue_num" ]]; then
		local task_id=""
		task_id=$(task_identity_extract_first "$branch" || true)
		if [[ -n "$task_id" ]]; then
			local repo_root=""
			repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || repo_root=""
			if [[ -n "$repo_root" && -f "$repo_root/TODO.md" ]]; then
				# Match ONLY the structured ref:GH#NNN field on the task's TODO line
				local task_id_ere=""
				task_id_ere=$(task_identity_escape_ere "$task_id") || return 0
				issue_num=$(grep -E "^- \[.\] ${task_id_ere}([[:space:]]|$)" "$repo_root/TODO.md" |
					grep -oE 'ref:GH#[0-9]+' |
					grep -oE '[0-9]+' |
					head -1 || true)
			fi
		fi
	fi

	if [[ -z "$issue_num" ]]; then
		return 0
	fi

	# Resolve the repo slug from the git remote
	local slug=""
	slug=$(git -C "$worktree_path" remote get-url origin 2>/dev/null |
		sed 's|.*github\.com[:/]||;s|\.git$||' || echo "")
	if [[ -z "$slug" ]]; then
		return 0
	fi

	# Locate the helper. Prefer the deployed copy (runtime source of truth);
	# fall back to the in-repo copy when running from the canonical repo
	# before deploy. Silent on missing helper — the Phase 1 AI rule handles
	# the agent-driven path.
	local helper=""
	if [[ -x "${HOME}/.aidevops/agents/scripts/interactive-session-helper.sh" ]]; then
		helper="${HOME}/.aidevops/agents/scripts/interactive-session-helper.sh"
	elif [[ -x "${SCRIPT_DIR}/interactive-session-helper.sh" ]]; then
		helper="${SCRIPT_DIR}/interactive-session-helper.sh"
	fi

	if [[ -z "$helper" ]]; then
		return 0
	fi

	echo -e "${BLUE}Checking issue #${issue_num} ownership for interactive session...${NC}"
	"$helper" claim "$issue_num" "$slug" --worktree "$worktree_path" >/dev/null 2>&1 || true
	return 0
}

# --- cmd_add Helpers ---

# Restore gitignored node_modules from the canonical repo into a new worktree.
# Git worktrees only contain tracked files — dirs in .gitignore are missing.
# If .opencode/tool/*.ts imports from node_modules the runtime crashes on
# startup. See pulse-dispatch-worker-launch.sh _dlw_restore_worktree_deps.
_restore_worktree_node_modules_lock_dir() {
	local wt_path="${1:-}"
	local workspace_dir="${AIDEVOPS_WORKSPACE_DIR:-${HOME}/.aidevops/.agent-workspace}"
	local key=""
	if [[ -n "$wt_path" ]]; then
		# Follow directory aliases (including case variants on APFS). Never
		# fall back to a different lock domain if we cannot identify the root.
		key=$(_stat_batch '%d-%i' "${wt_path}/.") || return 1
		[[ "$key" =~ ^[0-9]+-[0-9]+$ ]] || return 1
	fi
	printf '%s\n' "${workspace_dir}/tmp/worktree-node-modules-restore${key:+-$key}.lock.d"
	return 0
}

_restore_worktree_node_modules_acquire_lock() {
	local lock_dir="$1"
	local timeout_s="${WORKTREE_NODE_MODULES_RESTORE_LOCK_TIMEOUT_S:-2}"
	local elapsed=0 reaped=0 holder=""
	[[ "$timeout_s" =~ ^[0-9]+$ ]] || timeout_s=2
	mkdir -p "${lock_dir%/*}" 2>/dev/null || return 1
	while ! mkdir "$lock_dir" 2>/dev/null; do
		# Avoid spawning stat/date on each poll of a live install. Only one
		# successful reap earns an immediate retry (including timeout zero).
		if ((reaped == 0)) && _restore_worktree_reap_lock "$lock_dir"; then
			reaped=1
			continue
		fi
		if ((elapsed >= timeout_s * 10)); then
			return 1
		fi
		sleep 0.1
		elapsed=$((elapsed + 1))
	done
	# On Bash 3.2 $$ can identify a parent that outlives the executor.
	holder="${BASHPID:-}"
	[[ -n "$holder" ]] || holder="$(exec sh -c 'printf "%s" "$PPID"')" || holder="$$"
	if ! printf '%s\n' "$holder" >"${lock_dir}/pid" 2>/dev/null; then
		rm -f "${lock_dir}/pid" 2>/dev/null || true
		rmdir "$lock_dir" 2>/dev/null || true
		return 1
	fi
	return 0
}

# Only one stale observer may remove the marker. Check the owner first,
# then recheck it and the age under the guard before reclaiming.
_restore_worktree_reap_lock() {
	local lock_dir="$1"
	local holder="" current="" mtime="" removed=1
	[[ -d "$lock_dir" && ! -L "$lock_dir" ]] || return 1
	[[ ! -e "$lock_dir/pid" || (-f "$lock_dir/pid" && ! -L "$lock_dir/pid") ]] || return 1
	IFS= read -r holder 2>/dev/null <"${lock_dir}/pid" || true
	if [[ "$holder" =~ ^[1-9][0-9]*$ ]] && kill -0 "$holder" 2>/dev/null; then
		return 1
	fi
	mtime=$(_file_mtime_epoch "$lock_dir") || return 1
	((mtime > 0 && $(date +%s) - mtime > 60)) || return 1
	mkdir "${lock_dir}.reap" 2>/dev/null || return 1
	IFS= read -r current 2>/dev/null <"${lock_dir}/pid" || true
	if [[ ! -L "$lock_dir" && "$current" == "$holder" && "$(_file_mtime_epoch "$lock_dir")" == "$mtime" ]]; then
		rm -f "${lock_dir}/pid" 2>/dev/null || true
		rmdir "$lock_dir" 2>/dev/null && removed=0
	fi
	rmdir "${lock_dir}.reap" 2>/dev/null || true
	((removed == 0)) || return 1
	return 0
}

_restore_worktree_node_modules_release_lock() {
	local lock_dir="$1"
	rm -f "${lock_dir}/pid" 2>/dev/null || true
	rmdir "$lock_dir" 2>/dev/null || true
	return 0
}

# Re-prove the owner generation this provisioner is allowed to write for.
# Without an expected contract (pulse path) the owner must be this process and
# carry a complete session/task lease. With one (cmd_add path) the row must be
# exactly the generation that cmd_add just registered and verified.
# Args: $1=worktree path, $2=snapshot owner fields (pid|session|batch|task|created),
#       $3=expected contract from cmd_add or empty.
_provision_worktree_owner_still_exact() {
	local wt_path="$1"
	local snapshot="$2"
	local expected="$3"
	local -a fields=()
	IFS='|' read -r -a fields <<<"${snapshot}|"
	[[ "${#fields[@]}" -ge 5 ]] || return 1
	local owner_pid="${fields[0]}"
	local owner_session="${fields[1]}"
	local owner_batch="${fields[2]}"
	local owner_task="${fields[3]}"
	local owner_created="${fields[4]}"
	if [[ -z "$expected" ]]; then
		worktree_has_exact_owner_contract "$wt_path" "$$" "$owner_session" "$owner_task" || return 1
		return 0
	fi
	worktree_has_exact_owner_generation "$wt_path" "$owner_pid" "$owner_session" \
		"$owner_batch" "$owner_task" "$owner_created" || return 1
	return 0
}

# GH#38065: cheap bounded pre-check so a source that can never fit the byte
# budget is refused without the full validator walk. Returns 0 only when the
# apparent size clearly (>2x) exceeds the budget; any uncertainty (no timeout
# tool, no apparent-size du, timeout, error) returns 1 and the validator decides.
# GH#38525: BSD/macOS du rejects GNU --apparent-size; fall back to its -A flag.
# Args: $1=source node_modules path, $2=max bytes
_provision_source_clearly_over_budget() {
	local source_dir="$1"
	local max_bytes="$2"
	local timeout_cmd="" size_kb=""
	[[ -d "$source_dir" && "$max_bytes" =~ ^[0-9]+$ ]] || return 1
	if command -v timeout >/dev/null 2>&1; then
		timeout_cmd="timeout"
	elif command -v gtimeout >/dev/null 2>&1; then
		timeout_cmd="gtimeout"
	else
		return 1
	fi
	size_kb=$("$timeout_cmd" 5 du -sk --apparent-size -- "$source_dir" 2>/dev/null | cut -f1) || size_kb=""
	if [[ ! "$size_kb" =~ ^[0-9]+$ ]]; then
		size_kb=$("$timeout_cmd" 5 du -skA -- "$source_dir" 2>/dev/null | cut -f1) || return 1
	fi
	[[ "$size_kb" =~ ^[0-9]+$ ]] || return 1
	((size_kb > (max_bytes / 1024) * 2)) || return 1
	return 0
}

# Controller-only copy into a newly owned worktree. No resume or permission
# mutation: a continuation owned by another process (even dead) is left intact.
# Args: $1=worktree path, $2=canonical repo root, $3=relative package dir,
#       $4=optional exact registration contract (pid|session|batch|task|created)
#          that cmd_add created and verified for this new worktree (GH#34224).
_provision_worktree_node_modules() (
	local wt_path="$1"
	local repo_root="$2"
	local relative="${3:-.}"
	local expected_contract="${4:-}"
	local owner="" validator="" before="" after="" stage=""
	local owner_pid="" owner_session="" owner_batch="" owner_task="" owner_created="" owner_start=""
	local owner_fields=""
	local destination="${wt_path}/${relative}/node_modules"
	local max_bytes="${WORKTREE_NODE_MODULES_RESTORE_MAX_BYTES:-67108864}"
	# aidevops:trust-boundary -- only the registered current controller may write;
	# a live/foreign/continuation owner requires the existing ownership handoff.
	declare -F check_worktree_owner_snapshot >/dev/null 2>&1 || return 1
	declare -F worktree_has_exact_owner_contract >/dev/null 2>&1 || return 1
	owner=$(check_worktree_owner_snapshot "$wt_path") || return 1
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created owner_start <<<"$owner"
	owner_fields="${owner_pid}|${owner_session}|${owner_batch}|${owner_task}|${owner_created}"
	if [[ -n "$expected_contract" ]]; then
		# #aidevops:trust-boundary (GH#34224) -- cmd_add registers the runtime
		# PID, not $$, as owner. Accept only the exact generation it just
		# registered and verified (incl. created_at and live process start);
		# any foreign, replaced, recycled or continuation owner is refused.
		declare -F worktree_has_exact_owner_generation >/dev/null 2>&1 || return 1
		if [[ "$owner_fields" != "$expected_contract" || -z "$owner_start" || -z "$owner_created" ]] ||
			! _provision_worktree_owner_still_exact "$wt_path" "$owner_fields" "$expected_contract"; then
			printf 'dependency-provision-rejected reason=owner-contract-changed\n' >&2
			return 1
		fi
	else
		if [[ "$owner_pid" != "$$" || -z "$owner_start" || -z "$owner_created" ]]; then
			# GH#34199: name the refusal (fixed, path-free) so readiness reports it.
			printf 'dependency-provision-rejected reason=controller-not-owner\n' >&2
			return 1
		fi
		_provision_worktree_owner_still_exact "$wt_path" "$owner_fields" "" || return 1
	fi
	[[ ! -e "$destination" && ! -L "$destination" ]] || return 1
	validator="$(dirname "${BASH_SOURCE[0]}")/worktree-dependency-provision.py"
	if [[ ! -f "${repo_root}/pnpm-workspace.yaml" ]] &&
		_provision_source_clearly_over_budget "${repo_root}/${relative}/node_modules" "$max_bytes"; then
		printf 'dependency-provision-rejected reason=source-exceeds-budget\n' >&2
		return 1
	fi
	before=$(python3 "$validator" "$repo_root" "$wt_path" "$relative" --max-bytes "$max_bytes") || return 1
	stage=$(mktemp -d "${wt_path}/.aidevops-deps-XXXXXXXX") || return 1
	trap 'rm -rf -- "$stage"' EXIT
	mkdir -m 700 "${stage}/node_modules" || return 1
	# Keep the existing restore lifecycle/locks, but enforce limits during copying:
	# whole-directory fast_cp can exceed the budget if the source changes mid-copy.
	after=$(python3 "$validator" "$repo_root" "$wt_path" "$relative" --copy-to "${stage}/node_modules" --max-bytes "$max_bytes") || return 1
	[[ "$before" == "$after" ]] || return 1
	after=$(python3 "$validator" "$repo_root" "$wt_path" "$relative" --snapshot "${stage}/node_modules" --max-bytes "$max_bytes") || return 1
	[[ "$before" == "$after" ]] || return 1
	if [[ "$(check_worktree_owner_snapshot "$wt_path")" != "$owner" ]] ||
		! _provision_worktree_owner_still_exact "$wt_path" "$owner_fields" "$expected_contract"; then
		[[ -z "$expected_contract" ]] ||
			printf 'dependency-provision-rejected reason=owner-contract-changed\n' >&2
		return 1
	fi
	[[ ! -e "$destination" && ! -L "$destination" ]] || return 1
	python3 "$validator" "$repo_root" "$wt_path" "$relative" --publish "${stage}/node_modules" --max-bytes "$max_bytes" >/dev/null || return 1
	printf 'Dependency snapshot provisioned (sha256 bytes entries): %s\n' "$after"
	return 0
)

# GH#34199: persist the root restore outcome for the JavaScript readiness
# probe so a skipped or refused restore is reported, not silently successful.
_restore_worktree_node_modules_record() {
	local wt_path="$1"
	local outcome="$2"
	local reason="${3:-}"
	local helper="${SCRIPT_DIR}/worktree-js-readiness-helper.sh"
	[[ -x "$helper" ]] || return 0
	"$helper" record-restore "$wt_path" "$outcome" "$reason" >/dev/null 2>&1 || true
	return 0
}

# Provision one package directory. Validator stderr is still shown; only the
# fixed, path-free rejection code is retained for the root package record.
_restore_worktree_node_modules_one() {
	local wt_path="$1"
	local repo_root="$2"
	local rel="$3"
	local owner_contract="${4:-}"
	local err="" rc=0 reason="provision-refused"
	{ err=$(_provision_worktree_node_modules "$wt_path" "$repo_root" "${rel#/}" "$owner_contract" 2>&1 1>&3 3>&-) || rc=$?; } 3>&1
	if [[ "$rc" -eq 0 ]]; then
		[[ -n "$rel" ]] || _restore_worktree_node_modules_record "$wt_path" provisioned
		return 0
	fi
	[[ -z "$err" ]] || printf '%s\n' "$err" >&2
	if [[ "$err" =~ $_WORKTREE_REJECTION_RE ]]; then
		reason="${BASH_REMATCH[1]}"
	fi
	[[ -n "$rel" ]] || _restore_worktree_node_modules_record "$wt_path" rejected "$reason"
	return 1
}

# GH#41072: prove the registered owner may write to this worktree; prints the
# owner snapshot fields (pid|session|batch|task|created) on success.
# Args: $1=worktree path, $2=optional expected contract.
_hoisted_owner_prove() {
	local wt_path="$1"
	local expected_contract="${2:-}"
	local owner="" owner_pid="" owner_session="" owner_batch="" owner_task="" owner_created="" owner_start="" otuple=""
	declare -F check_worktree_owner_snapshot >/dev/null 2>&1 || return 1
	declare -F worktree_has_exact_owner_contract >/dev/null 2>&1 || return 1
	owner=$(check_worktree_owner_snapshot "$wt_path") || return 1
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created owner_start <<<"$owner"
	otuple="${owner_pid}|${owner_session}|${owner_batch}|${owner_task}|${owner_created}"
	if [[ -n "$expected_contract" ]]; then
		declare -F worktree_has_exact_owner_generation >/dev/null 2>&1 || return 1
		[[ "$otuple" == "$expected_contract" && -n "$owner_start" && -n "$owner_created" ]] || return 1
	else
		[[ "$owner_pid" == "$$" && -n "$owner_start" && -n "$owner_created" ]] || return 1
	fi
	_provision_worktree_owner_still_exact "$wt_path" "$otuple" "$expected_contract" || return 1
	printf '%s\n' "$otuple"
	return 0
}

# GH#41072: remove hoisted trees this restore published or staged.
# Args: $1=worktree path, remaining args = published node_modules dirs.
_hoisted_discard() {
	local wt_path="$1"
	shift
	local dir="" stage=""
	for dir in "$@"; do
		[[ -d "$dir" && ! -L "$dir" ]] || continue
		if declare -F trash_path >/dev/null 2>&1; then
			trash_path "$dir" >/dev/null 2>&1 || rm -rf -- "$dir"
		else
			rm -rf -- "$dir"
		fi
	done
	for stage in "$wt_path"/.aidevops-deps-*; do
		[[ -d "$stage" && ! -L "$stage" ]] && rm -rf -- "$stage"
	done
	return 0
}

# GH#41072: bounded frozen pnpm reconciliation of a cloned hoisted tree.
_hoisted_reconcile() {
	local wt_path="$1"
	local timeout_s="${WORKTREE_NODE_MODULES_RESTORE_HOISTED_TIMEOUT_S:-180}"
	local repo_root="$2"
	local validator="${BASH_SOURCE[0]%/*}/worktree-dependency-provision.py"
	[[ "$timeout_s" =~ ^[0-9]+$ ]] || timeout_s=180
	# The validator bounds pnpm portably (macOS has no timeout(1) by default).
	python3 "$validator" "$repo_root" "$wt_path" . --hoisted-reconcile "$timeout_s" || return 1
	return 0
}

# GH#41072: list node_modules directories already present in the worktree.
_hoisted_modules_snapshot() {
	local wt_path="$1"
	find "$wt_path" -maxdepth 4 -name node_modules -type d -prune 2>/dev/null | sort
	return 0
}

# GH#41072: provision a pnpm hoisted workspace by APFS directory clone, then
# reconcile with pnpm. Always returns 0 once the layout was recognised as
# hoisted, so the isolated-layout fallback cannot overwrite the recorded reason.
# Args: $1=worktree path, $2=canonical repo root, $3=optional owner contract.
_restore_worktree_hoisted_workspace() {
	local wt_path="$1"
	local repo_root="$2"
	local owner_contract="${3:-}"
	local validator="${BASH_SOURCE[0]%/*}/worktree-dependency-provision.py"
	local started=$SECONDS out="" line="" reason="" clone="" relative="" owner_fields="" owner_changed="owner-contract-changed"
	local -a published=() clones=() relatives=()
	if ! owner_fields=$(_hoisted_owner_prove "$wt_path" "$owner_contract"); then
		reason="$owner_changed"
		printf 'dependency-provision-rejected reason=%s\n' "$reason" >&2
		_restore_worktree_node_modules_record "$wt_path" rejected "$reason"
		printf 'Dependency workspace restore package=. outcome=rejected elapsed_seconds=%s\n' "$((SECONDS - started))"
		return 0
	fi
	out=$(python3 "$validator" "$repo_root" "$wt_path" . --hoisted-stage 2>&1) || reason="stage-failed"
	while IFS= read -r line; do
		if [[ "$line" =~ $_WORKTREE_REJECTION_RE ]]; then
			reason="${BASH_REMATCH[1]}"
			printf '%s\n' "$line" >&2
		elif [[ "$line" == *$'\t'* ]]; then
			clones+=("${line%%$'\t'*}")
			relatives+=("${line#*$'\t'}")
		fi
	done <<<"$out"
	if [[ -n "$reason" || "${#clones[@]}" -eq 0 ]]; then
		[[ -n "$reason" ]] || reason="stage-failed"
		_hoisted_discard "$wt_path"
		_restore_worktree_node_modules_record "$wt_path" rejected "$reason"
		printf 'Dependency workspace restore package=. outcome=rejected elapsed_seconds=%s\n' "$((SECONDS - started))"
		return 0
	fi
	local i=0 before_modules="" dir=""
	before_modules=$(_hoisted_modules_snapshot "$wt_path")
	if [[ "$(_hoisted_owner_prove "$wt_path" "$owner_contract" 2>/dev/null)" != "$owner_fields" ]]; then
		reason="$owner_changed"
	else
		for ((i = 0; i < ${#clones[@]}; i++)); do
			clone="${clones[$i]}"
			relative="${relatives[$i]}"
			if python3 "$validator" "$repo_root" "$wt_path" "$relative" --hoisted-publish "$clone" >/dev/null 2>&1; then
				published+=("${wt_path}/${relative}/node_modules")
			else
				reason="atomic-promotion-refused"
				break
			fi
		done
	fi
	if [[ -z "$reason" ]]; then
		out=$(_hoisted_reconcile "$wt_path" "$repo_root" 2>&1) || reason="hoisted-reconcile-failed"
		if [[ "$out" =~ $_WORKTREE_REJECTION_RE ]]; then
			reason="${BASH_REMATCH[1]}"
		fi
	fi
	if [[ -z "$reason" && "$(_hoisted_owner_prove "$wt_path" "$owner_contract" 2>/dev/null)" != "$owner_fields" ]]; then
		reason="$owner_changed"
	fi
	if [[ -n "$reason" ]]; then
		printf 'dependency-provision-rejected reason=%s\n' "$reason" >&2
		# A failed install may have created partial trees that were never published.
		while IFS= read -r dir; do
			[[ -n "$dir" ]] && ! grep -Fxq -- "$dir" <<<"$before_modules" && published+=("$dir")
		done < <(_hoisted_modules_snapshot "$wt_path")
		_hoisted_discard "$wt_path" ${published[@]+"${published[@]}"}
		_restore_worktree_node_modules_record "$wt_path" rejected "$reason"
		printf 'Dependency workspace restore package=. outcome=rejected elapsed_seconds=%s\n' "$((SECONDS - started))"
		return 0
	fi
	_hoisted_discard "$wt_path"
	_restore_worktree_node_modules_record "$wt_path" provisioned
	printf 'Dependency workspace restore package=. outcome=provisioned elapsed_seconds=%s\n' "$((SECONDS - started))"
	printf 'Dependency snapshot reconciled with lifecycle scripts disabled; project lifecycle hooks are not complete.\n'
	return 0
}

# Decide once, under the destination lock. Only the clone-only path may
# bypass the global copy guard; refusal must never fall through to copying.
_restore_worktree_is_hoisted() {
	local wt_path="$1"
	local repo_root="$2"
	local validator="${BASH_SOURCE[0]%/*}/worktree-dependency-provision.py"
	[[ -f "${repo_root}/pnpm-workspace.yaml" && -f "${repo_root}/pnpm-lock.yaml" ]] || return 1
	[[ "${WORKTREE_NODE_MODULES_RESTORE_ROOT_ENABLED:-auto}" != "0" ]] || return 1
	[[ "${WORKTREE_NODE_MODULES_RESTORE_HOISTED:-1}" != "0" ]] || return 1
	[[ "$(python3 "$validator" "$repo_root" "$wt_path" . --hoisted-check 2>/dev/null)" == "hoisted" ]] || return 1
	return 0
}

# Workspace members share one root lock rather than package-local lockfiles.
# Return 1 on identity rejection so callers retain their existing fallback path.
_restore_worktree_pnpm_workspace() {
	local wt_path="$1"
	local repo_root="$2"
	local owner_contract="${3:-}"
	local validator="${BASH_SOURCE[0]%/*}/worktree-dependency-provision.py"
	local members="" relative="" provision_relative="" started=0 elapsed=0 outcome=""
	[[ -f "${repo_root}/pnpm-workspace.yaml" && -f "${repo_root}/pnpm-lock.yaml" ]] || return 1
	[[ "${WORKTREE_NODE_MODULES_RESTORE_ROOT_ENABLED:-auto}" != "0" ]] || return 1
	started=$SECONDS
	if ! members=$(python3 "$validator" "$repo_root" "$wt_path" . --workspace-list); then
		elapsed=$((SECONDS - started))
		printf 'Dependency workspace restore package=. outcome=rejected elapsed_seconds=%s\n' "$elapsed"
		return 1
	fi
	while IFS= read -r relative; do
		[[ -n "$relative" && -d "${repo_root}/${relative}/node_modules" ]] || continue
		[[ ! -e "${wt_path}/${relative}/node_modules" && ! -L "${wt_path}/${relative}/node_modules" ]] || continue
		started=$SECONDS
		outcome=rejected
		provision_relative="$relative"
		[[ "$relative" != "." ]] || provision_relative=""
		if _restore_worktree_node_modules_one "$wt_path" "$repo_root" "$provision_relative" "$owner_contract"; then
			outcome=provisioned
		fi
		elapsed=$((SECONDS - started))
		printf 'Dependency workspace restore package=%s outcome=%s elapsed_seconds=%s\n' "$relative" "$outcome" "$elapsed"
	done <<<"$members"
	return 0
}

_restore_worktree_take_lock() {
	local lock_dir="$1"
	local mode="$2"
	_restore_worktree_node_modules_acquire_lock "$lock_dir" && return 0
	# Preserve the interactive retry without extending the dispatch lease.
	[[ "$mode" == interactive ]] || return 1
	_restore_worktree_node_modules_acquire_lock "$lock_dir" || return 1
	return 0
}

# GH#42681: all three entry points take the destination first, even when
# their restore settings differ. Only a destination owner may write a receipt.
_with_worktree_dependency_locks() {
	local wt_path="$1"
	local repo_root="$2"
	local mode="$3"
	local fallback="$4"
	local owner_contract="${5:-}"
	local destination="" global="" hoisted=0
	if ! declare -F _stat_batch >/dev/null 2>&1; then
		# shellcheck source=./portable-stat.sh
		source "${BASH_SOURCE[0]%/*}/portable-stat.sh" || return 0
	fi
	destination=$(_restore_worktree_node_modules_lock_dir "$wt_path") || {
		printf 'Skipping dependency preparation: cannot identify worktree directory\n' >&2
		return 0
	}
	if ! _restore_worktree_take_lock "$destination" "$mode"; then
		printf 'Skipping dependency preparation for %s: another restore is active (same worktree)\n' "$wt_path" >&2
		return 0
	fi

	if [[ "$mode" != prepare ]] && _restore_worktree_is_hoisted "$wt_path" "$repo_root"; then
		hoisted=1
	fi
	if [[ "$hoisted" != 1 || "$OSTYPE" != darwin* ]]; then
		global=$(_restore_worktree_node_modules_lock_dir)
		if ! _restore_worktree_take_lock "$global" "$mode"; then
			printf 'Skipping node_modules restore for %s: another restore is active (global copy)\n' "$wt_path" >&2
			[[ -d "$wt_path/node_modules" ]] || _restore_worktree_node_modules_record "$wt_path" contention
			_restore_worktree_node_modules_release_lock "$destination"
			return 0
		fi
	fi

	if ((hoisted)); then
		# A previous holder may have finished while we waited. Preserve its
		# receipt; existence alone does not certify the tree as ready.
		if [[ -d "$wt_path/node_modules" && ! -L "$wt_path/node_modules" ]]; then
			printf 'Skipping hoisted restore: destination already present\n'
		else
			_restore_worktree_hoisted_workspace "$wt_path" "$repo_root" "$owner_contract"
		fi
	elif [[ "$mode" == prepare ]] || ! _restore_worktree_pnpm_workspace "$wt_path" "$repo_root" "$owner_contract"; then
		"$fallback" "$wt_path" "$repo_root" "$owner_contract"
	fi
	[[ -z "$global" ]] || _restore_worktree_node_modules_release_lock "$global"
	_restore_worktree_node_modules_release_lock "$destination"
	return 0
}

# Args: $1=worktree path, $2=canonical repo root, $3=optional exact owner
#       registration contract created by cmd_add (see _provision_*).
_restore_worktree_node_modules() {
	local wt_path="$1"
	local repo_root="$2"
	local owner_contract="${3:-}"
	[[ -n "$repo_root" && -d "$wt_path" ]] || return 0
	[[ "$WORKTREE_NODE_MODULES_RESTORE_ENABLED" == "1" ]] || return 0
	_with_worktree_dependency_locks "$wt_path" "$repo_root" interactive _restore_worktree_packages "$owner_contract"
	return 0
}

_restore_worktree_packages() {
	local wt_path="$1"
	local repo_root="$2"
	local owner_contract="$3"
	local _pkg_file=""
	local _restored=0
	local _max_dirs="$WORKTREE_NODE_MODULES_RESTORE_MAX_DIRS"
	[[ "$_max_dirs" =~ ^[0-9]+$ ]] || _max_dirs=2
	while IFS= read -r _pkg_file; do
		if ((_restored >= _max_dirs)); then
			break
		fi
		local _pdir="" _rel=""
		_pdir=$(dirname "$_pkg_file") || continue
		_rel="${_pdir#"$wt_path"}"
		local _src="${repo_root}${_rel}/node_modules"
		local _dst="${wt_path}${_rel}/node_modules"
		[[ -d "$_src" && ! -d "$_dst" ]] || continue
		# Only a package-local package-lock.json or pnpm-lock.yaml can pass the
		# validator; skip guaranteed rejections instead of holding the lock.
		if [[ -f "${_pdir}/package-lock.json" || -f "${_pdir}/pnpm-lock.yaml" ]]; then
			if _restore_worktree_node_modules_one "$wt_path" "$repo_root" "$_rel" "$owner_contract"; then
				_restored=$((_restored + 1))
			fi
		elif [[ -z "$_rel" ]]; then
			_restore_worktree_node_modules_record "$wt_path" rejected unsupported-lockfile
		fi
	done < <(find "$wt_path" -maxdepth 3 -name "package.json" -not -path "*/node_modules/*" 2>/dev/null)
	return 0
}

# GH#34199: report whether the declared JavaScript verification tools can
# start in the new worktree. Read-only and bounded; never changes the exit
# status of worktree creation.
_print_worktree_js_readiness() {
	local wt_path="$1"
	local helper="${SCRIPT_DIR}/worktree-js-readiness-helper.sh"
	local report="" line=""
	[[ -x "$helper" && -d "$wt_path" ]] || return 0
	report=$("$helper" report "$wt_path" 2>/dev/null) || return 0
	while IFS= read -r line; do
		[[ -n "$line" ]] || continue
		if [[ "$line" == "JS_TOOL_READINESS=ready"* ]]; then
			print_info "$line"
		else
			print_warning "$line"
		fi
	done <<<"$report"
	return 0
}

_worktree_is_aidevops_js_repo() {
	local wt_path="$1"
	[[ -f "${wt_path}/package.json" && -f "${wt_path}/bun.lock" ]] || return 1
	[[ -f "${wt_path}/aidevops.sh" && -d "${wt_path}/.agents/scripts" ]] || return 1
	grep -Eq '"name"[[:space:]]*:[[:space:]]*"aidevops"' "${wt_path}/package.json" 2>/dev/null || return 1
	return 0
}

# GH#34200: aidevops keeps its built-in policy below. Every other project
# installs only under an owner-recorded, lockfile/runtime-bound
# js_dependency_policy (worktree-js-readiness-helper.sh prepare), serialized
# under the restore lock. Never changes the exit status of worktree creation.
_bootstrap_worktree_js_deps() {
	local wt_path="$1"
	local helper="${SCRIPT_DIR}/worktree-js-readiness-helper.sh"
	local rc=0

	# Defer installs/lifecycle scripts until the worker has entered its cgroup.
	[[ "${AIDEVOPS_WORKTREE_MANAGER:-}" != "$_WORKTREE_ADD_CGROUP_MANAGER" ]] || return 0
	[[ "$AIDEVOPS_WORKTREE_JS_BOOTSTRAP_ENABLED" == "1" ]] || return 0
	if _worktree_is_aidevops_js_repo "$wt_path"; then
		_bootstrap_aidevops_worktree_js_deps "$wt_path"
		return 0
	fi
	[[ -x "$helper" && -f "${wt_path}/package.json" ]] || return 0
	"$helper" prepare "$wt_path" >/dev/null 2>&1 || rc=$?
	[[ "$rc" -eq 3 ]] || return 0
	_with_worktree_dependency_locks "$wt_path" "" prepare _prepare_worktree_js_deps_locked
	return 0
}

_prepare_worktree_js_deps_locked() {
	local wt_path="$1"
	local helper="${SCRIPT_DIR}/worktree-js-readiness-helper.sh"
	local output="" line=""
	output=$("$helper" prepare "$wt_path" --lock-held) || true
	while IFS= read -r line; do
		[[ -z "$line" ]] || print_info "$line"
	done <<<"$output"
	return 0
}

# Install the aidevops repository's locked JavaScript dependencies when the
# canonical checkout could not provide node_modules (built-in policy).
_bootstrap_aidevops_worktree_js_deps() {
	local wt_path="$1"
	local bun_bin=""

	[[ "$AIDEVOPS_WORKTREE_JS_BOOTSTRAP_ENABLED" == "1" ]] || return 0
	_worktree_is_aidevops_js_repo "$wt_path" || return 0
	[[ ! -x "${wt_path}/node_modules/.bin/tsc" ]] || return 0

	bun_bin=$(command -v bun 2>/dev/null || true)
	if [[ -z "$bun_bin" && -n "${HOME:-}" && -x "${HOME}/.bun/bin/bun" ]]; then
		bun_bin="${HOME}/.bun/bin/bun"
	fi
	if [[ -z "$bun_bin" ]]; then
		print_warning "aidevops JavaScript dev dependencies are missing in ${wt_path}"
		print_warning "Run: (cd \"${wt_path}\" && bun install --frozen-lockfile --ignore-scripts)"
		return 0
	fi

	print_info "Installing aidevops JavaScript dev dependencies in ${wt_path}..."
	if (cd "$wt_path" && "$bun_bin" install --frozen-lockfile --ignore-scripts); then
		if [[ -x "${wt_path}/node_modules/.bin/tsc" ]]; then
			print_success "Bootstrapped aidevops JavaScript dev dependencies"
			return 0
		fi
		print_warning "bun install completed but node_modules/.bin/tsc is still missing"
	else
		print_warning "Automatic aidevops JavaScript dependency bootstrap failed"
	fi
	print_warning "Run: (cd \"${wt_path}\" && bun install --frozen-lockfile --ignore-scripts)"
	return 0
}

# t2885: exclude a fresh worktree from macOS Spotlight + Time Machine.
# Backed by .agents/scripts/worktree-exclusions-helper.sh. Best-effort —
# never blocks worktree creation. Silent on missing helper or non-macOS.
_apply_worktree_exclusions() {
	local wt_path="$1"
	[[ -n "$wt_path" && -d "$wt_path" ]] || return 0

	# Prefer the sibling copy. In an installed framework it is the deployed
	# helper; in a source checkout it preserves the source contract instead of
	# calling a stale helper from a previous deployment.
	local helper=""
	if [[ -x "${SCRIPT_DIR}/worktree-exclusions-helper.sh" ]]; then
		helper="${SCRIPT_DIR}/worktree-exclusions-helper.sh"
	elif [[ -x "${HOME}/.aidevops/agents/scripts/worktree-exclusions-helper.sh" ]]; then
		helper="${HOME}/.aidevops/agents/scripts/worktree-exclusions-helper.sh"
	fi
	[[ -n "$helper" ]] || return 0

	_ds_substage_run precreate.exclusions "$helper" apply "$wt_path" >/dev/null 2>&1 || true
	return 0
}

# GH#39739: warn when sessions in other repositories will be unable to write
# the new worktree, so the cause is named before the first denied edit.
# Best-effort and silent when the policy helper is unavailable.
_cmd_add_warn_untrusted_workspace_path() {
	local wt_path="$1"
	local policy_helper="${SCRIPT_DIR}/canonical-write-policy-helper.py"
	[[ -n "$wt_path" && -f "$policy_helper" ]] || return 0
	command -v python3 >/dev/null 2>&1 || return 0
	command -v jq >/dev/null 2>&1 || return 0
	local payload="" verdict=""
	payload=$(python3 "$policy_helper" check-worktree --path "$wt_path" 2>/dev/null) || return 0
	verdict=$(printf '%s' "$payload" | jq -r '[.decision, .target.classification, (.git_workspace_root // "")] | join("|")' 2>/dev/null) || return 0
	local decision="" classification="" workspace_root=""
	IFS='|' read -r decision classification workspace_root <<<"$verdict"
	[[ "$decision" == "untrusted" && "$classification" == "linked" ]] || return 0
	print_warning "Worktree is outside the trusted Git workspace (${workspace_root:-unavailable}): sessions started in other repositories cannot edit it."
	print_warning "Set AIDEVOPS_GIT_WORKSPACE_ROOT to a directory containing the worktree and its repository, or keep both under the workspace root and the worktree under the configured worktree base."
	return 0
}

# Print the success banner and editor hints after a worktree is created.
_print_worktree_add_success() {
	local wt_path="$1"
	local branch="$2"

	echo ""
	echo -e "${GREEN}Worktree created successfully!${NC}"
	echo ""
	echo -e "Path: ${BOLD}$wt_path${NC}"
	echo -e "Branch: ${BOLD}$branch${NC}"
	echo ""
	echo "To start working:"
	echo "  cd $wt_path" || exit
	echo ""
	echo "Or open in a new terminal/editor:"
	echo "  code $wt_path        # VS Code"
	echo "  cursor $wt_path      # Cursor"
	echo "  opencode $wt_path    # OpenCode"
	return 0
}

# t2701: Resolve a path to absolute canonical form (resolves symlinks in parent
# via `pwd -P`, handles relative and missing leaf components).
# Prints absolute path on stdout. Always returns 0 — best-effort.
_worktree_resolve_abs_path() {
	local input="$1"
	local parent base abs_parent
	parent="$(dirname -- "$input")"
	base="$(basename -- "$input")"
	if abs_parent="$(cd "$parent" 2>/dev/null && pwd -P)"; then
		if [[ "$base" = "." ]]; then
			printf '%s\n' "$abs_parent"
		else
			printf '%s/%s\n' "${abs_parent%/}" "$base"
		fi
	else
		# Parent does not exist — naive join (best-effort absolute form)
		case "$input" in
		/*) printf '%s\n' "$input" ;;
		*) printf '%s/%s\n' "$(pwd -P)" "$input" ;;
		esac
	fi
	return 0
}

# t2701/t3601: Assert that the requested worktree path follows aidevops
# worktree placement policy: never inside the canonical repo and, by default,
# under the configured central worktree base (`~/Git/_worktrees`). Aborts with a
# mentoring error on containment or sibling/custom path litter.
#
# The helper's `add <branch> [path]` signature does not mirror git's own
# `git worktree add -b <branch> <path> [<base>]` — our second positional is a
# filesystem PATH, not a base branch. Users passing `main` thinking it's a
# base branch silently create a worktree at $CWD/main, nested inside the
# canonical repo (state confusion, cleanup-script blast radius, pull/merge
# inconsistency). This guard rejects that input with a mentoring error.
#
# Env override: AIDEVOPS_WORKTREE_ALLOW_NESTED=1 bypasses all path checks for
# rare legitimate nested fixtures. AIDEVOPS_WORKTREE_ALLOW_CUSTOM_PATH=1 allows
# explicit non-central paths while still rejecting paths inside the repo.
_cmd_add_suggested_central_path() {
	local branch="$1"
	local abs_repo="$2"
	local abs_base="${3:-}"
	local suggested_path=""
	suggested_path=$(generate_worktree_path "$branch" 2>/dev/null || true)
	if [[ -n "$suggested_path" ]]; then
		printf '%s\n' "$suggested_path"
		return 0
	fi

	local repo_name slug parent_dir
	repo_name="$(basename -- "$abs_repo")"
	slug="$(echo "$branch" | tr '/' '-' | tr '[:upper:]' '[:lower:]')"
	if [[ -n "$abs_base" ]]; then
		printf '%s/%s-%s\n' "$abs_base" "$repo_name" "$slug"
		return 0
	fi
	parent_dir="$(dirname -- "$abs_repo")"
	printf '%s/_worktrees/%s-%s\n' "$parent_dir" "$repo_name" "$slug"
	return 0
}

_cmd_add_configured_worktree_base_abs() {
	local configured_base=""
	if declare -F aidevops_worktree_base_dir_configured >/dev/null 2>&1; then
		configured_base=$(aidevops_worktree_base_dir_configured)
	fi
	if [[ -z "$configured_base" ]]; then
		configured_base="${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME:-}/Git/_worktrees}"
	fi
	_worktree_resolve_abs_path "$configured_base"
	return 0
}

_cmd_add_emit_nested_path_error() {
	local path="$1"
	local abs_path="$2"
	local abs_repo="$3"
	local branch="$4"
	local suggested_path=""
	suggested_path=$(_cmd_add_suggested_central_path "$branch" "$abs_repo")
	{
		echo -e "${RED}Error: Worktree path '$path' resolves to '$abs_path',${NC}"
		echo -e "${RED}which is inside the canonical repo working tree ('$abs_repo').${NC}"
		echo ""
		echo "Worktrees must live outside the canonical repo to prevent git state"
		echo "confusion (cleanup scripts, git status ambiguity, pull/merge blast radius)."
		echo ""
		echo "If you meant to branch off 'main' (or another base branch), note that"
		echo "the 'path' argument is a FILESYSTEM PATH, not a base branch. Options:"
		echo ""
		echo "  - Omit [path] for auto-generated central path:"
		echo "      worktree-helper.sh add $branch"
		echo ""
		echo "  - Use the configured central worktree base explicitly:"
		echo "      worktree-helper.sh add $branch $suggested_path"
		echo ""
		echo "The created worktree branches from origin/<default-branch> automatically;"
		echo "use --base <ref> only when a different base is required."
		echo ""
		echo "(Override: AIDEVOPS_WORKTREE_ALLOW_NESTED=1 — use only with a documented"
		echo "reason for a nested worktree.)"
	} >&2
	return 0
}

_cmd_add_emit_noncentral_path_error() {
	local path="$1"
	local abs_path="$2"
	local abs_repo="$3"
	local abs_base="$4"
	local branch="$5"
	local suggested_path=""
	suggested_path=$(_cmd_add_suggested_central_path "$branch" "$abs_repo" "$abs_base")
	{
		echo -e "${RED}Error: Worktree path '$path' resolves to '$abs_path',${NC}"
		echo -e "${RED}which is outside the configured worktree base ('$abs_base').${NC}"
		echo ""
		echo "Durable aidevops worktrees must use one central, backup-excludable"
		echo "directory so cleanup can find them and ~/Git does not accumulate sibling"
		echo "repo/worktree litter. Options:"
		echo ""
		echo "  - Omit [path] for auto-generated central path:"
		echo "      worktree-helper.sh add $branch"
		echo ""
		echo "  - Pass an explicit path under the configured worktree base:"
		echo "      worktree-helper.sh add $branch $suggested_path"
		echo ""
		echo "Configure the base with AIDEVOPS_WORKTREE_BASE_DIR or repos.json"
		echo "worktree_base_dir when you need a different durable location."
		echo ""
		echo "(Override: AIDEVOPS_WORKTREE_ALLOW_CUSTOM_PATH=1 — use only with a"
		echo "documented cleanup owner and retention plan.)"
	} >&2
	return 0
}

_cmd_add_assert_path_outside_repo() {
	local path="$1"
	local branch="$2"

	[[ "${AIDEVOPS_WORKTREE_ALLOW_NESTED:-0}" = "1" ]] && return 0

	local abs_path abs_repo repo_root
	abs_path="$(_worktree_resolve_abs_path "$path")"
	repo_root="$(get_repo_root)"
	[[ -z "$repo_root" ]] && return 0
	abs_repo="$(cd "$repo_root" && pwd -P)"

	if [[ "$abs_path/" == "$abs_repo"/* ]]; then
		_cmd_add_emit_nested_path_error "$path" "$abs_path" "$abs_repo" "$branch"
		return 1
	fi
	[[ "${AIDEVOPS_WORKTREE_ALLOW_CUSTOM_PATH:-0}" = "1" ]] && return 0

	local abs_base=""
	abs_base="$(_cmd_add_configured_worktree_base_abs)"
	case "$abs_path/" in
	"$abs_base"/*) return 0 ;;
	esac
	# GH#41521: persistent Buzz agent homes have their own owned base.
	if declare -F aidevops_is_buzz_agent_branch >/dev/null 2>&1 &&
		aidevops_is_buzz_agent_branch "$branch"; then
		local abs_buzz_base=""
		abs_buzz_base="$(_worktree_resolve_abs_path "$(aidevops_buzz_worktree_base_dir_configured)")"
		if [[ "$abs_buzz_base" == /?* ]]; then
			case "$abs_path/" in
			"${abs_buzz_base%/}"/?*/) return 0 ;;
			esac
		fi
	fi
	_cmd_add_emit_noncentral_path_error "$path" "$abs_path" "$abs_repo" "$abs_base" "$branch"
	return 1
}

# Parse cmd_add arguments: positional (branch, path) + optional flags.
# Sets global _ADD_BRANCH, _ADD_PATH, _ADD_ISSUE, _ADD_BASE, and
# _ADD_FRESH_ON_COLLISION. Returns 1 on parse error.
# Extracted from cmd_add (t2260) to keep function bodies under 100 lines.
# --base <ref> (t2802): explicit base for new branch creation. Default is
# origin/<default_branch> — prevents scope-leak PRs when canonical HEAD is stale.
_parse_cmd_add_args() {
	_ADD_BRANCH=""
	_ADD_PATH=""
	_ADD_ISSUE=""
	_ADD_BASE=""
	_ADD_FRESH_ON_COLLISION=0
	_ADD_SPARSE=0
	while [[ $# -gt 0 ]]; do
		local _arg="$1"
		case "$_arg" in
		--sparse)
			_ADD_SPARSE=1
			shift
			;;
		--issue)
			local _next="${2:-}"
			if [[ -z "$_next" ]]; then
				echo -e "${RED}Error: --issue requires a number${NC}"
				return 1
			fi
			_ADD_ISSUE="$_next"
			shift 2
			;;
		--issue=*)
			_ADD_ISSUE="${_arg#--issue=}"
			shift
			;;
		--base)
			local _next_base="${2:-}"
			if [[ -z "$_next_base" ]]; then
				echo -e "${RED}Error: --base requires a ref (e.g. origin/main, develop, <sha>)${NC}"
				return 1
			fi
			_ADD_BASE="$_next_base"
			shift 2
			;;
		--base=*)
			_ADD_BASE="${_arg#--base=}"
			shift
			;;
		--fresh-on-collision)
			_ADD_FRESH_ON_COLLISION=1
			shift
			;;
		-*)
			echo -e "${RED}Error: Unknown option: $_arg${NC}"
			echo "Usage: worktree-helper.sh add <branch> [path] [--issue NNN] [--base REF] [--fresh-on-collision] [--sparse]"
			return 1
			;;
		*)
			if [[ -z "$_ADD_BRANCH" ]]; then
				_ADD_BRANCH="$_arg"
			elif [[ -z "$_ADD_PATH" ]]; then
				_ADD_PATH="$_arg"
			fi
			shift
			;;
		esac
	done
	if [[ -z "$_ADD_BRANCH" ]]; then
		echo -e "${RED}Error: Branch name required${NC}"
		echo "Usage: worktree-helper.sh add <branch> [path] [--issue NNN] [--base REF] [--fresh-on-collision] [--sparse]"
		return 1
	fi
	return 0
}

# Emit additive machine-readable provenance for callers that opt into safe
# task-branch collision handling.
_cmd_add_print_collision_provenance() {
	[[ "${_ADD_FRESH_ON_COLLISION:-0}" -eq 1 ]] || return 0
	printf 'WORKTREE_PATH=%s\n' "${_ADD_COLLISION_PATH:-}"
	printf 'WORKTREE_BRANCH=%s\n' "${_ADD_COLLISION_BRANCH:-}"
	printf 'WORKTREE_PROVENANCE=%s\n' "${_ADD_COLLISION_PROVENANCE:-unknown}"
	printf 'WORKTREE_TARGET=%s\n' "${_ADD_COLLISION_TARGET_SHA:-}"
	printf 'WORKTREE_AHEAD=%s\n' "${_ADD_COLLISION_AHEAD:-0}"
	printf 'WORKTREE_BEHIND=%s\n' "${_ADD_COLLISION_BEHIND:-0}"
	return 0
}

_cmd_add_emit_collision() {
	local collision="$1"
	local branch="$2"
	local action="$3"
	local path="${4:-}"
	printf 'WORKTREE_COLLISION=%s\n' "$collision" >&2
	printf 'WORKTREE_BRANCH=%s\n' "$branch" >&2
	[[ -z "$path" ]] || printf 'WORKTREE_PATH=%s\n' "$path" >&2
	printf 'WORKTREE_TARGET=%s\n' "${_ADD_COLLISION_TARGET_SHA:-}" >&2
	printf 'WORKTREE_AHEAD=%s\n' "${_ADD_COLLISION_AHEAD:-0}" >&2
	printf 'WORKTREE_BEHIND=%s\n' "${_ADD_COLLISION_BEHIND:-0}" >&2
	printf 'ACTION_REQUIRED=%s\n' "$action" >&2
	return 1
}

_cmd_add_measure_collision_branch() {
	local branch="$1"
	_ADD_COLLISION_AHEAD=$(git rev-list --count "${_ADD_COLLISION_TARGET_SHA}..refs/heads/${branch}" 2>/dev/null) || return 1
	_ADD_COLLISION_BEHIND=$(git rev-list --count "refs/heads/${branch}..${_ADD_COLLISION_TARGET_SHA}" 2>/dev/null) || return 1
	_ADD_COLLISION_PATH=$(get_worktree_path_for_branch "$branch" 2>/dev/null || true)
	return 0
}

_cmd_add_accept_owned_active_collision() {
	local branch="$1"
	local explicit_issue="$2"
	local owner_info=""
	local owner_pid="" owner_session="" owner_batch="" owner_task="" owner_created=""
	local current_session="${OPENCODE_SESSION_ID:-${CLAUDE_SESSION_ID:-${CODEX_THREAD_ID:-}}}"
	owner_info=$(check_worktree_owner "$_ADD_COLLISION_PATH" 2>/dev/null || true)
	IFS='|' read -r owner_pid owner_session owner_batch owner_task owner_created <<<"$owner_info"
	if [[ -z "$explicit_issue" || -z "$current_session" ||
		"$owner_task" != "$explicit_issue" || "$owner_session" != "$current_session" ]]; then
		_cmd_add_emit_collision active_ownership_unverified "$branch" \
			inspect_existing_task_worktree "$_ADD_COLLISION_PATH"
		return 1
	fi
	_ADD_COLLISION_PROVENANCE="continuation_active"
	_ADD_COLLISION_REUSED_ACTIVE=1
	return 0
}

_cmd_add_classify_fresh_collision_branch() {
	local branch="$1"
	local explicit_issue="$2"
	_ADD_COLLISION_BRANCH="$branch"
	_ADD_COLLISION_PROVENANCE="fresh_collision"
	_ADD_COLLISION_AHEAD=0
	_ADD_COLLISION_BEHIND=0
	_ADD_COLLISION_PATH=""
	branch_exists "$branch" || return 0
	_cmd_add_measure_collision_branch "$branch" || return 1
	if [[ -n "$_ADD_COLLISION_PATH" ]]; then
		_cmd_add_accept_owned_active_collision "$branch" "$explicit_issue"
		return $?
	fi
	if [[ "$_ADD_COLLISION_AHEAD" -eq 0 && "$_ADD_COLLISION_BEHIND" -eq 0 ]]; then
		_ADD_COLLISION_PROVENANCE="fresh_existing"
		return 0
	fi
	_cmd_add_emit_collision fresh_branch_changed "$branch" inspect_existing_task_branch
	return 1
}

# Classify an existing task-derived branch against a freshly resolved target.
# The opt-in policy is lossless: unique commits are never rewritten, and one
# deterministic "-fresh" branch bounds retries after a stale empty collision.
_cmd_add_classify_collision_branch() {
	local requested_branch="$1"
	local explicit_base="$2"
	local explicit_issue="$3"
	local target_ref=""
	if ! target_ref=$(_resolve_worktree_base_ref "$explicit_base"); then
		_cmd_add_emit_collision target_refresh_failed "$requested_branch" refresh_target
		return 1
	fi
	[[ -n "$target_ref" ]] || {
		_cmd_add_emit_collision target_unresolved "$requested_branch" refresh_target
		return 1
	}

	_ADD_COLLISION_TARGET_SHA=$(git rev-parse --verify "${target_ref}^{commit}" 2>/dev/null) || return 1
	_ADD_COLLISION_EXPECTED_SHA="$_ADD_COLLISION_TARGET_SHA"
	_ADD_COLLISION_BRANCH="$requested_branch"
	_ADD_COLLISION_PROVENANCE="fresh"
	_ADD_COLLISION_AHEAD=0
	_ADD_COLLISION_BEHIND=0
	_ADD_COLLISION_PATH=""
	_ADD_COLLISION_REUSED_ACTIVE=0
	branch_exists "$requested_branch" || return 0

	_cmd_add_measure_collision_branch "$requested_branch" || return 1
	if [[ -n "$_ADD_COLLISION_PATH" ]]; then
		_cmd_add_accept_owned_active_collision "$requested_branch" "$explicit_issue"
		return $?
	fi
	if [[ "$_ADD_COLLISION_AHEAD" -gt 0 ]]; then
		_cmd_add_emit_collision unique_commits "$requested_branch" inspect_existing_task_branch
		return 1
	fi
	if [[ "$_ADD_COLLISION_BEHIND" -eq 0 ]]; then
		_ADD_COLLISION_PROVENANCE="fresh_existing"
		return 0
	fi
	_cmd_add_classify_fresh_collision_branch "${requested_branch}-fresh" "$explicit_issue"
	return $?
}

#######################################
# Detect a GitHub SSH remote that can be retried over authenticated HTTPS.
# Arguments:
#   $1 - remote URL
# Returns: 0 for supported GitHub SSH URLs, 1 otherwise
#######################################
_worktree_is_github_ssh_remote() {
	local remote_url="$1"
	case "$remote_url" in
	git@github.com:* | ssh://git@github.com/*) return 0 ;;
	*) return 1 ;;
	esac
}

#######################################
# Detect a non-interactive SSH authentication failure eligible for HTTPS retry.
# Arguments:
#   $1 - captured git stderr
# Returns: 0 for SSH authentication/askpass failures, 1 otherwise
#######################################
_worktree_is_ssh_auth_failure() {
	local stderr_text="$1"
	case "$stderr_text" in
	*"ssh_askpass"* | *"Permission denied (publickey)"* | *"Could not read from remote repository"*) return 0 ;;
	*) return 1 ;;
	esac
}

#######################################
# Detect a rejected update of a remote-tracking ref that another process
# changed while this fetch was running (GH#38060). Concurrent fetches of one
# ref lose this way in all but one process; a repeat fetch then succeeds.
# Both Git message forms are matched (GH#39663: "is at X but expected Y").
# Arguments:
#   $1 - captured git stderr
# Returns: 0 for a concurrent ref-update rejection, 1 otherwise
#######################################
_worktree_is_ref_update_race() {
	local stderr_text="$1"
	case "$stderr_text" in
	*"incorrect old value provided"*) return 0 ;;
	# GH#39663: Git 2.43 form. Requires the remote-tracking prefix and
	# "but expected"; a bare "cannot lock ref" may be a stale .lock file.
	# The reason must follow the quoted ref immediately, so "but expected"
	# inside a stale-lock path is not misclassified.
	*"cannot lock ref 'refs/remotes/origin/"*"': is at "*" but expected "*) return 0 ;;
	*"cannot lock ref 'refs/remotes/origin/"*"': reference is missing but expected "*) return 0 ;;
	*) return 1 ;;
	esac
}

#######################################
# Run one plain fetch of an origin branch into its remote-tracking ref.
# Arguments:
#   $1 - clean linked/bootstrap worktree path
#   $2 - target branch
# Returns: git fetch exit code
#######################################
_worktree_fetch_origin_branch_once() {
	local fetch_cwd="$1"
	local target_branch="$2"
	GIT_TERMINAL_PROMPT=0 git -C "$fetch_cwd" fetch --quiet --no-tags origin \
		"+refs/heads/${target_branch}:refs/remotes/origin/${target_branch}"
	return $?
}

#######################################
# Refresh one origin branch. A fetch that lost a concurrent update of the ref
# is repeated at most twice; only a fetch that succeeds proves a fresh base.
# Eligible GitHub SSH auth failures are retried via gh: that retry rewrites the
# URL only for this command and never mutates the remote.
# Arguments:
#   $1 - clean linked/bootstrap worktree path
#   $2 - target branch
# Returns: git fetch exit code
#######################################
_worktree_fetch_origin_branch() {
	local fetch_cwd="$1"
	local target_branch="$2"
	local remote_url=""
	local fetch_stderr=""
	local fetch_rc=1
	local rewrite_from=""
	local race_retries=0
	local retry_start=""
	local fetch_refspec="+refs/heads/${target_branch}:refs/remotes/origin/${target_branch}"

	remote_url=$(git -C "$fetch_cwd" remote get-url origin 2>/dev/null || true)
	if fetch_stderr=$(_worktree_fetch_origin_branch_once "$fetch_cwd" "$target_branch" 2>&1); then
		return 0
	else
		fetch_rc=$?
	fi

	# GH#38060: each repeat is recorded as precreate.base_fetch_retry under a
	# dispatch context, so recovered races stay countable in the stage log.
	while [[ "$race_retries" -lt 2 ]] && _worktree_is_ref_update_race "$fetch_stderr"; do
		race_retries=$((race_retries + 1))
		[[ "$race_retries" -eq 1 ]] || sleep 1
		retry_start=$(_ds_substage_start)
		if fetch_stderr=$(_worktree_fetch_origin_branch_once "$fetch_cwd" "$target_branch" 2>&1); then
			fetch_rc=0
		else
			fetch_rc=$?
		fi
		_ds_substage_record precreate.base_fetch_retry "$retry_start"
		[[ "$fetch_rc" -ne 0 ]] || return 0
	done

	if _worktree_is_github_ssh_remote "$remote_url" &&
		_worktree_is_ssh_auth_failure "$fetch_stderr" &&
		command -v gh >/dev/null 2>&1 &&
		gh auth status --hostname github.com >/dev/null 2>&1; then
		case "$remote_url" in
		git@github.com:*) rewrite_from="git@github.com:" ;;
		ssh://git@github.com/*) rewrite_from="ssh://git@github.com/" ;;
		esac
		GIT_TERMINAL_PROMPT=0 git -C "$fetch_cwd" \
			-c credential.helper= \
			-c "credential.helper=!gh auth git-credential" \
			-c "url.https://github.com/.insteadOf=${rewrite_from}" \
			fetch --quiet --no-tags origin \
			"$fetch_refspec"
		return $?
	fi

	# gh auth setup-git can retain a garbage-collected Nix store path. Replace
	# that helper only for this fetch; never change the configured credentials.
	if [[ "$remote_url" == https://github.com/* ]] &&
		{ [[ "$fetch_stderr" =~ auth\ git-credential\ get:\ line\ [0-9]+: ]] ||
			[[ "$fetch_stderr" == *"credential helper"* && "$fetch_stderr" == *"not found"* ]]; } &&
		command -v gh >/dev/null 2>&1 &&
		gh auth status --hostname github.com >/dev/null 2>&1; then
		printf 'Configured Git credential helper failed to run; retrying with transient gh helper. Repair the stale credential.helper configuration:\n%s\n' "$fetch_stderr" >&2
		GIT_TERMINAL_PROMPT=0 git -C "$fetch_cwd" \
			-c credential.helper= \
			-c "credential.helper=!gh auth git-credential" \
			fetch --quiet --no-tags origin \
			"$fetch_refspec"
		return $?
	fi

	[[ -n "$fetch_stderr" ]] && printf '%s\n' "$fetch_stderr" >&2
	return "$fetch_rc"
}

# Refresh an origin branch from linked-worktree context so the canonical Git
# guard remains intact. If no linked worktree exists yet, create an owned,
# locked scratch worktree from HEAD (scratch-worktree-helper.sh, GH#35024),
# fetch from there, then remove it only while the lock is still ours. HEAD
# remains available when the remote-tracking ref has not been created locally.
# Args: branch name
#######################################
_worktree_refresh_origin_branch() {
	local branch="$1"
	local fetch_cwd=""
	local current_root=""
	local git_dir="" common_dir=""
	local bootstrap_path=""

	current_root=$(git rev-parse --show-toplevel 2>/dev/null) || return 1
	git_dir=$(git rev-parse --path-format=absolute --git-dir 2>/dev/null) || return 1
	common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || return 1
	if [[ "$git_dir" != "$common_dir" ]]; then
		fetch_cwd="$current_root"
	else
		local worktree_path=""
		while IFS= read -r worktree_path; do
			[[ -n "$worktree_path" && "$worktree_path" != "$current_root" && -d "$worktree_path" ]] || continue
			# GH#41503: `git worktree list` sorts `.lifecycle-retire-*` first, so
			# without this skip every precreation fetched (and auto-gc'd) inside
			# an archived private retirement tree and stranded its retirement.
			! _scratch_wt_is_private_retirement "$worktree_path" || continue
			# `rev-parse HEAD` does not read the index. Probe with status so a
			# truncated/corrupt sibling index cannot poison fresh-base fetches.
			if ! GIT_OPTIONAL_LOCKS=0 _ds_substage_run precreate.sibling_status \
				git -C "$worktree_path" status --porcelain --untracked-files=no >/dev/null 2>&1; then
				if declare -F log_worktree_removal_event >/dev/null 2>&1; then
					log_worktree_removal_event "${_WTAR_SKIPPED:-skipped}" "${_WTAR_WH_CALLER:-worktree-helper.sh}" \
						"$worktree_path" "unreadable-git-state" "skipped" \
						"operation=fresh-base-fetch target_branch=$branch"
				fi
				continue
			fi
			fetch_cwd="$worktree_path"
			break
		done < <(git worktree list --porcelain 2>/dev/null | sed -n 's/^worktree //p')
	fi

	if [[ -z "$fetch_cwd" ]]; then
		local base_dir=""
		if declare -F aidevops_worktree_base_dir_configured >/dev/null; then
			base_dir=$(aidevops_worktree_base_dir_configured) || base_dir=""
		fi
		base_dir="${base_dir:-${AIDEVOPS_WORKTREE_BASE_DIR:-${HOME}/Git/_worktrees}}"
		# GH#41512: an unborn canonical HEAD cannot seed a scratch worktree
		# (invalid-ref). Use an object-only empty root commit; the fetch only
		# needs a checkout context and writes shared remote-tracking refs.
		local scratch_commitish="HEAD" empty_tree="" unborn_commit=""
		if ! git -C "$current_root" rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
			empty_tree=$(printf '' | git -C "$current_root" mktree 2>/dev/null) || empty_tree=""
			if [[ -n "$empty_tree" ]]; then
				unborn_commit=$(GIT_AUTHOR_NAME=aidevops GIT_AUTHOR_EMAIL=aidevops@localhost \
					GIT_COMMITTER_NAME=aidevops GIT_COMMITTER_EMAIL=aidevops@localhost \
					git -C "$current_root" commit-tree "$empty_tree" -m "scratch: unborn fetch context" 2>/dev/null) || unborn_commit=""
				[[ -z "$unborn_commit" ]] || scratch_commitish="$unborn_commit"
			fi
		fi
		if ! _ds_substage_run precreate.scratch_add scratch_worktree_add "$current_root" "$base_dir" fetch "$scratch_commitish"; then
			print_warning "Could not create an owned scratch worktree for the fresh-base fetch.${SCRATCH_WORKTREE_CREATE_ERROR:+$'\n'}${SCRATCH_WORKTREE_CREATE_ERROR:-}"
			return 1
		fi
		bootstrap_path="$SCRATCH_WORKTREE_PATH"
		fetch_cwd="$bootstrap_path"
	fi

	local fetch_rc=0
	_ds_substage_run precreate.base_fetch _worktree_fetch_origin_branch "$fetch_cwd" "$branch" || fetch_rc=$?
	if [[ -n "$bootstrap_path" ]]; then
		scratch_worktree_remove "$bootstrap_path" "${_WTAR_WH_CALLER:-worktree-helper.sh}" || true
	fi
	return "$fetch_rc"
}

#######################################
# GH#40916: the cached default branch (origin/HEAD, repos.json) could not be
# refreshed. When upstream confirms that branch no longer exists, switch to the
# live default branch instead of refusing every worktree for the repository.
# Network/auth failures keep the original refusal so an offline runner is not
# misrouted. Never mutates the canonical checkout's refs.
# Args: $1 - cached default branch that failed to refresh
# Sets: _WORKTREE_LIVE_DEFAULT_BRANCH on success
# Returns: 0 when a live default branch was refreshed, 1 otherwise (error on stderr)
#######################################
_resolve_live_default_after_refresh_failure() {
	local cached_branch="$1"
	local live_branch=""
	local remote_heads=""
	_WORKTREE_LIVE_DEFAULT_BRANCH=""
	if ! origin_branch_confirmed_absent "$cached_branch"; then
		echo "Error: could not refresh origin/${cached_branch}; refusing stale worktree base" >&2
		return 1
	fi
	live_branch=$(get_live_default_branch 2>/dev/null) || live_branch=""
	if [[ -n "$live_branch" && "$live_branch" != "$cached_branch" ]] &&
		_worktree_refresh_origin_branch "$live_branch"; then
		echo "Warning: cached default branch origin/${cached_branch} no longer exists upstream; using live default origin/${live_branch}. Repair the canonical pointer: canonical-recovery-helper.sh follow-default --repo PATH --issue N --confirm FOLLOW_CANONICAL_DEFAULT" >&2
		_WORKTREE_LIVE_DEFAULT_BRANCH="$live_branch"
		return 0
	fi
	# Only a successful enumeration with no heads means an empty remote; a failed
	# ls-remote keeps the ordinary refusal so the hint cannot mislead seeding.
	if remote_heads=$(git ls-remote --heads origin 2>/dev/null) && [[ -z "$remote_heads" ]] &&
		! git rev-parse --verify --quiet 'HEAD^{commit}' >/dev/null 2>&1; then
		echo "Hint: origin has no branches (empty repository). Seed it: canonical-recovery-helper.sh seed-empty-remote --repo PATH --issue N --confirm SEED_EMPTY_REMOTE, then sync-mirror (see reference/repo-onboarding.md)." >&2
	fi
	echo "Error: base_branch_missing_on_remote: origin/${cached_branch} no longer exists upstream and no live default branch could be refreshed (live: '${live_branch:-unresolved}'); refusing stale worktree base" >&2
	return 1
}

#######################################
# Resolve the base ref for a new worktree branch (t2802).
# Precedence:
#   1. Explicit --base <ref> (or AIDEVOPS_WORKTREE_BASE env var) — caller intent wins.
#   2. origin/<default_branch> — safe, matches what the server will merge into.
#   3. Local <default_branch> — local-only repositories without an origin.
#   4. Empty string — fail closed; never inherit an arbitrary current HEAD.
#
# Rationale: the pulse calls `worktree-helper.sh add <branch>` from the canonical
# repo's cwd. If the canonical's HEAD is stale (long-lived feature branch,
# unsynced main, post-checkout leftover), `git worktree add -b` inherits that
# state and the resulting PR shows a diff proportional to the canonical's drift.
# Canonical failure: example-repo#2716 (PR #2733, 100 files for a 2-line fix)
# caused by canonical being on stale `main` while PR target was `develop`.
#
# Args:
#   $1 - explicit_base: value of --base (may be empty)
# Outputs:
#   Resolved ref on stdout, empty string if no safe base could be resolved.
# Returns: 0 on resolution/no-origin fallback, 1 when an explicit refresh fails.
#######################################
_resolve_worktree_base_ref() {
	local explicit_base="$1"
	local env_base="${AIDEVOPS_WORKTREE_BASE:-}"

	# 1. Explicit override (flag preferred, env as fallback). Resolve caller
	# intent to an immutable commit SHA. Remote refs are refreshed first.
	local requested_base="${explicit_base:-$env_base}"
	if [[ -n "$requested_base" ]]; then
		if [[ "$requested_base" == origin/* ]]; then
			local requested_branch="${requested_base#origin/}"
			if ! _worktree_refresh_origin_branch "$requested_branch"; then
				echo "Error: could not refresh ${requested_base}; refusing stale explicit base" >&2
				return 1
			fi
		fi
		local requested_sha="" requested_rev="$requested_base"
		# GH#41208: a local refs/heads/origin/* would win short-name lookup.
		[[ "$requested_base" == origin/* ]] && requested_rev="refs/remotes/${requested_base}"
		requested_sha=$(git rev-parse --verify "${requested_rev}^{commit}" 2>/dev/null || true)
		if [[ -z "$requested_sha" ]]; then
			echo "Error: explicit worktree base is not a resolvable commit: ${requested_base}" >&2
			return 1
		fi
		printf '%s' "$requested_sha"
		return 0
	fi

	# 2. origin/<default>. Refresh the remote-tracking ref before resolving it;
	# worktree provenance must reflect the server tip observed at creation time.
	local default_branch
	default_branch=$(get_default_branch 2>/dev/null) || default_branch=""
	if [[ -n "$default_branch" ]]; then
		if git remote get-url origin >/dev/null 2>&1; then
			if ! _worktree_refresh_origin_branch "$default_branch"; then
				_resolve_live_default_after_refresh_failure "$default_branch" || return 1
				default_branch="$_WORKTREE_LIVE_DEFAULT_BRANCH"
			fi
		fi
		# GH#41208: emit full refnames. A stray local refs/heads/origin/<branch>
		# makes the short "origin/<branch>" ambiguous to `git worktree add`.
		if git rev-parse --verify --quiet "refs/remotes/origin/${default_branch}" >/dev/null 2>&1; then
			printf 'refs/remotes/origin/%s' "$default_branch"
			return 0
		fi
		# 3. Local default (no origin tracking — e.g. first push pending, local-only repo).
		if git rev-parse --verify --quiet "refs/heads/${default_branch}" >/dev/null 2>&1; then
			printf 'refs/heads/%s' "$default_branch"
			return 0
		fi
	fi

	# 4. No safe base resolved — caller fails closed.
	printf ''
	return 0
}

# GH#41208: after a failed creation whose start point Git reports as
# ambiguous, name the local refs that shadow origin/* on stderr. Dispatch keys
# the repo-wide canonical_ref_shadowed reason on the CANONICAL_REF_SHADOWED
# token. Other failures (disk, hooks, registry) are never tagged.
_cmd_add_report_shadowing_refs() {
	local start_point="$1"
	local lib="${BASH_SOURCE[0]%/*}/canonical-shadow-refs.sh"
	local top="" resolve_err=""
	# No --quiet: it suppresses the "refname ... is ambiguous" warning.
	resolve_err=$(git rev-parse --verify "${start_point}^{commit}" 2>&1 >/dev/null) || true
	[[ "$resolve_err" == *"is ambiguous"* ]] || return 0
	if ! declare -F csr_report_shadowing_refs >/dev/null 2>&1; then
		[[ -f "$lib" ]] || return 0
		# shellcheck source=./canonical-shadow-refs.sh
		source "$lib" || return 0
	fi
	top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
	csr_report_shadowing_refs "$top" origin "[worktree-helper]" >&2 || true
	return 0
}

# GH#41158: true when the repository has no remotes and HEAD symbolically
# targets an absent main, master or init.defaultBranch ref.
_cmd_add_default_is_unborn() {
	local head_branch=""
	local configured_default=""
	[[ -z "$(git remote 2>/dev/null)" ]] || return 1
	head_branch=$(git symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
	configured_default=$(git config --get init.defaultBranch 2>/dev/null || true)
	[[ "$head_branch" == "main" || "$head_branch" == "master" ||
		(-n "$configured_default" && "$head_branch" == "$configured_default") ]] || return 1
	git rev-parse --verify --quiet "refs/heads/${head_branch}" >/dev/null 2>&1 && return 1
	git rev-parse --verify --quiet HEAD >/dev/null 2>&1 && return 1
	return 0
}

# `git worktree add --orphan` requires Git 2.42 or newer.
_cmd_add_git_supports_orphan() {
	local version=""
	local major=0
	local minor=0
	version=$(git --version 2>/dev/null | awk '{ print $3 }')
	major="${version%%.*}"
	minor="${version#*.}"
	minor="${minor%%.*}"
	if [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] &&
		{ [[ "$major" -gt 2 ]] || [[ "$major" -eq 2 && "$minor" -ge 42 ]]; }; then
		return 0
	fi
	echo -e "${RED}Error: the default branch is unborn and Git ${version:-unknown} lacks 'worktree add --orphan' (needs 2.42+).${NC}" >&2
	echo "Upgrade Git, then rerun: aidevops worktree add <branch>" >&2
	return 1
}

# Create the underlying git worktree for cmd_add (extracted t2802 to keep
# cmd_add under 100 lines per the function-complexity gate). Handles both
# existing-branch checkout and new-branch creation with explicit base ref.
#
# Args:
#   $1 - branch name
#   $2 - worktree path (already resolved + validated by caller)
#   $3 - explicit base ref for new-branch path (may be empty)
# Returns: 0 on success, 1 on handle_stale_remote_branch rejection.
_cmd_add_create_worktree() {
	local _branch="$1"
	local _path="$2"
	local _explicit_base="$3"
	local AIDEVOPS_WORKTREE_CREATE_TASK="${4:-}"
	# GH#41529, GH#41959: dynamically scoped (never exported) for
	# worktree_create_registered; resolved against the exact checkout ref below.
	local AIDEVOPS_WORKTREE_SPARSE_PATTERNS=""
	# shellcheck source=shared-worktree-create.sh
	source "${SCRIPT_DIR}/shared-worktree-create.sh" || return 1

	if branch_exists "$_branch"; then
		_cmd_add_resolve_sparse "$AIDEVOPS_WORKTREE_CREATE_TASK" "refs/heads/${_branch}"
		echo -e "${BLUE}Creating worktree for existing branch '$_branch'...${NC}"
		worktree_create_registered . "$_path" "$_branch" || return 1
		return 0
	fi

	# Interactive callers may be checking out a PR head pushed elsewhere. Pulse
	# creates new auto branches and must not incur an additional network fetch.
	# A missing remote branch is normal for a new branch.
	if [[ -z "$_explicit_base" && -z "${AIDEVOPS_WORKTREE_MANAGER:-}" && -z "${AIDEVOPS_WORKTREE_PULSE_CREATE:-}" ]] &&
		git remote get-url origin >/dev/null 2>&1; then
		if ! _worktree_refresh_origin_branch "$_branch" 2>/dev/null; then
			local _remote_status=0
			git ls-remote --exit-code origin "refs/heads/${_branch}" >/dev/null 2>&1 || _remote_status=$?
			# Only status 2 confirms absence, independent of Git's locale. An
			# existing or unreachable branch must not fall back to the default base.
			if [[ "$_remote_status" -ne 2 ]]; then
				echo "Error: could not refresh or confirm absence of origin/${_branch}; refusing default-base fallback" >&2
				echo "Retry when origin is reachable, or pass --base with a known commit." >&2
				return 1
			fi
		fi
	fi

	# Branch doesn't exist locally — check for stale remote ref (t1060)
	_ds_substage_run precreate.stale_remote_check handle_stale_remote_branch "$_branch" || return 1

	# GH#33194: an unmerged remote branch (e.g. an open PR head) must be
	# checked out directly rather than diverging from origin/<default>.
	# An explicit --base REF always overrides this.
	if [[ -z "$_explicit_base" ]]; then
		local _unmerged_remote_ref=""
		_unmerged_remote_ref=$(_ds_substage_run precreate.unmerged_remote_check \
			_unmerged_remote_branch_ref "$_branch" 2>/dev/null || true)
		if [[ -n "$_unmerged_remote_ref" ]]; then
			_cmd_add_resolve_sparse "$AIDEVOPS_WORKTREE_CREATE_TASK" "$_unmerged_remote_ref"
			echo -e "${BLUE}Creating worktree with new branch '$_branch' on unmerged remote '$_unmerged_remote_ref'...${NC}"
			worktree_create_registered . "$_path" "$_unmerged_remote_ref" -b "$_branch" || return 1
			git -C "$_path" branch --set-upstream-to="$_unmerged_remote_ref" "$_branch" 2>/dev/null || true
			return 0
		fi
	fi

	# t2802: explicitly base new branches on origin/<default> (or --base REF)
	# to prevent scope-leak PRs when canonical HEAD is stale. Canonical
	# failure: example-repo#2716 (PR #2733, 100-file diff for a 2-line fix).
	local _base_ref
	_base_ref=$(_resolve_worktree_base_ref "$_explicit_base") || return 1
	if [[ -n "$_base_ref" ]]; then
		_cmd_add_resolve_sparse "$AIDEVOPS_WORKTREE_CREATE_TASK" "$_base_ref"
		echo -e "${BLUE}Creating worktree with new branch '$_branch' based on '$_base_ref'...${NC}"
		if ! worktree_create_registered . "$_path" "$_base_ref" -b "$_branch"; then
			_cmd_add_report_shadowing_refs "$_base_ref"
			return 1
		fi
		return 0
	fi

	# GH#41158: a brand-new local-only repository has no commit to base on.
	# Start the first branch as an orphan; canonical-recovery-helper.sh
	# fast-forward-local then initializes the unborn default branch.
	if [[ -z "$_explicit_base" ]] && _cmd_add_default_is_unborn; then
		_cmd_add_git_supports_orphan || return 1
		echo -e "${BLUE}Default branch is unborn; creating orphan branch '$_branch'...${NC}"
		worktree_create_registered . "$_path" "" --orphan -b "$_branch" || return 1
		return 0
	fi

	echo -e "${RED}Error: could not resolve a safe worktree base.${NC}" >&2
	echo "Fetch origin/<default>, or pass an explicit immutable commit SHA with --base." >&2
	return 1
}

# Reconcile a terminal cleanup receipt when manual add intentionally creates a
# new generation at the same path. The old receipt remains historical CLEANED
# evidence but is no longer selectable by cleanup supervisors.
# Args: $1=branch, $2=worktree path, $3=registered owner PID,
#       $4=registered owner session
_cmd_add_reconcile_cleanup_generation() {
	local branch="$1"
	local path="$2"
	local owner_pid="$3"
	local owner_session="$4"
	local head_sha=""
	local receipt_path=""
	local prior_pr=""
	local reconcile_status=0

	declare -F full_loop_supersede_cleaned_receipts_for_recreated_worktree >/dev/null 2>&1 || return 0
	# GH#41158: an orphan branch has no HEAD commit to record. Nothing needs
	# superseding when no cleanup receipt names this path; otherwise fail closed.
	if _cmd_add_worktree_is_unborn_orphan "$path" "$branch" && _cmd_add_path_has_no_receipts "$path"; then
		return 0
	fi
	head_sha=$(git -C "$path" rev-parse --verify HEAD 2>/dev/null) || {
		print_warning "Cleanup-receipt reconciliation refused: could not resolve HEAD of the new worktree at ${path}."
		printf 'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=RECONCILIATION_FAILED branch=%s head=unknown reason=head_unresolved\n' \
			"$branch" >&2
		return 1
	}
	if receipt_path=$(full_loop_supersede_cleaned_receipts_for_recreated_worktree \
		"$path" "$branch" "$head_sha" "$owner_pid" "$owner_session"); then
		prior_pr=$(jq -r '.pr_number // empty' "$receipt_path" 2>/dev/null || true)
		print_warning "Reopened a path with terminal cleanup history; the historical CLEANED receipt is now superseded by this worktree generation."
		printf 'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=PATH_RECREATED_AFTER_CLEANUP prior_pr=%s branch=%s head=%s\n' \
			"${prior_pr:-unknown}" "$branch" "$head_sha"
		return 0
	else
		reconcile_status=$?
	fi
	[[ "$reconcile_status" -eq 2 ]] && return 0
	print_warning "Worktree creation cannot continue because cleanup-receipt generation reconciliation failed (status ${reconcile_status}; reason printed above)."
	printf 'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=RECONCILIATION_FAILED branch=%s head=%s status=%s\n' \
		"$branch" "$head_sha" "$reconcile_status" >&2
	return 1
}

# GH#41158: true when the worktree's HEAD targets refs/heads/<branch> and that
# ref does not exist yet (fresh `worktree add --orphan`).
_cmd_add_worktree_is_unborn_orphan() {
	local path="$1"
	local branch="$2"
	[[ "$(git -C "$path" symbolic-ref --quiet HEAD 2>/dev/null)" == "refs/heads/${branch}" ]] || return 1
	git -C "$path" rev-parse --verify --quiet "refs/heads/${branch}" >/dev/null 2>&1 && return 1
	return 0
}

# True only when the receipt scan positively reports no receipt for the path.
_cmd_add_path_has_no_receipts() {
	local path="$1"
	local receipt_dir=""
	local scan_output=""
	local receipt_file_count=""
	local matched_count=""
	declare -F _full_loop_recreated_receipt_scan >/dev/null 2>&1 || return 1
	receipt_dir=$(_full_loop_cleanup_receipt_dir) || return 1
	[[ -d "$receipt_dir" ]] || return 0
	scan_output=$(_full_loop_recreated_receipt_scan "$receipt_dir" "$path") || return 1
	{
		IFS= read -r receipt_file_count
		IFS= read -r matched_count
	} <<<"$scan_output"
	[[ "$receipt_file_count" =~ ^[0-9]+$ && "$matched_count" =~ ^[0-9]+$ ]] || return 1
	[[ "$receipt_file_count" -eq 0 || "$matched_count" -eq 0 ]] || return 1
	return 0
}

_cmd_add_created_registration_contract() {
	local path="$1"
	local expected_owner_pid="$2"
	local expected_owner_session="$3"
	local expected_task="$4"
	local owner_info=""
	local actual_owner_pid=""
	local actual_owner_session=""
	local actual_owner_batch=""
	local actual_task=""
	local actual_created_at=""

	owner_info=$(check_worktree_owner "$path" 2>/dev/null) || return 1
	IFS='|' read -r actual_owner_pid actual_owner_session actual_owner_batch actual_task actual_created_at <<<"$owner_info"
	[[ -n "$actual_created_at" ]] || return 1
	[[ "$actual_owner_pid" == "$expected_owner_pid" &&
		"$actual_owner_session" == "$expected_owner_session" &&
		-z "$actual_owner_batch" && "$actual_task" == "$expected_task" ]] || return 1
	printf '%s\n' "$owner_info"
	return 0
}

_cmd_add_warn_task_id_variant() {
	local branch="$1"
	if [[ ! "$branch" =~ t[0-9]+[a-z]($|[-_/]) && ! "$branch" =~ t[0-9]+[-._][0-9]+($|[-_/]) ]]; then
		return 0
	fi
	print_warning "Branch name contains a non-claimed task ID variant ($branch)."
	print_warning "Task IDs come ONLY from claim-task-id.sh. For follow-ups, claim a fresh ID."
	if [[ -t 0 ]]; then
		local confirm=""
		read -rp "Continue with this branch name anyway? [y/N] " confirm
		[[ "$confirm" =~ ^[Yy]$ ]] || return 1
	fi
	return 0
}

_cmd_add_use_existing_worktree() {
	local branch="$1"
	local existing_path=""
	existing_path=$(get_worktree_path_for_branch "$branch") || return 1
	if [[ "${_ADD_FRESH_ON_COLLISION:-0}" -eq 1 ]]; then
		_ADD_COLLISION_PATH="$existing_path"
		_cmd_add_emit_collision concurrent_worktree "$branch" inspect_existing_task_worktree "$existing_path"
		return 2
	fi
	# A previous creation may have retained this tree after enrollment failed.
	# Retry before offering reuse; return 2 so cmd_add cannot fall through to creation.
	# The canonical checkout has a .git directory and is not enrolled.
	if [[ ! -d "${existing_path}/.git" || -L "${existing_path}/.git" ]]; then
		# shellcheck source=shared-worktree-create.sh
		source "${SCRIPT_DIR}/shared-worktree-create.sh" || return 2
		_worktree_enroll_generation "$existing_path" || return 2
	fi
	echo -e "${YELLOW}Worktree already exists for branch '$branch'${NC}"
	echo -e "Path: ${BOLD}$existing_path${NC}"
	echo ""
	echo "To use it:"
	echo "  cd $existing_path" || exit
	return 0
}

_cmd_add_assert_collision_ref_unchanged() {
	local branch="$1"
	[[ "${_ADD_FRESH_ON_COLLISION:-0}" -eq 1 ]] || return 0
	branch_exists "$branch" || return 0
	local current_sha=""
	current_sha=$(git rev-parse --verify "refs/heads/${branch}^{commit}" 2>/dev/null) || return 1
	if [[ "$current_sha" != "$_ADD_COLLISION_EXPECTED_SHA" ]]; then
		_cmd_add_emit_collision branch_changed_during_creation "$branch" inspect_existing_task_branch
		return 1
	fi
	return 0
}

_cmd_add_verify_collision_tip() {
	local branch="$1"
	local path="$2"
	[[ "${_ADD_FRESH_ON_COLLISION:-0}" -eq 1 ]] || return 0
	local actual_sha=""
	actual_sha=$(git -C "$path" rev-parse HEAD 2>/dev/null || true)
	if [[ "$actual_sha" == "$_ADD_COLLISION_EXPECTED_SHA" ]]; then
		return 0
	fi
	git worktree remove --force "$path" >/dev/null 2>&1 || true
	_ADD_COLLISION_PATH=""
	_cmd_add_emit_collision branch_changed_during_creation "$branch" inspect_existing_task_branch
	return 1
}

_cmd_add_prepare_collision_mode() {
	local branch="$1"
	local explicit_base="$2"
	local explicit_issue="$3"
	_cmd_add_classify_collision_branch "$branch" "$explicit_base" "$explicit_issue" || return 1
	if [[ "$_ADD_COLLISION_REUSED_ACTIVE" -eq 1 ]]; then
		_cmd_add_print_collision_provenance
		return 2
	fi
	return 0
}

_cmd_add_verify_created_generation() {
	local branch="$1"
	local path="$2"
	local explicit_issue="$3"
	local owner_pid=""
	local owner_session="${OPENCODE_SESSION_ID:-${CLAUDE_SESSION_ID:-${CODEX_THREAD_ID:-}}}"
	local registration_status=0
	local registration_contract=""
	local registered_owner_pid=""
	local registered_owner_session=""
	local registered_owner_batch=""
	local registered_task=""
	local registered_created_at=""
	local repository_root=""

	# GH#34224: only a contract registered and verified by this call may be
	# handed to dependency provisioning; never inherit a stale/env value.
	_ADD_PROVISION_OWNER_CONTRACT=""
	_cmd_add_verify_collision_tip "$branch" "$path" || return 1
	owner_pid=$(_resolve_worktree_owner_pid "") || return 1
	# GH#38149: time each verification step so the dominant cost is visible.
	# GH#43068: creation already enrolled (and, for a declared runtime, admitted)
	# the tree; Pulse pre-created trees must stay never-bound until launch.
	_ds_substage_run precreate.verify.register \
		register_worktree "$path" "$branch" --task "$explicit_issue" --no-lifecycle-admit || registration_status=$?
	registration_contract=$(_ds_substage_run precreate.verify.contract _cmd_add_created_registration_contract \
		"$path" "$owner_pid" "$owner_session" "$explicit_issue" 2>/dev/null) || registration_contract=""
	if [[ "$registration_status" -ne 0 ]] ||
		[[ -z "$registration_contract" ]]; then
		print_warning "Worktree creation cannot continue because ownership registration failed verification."
		printf 'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=REGISTRATION_FAILED branch=%s\n' "$branch" >&2
		print_warning "Rollback preserved the newly created worktree because no exact ownership contract is available for safe removal."
		return 1
	fi
	IFS='|' read -r registered_owner_pid registered_owner_session registered_owner_batch \
		registered_task registered_created_at <<<"$registration_contract"

	if _ds_substage_run precreate.verify.reconcile \
		_cmd_add_reconcile_cleanup_generation "$branch" "$path" "$owner_pid" "$owner_session"; then
		_ADD_PROVISION_OWNER_CONTRACT="${registered_owner_pid}|${registered_owner_session}|${registered_owner_batch}|${registered_task}|${registered_created_at}"
		return 0
	fi
	repository_root=$(get_repo_root) || return 1
	if ! remove_worktree_if_owner_contract "$path" "$repository_root" "$branch" \
		"$registered_owner_pid" "$registered_owner_session" "$registered_owner_batch" \
		"$registered_task" "$registered_created_at"; then
		print_warning "Rollback preserved the newly created worktree because its exact ownership contract changed or safe removal failed."
		return 1
	fi
	return 1
}

# GH#35781: managed enrollment failed after the generation was created and its
# exact owner contract verified. Remove only that generation through the same
# owner-contract compensation; never leave an unenrolled orphan for reuse.
_cmd_add_rollback_unenrolled_generation() {
	local branch="$1"
	local path="$2"
	local owner_pid owner_session owner_batch task created_at
	local repository_root=""
	printf 'AIDEVOPS_WORKTREE_LIFECYCLE_DISPOSITION=MANAGED_ENROLL_FAILED branch=%s\n' "$branch" >&2
	IFS='|' read -r owner_pid owner_session owner_batch task created_at <<<"${_ADD_PROVISION_OWNER_CONTRACT:-}"
	repository_root=$(get_repo_root) || repository_root=""
	if [[ -z "$repository_root" ]] || ! remove_worktree_if_owner_contract "$path" "$repository_root" "$branch" \
		"$owner_pid" "$owner_session" "$owner_batch" "$task" "$created_at"; then
		print_warning "Rollback preserved the unenrolled worktree because its exact ownership contract changed or safe removal failed: $path"
		return 1
	fi
	print_warning "Managed enrollment failed; removed the newly created worktree: $path"
	return 0
}

# Canonicalize, register and (for managed creation) enroll a newly created
# worktree. Sets _ADD_CANONICAL_PATH on success.
# GH#35781: git porcelain, the owner registry and managed enrollment all key a
# generation by its physical path. A worktree base reached through a symlinked
# parent must use that one canonical form from here on.
_cmd_add_register_created_generation() {
	local branch="$1"
	local path="$2"
	local explicit_issue="$3"
	local canonical_path=""
	_ADD_CANONICAL_PATH=""
	canonical_path=$(cd "$path" 2>/dev/null && pwd -P) || canonical_path=""
	if [[ -z "$canonical_path" ]]; then
		print_warning "Created worktree path cannot be resolved to a canonical path: $path"
		return 1
	fi
	# Register ownership before retiring historical cleanup receipts. The
	# transaction helper verifies the exact row and compensates on failure.
	_ds_substage_run precreate.verify_generation _cmd_add_verify_created_generation "$branch" "$canonical_path" "$explicit_issue" || return 1
	if [[ "${AIDEVOPS_WORKTREE_MANAGER:-}" == "$_WORKTREE_ADD_CGROUP_MANAGER" ]]; then
		# Enroll only after native creation succeeds, before any worker launch.
		if ! WORKTREE_REGISTRY_DB="${WORKTREE_REGISTRY_DB:-}" _ds_substage_run precreate.managed_enroll \
			python3 "${SCRIPT_DIR}/worktree-managed-lifetime.py" enroll "$canonical_path"; then
			_cmd_add_rollback_unenrolled_generation "$branch" "$canonical_path" || true
			return 1
		fi
	fi
	_ADD_CANONICAL_PATH="$canonical_path"
	return 0
}

# Restore/bootstrap worktree-local JavaScript dependencies and report readiness.
# GH#34224: pass the exact owner contract this add just registered so the
# controller-owned snapshot can run for a runtime-owned (interactive) row.
_cmd_add_prepare_worktree_deps() {
	local path="$1"
	local repo_root="" common_dir="" stage_t0=""
	stage_t0=$(_ds_substage_start)
	repo_root=$(git rev-parse --show-toplevel 2>/dev/null) || repo_root=""
	# Snapshot validation requires the canonical checkout, not the linked caller.
	common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common_dir=""
	if [[ "${common_dir##*/}" == ".git" ]]; then
		repo_root="${common_dir%/.git}"
	fi
	_restore_worktree_node_modules "$path" "$repo_root" "${_ADD_PROVISION_OWNER_CONTRACT:-}"
	_ADD_PROVISION_OWNER_CONTRACT=""
	_bootstrap_worktree_js_deps "$path"
	_print_worktree_js_readiness "$path"
	_ds_substage_record precreate.helper_deps "$stage_t0"
	return 0
}

_cmd_add_preview_routes() {
	local branch="$1"
	# Managed creation must not start preview services outside its lifetime cgroup.
	[[ "${AIDEVOPS_WORKTREE_MANAGER:-}" != "$_WORKTREE_ADD_CGROUP_MANAGER" ]] || return 0
	local stage_t0=""
	stage_t0=$(_ds_substage_start)
	localdev_auto_branch "$branch"
	preview_proxy_auto_allocate "$branch"
	_ds_substage_record precreate.preview_routes "$stage_t0"
	return 0
}

# GH#41529, GH#41959: pulse creation for an issue, or an explicit --sparse,
# skips the repository's declared bulk-data directories (read from the exact
# checkout ref) except the Files Scope paths. Sets the caller's
# AIDEVOPS_WORKTREE_SPARSE_PATTERNS; AIDEVOPS_WORKTREE_SPARSE=0 keeps pulse
# creations full.
_cmd_add_resolve_sparse() {
	local issue="$1"
	local base_ref="${2:-}"
	local mode=""
	if [[ "${_ADD_SPARSE:-0}" -eq 1 ]]; then
		mode="explicit"
	elif [[ -n "${AIDEVOPS_WORKTREE_PULSE_CREATE:-}" && -n "$issue" && "${AIDEVOPS_WORKTREE_SPARSE:-1}" != 0 ]]; then
		mode="scoped"
	else
		return 0
	fi
	# shellcheck source=worktree-sparse-lib.sh
	source "${SCRIPT_DIR}/worktree-sparse-lib.sh" || return 0
	worktree_sparse_resolve "." "$issue" "$mode" "${AIDEVOPS_DISPATCH_STAGE_REPO:-}" "$base_ref"
	AIDEVOPS_WORKTREE_SPARSE_PATTERNS="$WORKTREE_SPARSE_PATTERNS"
	[[ -z "$WORKTREE_SPARSE_STATUS" ]] || printf 'WORKTREE_SPARSE_PLAN=%s\n' "$WORKTREE_SPARSE_STATUS"
	return 0
}

# Refuse creation when the target filesystem is below the free-space floor.
_cmd_add_require_capacity() {
	local path="$1"
	local capacity_rc=0
	_ds_substage_run precreate.capacity_check aidevops_worktree_capacity_check "$path" || capacity_rc=$?
	if [[ "$capacity_rc" -ne 0 ]]; then
		echo -e "${RED}Error: Refusing to create a worktree because filesystem capacity is unsafe.${NC}" >&2
		echo "Capacity reason: ${AIDEVOPS_DISK_CAPACITY_REASON}; available=${AIDEVOPS_DISK_CAPACITY_AVAILABLE_KB}KB (${AIDEVOPS_DISK_CAPACITY_AVAILABLE_PERCENT}%); minimum=${AIDEVOPS_MIN_WORKTREE_FREE_KB:-5242880}KB and ${AIDEVOPS_MIN_WORKTREE_FREE_PERCENT:-5}% (percentage floor ${AIDEVOPS_DISK_PERCENT_FLOOR_KB:-0}KB after the large-volume ceiling)." >&2
		echo "Free disk space before creating another worktree." >&2
		aidevops_disk_capacity_reclaim_hint >&2 || true
		return 1
	fi
	# GH#41726: surface a soft-quota overrun admitted under the "warn" policy.
	if [[ -n "${AIDEVOPS_DISK_CAPACITY_WARNING:-}" && -z "${AIDEVOPS_WORKTREE_PULSE_CREATE:-}" ]]; then
		echo -e "${YELLOW:-}Warning: disk quota soft limit exceeded (${AIDEVOPS_DISK_CAPACITY_WARNING}); creating the worktree within hard headroom. Free disk space soon.${NC}" >&2
	fi
	return 0
}

# --- cmd_add ---

cmd_add() {
	_parse_cmd_add_args "$@" || return 1
	local branch="$_ADD_BRANCH"
	local path="$_ADD_PATH"
	local explicit_issue="$_ADD_ISSUE" # t2260: --issue NNN for unambiguous claim
	local explicit_base="$_ADD_BASE"   # t2802: --base REF for explicit base

	# t2235: warn about self-invented task ID variants; headless callers continue.
	_cmd_add_warn_task_id_variant "$branch" || return 1

	# Check if we're in a git repo
	if [[ -z "$(get_repo_root)" ]]; then
		echo -e "${RED}Error: Not in a git repository${NC}"
		return 1
	fi

	if [[ "$_ADD_FRESH_ON_COLLISION" -eq 1 ]]; then
		local collision_rc=0
		_cmd_add_prepare_collision_mode "$branch" "$explicit_base" "$explicit_issue" || collision_rc=$?
		[[ "$collision_rc" -eq 1 ]] && return 1
		[[ "$collision_rc" -eq 2 ]] && return 0
		branch="$_ADD_COLLISION_BRANCH"
		explicit_base="$_ADD_COLLISION_TARGET_SHA"
	fi

	# Recheck both the ref and active-worktree state at mutation time.
	_cmd_add_assert_collision_ref_unchanged "$branch" || return 1
	local existing_rc=0
	_cmd_add_use_existing_worktree "$branch" || existing_rc=$?
	if [[ "$existing_rc" -eq 0 ]]; then
		return 0
	elif [[ "$existing_rc" -eq 2 ]]; then
		return 1
	fi

	# Generate path if not provided
	if [[ -z "$path" ]]; then
		path=$(generate_worktree_path "$branch")
	fi

	# t2701: Reject user-supplied paths that resolve inside the canonical repo.
	# Catches the common footgun of passing a base-branch name as the path arg
	# (e.g. `add feature/foo main` creating $CWD/main nested inside the repo).
	# Auto-generated paths are siblings of the repo, so this is a no-op for them.
	_cmd_add_assert_path_outside_repo "$path" "$branch" || return 1

	# Check if path already exists
	if [[ -d "$path" ]]; then
		echo -e "${RED}Error: Path already exists: $path${NC}"
		return 1
	fi

	_cmd_add_require_capacity "$path" || return 1

	# Create worktree (existing branch → simple checkout; new branch → base-ref dance).
	if ! _ds_substage_run precreate.create_worktree _cmd_add_create_worktree "$branch" "$path" "$explicit_base" "$explicit_issue"; then
		# GH#41088: an interrupted checkout leaves `locked initializing`; name the recovery.
		worktree_report_initializing_lock "$(get_repo_root)" "$path" || true
		return 1
	fi
	_cmd_add_register_created_generation "$branch" "$path" "$explicit_issue" || return 1
	path="$_ADD_CANONICAL_PATH"

	# Restore gitignored dependencies (node_modules) from canonical repo.
	_cmd_add_prepare_worktree_deps "$path"

	# t2885: exclude the new worktree from macOS Spotlight + Time Machine.
	# Worktrees are ephemeral — persistent state lives on the git remote.
	# Best-effort, never fails worktree creation.
	_apply_worktree_exclusions "$path"

	# t2057: interactive issue auto-claim. When the branch name encodes an
	# issue number AND this is an interactive session, immediately apply
	# status:in-review + self-assign so the pulse's dispatch-dedup guard
	# blocks parallel worker dispatch. Silent on failure — the agent-driven
	# contract in AGENTS.md covers the fallback path. Guard on
	# helper presence so the worktree create works even before Phase 1
	# has been deployed to the running environment.
	# t2260: pass explicit --issue arg if provided for unambiguous claim.
	_interactive_session_auto_claim "$branch" "$path" "$explicit_issue" || true

	_print_worktree_add_success "$path" "$branch"
	_cmd_add_warn_untrusted_workspace_path "$path"
	_ADD_COLLISION_PATH="$path"
	_cmd_add_print_collision_provenance

	_cmd_add_preview_routes "$branch"

	return 0
}
