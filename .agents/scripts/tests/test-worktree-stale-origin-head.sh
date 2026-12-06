#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# test-worktree-stale-origin-head.sh — GH#40916 regression guard.
#
# When upstream deletes the branch origin/HEAD names, a pruned fetch leaves the
# symbolic ref dangling. Worktree creation must use the live default branch
# instead of refusing every worktree for the repository, must keep refusing on
# network/auth uncertainty, and dispatch must name the repo-wide cause.

set -uo pipefail

TEST_SCRIPTS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
TESTS_RUN=0
TESTS_FAILED=0

TEST_ROOT=$(mktemp -d)
trap 'rm -rf "$TEST_ROOT"' EXIT

# Disposable fixtures, not operator checkouts: bypass the canonical Git shim.
# A PATH entry (not a wrapper function) keeps git's exact exit codes, which
# origin_branch_confirmed_absent depends on (ls-remote exit 2).
TEST_NATIVE_GIT=$(PATH=$(command -p getconf PATH) command -v git) || exit 1
mkdir -p "${TEST_ROOT}/bin"
ln -s "$TEST_NATIVE_GIT" "${TEST_ROOT}/bin/git"
export PATH="${TEST_ROOT}/bin:${PATH}"

print_result() {
	local name="$1" rc="$2" extra="${3:-}"
	TESTS_RUN=$((TESTS_RUN + 1))
	if [[ "$rc" -eq 0 ]]; then
		printf 'PASS %s\n' "$name"
	else
		printf 'FAIL %s %s\n' "$name" "$extra"
		TESTS_FAILED=$((TESTS_FAILED + 1))
	fi
	return 0
}

TEST_ROOT=$(cd "$TEST_ROOT" && pwd -P) # lifecycle state parent must be canonical
export HOME="${TEST_ROOT}/home"
export AIDEVOPS_LIFECYCLE_STATE_DIR="${TEST_ROOT}/lifecycle-state"
mkdir -p "${HOME}/.config/aidevops"
export REPOS_JSON="${HOME}/.config/aidevops/repos.json"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="${TEST_ROOT}/gitconfig"
export GIT_AUTHOR_NAME="Test" GIT_AUTHOR_EMAIL="test@example.com"
export GIT_COMMITTER_NAME="Test" GIT_COMMITTER_EMAIL="test@example.com"
export LOGFILE="${TEST_ROOT}/pulse.log"
: >"$LOGFILE"

# shellcheck source=../shared-constants.sh
source "${TEST_SCRIPTS_DIR}/shared-constants.sh" >/dev/null 2>&1 || true
# shellcheck source=../worktree-helper-git.sh
source "${TEST_SCRIPTS_DIR}/worktree-helper-git.sh" || exit 1
# shellcheck source=../worktree-helper-add.sh
source "${TEST_SCRIPTS_DIR}/worktree-helper-add.sh" || exit 1
set +e

# The real refresh fetches through a linked/scratch worktree; the fixture only
# needs its contract: succeed iff origin/<branch> can be fetched.
_worktree_refresh_origin_branch() {
	local branch="$1"
	git fetch --quiet origin "+refs/heads/${branch}:refs/remotes/origin/${branch}" >/dev/null 2>&1 || return 1
	return 0
}

# Bare origin (HEAD=main) with main + develop; the clone caches origin/HEAD at
# develop, then upstream deletes develop and the clone prunes it.
ORIGIN="${TEST_ROOT}/origin.git"
CLONE="${TEST_ROOT}/clone"
git init --quiet --bare --initial-branch=main "$ORIGIN"
git clone --quiet "$ORIGIN" "$CLONE" 2>/dev/null
git -C "$CLONE" commit --quiet --allow-empty -m init
git -C "$CLONE" push --quiet origin HEAD:main HEAD:develop
git -C "$CLONE" fetch --quiet origin
git -C "$CLONE" remote set-head origin develop >/dev/null
git -C "$CLONE" push --quiet origin --delete develop
git -C "$CLONE" fetch --quiet --prune origin
cd "$CLONE" || exit 1

