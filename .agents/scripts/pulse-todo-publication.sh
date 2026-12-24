#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# Protected-default TODO publication: persist an isolated Pulse projection as
# a reviewable PR, never as a successful default-branch publication.

_PULSE_TODO_HANDOFF_PENDING="pending"
_PULSE_TODO_HANDOFF_CLOSED="closed"
_PULSE_TODO_HANDOFF_PREFIX="aidevops/pulse-todo-"
_PULSE_TODO_ARCHIVE_PREFIX="aidevops/pulse-todo-archive-"

if ! declare -F ci_skip_append_planning_directives >/dev/null 2>&1 &&
	[[ -f "${BASH_SOURCE[0]%/*}/ci-skip-directive-lib.sh" ]]; then
	# shellcheck source=./ci-skip-directive-lib.sh
	source "${BASH_SOURCE[0]%/*}/ci-skip-directive-lib.sh"
fi

_pulse_todo_handoff_identity() {
	local workspace="$1" repo_slug="$2" base_sha="$3" changed_paths="$4" kind="${5:-todo}"
	local snapshot="" digest="" prefix="$_PULSE_TODO_HANDOFF_PREFIX"
	[[ "$kind" != "archive" ]] || prefix="$_PULSE_TODO_ARCHIVE_PREFIX"
	snapshot=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-handoff.XXXXXX") || return 1
	if ! _planning_publish_snapshot_readonly "$workspace" "$changed_paths" "$snapshot" planning; then
		rm -f "$snapshot"
		return 1
	fi
	digest=$( { printf '%s\n%s\n' "$repo_slug" "$base_sha"; sort "$snapshot"; } |
		git -C "$workspace" hash-object --stdin) || { rm -f "$snapshot"; return 1; }
	rm -f "$snapshot"
	_PULSE_TODO_HANDOFF_ID="$digest"
	_PULSE_TODO_HANDOFF_BRANCH="${prefix}${digest:0:16}"
	return 0
}

