#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# Sealed-generation recovery and rejected-head fence tests (split from test-precreation-failure-skip.sh).
# Sourced by test-precreation-failure-skip.sh; shares its sandbox, stubs and counters.

test_sealed_generation_recovery() (
	# Real Git state with only lifecycle classification, GitHub and the guarded
	# removal boundary stubbed. Never touch the runner's registries or caches.
	local sandbox="${TMP}/sealed-recovery" repo_slug="owner/repo" rc=0
	mkdir -p "$sandbox/helpers" "$sandbox/repo" || return 1
	local SCRIPT_DIR="$sandbox/helpers"
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="$sandbox/holds"
	local LOGFILE="$sandbox/diagnostic.log" reuse_class="sealed" removal_allowed=1
	local PATH="$SCRIPT_DIR:$PATH"
	export PATH SEALED_TEST_PRS='[[]]' SEALED_TEST_UPSTREAM_PRS='[[]]' SEALED_TEST_CLOSED='[[]]'
	# The lifecycle PR lookup invokes gh as a process, not a shell function.
	cat >"$SCRIPT_DIR/gh" <<'SEALED_GH'
#!/usr/bin/env bash
case "$*" in
"api repos/owner/repo") printf '%s\n' '{"fork":true,"parent":{"full_name":"owner/upstream"},"source":{"full_name":"owner/upstream"}}' ;;
"api --paginate --slurp repos/owner/repo/pulls?state=open&per_page=100") printf '%s\n' "$SEALED_TEST_PRS" ;;
"api --paginate --slurp repos/owner/upstream/pulls?state=open&per_page=100") printf '%s\n' "$SEALED_TEST_UPSTREAM_PRS" ;;
"api --paginate --slurp repos/owner/"*"/pulls?state=closed&head=owner:"*"&per_page=100") printf '%s\n' "$SEALED_TEST_CLOSED" ;;
*) exit 1 ;;
esac
SEALED_GH
	chmod +x "$SCRIPT_DIR/gh"
	# Earlier cases deliberately replace these functions. Restore only the
	# production entry points exercised here, following the lease fixture above.
	eval "$(awk '/^_dlw_precreate_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-launch-worktree.sh")"
	eval "$(awk '/^dispatch_with_dedup\(\) \{/,/^}$/ { print } /^_release_dispatch_claim_on_abort\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-core.sh")"
	git() { command -p git "$@"; return $?; }
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf '%s\n' "$reuse_class"; return 0; }
	git -C "$sandbox/repo" init -q || return 1
	local tree="" initial="" ahead=""
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	initial=$(printf 'initial\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/gh37806 "$sandbox/sealed" "$initial" || return 1
	# Removal spy also emulates the helper's process/ownership safety refusal.
	export SEALED_TEST_CALLS="$sandbox/calls" SEALED_TEST_REMOVE_ALLOWED="$removal_allowed"
	cat >"$SCRIPT_DIR/worktree-helper.sh" <<'SEALED_HELPER'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$SEALED_TEST_CALLS"
if [[ "$1" == remove ]]; then
	[[ "$SEALED_TEST_REMOVE_ALLOWED" == 1 ]] || exit 1
	command -p git -C "$2" worktree remove "$2" || exit 1
	printf '{"status":"retired"}\n'
else
	mkdir -p "$STUB_WT_SUCCESS_PATH"
	printf 'Created worktree at %s\n' "$STUB_WT_SUCCESS_PATH"
fi
SEALED_HELPER
	chmod +x "$SCRIPT_DIR/worktree-helper.sh"
	# A clean empty generation is retired and fresh creation happens in the
	# same precreation invocation, rather than returning a reuse refusal.
	_dlw_restore_worktree_deps() { return 0; }
	export STUB_WT_SUCCESS_PATH="$sandbox/fresh"
	_dlw_precreate_worktree 37806 "$sandbox/repo" || return 1
	[[ ! -d "$sandbox/sealed" && "$_DLW_WORKTREE_PATH" == "$sandbox/fresh" ]] || return 1
	[[ "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove add ' ]] || return 1
	# GH#41335: ignored OpenCode plugin artifacts are runtime noise, not work.
	# Untracked entries and any other ignored path must still hold as dirty.
	git -C "$sandbox/repo" worktree add -q -b feature/opencode-gh37806 "$sandbox/opencode" "$initial" || return 1
	mkdir -p "$sandbox/opencode/.opencode/node_modules/pkg" "$sandbox/opencode/.opencode/plugin" || return 1
	printf '*\n!plugin/\n!plugin/**\n' >"$sandbox/opencode/.opencode/.gitignore"
	printf '{}\n' >"$sandbox/opencode/.opencode/package.json"
	printf '{}\n' >"$sandbox/opencode/.opencode/package-lock.json"
	printf 'lock\n' >"$sandbox/opencode/.opencode/bun.lock"
	printf 'module\n' >"$sandbox/opencode/.opencode/node_modules/pkg/index.js"
	local opencode_status=""
	opencode_status=$(git -C "$sandbox/opencode" status --porcelain --ignored --untracked-files=all) || return 1
	[[ "$opencode_status" == *'!! .opencode/node_modules/pkg/index.js'* ]] || return 1
	: >"$SEALED_TEST_CALLS"
	printf 'work\n' >"$sandbox/opencode/.opencode/plugin/x.ts"
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/opencode" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/opencode/.opencode/plugin/x.ts"
	printf 'other\n' >"$sandbox/opencode/.opencode/other.txt"
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/opencode" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/opencode/.opencode/other.txt"
	# A bare file named node_modules is not the dependency directory, and
	# untracked entries never qualify; an empty ignored directory does.
	_dlw_is_ignored_runtime_artifact '!! .opencode/node_modules' && return 1
	_dlw_is_ignored_runtime_artifact '?? .opencode/package.json' && return 1
	_dlw_is_ignored_runtime_artifact '!! .opencode/node_modules/' || return 1
	_dlw_retire_empty_sealed "$sandbox/opencode" feature/opencode-gh37806 "$repo_slug" || return 1
	[[ ! -d "$sandbox/opencode" && "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove ' ]] || return 1
	# GH#41350: regenerable ignored dependency/build caches are noise; untracked
	# entries, bare files and other ignored paths (.env*) stay dirty.
	local noise=""
	for noise in '!! node_modules/' '!! packages/x/node_modules/' '!! apps/web/node_modules/pkg/index.js' \
		'!! .turbo/' '!! apps/web/.next/' '!! apps/extension/.wxt/' '!! apps/web/.source/' \
		'!! apps/web/playwright-report/' '!! apps/web/test-results/' '!! .husky/_/'; do
		_dlw_is_ignored_runtime_artifact "$noise" || return 1
	done
	for noise in '?? node_modules/' '?? packages/x/node_modules/' '!! node_modules' '!! .env.local' \
		'!! src/not_node_modules/' '!! .husky/pre-commit' '!! scratch/output.txt'; do
		_dlw_is_ignored_runtime_artifact "$noise" && return 1
	done
	# A merged PR's exact HEAD is published even though a squash merge leaves
	# the branch ahead of the default. Only a provable exact match retires it.
	local merged=""
	merged=$(printf 'merged\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/merged-gh37806 "$sandbox/merged" "$merged" || return 1
	printf 'node_modules/\n.env.local\n' >>"$sandbox/repo/.git/info/exclude" || return 1
	mkdir -p "$sandbox/merged/node_modules/pkg" "$sandbox/merged/packages/x/node_modules" || return 1
	printf 'module\n' >"$sandbox/merged/node_modules/pkg/index.js"
	printf 'module\n' >"$sandbox/merged/packages/x/node_modules/index.js"
	: >"$SEALED_TEST_CALLS"
	local merged_pr="[[{\"merged_at\":\"2026-01-01T00:00:00Z\",\"head\":{\"sha\":\"$merged\",\"ref\":\"feature/merged-gh37806\",\"repo\":{\"full_name\":\"owner/repo\"}}}]]"
	# Lookup failure, no PR, unmerged closed PR, other SHA, other head repo: hold.
	SEALED_TEST_CLOSED='invalid'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED='[[]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"merged_at\":\"2026-01-01T00:00:00Z\"/\"merged_at\":null}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"sha\":\"$merged\"/\"sha\":\"other\"}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_CLOSED="${merged_pr/\"full_name\":\"owner\/repo\"/\"full_name\":\"other\/repo\"}"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == unpublished_commits && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	# An ignored non-cache file keeps even a merged tree dirty.
	SEALED_TEST_CLOSED="$merged_pr"
	printf 'SECRET=x\n' >"$sandbox/merged/.env.local"
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	rm "$sandbox/merged/.env.local"
	# An open PR still protects a merged-head tree (existing check follows).
	SEALED_TEST_PRS='[[{"head":{"sha":"other","ref":"feature/merged-gh37806","repo":{"full_name":"owner/repo"}}}]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && -d "$sandbox/merged" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_PRS='[[]]'
	_dlw_retire_empty_sealed "$sandbox/merged" feature/merged-gh37806 "$repo_slug" || return 1
	[[ ! -d "$sandbox/merged" && "$(tr '\n' ' ' <"$SEALED_TEST_CALLS")" == 'remove ' ]] || return 1
	grep -q 'reason=retired_merged_head' "$LOGFILE" || return 1
	SEALED_TEST_CLOSED='[[]]'
	# Recreate a sealed checkpoint with a real unpublished commit.
	ahead=$(printf 'checkpoint\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	# Git retains missing worktrees. They must not poison another tree's hold.
	git -C "$sandbox/repo" worktree add -q -b feature/missing-gh37806 "$sandbox/missing" "$initial" || return 1
	mv "$sandbox/missing" "$sandbox/moved" || return 1
	git -C "$sandbox/repo" worktree add -q -b feature/checkpoint-gh37806 "$sandbox/checkpoint" "$ahead" || return 1
	: >"$SEALED_TEST_CALLS"
	_dlw_precreate_worktree 37806 "$sandbox/repo" && return 1
	[[ "$_DLW_PRECREATE_FAILURE_REASON" == worktree_reuse_sealed_generation && -d "$sandbox/checkpoint" && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	# Direct dispatch must skip before metadata/dedup can claim or spend a slot.
	_dispatch_load_and_validate_metadata() { return 99; }
	dispatch_with_dedup 37806 "$repo_slug" title issue user "$sandbox/repo" prompt || rc=$?
	[[ "$rc" == 1 ]] || return 1
	# The deterministic pre-publication abort releases its exact claim without
	# requiring a queued-ownership rollback that never occurred.
	local _claim_comment_id=123
	_rollback_prelaunch_ownership() { return 1; }
	gh() { printf '%s\n' "$*" >>"$sandbox/gh-calls"; return 0; }
	_release_dispatch_claim_on_abort 37806 "$repo_slug" user worker_launch_rc_2:worktree_reuse_sealed_generation || return 1
	[[ -z "$_claim_comment_id" ]] || return 1
	grep -q -- '--method DELETE' "$sandbox/gh-calls" || return 1
	# Normal default-branch traffic cannot re-arm the same ahead checkpoint.
	local unrelated=""
	unrelated=$(printf 'unrelated\n' | GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$unrelated" || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	# Advancing the default to include the checkpoint invalidates the hold.
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$ahead" || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" && return 1
	# Dirty and ignored files are never auto-removed; only the sentinel may be
	# ignored. Clearing dirt wakes the candidate without a time-based retry.
	printf 'valuable\n' >"$sandbox/checkpoint/untracked"
	_dlw_select_issue_worktree "$sandbox/repo" 37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == dirty && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" || return 1
	rm "$sandbox/checkpoint/untracked"
	_dlw_sealed_hold_active "$sandbox/repo" 37806 "$repo_slug" && return 1
	# A live owner/process (guard refusal) and an open PR both preserve source.
	SEALED_TEST_PRS='[[{"head":{"sha":"other","ref":"feature/checkpoint-gh37806","repo":{"full_name":"owner/repo"}}}]]'
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_PRS='[[]]'
	SEALED_TEST_UPSTREAM_PRS="[[{\"head\":{\"sha\":\"$ahead\",\"ref\":\"another-name\"}}]]"
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == open_pr && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_UPSTREAM_PRS='invalid'
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ "$_DLW_SEALED_REASON" == evidence_unavailable && ! -s "$SEALED_TEST_CALLS" ]] || return 1
	SEALED_TEST_UPSTREAM_PRS='[[]]' SEALED_TEST_REMOVE_ALLOWED=0
	_dlw_retire_empty_sealed "$sandbox/checkpoint" feature/checkpoint-gh37806 "$repo_slug" && return 1
	[[ -d "$sandbox/checkpoint" && "$_DLW_SEALED_REASON" == guarded_retirement_refused ]] || return 1
	# A silent classification failure alongside a sealed candidate still logs.
	git -C "$sandbox/repo" worktree add -q -b feature/unknown-gh37806 "$sandbox/unknown" "$initial" || return 1
	_dlw_classify_reuse_candidate() {
		local path="$1"
		[[ "$path" != "$sandbox/unknown" ]] || return 1
		printf 'sealed\n'
		return 0
	}
	_dlw_select_issue_worktree "$sandbox/repo" 37806 "$repo_slug" && return 1
	[[ "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	grep -q 'worktree_reuse_evidence_unavailable.*sealed=1 unavailable=1' "$LOGFILE" || return 1
	local sealed_log=""
	sealed_log=$(grep 'path_class=sealed_issue_generation' "$LOGFILE" || true)
	[[ "$sealed_log" != *"$sandbox"* ]] || return 1
	return 0
)
if test_sealed_generation_recovery; then
	pass "sealed empty generation retires and creates fresh; unpublished/dirty checkpoints hold before claim and deterministic refusal releases claim"
else
	fail "sealed generation recovery and state-aware preclaim hold"
fi

test_sealed_evidence_fences() (
	local stored_record='{"task":{"issue":"99","repo":"owner/repo"}}' python_rc=0
	local legacy_branch='feature/gh37806'
	python3() { printf '%s\n' "$stored_record"; return "$python_rc"; }
	git() { printf '%s\n' "$legacy_branch"; return 0; }
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	stored_record='{"task":{"issue":"37806","repo":"other/repo"}}'
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	stored_record='{"task":{"issue":"37806","repo":"owner/repo"}}'
	[[ "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" == sealed ]] || return 1
	python_rc=3
	[[ "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" == sealed ]] || return 1
	legacy_branch='feature/gh37806-other-task'
	[[ -z "$(_dlw_classify_sealed_candidate /fixture 37806 owner/repo)" ]] || return 1
	# A clean snapshot after a dirty refusal must not acquire a permanent hold.
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="${TMP}/sealed-fences"
	local LOGFILE="${TMP}/sealed-fences.log" snapshot_value=clean file=""
	_dlw_sealed_snapshot() { printf '%s\n' "$snapshot_value"; return 0; }
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty && return 1
	file=$(_dlw_sealed_hold_file 37806 owner/repo)
	[[ ! -e "$file" ]] || return 1
	snapshot_value=dirty
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty || return 1
	_dlw_sealed_hold_record /fixture 37806 owner/repo dirty dirty || return 1
	[[ "$(wc -l <"$LOGFILE" | tr -d ' ')" == 1 ]] || return 1
	_dlw_sealed_hold_active /fixture 37806 owner/repo || return 1
	snapshot_value=clean
	_dlw_sealed_hold_active /fixture 37806 owner/repo && return 1
	# Missing origin/HEAD is cacheable evidence, never permission for removal.
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	git() {
		local operation="${3:-}"
		case "$operation" in
		worktree) printf 'worktree %s\nHEAD abc\nbranch refs/heads/feature/gh37806\n' "$TMP" ;;
		rev-parse) [[ "${4:-}" != --verify ]] || return 1; printf 'abc\n' ;;
		status) printf '?? valuable\n' ;;
		-c) [[ "${5:-}" == status ]] || return 1; printf '?? valuable\n' ;;
		hash-object) command -p git hash-object --stdin; return $? ;;
		*) return 1 ;;
		esac
		return 0
	}
	_dlw_classify_reuse_candidate() { printf 'sealed\n'; return 0; }
	[[ -n "$(_dlw_sealed_snapshot /fixture 37806 owner/repo)" ]] || return 1
	# A failed or partial enumeration is not proof that no generation exists.
	eval "$(awk '/^_dlw_select_issue_worktree\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh")"
	local partial_output="" selection_rc=0
	git() { printf '%s' "$partial_output"; return 1; }
	_dlw_select_issue_worktree /fixture 37806 owner/repo || selection_rc=$?
	[[ "$selection_rc" == 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_evidence_unavailable ]] || return 1
	partial_output=$'worktree /fixture\nbranch refs/heads/feature/gh37806\n'
	selection_rc=0
	_dlw_select_issue_worktree /fixture 37806 owner/repo || selection_rc=$?
	[[ "$selection_rc" == 2 && -z "$_DLW_REUSE_PATH" ]] || return 1
	return 0
)
if test_sealed_evidence_fences; then
	pass "sealed identity, refusal/snapshot race, diagnostic dedup and missing-default evidence fences"
else
	fail "sealed identity and snapshot evidence fences"
fi

test_rejected_head_reuse_fence() (
	# GH#38355: real Git state; only GitHub and lifecycle classification are stubbed.
	local sandbox="${TMP}/rejected-head" repo_slug="owner/repo" tree="" initial="" rejected="" extra=""
	local branch="feature/auto-20261010-095500-gh38355" rc=0
	local LOGFILE="$sandbox/diagnostic.log" GH_CALLS="$sandbox/gh-calls"
	mkdir -p "$sandbox/repo" || return 1
	unset -f git # the file-level git stub would hide real repository state
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'legacy\n'; return 0; }
	local pr_state="closed" merged_at="null" pr_sha="" gh_rc=0
	gh() {
		printf '%s\n' "$*" >>"$GH_CALLS"
		[[ "$gh_rc" -eq 0 ]] || return "$gh_rc"
		printf '[{"number":905,"state":"%s","merged_at":%s,"head":{"ref":"%s","sha":"%s","repo":{"full_name":"owner/repo"}}}]\n' \
			"$pr_state" "$merged_at" "$branch" "$pr_sha"
		return 0
	}
	git -C "$sandbox/repo" init -q || return 1
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	initial=$(printf 'initial\n' | git -C "$sandbox/repo" commit-tree "$tree") || return 1
	rejected=$(printf 'rejected checkpoint\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/wt" "$rejected" || return 1
	pr_sha="$rejected"
	# A maintainer-closed, unmerged draft at the exact head is skipped, not reset.
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#38355 pr=#905 class=legacy action=fresh_branch_from_default' "$LOGFILE" || return 1
	[[ "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	grep -q "pulls?state=all&head=owner:${branch}" "$GH_CALLS" || return 1
	# Later local commits on the rejected head are still rejected, and preserved.
	extra=$(printf 'resumed\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$rejected") || return 1
	git -C "$sandbox/wt" reset -q --hard "$extra" || return 1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$extra" ]] || return 1
	# An open PR, a merged PR, no PR or unreadable evidence keeps same-runner resume.
	local case_state="" case_merged="" case_rc=""
	for case_state in open:null:0 closed:'"2026-10-11T00:00:00Z"':0 none:null:0 closed:null:1; do
		IFS=: read -r pr_state case_merged case_rc <<<"$case_state"
		merged_at="$case_merged" gh_rc="$case_rc"
		[[ "$pr_state" != none ]] || pr_sha="0000000000000000000000000000000000000000"
		rc=0
		_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
		[[ "$rc" -eq 0 && "$_DLW_REUSE_PATH" == "$sandbox/wt" ]] || return 1
	done
	grep -q 'reuse_rejected_head_unverified' "$LOGFILE" || return 1
	# Zero-ahead trees restart from the default anyway and spend no rejected-head
	# read. The exact-head delivery lookup (GH#41499) still runs: a receipt-free
	# merged zero-ahead head must start fresh (GH#41692).
	git -C "$sandbox/wt" reset -q --hard "$initial" || return 1
	: >"$GH_CALLS"
	pr_state="closed" merged_at="null" pr_sha="$initial" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 38355 "$repo_slug" || rc=$?
	[[ "$rc" -eq 0 ]] || return 1
	! grep -q 'pulls?state=all&head=' "$GH_CALLS" || return 1
	return 0
)
if test_rejected_head_reuse_fence; then
	pass "closed unmerged PR head is never resumed; open/merged/no-PR/unverified keep same-runner resume"
else
	fail "rejected-head reuse fence (GH#38355)"
fi

test_sealed_rejected_head_skips_hold() (
	# GH#42448: a sealed dirty/unpublished generation on a closed-unmerged PR head
	# must be skipped (preserved intact) so dispatch starts a fresh branch instead
	# of recording a 24h sealed hold.
	local sandbox="${TMP}/sealed-rejected-head" repo_slug="owner/repo" tree="" initial="" rejected=""
	local branch="feature/auto-20261210-054500-gh42448" rc=0 hold_file=""
	local LOGFILE="$sandbox/diagnostic.log" GH_CALLS="$sandbox/gh-calls"
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="$sandbox/holds"
	mkdir -p "$sandbox/repo" || return 1
	unset -f git
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-worker-systemd.sh"
	_dlw_classify_reuse_candidate() { printf 'sealed\n'; return 0; }
	_dlw_head_is_merged_pr() { return 1; }
	local pr_state="closed" merged_at="null" pr_sha="" gh_rc=0
	gh() {
		printf '%s\n' "$*" >>"$GH_CALLS"
		[[ "$gh_rc" -eq 0 ]] || return "$gh_rc"
		printf '[{"number":906,"state":"%s","merged_at":%s,"head":{"ref":"%s","sha":"%s","repo":{"full_name":"owner/repo"}}}]\n' \
			"$pr_state" "$merged_at" "$branch" "$pr_sha"
		return 0
	}
	git -C "$sandbox/repo" init -q || return 1
	tree=$(git -C "$sandbox/repo" mktree </dev/null) || return 1
	local -x GIT_AUTHOR_NAME=Test GIT_AUTHOR_EMAIL=test@example.invalid GIT_COMMITTER_NAME=Test GIT_COMMITTER_EMAIL=test@example.invalid
	initial=$(printf 'initial\n' | git -C "$sandbox/repo" commit-tree "$tree") || return 1
	rejected=$(printf 'conflict route closed head\n' | git -C "$sandbox/repo" commit-tree "$tree" -p "$initial") || return 1
	git -C "$sandbox/repo" update-ref refs/remotes/origin/main "$initial" || return 1
	git -C "$sandbox/repo" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || return 1
	git -C "$sandbox/repo" worktree add -q -b "$branch" "$sandbox/wt" "$rejected" || return 1
	pr_sha="$rejected"
	hold_file=$(_dlw_sealed_hold_file 42448 "$repo_slug") || return 1

	# 1. Sealed + dirty + closed-unmerged PR head -> skip (rc=1), preserve dirt, no hold.
	printf 'dirty artifact\n' >"$sandbox/wt/untracked-work.txt"
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	[[ -f "$sandbox/wt/untracked-work.txt" && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	[[ ! -e "$hold_file" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#42448 pr=#906 class=sealed action=fresh_branch_from_default' "$LOGFILE" || return 1

	# 2. Sealed + clean unpublished commit + closed-unmerged PR head -> skip (rc=1), no hold.
	rm -f "$sandbox/wt/untracked-work.txt"
	: >"$LOGFILE"
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 1 && -z "$_DLW_REUSE_PATH" && -z "$_DLW_REUSE_REFUSAL" ]] || return 1
	[[ -d "$sandbox/wt" && "$(git -C "$sandbox/wt" rev-parse HEAD)" == "$rejected" ]] || return 1
	[[ ! -e "$hold_file" ]] || return 1
	grep -q 'WORKTREE_REUSE_REJECTED_HEAD issue=#42448 pr=#906 class=sealed action=fresh_branch_from_default' "$LOGFILE" || return 1

	# 3. Sealed + dirty + open PR on same branch -> still refuses and records hold.
	printf 'dirty artifact\n' >"$sandbox/wt/untracked-work.txt"
	pr_state="open" merged_at="null" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	rm -f "$hold_file"

	# 4. Sealed + dirty + unreadable PR list -> still refuses and records hold.
	pr_state="closed" merged_at="null" gh_rc=1
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	grep -q 'reuse_rejected_head_unverified' "$LOGFILE" || return 1
	rm -f "$hold_file"

	# 5. Sealed + dirty + zero-ahead (HEAD == initial) -> still refuses, no PR lookup.
	git -C "$sandbox/wt" reset -q --hard "$initial" || return 1
	: >"$GH_CALLS"
	pr_state="closed" merged_at="null" pr_sha="$initial" gh_rc=0
	rc=0
	_dlw_select_issue_worktree "$sandbox/repo" 42448 "$repo_slug" || rc=$?
	[[ "$rc" -eq 2 && "$_DLW_REUSE_REFUSAL" == worktree_reuse_sealed_generation && -f "$hold_file" ]] || return 1
	! grep -q 'pulls?state=all&head=' "$GH_CALLS" || return 1
	return 0
)
if test_sealed_rejected_head_skips_hold; then
	pass "sealed dirty/unpublished generation on closed-unmerged PR head skips hold and starts fresh; open/unverified/zero-ahead still hold (GH#42448)"
else
	fail "sealed rejected-head skip fence (GH#42448)"
fi

test_sealed_helper_error_hold_and_prelaunch_lease_cleanup() (
	# GH#43957: deterministic helper errors hold for 24h (waking on version
	# upgrade), post one sanitized path-free notice, and pre-launch aborts
	# delete any matching DISPATCH_LEASE phase=prelaunch comment alongside the claim.
	local sandbox="${TMP}/sealed-helper-err" repo_slug="owner/repo"
	mkdir -p "$sandbox/holds" || return 1
	export AIDEVOPS_DISPATCH_SEALED_HOLD_DIR="$sandbox/holds"
	local LOGFILE="$sandbox/diagnostic.log" err_file="$sandbox/err.log"
	local notice_file="$sandbox/notices.log" notice_count=0 mock_ver="3.39.501"
	unset _PULSE_DISPATCH_WORKER_SYSTEMD_LOADED
	source "${SCRIPTS_DIR}/pulse-dispatch-sealed-worktree.sh"
	eval "$(awk '/^_release_dispatch_claim_on_abort\(\) \{/,/^}$/ { print }' "${SCRIPTS_DIR}/pulse-dispatch-core.sh")"
	_dlw_sealed_hold_version() { printf '%s\n' "$mock_ver"; }
	_dlw_sealed_snapshot() { printf 'snap-abc123\n'; }
	gh_issue_comment() {
		local body_path=""
		while [[ $# -gt 0 ]]; do
			[[ "$1" == "--body-file" ]] && { body_path="$2"; shift 2; continue; }
			shift
		done
		cat "$body_path" >>"$notice_file"
		notice_count=$((notice_count + 1))
		return 0
	}

	# 1. Unexpected helper error classifies as deterministic helper error (sanitized, no paths).
	printf '[worker-lifecycle] retirement-refused status=unavailable detail=unexpected-error error=CalledProcessError helper=worktree_archive_snapshot.py path=/private/secret/path rc=1\n' >"$err_file"
	_dlw_classify_retirement_refusal "$err_file"
	[[ "$_DLW_SEALED_REASON" == "guarded_retirement_helper_error" ]] || return 1
	[[ "$_DLW_SEALED_HELPER_DETAIL" == *"helper=worktree_archive_snapshot.py"* ]] || return 1
	[[ "$_DLW_SEALED_HELPER_DETAIL" != *"/private/secret/path"* ]] || return 1

	# 2. Named git_admin refusal also classifies as deterministic helper error.
	printf '[worker-lifecycle] retirement-refused status=held helper_reason=git_admin:submodule_dirty rc=1\n' >"$err_file"
	_dlw_classify_retirement_refusal "$err_file"
	[[ "$_DLW_SEALED_REASON" == "guarded_retirement_helper_error" ]] || return 1
	[[ "$_DLW_SEALED_HELPER_DETAIL" == *"helper_reason=git_admin:submodule_dirty"* ]] || return 1

	# 3. Transient refusals stay guarded_retirement_refused (300s TTL).
	printf '[worker-lifecycle] retirement-refused status=refused detail=live-owner rc=1\n' >"$err_file"
	_dlw_classify_retirement_refusal "$err_file"
	[[ "$_DLW_SEALED_REASON" == "guarded_retirement_refused" && -z "$_DLW_SEALED_HELPER_DETAIL" ]] || return 1
	printf '[worker-lifecycle] retirement-refused status=unavailable detail=git-timeout rc=1\n' >"$err_file"
	_dlw_classify_retirement_refusal "$err_file"
	[[ "$_DLW_SEALED_REASON" == "guarded_retirement_refused" && -z "$_DLW_SEALED_HELPER_DETAIL" ]] || return 1

	# 4. Recording deterministic helper error posts notice ONCE and holds beyond 300s.
	local hold_file=""
	hold_file=$(_dlw_sealed_hold_file 43957 "$repo_slug") || return 1
	_dlw_sealed_hold_record /fixture 43957 "$repo_slug" "guarded_retirement_helper_error" "snap-abc123" "detail=unexpected-error helper=worktree_archive_snapshot.py" || return 1
	_dlw_sealed_hold_record /fixture 43957 "$repo_slug" "guarded_retirement_helper_error" "snap-abc123" "detail=unexpected-error helper=worktree_archive_snapshot.py" || return 1
	[[ "$notice_count" -eq 1 ]] || return 1
	grep -q 'sealed-retirement-helper-error' "$notice_file" || return 1
	grep -q 'helper=worktree_archive_snapshot.py' "$notice_file" || return 1
	# Age stamp past 300s (e.g. 600s ago): hold must STILL be active on same version.
	local aged_stamp=$(($(date +%s) - 600))
	jq --argjson s "$aged_stamp" '.stamp = $s' "$hold_file" >"${hold_file}.tmp" && mv "${hold_file}.tmp" "$hold_file" || return 1
	_dlw_sealed_hold_active /fixture 43957 "$repo_slug" || return 1
	[[ "$_DLW_SEALED_HOLD_REASON" == "guarded_retirement_helper_error" ]] || return 1
	# Version upgrade immediately clears the hold without waiting 24h.
	mock_ver="3.39.502"
	_dlw_sealed_hold_active /fixture 43957 "$repo_slug" && return 1

	# 5. Pre-launch abort deletes both DISPATCH_CLAIM and matching DISPATCH_LEASE phase=prelaunch.
	local _claim_comment_id=501 _claim_lease_token="tok-43957"
	local _dlw_prelaunch_lease_started_utc="2027-01-01T21:00:00Z"
	local gh_log="$sandbox/gh-abort.log"
	gh() {
		printf '%s\n' "$*" >>"$gh_log"
		if [[ "$1" == "api" && "$2" == *"issues/43957/comments?since="* ]]; then
			printf '%s\n' '[{"id":501,"user":{"login":"runner"},"body":"DISPATCH_CLAIM nonce=tok-43957"},{"id":502,"user":{"login":"runner"},"body":"DISPATCH_LEASE phase=prelaunch lease_token=tok-43957"},{"id":503,"user":{"login":"other"},"body":"DISPATCH_LEASE phase=prelaunch lease_token=tok-43957"}]'
		fi
		return 0
	}
	_release_dispatch_claim_on_abort 43957 "$repo_slug" runner "worker_launch_rc_2:worktree_reuse_sealed_generation" || return 1
	grep -q 'repos/owner/repo/issues/comments/501 --method DELETE' "$gh_log" || return 1
	grep -q 'repos/owner/repo/issues/comments/502 --method DELETE' "$gh_log" || return 1
	! grep -q 'repos/owner/repo/issues/comments/503 --method DELETE' "$gh_log" || return 1
	[[ -z "$_claim_comment_id" && -z "$_dlw_prelaunch_lease_started_utc" ]] || return 1
	return 0
)
if test_sealed_helper_error_hold_and_prelaunch_lease_cleanup; then
	pass "deterministic sealed helper-error 24h/version-aware hold, single sanitized notice, and prelaunch lease abort cleanup (GH#43957)"
else
	fail "sealed helper-error hold and prelaunch lease cleanup (GH#43957)"
fi