dangling=0
git symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1 &&
	! git show-ref --verify --quiet refs/remotes/origin/develop && dangling=1
print_result "fixture-origin-head-dangling" "$([[ "$dangling" -eq 1 ]] && echo 0 || echo 1)"

# 1. get_default_branch skips the dangling origin/HEAD and reaches live metadata.
detected=$(get_default_branch 2>/dev/null)
print_result "get-default-branch-skips-dangling-origin-head" \
	"$([[ "$detected" == "main" ]] && echo 0 || echo 1)" "(got '${detected}')"

# 2. A stale cached default (e.g. repos.json) confirmed absent upstream switches
#    to the live default instead of refusing the worktree.
_resolve_live_default_after_refresh_failure develop >/dev/null 2>"${TEST_ROOT}/err.txt"
rc=$?
err=$(<"${TEST_ROOT}/err.txt")
print_result "stale-cached-default-uses-live-default" \
	"$([[ "$rc" -eq 0 && "${_WORKTREE_LIVE_DEFAULT_BRANCH:-}" == "main" && "$err" == *"no longer exists upstream"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} live='${_WORKTREE_LIVE_DEFAULT_BRANCH:-}' err='${err}')"

# 3. A refresh failure for a branch that still exists keeps the original refusal.
err=$(_resolve_live_default_after_refresh_failure main 2>&1 >/dev/null)
rc=$?
print_result "existing-branch-refresh-failure-still-refuses" \
	"$([[ "$rc" -ne 0 && "$err" == *"refusing stale worktree base"* && "$err" != *"base_branch_missing_on_remote"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 4. Confirmed absent but no live default resolvable: distinct reason.
saved_live=$(declare -f get_live_default_branch)
get_live_default_branch() { return 1; }
err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
rc=$?
eval "$saved_live"
print_result "unresolvable-live-default-names-missing-base" \
	"$([[ "$rc" -ne 0 && "$err" == *"base_branch_missing_on_remote"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 5. An unreachable origin is not confirmation of absence (offline runner).
git remote set-url origin "${TEST_ROOT}/missing.git"
err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
rc=$?
git remote set-url origin "$ORIGIN"
print_result "unreachable-origin-keeps-refusal" \
	"$([[ "$rc" -ne 0 && "$err" != *"base_branch_missing_on_remote"* && "$err" != *"no longer exists"* ]] && echo 0 || echo 1)" \
	"(rc=${rc} err='${err}')"

# 6. End-to-end base resolution with a dangling origin/HEAD resolves origin/main.
base=$(_resolve_worktree_base_ref "" 2>/dev/null)
rc=$?
print_result "resolve-worktree-base-ref-dangling-head" \
	"$([[ "$rc" -eq 0 && "$base" == "refs/remotes/origin/main" ]] && echo 0 || echo 1)" "(rc=${rc} base='${base}')"

# 6b. End-to-end with a stale cached default (repos.json/API cache naming the
#     deleted branch): the refresh fails, absence is confirmed, origin/main wins.
saved_default=$(declare -f get_default_branch)
get_default_branch() { printf 'develop\n'; return 0; }
base=$(_resolve_worktree_base_ref "" 2>/dev/null)
rc=$?
eval "$saved_default"
print_result "resolve-worktree-base-ref-stale-cached-default" \
	"$([[ "$rc" -eq 0 && "$base" == "refs/remotes/origin/main" ]] && echo 0 || echo 1)" "(rc=${rc} base='${base}')"

# 6c. GH#41208: a local refs/heads/origin/main (behind the remote) shadows the
#     short name. The resolved base must still create a worktree on the
#     remote-tracking commit, and explicit origin/* bases must not resolve to
#     the local shadow.
git commit --quiet --allow-empty -m second
git push --quiet origin HEAD:main
git fetch --quiet origin
git branch origin/main HEAD~1
remote_sha=$(git rev-parse refs/remotes/origin/main)
base=$(_resolve_worktree_base_ref "" 2>/dev/null)
git worktree add --quiet -b shadow-test "${TEST_ROOT}/wt-shadow" "$base" >/dev/null 2>&1
rc=$?
wt_sha=$(git -C "${TEST_ROOT}/wt-shadow" rev-parse HEAD 2>/dev/null)
print_result "shadowed-base-creates-worktree-on-remote-commit" \
	"$([[ "$rc" -eq 0 && "$wt_sha" == "$remote_sha" ]] && echo 0 || echo 1)" "(rc=${rc} base='${base}')"