_pulse_todo_handoff_existing() {
	local repo_slug="$1" default_branch="$2" branch="$3" handoff_id="$4" kind="${5:-todo}"
	local existing="" count=0 state="" body="" pending="" matches=""
	local prefix="$_PULSE_TODO_HANDOFF_PREFIX" marker_name="pulse-todo-handoff"
	if [[ "$kind" == "archive" ]]; then
		prefix="$_PULSE_TODO_ARCHIVE_PREFIX"
		marker_name="pulse-todo-archive"
	fi
	_PULSE_TODO_HANDOFF_URL=""
	_PULSE_TODO_HANDOFF_STATE="absent"
	# Default may advance while the first handoff is awaiting review. Its
	# snapshot-derived branch then differs, but a second PR would compete with
	# the pending projection. Fail closed if the bounded listing is saturated.
	pending=$(gh pr list --repo "$repo_slug" --base "$default_branch" --state open \
		--json url,state,body,headRefName --limit 100) || return 1
	count=$(printf '%s\n' "$pending" | jq 'length') || return 1
	[[ "$count" -lt 100 ]] || return 1
	matches=$(printf '%s\n' "$pending" | jq --arg prefix "$prefix" \
		--arg marker "<!-- aidevops:${marker_name} id=[0-9a-f]{40} -->" \
		'[.[] | select(.state == "OPEN" and
			(.headRefName // "" | startswith($prefix)) and
			(.body // "" | test($marker))) ]') || return 1
	count=$(printf '%s\n' "$matches" | jq 'length') || return 1
	[[ "$count" -le 1 ]] || return 1
	if [[ "$count" -eq 1 ]]; then
		_PULSE_TODO_HANDOFF_URL=$(printf '%s\n' "$matches" | jq -r '.[0].url') || return 1
		[[ -n "$_PULSE_TODO_HANDOFF_URL" ]] || return 1
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
		return 0
	fi
	existing=$(gh pr list --repo "$repo_slug" --head "$branch" --base "$default_branch" \
		--state all --json url,state,body --limit 10) || return 1
	count=$(printf '%s\n' "$existing" | jq 'length') || return 1
	[[ "$count" -le 1 ]] || return 1
	[[ "$count" -ne 0 ]] || return 0
	state=$(printf '%s\n' "$existing" | jq -r '.[0].state') || return 1
	body=$(printf '%s\n' "$existing" | jq -r '.[0].body') || return 1
	[[ "$body" == *"<!-- aidevops:${marker_name} id=${handoff_id} -->"* ]] || return 1
	_PULSE_TODO_HANDOFF_URL=$(printf '%s\n' "$existing" | jq -r '.[0].url') || return 1
	case "$state" in
	OPEN) _PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING" ;;
	*) _PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_CLOSED" ;;
	esac
	return 0
}

_pulse_todo_handoff_linkage() {
	local workspace="$1" refs="" issue_num=""
	refs=$(git -C "$workspace" diff --unified=0 HEAD -- TODO.md |
		grep -E '^\+[^+]' | grep -oE 'ref:GH#[0-9]+' |
		grep -oE '[0-9]+' | LC_ALL=C sort -nu) || return 1
	[[ -n "$refs" ]] || return 1
	while IFS= read -r issue_num; do
		[[ "$issue_num" =~ ^[1-9][0-9]*$ ]] || return 1
		printf -- '- Ref #%s\n' "$issue_num"
	done <<<"$refs"
	return 0
}

# Called on every changed snapshot before the default push and again on GH006.
# Return 0 only when an existing reviewable handoff is pending; return 4 after
# creating one; return 1 for unsafe or unavailable publication.
pulse_todo_publication_handoff() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" changed_paths="$5" mode="$6"
	local branch="" handoff_id="" linkage="" body_file="" pr_url="" publish_rc=0
	local remote_branch="" permission="" issue_num=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && -n "$changed_paths" ]] || return 1
	_pulse_todo_handoff_identity "$workspace" "$repo_slug" "$base_sha" "$changed_paths" || return 1
	branch="$_PULSE_TODO_HANDOFF_BRANCH"; handoff_id="$_PULSE_TODO_HANDOFF_ID"
	_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" || return 1
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 0
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_CLOSED" ]] || return 1
	[[ "$mode" == "publish" ]] || return 4
	permission=$(gh repo view "$repo_slug" --json viewerPermission --jq '.viewerPermission') || return 1
	case "$permission" in ADMIN | MAINTAIN | WRITE) ;; *) return 1 ;; esac
	linkage=$(_pulse_todo_handoff_linkage "$workspace") || return 1
	issue_num=$(printf '%s\n' "$linkage" | grep -oE '#[0-9]+' | grep -oE '[0-9]+' | sed -n '1p') || return 1
	# The pipeline exits through sed, which succeeds on empty input. Without an
	# identity the title would read "GH#:" and the body could only carry a bare
	# "For #", so fail the handoff instead of publishing a malformed PR.
	[[ "$issue_num" =~ ^[0-9]+$ ]] || return 1
	remote_branch=$(git -C "$workspace" ls-remote --heads origin "refs/heads/${branch}") || return 1
	if [[ -n "$remote_branch" ]]; then
		git -C "$workspace" fetch -q origin "$branch" || return 1
		git -C "$workspace" log -1 --format=%B FETCH_HEAD |
			grep -Fx "Pulse-TODO-Handoff-ID: ${handoff_id}" >/dev/null || return 1
	fi
	_pulse_todo_sync_exact_default_snapshot "$workspace" "$default_branch" "$base_sha" || return 1
	AIDEVOPS_PLANNING_PARENT_BRANCH="$default_branch" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" PLANNING_PUBLISH_MAX_RETRIES=1 \
		planning_publish "$workspace" "chore: sync GitHub issue refs to TODO.md