explicit=$(_resolve_worktree_base_ref "origin/main" 2>/dev/null)
print_result "shadowed-explicit-base-resolves-remote-commit" \
	"$([[ "$explicit" == "$remote_sha" ]] && echo 0 || echo 1)" "(got '${explicit}')"

# 6c2. The creation-failure token is emitted only for a genuinely ambiguous
#      start point, never for an unambiguous one (other failure causes).
tagged=$(_cmd_add_report_shadowing_refs origin/main 2>&1)
untagged=$(_cmd_add_report_shadowing_refs refs/remotes/origin/main 2>&1)
print_result "shadow-token-only-for-ambiguous-start-point" \
	"$([[ "$tagged" == *"CANONICAL_REF_SHADOWED"* && -z "$untagged" ]] && echo 0 || echo 1)" \
	"(tagged='${tagged}' untagged='${untagged}')"

# 6d. Diagnostic names the shadow, its containment and the recovery action.
# shellcheck source=../canonical-shadow-refs.sh
source "${TEST_SCRIPTS_DIR}/canonical-shadow-refs.sh" || exit 1
report=$(csr_report_shadowing_refs "$CLONE" origin "[t]")
print_result "shadow-report-names-contained-ref" \
	"$([[ "$report" == *"CANONICAL_REF_SHADOWED"* && "$report" == *"ref=refs/heads/origin/main"* &&
		"$report" == *"status=contained"* && "$report" == *"remove-shadow-refs"* ]] && echo 0 || echo 1)" \
	"(report='${report}')"
git branch diverged-src HEAD
git -C "$CLONE" checkout --quiet diverged-src
git commit --quiet --allow-empty -m unique
git branch origin/feature HEAD
git tag origin/v1 HEAD
git checkout --quiet --detach refs/remotes/origin/main
listing=$(csr_list_shadowing_refs "$CLONE" origin)
print_result "shadow-list-classifies-untracked-and-tag" \
	"$([[ "$listing" == *$'refs/heads/origin/feature\t'*$'\tuntracked'* &&
		"$listing" == *$'refs/tags/origin/v1\t'*$'\ttag'* ]] && echo 0 || echo 1)" "(listing='${listing}')"

# 6e. Recovery removes only contained branches, audits first, refuses the rest.
RECOVERY_SCRIPTS="${TEST_ROOT}/scripts"
mkdir -p "$RECOVERY_SCRIPTS"
cat >"${RECOVERY_SCRIPTS}/audit-log-helper.sh" <<'SH'
#!/usr/bin/env bash
[[ "${1:-}" == verify ]] && exit 0
printf '%s\n' "$*" >>"${AUDIT_LOG_FILE:?}"
exit 0
SH
chmod +x "${RECOVERY_SCRIPTS}/audit-log-helper.sh"
crl_acquire() { mkdir "$1" 2>/dev/null; return $?; }
crl_release() { rmdir "$1" 2>/dev/null; return 0; }
export AIDEVOPS_CANONICAL_RECOVERY_AUDIT_FILE="${TEST_ROOT}/audit.log"
shadow_sha=$(git rev-parse refs/heads/origin/main)
# A symbolic shadow aimed at a real branch must never delete through to it.
git symbolic-ref refs/heads/origin/sym refs/heads/main
main_sha_before=$(git rev-parse refs/heads/main)
out=$(SCRIPT_DIR="$RECOVERY_SCRIPTS" csr_remove_contained_shadows "$CLONE" origin GH-41208 \
	"${TEST_ROOT}/recovery.lock" 2>&1)
rc=$?
audit=$(<"${TEST_ROOT}/audit.log")
print_result "shadow-recovery-removes-contained-refuses-others" \
	"$([[ "$rc" -ne 0 && "$out" == *"REMOVED: refs/heads/origin/main"* &&
		"$out" == *"REFUSED: refs/heads/origin/feature is untracked"* &&
		"$out" == *"REFUSED: refs/tags/origin/v1 is tag"* &&
		"$audit" == *"ref=refs/heads/origin/main"* && "$audit" == *"sha=${shadow_sha}"* &&
		"$audit" == *"upstream_merge="* && "$audit" == *"tracking_sha="* &&
		"$out" == *"REFUSED: refs/heads/origin/sym is symbolic"* ]] &&
		! git show-ref --verify --quiet refs/heads/origin/main &&
		git show-ref --verify --quiet refs/heads/origin/feature &&
		[[ "$(git rev-parse refs/heads/main)" == "$main_sha_before" ]] &&
		git show-ref --verify --quiet refs/tags/origin/v1 && echo 0 || echo 1)" "(rc=${rc} out='${out}')"
git symbolic-ref --delete refs/heads/origin/sym
git branch -D --quiet origin/feature
git tag -d origin/v1 >/dev/null
git checkout --quiet main 2>/dev/null || git checkout --quiet -B main refs/remotes/origin/main

# 7. Dispatch names the repo-wide cause rather than a generic precreate failure.
pulse_stats_increment() { return 0; }
_dlw_pre_runtime_failure() {
	_DLW_LAST_PRE_RUNTIME_FAILURE="$3"
	STUB_REQUESTED_RC="${4:-}"
	return 0
}
launch_script="${TEST_SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh"
eval "$(grep -E '^DLW_(LIVE_OWNER_REFUSED|BASE_BRANCH_MISSING|CANONICAL_REF_SHADOWED)_REASON=' "$launch_script")"
eval "$(awk '/^_dlw_(report_precreate_failure|tag_base_branch_missing)\(\) \{/,/^}$/ { print }' "$launch_script")"
_DLW_PRECREATE_FAILURE_REASON=""
_dlw_tag_base_branch_missing "Error: could not refresh origin/develop; refusing stale worktree base"
tag_generic="${_DLW_PRECREATE_FAILURE_REASON}"
saved_live=$(declare -f get_live_default_branch)
get_live_default_branch() { return 1; }
helper_err=$(_resolve_live_default_after_refresh_failure develop 2>&1 >/dev/null)
eval "$saved_live"
_dlw_tag_base_branch_missing "$helper_err"
print_result "dispatch-tags-helper-base-branch-token" \
	"$([[ -z "$tag_generic" && "$_DLW_PRECREATE_FAILURE_REASON" == "base_branch_missing_on_remote" ]] && echo 0 || echo 1)" \
	"(generic='${tag_generic}' tagged='${_DLW_PRECREATE_FAILURE_REASON}')"
_DLW_LAST_PRE_RUNTIME_FAILURE=""
STUB_REQUESTED_RC=""
_dlw_report_precreate_failure 40916 "o/r"
print_result "dispatch-reports-base-branch-missing" \
	"$([[ "$STUB_REQUESTED_RC" == "2" && "$_DLW_LAST_PRE_RUNTIME_FAILURE" == "base_branch_missing_on_remote" ]] &&
		grep -q 'BASE_BRANCH_MISSING_ON_REMOTE issue=#40916' "$LOGFILE" && echo 0 || echo 1)" \
	"(requested_rc=${STUB_REQUESTED_RC} reason='${_DLW_LAST_PRE_RUNTIME_FAILURE}')"

# GH#41208: shadowing refs get the repo-wide reason, logged once per repo.
_DLW_PRECREATE_FAILURE_REASON=""
_dlw_tag_base_branch_missing "fatal: ambiguous object name: 'origin/main'
[worktree-helper] CANONICAL_REF_SHADOWED repo=/r ref=refs/heads/origin/main"
_dlw_report_precreate_failure 1 "o/r"
_DLW_PRECREATE_FAILURE_REASON="canonical_ref_shadowed"
_dlw_report_precreate_failure 2 "o/r"
shadow_lines=$(grep -c 'CANONICAL_REF_SHADOWED issue=' "$LOGFILE")
print_result "dispatch-reports-shadowed-refs-once-per-repo" \
	"$([[ "$_DLW_LAST_PRE_RUNTIME_FAILURE" == "canonical_ref_shadowed" && "$shadow_lines" == "1" ]] && echo 0 || echo 1)" \
	"(reason='${_DLW_LAST_PRE_RUNTIME_FAILURE}' lines=${shadow_lines})"