Pulse-TODO-Handoff-ID: ${handoff_id}" origin "$branch" "$changed_paths" || publish_rc=$?
	[[ "$publish_rc" -eq 0 ]] || return 1
	# Confirm that the candidate is still a planning-only projection before PR creation.
	[[ -n "$PLANNING_PUBLISHED_COMMIT" ]] || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-pr.XXXXXX") || return 1
	{
		printf '<!-- aidevops:pulse-todo-handoff id=%s -->\n' "$handoff_id"
		# shellcheck disable=SC2016 # Backticks in the Markdown body are literal.
		printf '## Pulse TODO publication\n\nValidated allowlisted planning changes from default-base `%s` are pending review. This PR is not a completed TODO update. Required checks and review gates still apply; Pulse merges it once its exact head is verified as a TODO.md handoff (plus only newly added todo/tasks brief captures) from a maintainer-equivalent author.\n\n' "$base_sha"
		# A standalone non-closing declaration in the primary section: the
		# origin:worker identity guard reads the body, not the title, and skips
		# everything under the "Related issues" heading as secondary. A planning
		# handoff closes no issue, so "For" is correct and "Resolves" is not.
		printf 'For #%s\n\n' "$issue_num"
		printf '## Related issues\n\n%s\n' "$linkage"
	} >"$body_file"
	# The wrapper supplies the signature, origin and policy checks at publication.
	if ! declare -F gh_create_pr >/dev/null 2>&1; then
		# shellcheck source=shared-gh-wrappers.sh
		source "${BASH_SOURCE[0]%/*}/shared-gh-wrappers.sh"
	fi
	pr_url=$(AIDEVOPS_PR_CREATE_READY=1 gh_create_pr --repo "$repo_slug" \
		--base "$default_branch" --head "$branch" \
		--title "GH#${issue_num}: sync verified TODO refs" \
		--body-file "$body_file") || pr_url=""
	rm -f "$body_file"
	if [[ -z "$pr_url" ]]; then
		_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" || return 1
		[[ "$_PULSE_TODO_HANDOFF_STATE" == "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 1
	else
		_PULSE_TODO_HANDOFF_URL="$pr_url"
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
	fi
	return 4
}

# GH#41658: monthly archive handoff. Mirrors pulse_todo_publication_handoff with
# its own branch prefix and marker, and needs no added `ref:GH#` line: the
# linkage is the issue that introduced the archive. The merge pass verifies the
# head by row conservation (todo-archive-helper.sh verify-diff).
# Returns 0 when an archive handoff is already pending, 4 after creating one,
# 1 for unsafe or unavailable publication.
_PULSE_TODO_ARCHIVE_ISSUE="41532"
# The archive-introducing issue lives only in the framework repo. A bare
# same-repo ref elsewhere resolves to a missing issue and the merge safety
# check refuses the PR permanently (GH#41769).
_PULSE_TODO_ARCHIVE_ISSUE_REPO="marcusquinn/aidevops"
pulse_todo_archive_handoff() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" changed_paths="$5" mode="$6"
	local branch="" handoff_id="" body_file="" pr_url="" publish_rc=0 remote_branch="" permission="" pr_title=""
	[[ "$repo_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ && -n "$changed_paths" ]] || return 1
	_pulse_todo_handoff_identity "$workspace" "$repo_slug" "$base_sha" "$changed_paths" archive || return 1
	branch="$_PULSE_TODO_HANDOFF_BRANCH"; handoff_id="$_PULSE_TODO_HANDOFF_ID"
	_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" archive || return 1
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 0
	[[ "$_PULSE_TODO_HANDOFF_STATE" != "$_PULSE_TODO_HANDOFF_CLOSED" ]] || return 1
	[[ "$mode" == "publish" ]] || return 4
	permission=$(gh repo view "$repo_slug" --json viewerPermission --jq '.viewerPermission') || return 1
	case "$permission" in ADMIN | MAINTAIN | WRITE) ;; *) return 1 ;; esac
	remote_branch=$(git -C "$workspace" ls-remote --heads origin "refs/heads/${branch}") || return 1
	if [[ -n "$remote_branch" ]]; then
		git -C "$workspace" fetch -q origin "$branch" || return 1
		git -C "$workspace" log -1 --format=%B FETCH_HEAD |
			grep -Fx "Pulse-TODO-Handoff-ID: ${handoff_id}" >/dev/null || return 1
	fi
	_pulse_todo_sync_exact_default_snapshot "$workspace" "$default_branch" "$base_sha" || return 1
	AIDEVOPS_PLANNING_PARENT_BRANCH="$default_branch" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" PLANNING_PUBLISH_MAX_RETRIES=1 \
		planning_publish "$workspace" "chore: archive done TODO rows to todo/done/
Pulse-TODO-Handoff-ID: ${handoff_id}" origin "$branch" "$changed_paths" || publish_rc=$?
	[[ "$publish_rc" -eq 0 && -n "$PLANNING_PUBLISHED_COMMIT" ]] || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/pulse-pr.XXXXXX") || return 1
	{
		printf '<!-- aidevops:pulse-todo-archive id=%s -->\n' "$handoff_id"
		# shellcheck disable=SC2016 # Backticks in the Markdown body are literal.
		printf '## Pulse TODO archive\n\nCompleted and declined TODO.md rows from ended months, moved verbatim into `todo/done/` (plus briefs of archived closed tasks) from default-base `%s`. Pulse merges this PR once its exact head is verified as a pure row move by `todo-archive-helper.sh verify-diff`.\n\n' "$base_sha"
		if [[ "$repo_slug" == "$_PULSE_TODO_ARCHIVE_ISSUE_REPO" ]]; then
			printf 'For #%s\n\n' "$_PULSE_TODO_ARCHIVE_ISSUE"
			printf '## Related issues\n\n- Ref #%s\n' "$_PULSE_TODO_ARCHIVE_ISSUE"
		fi
	} >"$body_file"
	pr_title="chore: archive done TODO rows"
	[[ "$repo_slug" != "$_PULSE_TODO_ARCHIVE_ISSUE_REPO" ]] || pr_title="GH#${_PULSE_TODO_ARCHIVE_ISSUE}: archive done TODO rows"
	if ! declare -F gh_create_pr >/dev/null 2>&1; then
		# shellcheck source=shared-gh-wrappers.sh
		source "${BASH_SOURCE[0]%/*}/shared-gh-wrappers.sh"
	fi
	pr_url=$(AIDEVOPS_PR_CREATE_READY=1 gh_create_pr --repo "$repo_slug" \
		--base "$default_branch" --head "$branch" \
		--title "$pr_title" \
		--body-file "$body_file") || pr_url=""
	rm -f "$body_file"
	if [[ -z "$pr_url" ]]; then
		_pulse_todo_handoff_existing "$repo_slug" "$default_branch" "$branch" "$handoff_id" archive || return 1
		[[ "$_PULSE_TODO_HANDOFF_STATE" == "$_PULSE_TODO_HANDOFF_PENDING" ]] || return 1
	else
		_PULSE_TODO_HANDOFF_URL="$pr_url"
		_PULSE_TODO_HANDOFF_STATE="$_PULSE_TODO_HANDOFF_PENDING"
	fi
	return 4
}