# shellcheck source=../worker-lifecycle-common-escalation-gate.sh
source "${TEST_SCRIPTS_DIR}/worker-lifecycle-common-escalation-gate.sh" >/dev/null 2>&1 || true
print_result "shadowed-refs-excluded-from-per-issue-fast-fail" \
	"$(_worker_failure_reason_is_launch_preflight "worker_launch_rc_2:canonical_ref_shadowed" && echo 0 || echo 1)"

# --- GH#41243: remaining short origin/<branch> consumers ----------------------
# A stray local branch named origin/main (behind the remote-tracking ref) makes
# the short name `origin/main` ambiguous: `symbolic-ref --short` prints
# `remotes/origin/main` and a bare `origin/main` revision resolves the local
# shadow. Each converted consumer must still resolve the remote-tracking state.
ORIGIN2="${TEST_ROOT}/origin2.git"
SHADOW="${TEST_ROOT}/shadow"
git init --quiet --bare --initial-branch=main "$ORIGIN2"
git clone --quiet "$ORIGIN2" "$SHADOW" 2>/dev/null
cd "$SHADOW" || exit 1
git checkout --quiet -b main 2>/dev/null
printf 'base\n' >TODO.md
git add TODO.md
git commit --quiet -m base
SHADOW_BASE_SHA=$(git rev-parse HEAD)
git push --quiet origin HEAD:main
git checkout --quiet -b feature
printf 'feature\n' >TODO.md
git commit --quiet -am feature
git checkout --quiet main
printf 'main change\n' >TODO.md
printf 'tip\n' >tip-only.txt
git add tip-only.txt
git commit --quiet -am "main change"
git push --quiet origin main
git fetch --quiet origin
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
git worktree add --quiet "${TEST_ROOT}/shadow-wt" feature
git update-ref refs/heads/origin/main "$SHADOW_BASE_SHA"

shadow_tip=$(git rev-parse refs/remotes/origin/main)
resolved_short=$(git rev-parse origin/main 2>/dev/null)
print_result "fixture-local-origin-main-shadows-short-name" \
	"$([[ "$resolved_short" == "$SHADOW_BASE_SHA" && "$shadow_tip" != "$SHADOW_BASE_SHA" ]] && echo 0 || echo 1)" \
	"(short='${resolved_short}' tracking='${shadow_tip}')"

# Extract one function body from a script without sourcing its dependencies.
extract_fn() {
	local file="$1" name="$2"
	awk -v pat="^${name}\\\\(\\\\) \\\\{" '$0 ~ pat { p = 1 } p { print } p && /^}$/ { exit }' "$file"
	return 0
}

# 8. Large-file gate freshness check names the real default branch.
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/pulse-dispatch-large-file-gate.sh" _large_file_gate_repo_matches_remote_default)"
_large_file_gate_targets_match_remote_default() { return 1; }
_large_file_gate_repo_matches_remote_default "$SHADOW" ""
rc=$?
print_result "large-file-gate-default-branch-ignores-shadow" \
	"$([[ "$rc" -eq 0 ]] && echo 0 || echo 1)" "(rc=${rc})"

# 9. Cleanup job records carry the plain default branch, not remotes/origin/*.
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/pulse-cleanup-progress.sh" _pc_progress_repo_jobs)"
jobs_out=$(_pc_progress_repo_jobs "$SHADOW" 2>/dev/null)
orphan_main=$(jq -sr '[.[] | select(.[0] == "orphan")][0][5] // ""' <<<"$jobs_out" 2>/dev/null)
print_result "cleanup-progress-default-branch-ignores-shadow" \
	"$([[ "$orphan_main" == "main" ]] && echo 0 || echo 1)" "(got '${orphan_main}')"