# Open archive handoff PR URL on stdout when one exists; rc 1 when none or unknown.
_pulse_todo_archive_pending_pr() {
	local repo_slug="$1" default_branch="$2"
	local listing="" url=""
	listing=$(gh pr list --repo "$repo_slug" --base "$default_branch" --state open \
		--json url,headRefName --limit 100) || return 1
	url=$(printf '%s\n' "$listing" | jq -r --arg prefix "$_PULSE_TODO_ARCHIVE_PREFIX" \
		'[.[] | select(.headRefName // "" | startswith($prefix))][0].url // empty') || return 1
	[[ -n "$url" ]] || return 1
	printf '%s\n' "$url"
	return 0
}

# GH#41658: monthly archive stage of the per-repo TODO sync. Call only when the
# ref sync produced nothing to publish. Mid-month the dry run reports moved=0
# and nothing else happens. Returns 10 when there is nothing to archive, 0 after
# a direct archive commit, 4 when an archive handoff PR is pending or was
# created, and 1 for any failure (the caller keeps the ref sync result).
pulse_todo_archive_stage() {
	local workspace="$1" repo_slug="$2" default_branch="$3" base_sha="$4" script_dir="$5"
	local helper="${script_dir}/todo-archive-helper.sh" log="${WRAPPER_LOGFILE:-/dev/null}"
	local out="" moved="" pending_url="" open_file="" open_count="" changed_paths="" rc=0
	local msg="chore: archive done TODO rows to todo/done/"
	if declare -F ci_skip_append_planning_directives >/dev/null 2>&1; then
		msg=$(ci_skip_append_planning_directives "$msg")
	else
		msg="${msg} ${CI_SKIP_PLANNING_DIRECTIVES:-[skip ci] [skip render]}"
	fi
	[[ -f "$helper" ]] || return 10
	out=$(bash "$helper" archive --repo "$workspace" --dry-run) || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=probe repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	moved=$(printf '%s\n' "$out" | sed -n 's/.*moved=\([0-9][0-9]*\).*/\1/p' | tail -n 1)
	[[ "$moved" =~ ^[1-9][0-9]*$ ]] || return 10
	if pending_url=$(_pulse_todo_archive_pending_pr "$repo_slug" "$default_branch"); then
		printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
			"$repo_slug" "$pending_url" >>"$log"
		return 4
	fi
	bash "$helper" archive --repo "$workspace" >/dev/null || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=archive repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	# Pruning fails closed: without a complete open-issue list no brief is deleted.
	open_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/archive-open.XXXXXX") || return 1
	if gh issue list --repo "$repo_slug" --state open --limit 10000 --json number --jq '.[].number' >"$open_file" &&
		open_count=$(wc -l <"$open_file" | tr -d ' ') && [[ "$open_count" -lt 10000 ]]; then
		bash "$helper" prune-briefs --repo "$workspace" --open-issues "$open_file" >/dev/null || rc=1
	else
		printf '[pulse-wrapper] TODO archive status=prune_skipped reason=open_issue_list_unavailable repo=%s\n' "$repo_slug" >>"$log"
	fi
	rm -f "$open_file"
	[[ "$rc" -eq 0 ]] || {
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=prune repo=%s\n' "$repo_slug" >>"$log"
		return 1
	}
	changed_paths=$(_planning_publish_changed_paths "$workspace")
	[[ -n "$changed_paths" ]] || return 10
	pulse_todo_archive_handoff "$workspace" "$repo_slug" "$default_branch" "$base_sha" "$changed_paths" check || rc=$?
	case "$rc" in
	0)
		printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
			"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$log"
		return 4 ;;
	4) ;;
	*)
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=handoff_lookup repo=%s\n' "$repo_slug" >>"$log"
		return 1 ;;
	esac
	PLANNING_PUBLISH_RESULT=""
	PLANNING_PUBLICATION_ID=""
	PLANNING_PUBLISHED_COMMIT=""
	rc=0
	TMPDIR="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" \
		AIDEVOPS_PLANNING_BASE_SHA="$base_sha" \
		planning_publish "$workspace" "$msg" origin "$default_branch" "$changed_paths" || rc=$?
	case "$rc" in
	0)
		printf '[pulse-wrapper] TODO archive status=%s repo=%s moved=%s commit=%s\n' \
			"${PLANNING_PUBLISH_RESULT:-published}" "$repo_slug" "$moved" "${PLANNING_PUBLISHED_COMMIT:0:12}" >>"$log"
		return 0 ;;
	4)
		rc=0
		pulse_todo_archive_handoff "$workspace" "$repo_slug" "$default_branch" "$base_sha" "$changed_paths" publish || rc=$?
		if [[ "$rc" -eq 4 ]]; then
			printf '[pulse-wrapper] TODO archive status=protected_branch_pr_pending repo=%s pr=%s wake=pr_merged_or_default_changes\n' \
				"$repo_slug" "$_PULSE_TODO_HANDOFF_URL" >>"$log"
			return 4
		fi
		printf '[pulse-wrapper] TODO archive status=protected_branch_publication_deferred repo=%s wake=handoff_recovery\n' "$repo_slug" >>"$log"
		return 1 ;;
	*)
		printf '[pulse-wrapper] TODO archive status=retryable_failure stage=publication repo=%s rc=%s\n' "$repo_slug" "$rc" >>"$log"
		return 1 ;;
	esac
}