# 10. Dirty-PR sweep resolves the default branch and measures the conflict
#     against the remote-tracking tip (the shadow predates the TODO.md conflict).
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/pulse-dirty-pr-sweep.sh" _dps_get_default_branch)"
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/pulse-dirty-pr-sweep.sh" _dps_conflicting_files)"
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/pulse-dirty-pr-sweep.sh" _dps_consider_rebase)"
_DIRTY_ACTION_REBASE="rebase"
DIRTY_PR_REBASE_PLANNING_MAX_AGE=100000
_dps_log() { return 0; }
dps_branch=$(_dps_get_default_branch "$SHADOW" 2>/dev/null)
print_result "dirty-pr-sweep-default-branch-ignores-shadow" \
	"$([[ "$dps_branch" == "main" ]] && echo 0 || echo 1)" "(got '${dps_branch}')"
dps_action=$(_dps_consider_rebase 10 1 0 "$SHADOW" feature 2>/dev/null)
print_result "dirty-pr-sweep-conflict-uses-remote-tracking-base" \
	"$([[ "$dps_action" == "rebase|planning-only-conflict" ]] && echo 0 || echo 1)" "(got '${dps_action}')"

# 11. Worker output guard counts commits beyond the remote-tracking tip, not the
#     stale shadow (HEAD equals the tip, so the count is 0; the shadow says 1).
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/headless-runtime-worker-output.sh" _hrw_resolve_default_branch)"
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/headless-runtime-worker-output.sh" _hrw_worker_base_commit_state)"
_HRW_GIT_HEAD="HEAD"
hrw_state=$(_hrw_worker_base_commit_state "$SHADOW" 2>/dev/null)
print_result "worker-output-base-commit-count-ignores-shadow" \
	"$([[ "$hrw_state" == "main|0" ]] && echo 0 || echo 1)" "(got '${hrw_state}')"

# 12. PR base resolution from origin/HEAD yields the plain branch name.
unset AIDEVOPS_PR_BASE_BRANCH WORKER_PR_BASE_BRANCH DISPATCH_REPO_PR_BASE_BRANCH
# shellcheck source=../shared-pr-base.sh
source "${TEST_SCRIPTS_DIR}/shared-pr-base.sh" || exit 1
pr_base=$(aidevops_pr_base_resolve "" "$SHADOW" 2>/dev/null)
print_result "pr-base-origin-head-ignores-shadow" \
	"$([[ "$pr_base" == "main origin-head" ]] && echo 0 || echo 1)" "(got '${pr_base}')"

# 13. Watchdog WIP-push base is the full remote-tracking ref.
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/worker-activity-watchdog.sh" _wip_push_base_ref)"
wip_base=$(_wip_push_base_ref "$SHADOW" 2>/dev/null)
wip_ahead=$(git rev-list --count "${wip_base}..HEAD" 2>/dev/null)
print_result "watchdog-wip-base-ignores-shadow" \
	"$([[ "$wip_base" == "refs/remotes/origin/main" && "$wip_ahead" == "0" ]] && echo 0 || echo 1)" \
	"(base='${wip_base}' ahead='${wip_ahead}')"

# 14. Brief Files Scope check reads the default branch, with or without origin/HEAD.
# shellcheck source=../pre-dispatch-validator-lib-brief-scope.sh
source "${TEST_SCRIPTS_DIR}/pre-dispatch-validator-lib-brief-scope.sh" || exit 1
set +e
scope_body=$'### Files Scope\n\n- `tip-only.txt`\n'
scope_missing=$(_brief_files_scope_missing_paths "$scope_body" "$SHADOW" 2>/dev/null)
print_result "brief-scope-origin-head-ignores-shadow" \
	"$([[ -z "$scope_missing" ]] && echo 0 || echo 1)" "(missing='${scope_missing}')"
git symbolic-ref --delete refs/remotes/origin/HEAD
scope_missing=$(_brief_files_scope_missing_paths "$scope_body" "$SHADOW" 2>/dev/null)
git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
print_result "brief-scope-fallback-ignores-shadow" \
	"$([[ -z "$scope_missing" ]] && echo 0 || echo 1)" "(missing='${scope_missing}')"

# 15. Archive provenance and recovery attribution record the plain branch name.
eval "$(extract_fn "${TEST_SCRIPTS_DIR}/worktree-archive-helper.sh" resolve_default_branch)"
archive_default_result=$(resolve_default_branch "$SHADOW" "fallback" 2>/dev/null)
print_result "archive-default-branch-ignores-shadow" \
	"$([[ "$archive_default_result" == "main" ]] && echo 0 || echo 1)" "(got '${archive_default_result}')"
attribution_result=$(PYTHONPATH="$TEST_SCRIPTS_DIR" python3 -c '
import sys
from pathlib import Path
import worktree_recovery_producer as p
repo, base = p.attribution(Path(sys.argv[1]), {"common": sys.argv[2]})
print(base)
' "$SHADOW" "${SHADOW}/.git" 2>/dev/null)
print_result "recovery-attribution-ignores-shadow" \
	"$([[ "$attribution_result" == "main" ]] && echo 0 || echo 1)" "(got '${attribution_result}')"

# 16. repair-upstream compares and sets the full remote-tracking refname.
#     The helper's branch-policy resolver is covered by GH#41208, so run the
#     helper end to end without the shadow, then pin the git semantics it relies
#     on with the shadow present.
printf '{"initialized_repos":[{"path":"%s","slug":"owner/repo"}]}\n' "$SHADOW" >"$REPOS_JSON"
recovery_helper="${TEST_SCRIPTS_DIR}/canonical-recovery-helper.sh"
git update-ref -d refs/heads/origin/main
git branch --unset-upstream main
repair_out=$(bash "$recovery_helper" repair-upstream --repo "$SHADOW" --issue 41243 \
	--confirm REPAIR_CANONICAL_UPSTREAM 2>&1)
repair_remote=$(git config branch.main.remote)
repair_merge=$(git config branch.main.merge)
print_result "repair-upstream-sets-remote-tracking-upstream" \
	"$([[ "$repair_out" == *"REPAIRED: main"* && "$repair_remote" == "origin" && "$repair_merge" == "refs/heads/main" ]] && echo 0 || echo 1)" \
	"(remote='${repair_remote}' merge='${repair_merge}' out='${repair_out}')"
repair_again=$(bash "$recovery_helper" repair-upstream --repo "$SHADOW" --issue 41243 \
	--confirm REPAIR_CANONICAL_UPSTREAM 2>&1)
print_result "repair-upstream-recognises-existing-upstream" \
	"$([[ "$repair_again" == *"VERIFIED: main already tracks"* ]] && echo 0 || echo 1)" "(out='${repair_again}')"
git update-ref refs/heads/origin/main "$SHADOW_BASE_SHA"
full_upstream=$(git rev-parse --symbolic-full-name '@{u}' 2>/dev/null)
abbrev_upstream=$(git rev-parse --abbrev-ref '@{u}' 2>/dev/null)
print_result "shadow-upstream-full-name-stays-remote-tracking" \
	"$([[ "$full_upstream" == "refs/remotes/origin/main" && "$abbrev_upstream" == "remotes/origin/main" ]] && echo 0 || echo 1)" \
	"(full='${full_upstream}' abbrev='${abbrev_upstream}')"
git branch --unset-upstream main
git branch --quiet --set-upstream-to=refs/remotes/origin/main main
full_set_rc=$?
git branch --unset-upstream main
git branch --quiet --set-upstream-to=origin/main main 2>/dev/null
short_set_rc=$?
git branch --quiet --set-upstream-to=refs/remotes/origin/main main
print_result "set-upstream-full-refname-bypasses-shadow" \
	"$([[ "$full_set_rc" -eq 0 && "$short_set_rc" -ne 0 ]] && echo 0 || echo 1)" \
	"(full_rc=${full_set_rc} short_rc=${short_set_rc})"

printf '\nTests run: %s, failed: %s\n' "$TESTS_RUN" "$TESTS_FAILED"
[[ "$TESTS_FAILED" -eq 0 ]] || exit 1
exit 0
