#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# shellcheck disable=SC2016 # Markdown backticks in printf format strings are literal.
# Protected-main release recovery shared by version-manager publication and
# full-loop reconciliation.

[[ -n "${_VERSION_MANAGER_PROTECTED_MAIN_LOADED:-}" ]] && return 0
_VERSION_MANAGER_PROTECTED_MAIN_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_vm_protected_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_vm_protected_lib_path" == "${BASH_SOURCE[0]}" ]] && _vm_protected_lib_path="."
	SCRIPT_DIR="$(cd "$_vm_protected_lib_path" && pwd)"
	unset _vm_protected_lib_path
fi
if ! declare -F print_error >/dev/null 2>&1; then
	# shellcheck source=./shared-constants.sh
	source "${SCRIPT_DIR}/shared-constants.sh"
fi

_VERSION_MANAGER_PROTECTED_PR_JSON=""
_VERSION_MANAGER_PROTECTED_PR_NUMBER=""
_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH=""
_VERSION_MANAGER_PROTECTED_RELEASE_HEAD=""
_VERSION_MANAGER_PROTECTED_RELEASE_RESULT=""
_VERSION_MANAGER_LOCAL_TAG_OBJECT=""
_VERSION_MANAGER_LOCAL_TAG_COMMIT=""
_VERSION_MANAGER_REMOTE_TAG_OBJECT=""
_VERSION_MANAGER_REMOTE_TAG_COMMIT=""
_VERSION_MANAGER_REMOTE_TAG_STATE=""
_VERSION_MANAGER_PROTECTED_SUPERSESSION_JSON=""
_VERSION_MANAGER_TAG_STATE_ABSENT="absent"
_VERSION_MANAGER_TAG_STATE_MATCHING="matching"
_VERSION_MANAGER_RELEASE_RESULT_QUEUED="queued"
_VERSION_MANAGER_RELEASE_PR_MISSING="pr-missing"
_VERSION_MANAGER_MODE_RECONCILE="reconcile"
_VERSION_MANAGER_PR_STATE_OPEN="open"
_VERSION_MANAGER_PR_STATE_CLOSED="closed"
_VERSION_MANAGER_TIMESTAMP_REGEX='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

#aidevops:trust-boundary
# GH#34434: release-tool pushes (direct main+tags, protected recovery branch,
# preserved tag, hotfix signal tag) carry only version-file bumps, provenance
# merges and signed tags on top of CI-verified main. They run from detached,
# dependency-free release/tag worktrees where the repo-verify pre-push guard
# (format/lint/typecheck) cannot start, which blocked every release push. Each
# of those exact push commands sets AIDEVOPS_PREPUSH_REPO_VERIFY=0 for that one
# command only; the privacy, credential, complexity and scope guards still run.

#aidevops:trust-boundary
_version_manager_require_aggregate_fence() {
	if declare -F _version_manager_verify_preserved_lane_fence >/dev/null 2>&1; then
		_version_manager_verify_preserved_lane_fence || return 1
	fi
	if declare -F _version_manager_verify_aggregate_lane_fence >/dev/null 2>&1; then
		_version_manager_verify_aggregate_lane_fence
		return $?
	fi
	[[ -z "${AIDEVOPS_RELEASE_LANE_OPERATION_TOKEN:-}" ]]
	return $?
}

_version_manager_push_requires_pr() {
	local push_output="$1"

	case "$push_output" in
	*"Changes must be made through a pull request"*)
		case "$push_output" in
		*"GH006"* | *"GH013"* | *"protected branch hook declined"*) return 0 ;;
		esac
		;;
	esac
	return 1
}

_version_manager_protected_release_branch_name() {
	local version="$1"

	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	printf 'chore/release-v%s-provenance\n' "$version"
	return 0
}

_version_manager_protected_repo_slug() {
	local repo="${AIDEVOPS_VERSION_MANAGER_REPO_SLUG:-}"

	if [[ -z "$repo" ]] && declare -F _release_repo_slug >/dev/null 2>&1; then
		repo=$(_release_repo_slug 2>/dev/null || true)
	fi
	[[ "$repo" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]] || return 1
	printf '%s\n' "$repo"
	return 0
}

_version_manager_local_tag_identity() {
	local tag_name="$1"
	local object_type=""
	local tag_ref="refs/tags/${tag_name}"

	_VERSION_MANAGER_LOCAL_TAG_OBJECT=""
	_VERSION_MANAGER_LOCAL_TAG_COMMIT=""
	_VERSION_MANAGER_LOCAL_TAG_OBJECT=$(git -C "$REPO_ROOT" rev-parse "$tag_ref" 2>/dev/null) || return 1
	_VERSION_MANAGER_LOCAL_TAG_COMMIT=$(git -C "$REPO_ROOT" rev-parse "${tag_ref}^{commit}" 2>/dev/null) || return 1
	object_type=$(git -C "$REPO_ROOT" cat-file -t "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" 2>/dev/null) || return 1
	if [[ "$object_type" != "tag" ]]; then
		print_error "Protected release recovery requires the original annotated tag object for ${tag_name}"
		return 1
	fi
	return 0
}

_version_manager_remote_tag_identity() {
	local tag_name="$1"
	local refs_output=""
	local object_id=""
	local ref_name=""
	local tag_ref="refs/tags/${tag_name}"

	_VERSION_MANAGER_REMOTE_TAG_OBJECT=""
	_VERSION_MANAGER_REMOTE_TAG_COMMIT=""
	_VERSION_MANAGER_REMOTE_TAG_STATE="$_VERSION_MANAGER_TAG_STATE_ABSENT"
	refs_output=$(git -C "$REPO_ROOT" ls-remote --tags origin \
		"$tag_ref" "${tag_ref}^{}" 2>/dev/null) || return 1
	while IFS=$'\t' read -r object_id ref_name; do
		case "$ref_name" in
		"$tag_ref") _VERSION_MANAGER_REMOTE_TAG_OBJECT="$object_id" ;;
		"${tag_ref}^{}") _VERSION_MANAGER_REMOTE_TAG_COMMIT="$object_id" ;;
		esac
	done <<<"$refs_output"
	if [[ -z "$_VERSION_MANAGER_REMOTE_TAG_OBJECT" ]]; then
		return 0
	fi
	_VERSION_MANAGER_REMOTE_TAG_STATE="present"
	[[ -n "$_VERSION_MANAGER_REMOTE_TAG_COMMIT" ]] ||
		_VERSION_MANAGER_REMOTE_TAG_COMMIT="$_VERSION_MANAGER_REMOTE_TAG_OBJECT"
	return 0
}

_version_manager_classify_remote_tag() {
	local tag_name="$1"

	_VERSION_MANAGER_REMOTE_TAG_STATE=""
	_version_manager_local_tag_identity "$tag_name" || return 1
	_version_manager_remote_tag_identity "$tag_name" || return 1
	if [[ "$_VERSION_MANAGER_REMOTE_TAG_STATE" == "$_VERSION_MANAGER_TAG_STATE_ABSENT" ]]; then
		return 0
	fi
	if [[ "$_VERSION_MANAGER_REMOTE_TAG_OBJECT" == "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" &&
		"$_VERSION_MANAGER_REMOTE_TAG_COMMIT" == "$_VERSION_MANAGER_LOCAL_TAG_COMMIT" ]]; then
		_VERSION_MANAGER_REMOTE_TAG_STATE="$_VERSION_MANAGER_TAG_STATE_MATCHING"
		return 0
	fi
	_VERSION_MANAGER_REMOTE_TAG_STATE="mismatch"
	print_error "Remote ${tag_name} does not match the preserved local tag object"
	return 1
}

_version_manager_remote_branch_head() {
	local branch_name="$1"
	local branch_line=""
	local branch_sha=""
	local branch_ref=""

	_VERSION_MANAGER_PROTECTED_RELEASE_HEAD=""
	branch_line=$(git -C "$REPO_ROOT" ls-remote --heads origin "refs/heads/${branch_name}" 2>/dev/null) || return 1
	[[ -n "$branch_line" ]] || return 0
	IFS=$'\t' read -r branch_sha branch_ref <<<"$branch_line"
	[[ "$branch_ref" == "refs/heads/${branch_name}" && "$branch_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	_VERSION_MANAGER_PROTECTED_RELEASE_HEAD="$branch_sha"
	return 0
}

# Read-only status must not mutate the canonical checkout (GH#41837). Skip the
# fetch and require the already-present remote-tracking ref instead.
_version_manager_fetch_origin_main() {
	local mode="${1:-}"

	if [[ "$mode" == "status" && "${_FULL_LOOP_RELEASE_READ_ONLY:-0}" == "1" ]]; then
		if ! git -C "$REPO_ROOT" rev-parse --verify --quiet refs/remotes/origin/main >/dev/null; then
			print_error "Read-only status: refs/remotes/origin/main is absent; run a reconcile to refresh it"
			return 1
		fi
		return 0
	fi
	git -C "$REPO_ROOT" fetch origin main --quiet || return 1
	return 0
}

_version_manager_fetch_recovery_branch() {
	local branch_name="$1"

	if [[ "${_FULL_LOOP_RELEASE_READ_ONLY:-0}" == "1" ]]; then
		if ! git -C "$REPO_ROOT" rev-parse --verify --quiet \
			"refs/remotes/origin/${branch_name}" >/dev/null; then
			print_error "Read-only status: refs/remotes/origin/${branch_name} is absent locally"
			return 1
		fi
		return 0
	fi
	# Mirror lease-replaced remote heads locally; provenance is checked by callers.
	if ! git -C "$REPO_ROOT" fetch origin \
		"+refs/heads/${branch_name}:refs/remotes/origin/${branch_name}" --quiet; then
		return 1
	fi
	return 0
}

_version_manager_verify_recovery_head() {
	local recovery_head="$1"
	local release_commit="$2"
	local release_parent="$3"
	local current_main="$4"
	local parent_line=""
	local first_parent=""
	local second_parent=""
	local -a commit_and_parents=()

	[[ "$recovery_head" =~ ^[0-9a-f]{40}$ ]] || return 1
	if [[ "$recovery_head" == "$release_commit" ]]; then
		return 0
	fi
	parent_line=$(git -C "$REPO_ROOT" rev-list --parents -n 1 "$recovery_head" 2>/dev/null) || return 1
	read -r -a commit_and_parents <<<"$parent_line"
	if [[ "${#commit_and_parents[@]}" -ne 3 ]]; then
		print_error "Protected release recovery head contains commits outside the required merge topology"
		return 1
	fi
	first_parent="${commit_and_parents[1]}"
	second_parent="${commit_and_parents[2]}"
	if [[ "$second_parent" != "$release_commit" ]] ||
		! git -C "$REPO_ROOT" merge-base --is-ancestor "$release_parent" "$first_parent" ||
		! git -C "$REPO_ROOT" merge-base --is-ancestor "$first_parent" "$current_main"; then
		print_error "Protected release recovery head does not preserve the exact release/main parent topology"
		return 1
	fi
	return 0
}

_version_manager_find_protected_release_pr() {
	local repo="$1"
	local branch_name="$2"
	local owner="${repo%%/*}"
	local pulls_json=""

	_VERSION_MANAGER_PROTECTED_PR_JSON=""
	_VERSION_MANAGER_PROTECTED_PR_NUMBER=""
	pulls_json=$(gh api --method GET "repos/${repo}/pulls" \
		-f "head=${owner}:${branch_name}" -f state=all -F per_page=10 2>/dev/null) || return 1
	_VERSION_MANAGER_PROTECTED_PR_JSON=$(jq -c --arg branch "$branch_name" '
		[.[] | select(.head.ref == $branch and .base.ref == "main")]
		| sort_by(.number) | last // empty
	' <<<"$pulls_json") || return 1
	[[ -n "$_VERSION_MANAGER_PROTECTED_PR_JSON" ]] || return 0
	_VERSION_MANAGER_PROTECTED_PR_NUMBER=$(jq -er '.number' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	return 0
}

_version_manager_verify_protected_pr_head() {
	local expected_head="$1"
	local actual_head=""
	local base_ref=""

	[[ -n "$_VERSION_MANAGER_PROTECTED_PR_JSON" ]] || return 1
	actual_head=$(jq -r '.head.sha // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	base_ref=$(jq -r '.base.ref // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	if [[ "$actual_head" != "$expected_head" || "$base_ref" != "main" ]]; then
		print_error "Protected release PR head/base does not match the preserved recovery branch"
		return 1
	fi
	return 0
}

_version_manager_clear_stale_closed_protected_pr() {
	local expected_head="$1"
	local actual_head=""
	local pr_state=""

	[[ -n "$_VERSION_MANAGER_PROTECTED_PR_JSON" ]] || return 0
	actual_head=$(jq -r '.head.sha // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	pr_state=$(jq -r '.state // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	if [[ "$actual_head" == "$expected_head" || "$pr_state" != "$_VERSION_MANAGER_PR_STATE_CLOSED" ]]; then
		return 0
	fi
	# A prior closed PR for this deterministic branch cannot authorize its
	# advanced head. Clear only that stale result so a new exact-head PR can be
	# created; open mismatches continue to fail closed below.
	_VERSION_MANAGER_PROTECTED_PR_JSON=""
	_VERSION_MANAGER_PROTECTED_PR_NUMBER=""
	return 0
}

_version_manager_verify_protected_pr_identity() {
	local repo="$1"
	local branch_name="$2"
	local version="$3"
	local tag_object="$4"
	local release_commit="$5"
	local head_repo=""
	local base_repo=""
	local author_association=""
	local body=""
	local provenance_marker=""

	[[ -n "$_VERSION_MANAGER_PROTECTED_PR_JSON" ]] || return 1
	head_repo=$(jq -r '.head.repo.full_name // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	base_repo=$(jq -r '.base.repo.full_name // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	author_association=$(jq -r '.author_association // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	body=$(jq -r '.body // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	if [[ "$head_repo" != "$repo" || "$base_repo" != "$repo" ||
		"$(jq -r '.head.ref // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON")" != "$branch_name" ]]; then
		print_error "Protected release PR does not belong to the expected repository branch"
		return 1
	fi
	#aidevops:trust-boundary — exact-head auto-merge is allowed only for a
	# collaborator-authored same-repository PR carrying immutable provenance.
	case "$author_association" in
	OWNER | MEMBER | COLLABORATOR) ;;
	*)
		print_error "Protected release PR author is not a trusted repository collaborator"
		return 1
		;;
	esac
	provenance_marker="<!-- aidevops:release-provenance tag=v${version} tag-object=${tag_object} release-commit=${release_commit} merge-method=merge -->"
	case "$body" in
	*"$provenance_marker"*) ;;
	*)
		print_error "Protected release PR lacks matching immutable provenance metadata"
		return 1
		;;
	esac
	return 0
}

_version_manager_require_unowned_release_branch() {
	local branch_name="$1"
	local stale_head="$2"
	local repo=""
	local pulls_json=""

	repo=$(_version_manager_protected_repo_slug) || return 1
	# Inspect every PR, not just the latest or those targeting main. An open
	# PR owns the branch; a merged PR owns its immutable historical head.
	pulls_json=$(gh api --method GET "repos/${repo}/pulls" --paginate \
		-f "head=${repo%%/*}:${branch_name}" -f state=all -F per_page=100 2>/dev/null) || return 1
	if ! jq -e -s --arg head "$stale_head" '
		length > 0 and all(.[]; type == "array") and
		all(.[][]; .state != "open" and
			((.merged_at // "") == "" or .head.sha != $head))
	' <<<"$pulls_json" >/dev/null; then
		print_error "Existing protected release branch is owned by an open or merged PR"
		return 1
	fi
	return 0
}

_version_manager_prepare_protected_release_head() {
	local version="$1"
	local release_commit="$2"
	local release_parent="$3"
	local branch_name="$4"
	local push_output=""
	local stale_head=""
	local ancestry_rc=0
	local -a push_options=()

	git -C "$REPO_ROOT" fetch origin main --quiet || return 1
	if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$release_parent" origin/main; then
		print_error "Protected release recovery refused rewritten main provenance"
		return 1
	fi

	_version_manager_remote_branch_head "$branch_name" || return 1
	if [[ -n "$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" ]]; then
		_version_manager_fetch_recovery_branch "$branch_name" || return 1
		if _version_manager_verify_recovery_head \
			"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" "$release_commit" \
			"$release_parent" "$(git -C "$REPO_ROOT" rev-parse origin/main)"; then
			return 0
		fi
		# Only a previous attempt without the current release commit is stale.
		# Other invalid topology must still fail closed, not be overwritten.
		git -C "$REPO_ROOT" merge-base --is-ancestor "$release_commit" \
			"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" || ancestry_rc=$?
		if [[ "$ancestry_rc" -ne 1 ]]; then
			print_error "Existing protected release branch has incompatible provenance"
			return 1
		fi
		stale_head="$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD"
		push_options=("--force-with-lease=refs/heads/${branch_name}:${stale_head}")
	fi

	if git -C "$REPO_ROOT" merge-base --is-ancestor "$release_commit" origin/main; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="main-reachable"
		_VERSION_MANAGER_PROTECTED_RELEASE_HEAD=$(git -C "$REPO_ROOT" rev-parse origin/main) || return 1
		return 0
	fi

	if git -C "$REPO_ROOT" merge-base --is-ancestor origin/main "$release_commit"; then
		git -C "$REPO_ROOT" checkout --detach --quiet "$release_commit" || return 1
	else
		git -C "$REPO_ROOT" checkout --detach --quiet origin/main || return 1
		if ! git -C "$REPO_ROOT" -c commit.gpgsign=false merge --no-ff --no-edit \
			-m "chore(release): preserve signed v${version} commit" "$release_commit"; then
			git -C "$REPO_ROOT" merge --abort >/dev/null 2>&1 || true
			git -C "$REPO_ROOT" checkout --detach --quiet "$release_commit" || true
			print_error "Protected release commit conflicts with current origin/main"
			return 1
		fi
	fi

	_VERSION_MANAGER_PROTECTED_RELEASE_HEAD=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null) || return 1
	if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$release_commit" \
		"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" ||
		! git -C "$REPO_ROOT" merge-base --is-ancestor origin/main \
			"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD"; then
		print_error "Protected release branch does not retain both required parents"
		return 1
	fi

	if [[ -n "$stale_head" ]]; then
		_version_manager_require_unowned_release_branch "$branch_name" "$stale_head" || return 1
	fi
	_version_manager_require_aggregate_fence || return 1
	# GH#34434: release-tool push; skip only the dependency-bound repo-verify guard.
	if push_output=$(AIDEVOPS_PREPUSH_REPO_VERIFY=0 git -C "$REPO_ROOT" push origin \
		${push_options[@]+"${push_options[@]}"} \
		"${_VERSION_MANAGER_PROTECTED_RELEASE_HEAD}:refs/heads/${branch_name}" 2>&1); then
		return 0
	fi
	# A concurrent creator may have won the branch race. Reuse only an exact,
	# provenance-preserving remote head; never retry a rejected stale-head lease.
	_version_manager_remote_branch_head "$branch_name" || return 1
	if [[ -n "$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" ]]; then
		_version_manager_fetch_recovery_branch "$branch_name" || return 1
		if _version_manager_verify_recovery_head \
			"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" "$release_commit" \
			"$release_parent" "$(git -C "$REPO_ROOT" rev-parse origin/main)"; then
			return 0
		fi
	fi
	print_error "Could not publish protected release recovery branch"
	[[ -z "$push_output" ]] || print_info "Git rejected the recovery branch push"
	return 1
}

_version_manager_write_protected_pr_body() {
	local body_file="$1"
	local repo="$2"
	local version="$3"
	local tag_object="$4"
	local release_commit="$5"
	local source_pr="${VERSION_MANAGER_SOURCE_PR:-}"
	local signature_helper="${AIDEVOPS_VERSION_MANAGER_SIGNATURE_HELPER:-${SCRIPT_DIR}/gh-signature-helper.sh}"

	{
		printf '## Summary\n\n'
		printf 'Route v%s through protected `main` without rebasing, amending, or recreating its signed release commit.\n\n' "$version"
		printf '## Immutable provenance\n\n'
		printf -- '- Release tag: `v%s`\n' "$version"
		printf -- '- Signed tag object: `%s`\n' "$tag_object"
		printf -- '- Release commit: `%s`\n' "$release_commit"
		printf -- '- Required merge method: merge commit (never squash or rebase)\n'
		if [[ "$source_pr" =~ ^[0-9]+$ ]]; then
			printf -- '- Source publication: Ref #%s\n' "$source_pr"
		fi
		printf '\nRequired checks and review gates remain authoritative. The final `v%s` ref must not be pushed until this exact release commit is reachable from `main`.\n\n' "$version"
		printf '<!-- aidevops:release-provenance tag=v%s tag-object=%s release-commit=%s merge-method=merge -->\n' \
			"$version" "$tag_object" "$release_commit"
	} >"$body_file" || return 1

	if [[ "$repo" == "marcusquinn/aidevops" ]]; then
		[[ -x "$signature_helper" ]] || return 1
		bash "$signature_helper" footer >>"$body_file" || return 1
	fi
	return 0
}

_version_manager_queue_exact_merge() {
	local repo="$1"
	local branch_name="$2"
	local expected_head="$3"
	local pr_number="$4"
	local version="$5"
	local tag_object="$6"
	local release_commit="$7"
	local merge_output=""
	local merge_rc=0
	local state=""
	local auto_merge=""
	local is_draft=""

	_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
	_version_manager_verify_protected_pr_head "$expected_head" || return 1
	_version_manager_verify_protected_pr_identity "$repo" "$branch_name" "$version" \
		"$tag_object" "$release_commit" || return 1
	is_draft=$(jq -r '.draft // false' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	if [[ "$is_draft" == "true" ]]; then
		_version_manager_require_aggregate_fence || return 1
		gh pr ready "$pr_number" --repo "$repo" >/dev/null 2>&1 || return 1 # aidevops-allow: raw-gh-wrapper
	fi

	_version_manager_require_aggregate_fence || return 1
	merge_output=$(gh pr merge "$pr_number" --repo "$repo" --auto --merge \
		--match-head-commit "$expected_head" 2>&1) || merge_rc=$? # aidevops-allow: raw-gh-wrapper
	if [[ "$merge_rc" -eq 0 ]]; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="$_VERSION_MANAGER_RELEASE_RESULT_QUEUED"
		return 0
	fi

	_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
	_version_manager_verify_protected_pr_head "$expected_head" || return 1
	state=$(jq -r '.state // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	auto_merge=$(jq -r 'if .auto_merge == null then "" else "configured" end' \
		<<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	if [[ "$state" == "$_VERSION_MANAGER_PR_STATE_CLOSED" && "$(jq -r '.merged_at // ""' \
		<<<"$_VERSION_MANAGER_PROTECTED_PR_JSON")" != "" ]]; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="merged"
		return 0
	fi
	if [[ "$auto_merge" == "configured" ]]; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="$_VERSION_MANAGER_RELEASE_RESULT_QUEUED"
		return 0
	fi
	#aidevops:trust-boundary — GH#42046: when all required checks are already green,
	# GitHub rejects `--auto` ("clean status"). Fall back to an immediate exact-head
	# merge commit only after re-verifying collaborator provenance identity and the
	# aggregate fence; never fall back to squash or unverified heads.
	if [[ "$state" == "$_VERSION_MANAGER_PR_STATE_OPEN" ]] &&
		grep -Eiq 'clean status|already mergeable|not allowed.*clean' <<<"$merge_output"; then
		_version_manager_verify_protected_pr_identity "$repo" "$branch_name" "$version" \
			"$tag_object" "$release_commit" || return 1
		_version_manager_require_aggregate_fence || return 1
		if gh pr merge "$pr_number" --repo "$repo" --merge \
			--match-head-commit "$expected_head" >/dev/null 2>&1; then # aidevops-allow: raw-gh-wrapper
			_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="merged"
			return 0
		fi
	fi

	# Prevent generic squash automation from destroying ancestry when native
	# merge queueing is unavailable. Reconciliation retries the exact merge.
	_version_manager_require_aggregate_fence || return 1
	if gh pr ready "$pr_number" --repo "$repo" --undo >/dev/null 2>&1; then # aidevops-allow: raw-gh-wrapper
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="queued-draft"
		print_warning "Protected release PR #${pr_number} is preserved as a draft because exact merge queueing was unavailable"
		return 0
	fi
	print_error "Could not queue or safely hold protected release PR #${pr_number}"
	[[ -z "$merge_output" ]] || print_info "GitHub rejected the exact merge request"
	return 1
}

_version_manager_create_or_reuse_protected_pr() {
	local repo="$1"
	local version="$2"
	local branch_name="$3"
	local recovery_head="$4"
	local tag_object="$5"
	local release_commit="$6"
	local body_file=""
	local create_output=""
	local create_rc=0
	local origin_label="origin:interactive"
	local -a create_args=()

	_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
	_version_manager_clear_stale_closed_protected_pr "$recovery_head" || return 1
	if [[ -z "$_VERSION_MANAGER_PROTECTED_PR_NUMBER" ]]; then
		body_file=$(mktemp) || return 1
		_version_manager_write_protected_pr_body "$body_file" "$repo" "$version" \
			"$tag_object" "$release_commit" || {
			rm -f "$body_file"
			return 1
		}
		create_args=(--repo "$repo" --head "$branch_name" --base main
			--title "chore(release): preserve signed v${version} publication"
			--body-file "$body_file")
		if [[ "$repo" == "marcusquinn/aidevops" ]]; then
			if declare -F _version_manager_is_headless_task_worker >/dev/null 2>&1 &&
				_version_manager_is_headless_task_worker; then
				origin_label="origin:worker"
			fi
			create_args+=(--label "$origin_label" --label "status:in-review" --label "release")
		fi
		_version_manager_require_aggregate_fence || return 1
		create_output=$(gh pr create "${create_args[@]}" 2>&1) || create_rc=$? # aidevops-allow: raw-gh-wrapper
		rm -f "$body_file"
		_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
		if [[ -z "$_VERSION_MANAGER_PROTECTED_PR_NUMBER" ]]; then
			print_error "Protected-main push was rejected and no recovery PR could be created"
			[[ "$create_rc" -eq 0 || -z "$create_output" ]] || print_info "GitHub rejected PR creation"
			return 1
		fi
	fi

	_version_manager_verify_protected_pr_head "$recovery_head" || return 1
	_VERSION_MANAGER_PROTECTED_PR_NUMBER=$(jq -er '.number' \
		<<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	_version_manager_queue_exact_merge "$repo" "$branch_name" "$recovery_head" \
		"$_VERSION_MANAGER_PROTECTED_PR_NUMBER" "$version" "$tag_object" \
		"$release_commit" || return 1
	print_success "Protected release PR #${_VERSION_MANAGER_PROTECTED_PR_NUMBER} preserves v${version} provenance"
	print_info "Required checks and review gates remain enforced on exact head ${recovery_head}"
	return 0
}

# Snapshot publication may lag main, but only for a cryptographically verified
# tag explicitly binding the immutable range and direct release parent. A
# recovery-pinned aggregate (GH#34710) binds its reviewed aggregate merge the
# same way: the signed pin must equal the direct parent and the source PR must
# be that commit's immutable aggregator identity.
_version_manager_is_signed_snapshot() {
	local tag_name="$1"
	local base=""
	local source=""
	local source_pr=""
	local pin=""
	local aggregator_pr=""
	local verification=""
	local tagger=""
	local tag_ref="refs/tags/$tag_name"
	_VERSION_MANAGER_SNAPSHOT_SIGNATURE_UNTRUSTED=0
	base=$(git -C "$REPO_ROOT" for-each-ref --format='%(contents:body)' "$tag_ref" |
		awk '/^Aidevops-Snapshot-Base: / {print $2}') || return 1
	source=$(git -C "$REPO_ROOT" for-each-ref --format='%(contents:body)' "$tag_ref" |
		awk '/^Aidevops-Source-Merge: / {print $2}') || return 1
	[[ "$source" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$(git -C "$REPO_ROOT" rev-parse "${tag_ref}^{commit}^1")" == "$source" ]] || return 1
	if [[ -n "$base" ]]; then
		[[ "$base" =~ ^[0-9a-f]{40}$ ]] || return 1
		git -C "$REPO_ROOT" merge-base --is-ancestor "$base" "$source" || return 1
	else
		pin=$(git -C "$REPO_ROOT" for-each-ref --format='%(contents:body)' "$tag_ref" |
			awk '/^Aidevops-Aggregate-Pin: / {print $2}') || return 1
		source_pr=$(git -C "$REPO_ROOT" for-each-ref --format='%(contents:body)' "$tag_ref" |
			awk '/^Aidevops-Source-PR: / {print $2}') || return 1
		[[ "$pin" == "$source" && "$source_pr" =~ ^[0-9]+$ ]] || return 1
		aggregator_pr=$(git -C "$REPO_ROOT" log -1 --format='%B' "$source" |
			git -C "$REPO_ROOT" interpret-trailers --parse |
			awk '/^Aidevops-Release-Aggregator-PR: / {print $2}') || return 1
		[[ "$aggregator_pr" == "$source_pr" ]] || return 1
	fi
	if ! verification=$(git -C "$REPO_ROOT" verify-tag "$tag_name" 2>&1); then
		_VERSION_MANAGER_SNAPSHOT_SIGNATURE_UNTRUSTED=1
		print_error "Snapshot ${tag_name} is signature-unverified on this host (signer-untrusted)"
		tagger=$(git -C "$REPO_ROOT" for-each-ref --format='%(taggername) %(taggeremail)' "$tag_ref") || tagger="unknown"
		print_info "Tagger (unverified identity): $tagger"
		# Git's diagnostics identify the signer/fingerprint without reading keys.
		print_info "$verification"
		print_info "Verify the exact tag object's GitHub signing-key registration and local signer trust; do not recreate the tag or aggregate"
		return 1
	fi
	return 0
}

# Print a bounded, credential-redacted tail of Git push output so operators can
# tell transient failures from ruleset, hook, or auth rejections.
_version_manager_print_push_rejection() {
	local push_output="$1"
	local tail_text=""
	local line=""

	print_info "Git rejected the exact tag push"
	[[ -n "$push_output" ]] || return 0
	local redacted=""
	redacted=$(printf '%s\n' "$push_output" |
		sed -E \
			-e 's#(https?|ssh)://[^/@[:space:]]+@#\1://[redacted]@#g' \
			-e 's#(gh[pousr]_|github_pat_)[A-Za-z0-9_]+#[redacted]#g' \
			-e 's#([Tt]oken|[Pp]assword|[Aa]uthorization)([=:] *)[^[:space:]]+#\1\2[redacted]#g')
	tail_text=$(printf '%s\n' "$redacted" |
		grep -E '^(remote:|error:|fatal:|!| ! |hint:)' | tail -n 5) || true
	[[ -n "$tail_text" ]] || tail_text=$(printf '%s\n' "$redacted" | tail -n 2)
	while IFS= read -r line; do
		[[ -z "$line" ]] || print_info "  git: ${line:0:300}"
	done <<<"$tail_text"
	return 0
}

_version_manager_publish_reachable_tag() {
	local tag_name="$1"
	local push_output=""
	local release_tree=""
	local main_tree=""

	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT=""
	_version_manager_classify_remote_tag "$tag_name" || return 1
	case "$_VERSION_MANAGER_REMOTE_TAG_STATE" in
	matching)
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="remote-tag-present"
		return 0
		;;
	absent) ;;
	*) return 1 ;;
	esac
	git -C "$REPO_ROOT" fetch origin main --quiet || return 1
	if ! git -C "$REPO_ROOT" merge-base --is-ancestor \
		"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" origin/main; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="not-reachable"
		return 0
	fi
	release_tree=$(git -C "$REPO_ROOT" rev-parse "${_VERSION_MANAGER_LOCAL_TAG_COMMIT}^{tree}" 2>/dev/null) || return 1
	main_tree=$(git -C "$REPO_ROOT" rev-parse "origin/main^{tree}" 2>/dev/null) || return 1
	if [[ "$release_tree" != "$main_tree" ]] && ! _version_manager_is_signed_snapshot "$tag_name"; then
		if [[ "${_VERSION_MANAGER_SNAPSHOT_SIGNATURE_UNTRUSTED:-0}" == "1" ]]; then
			_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="signer-untrusted"
			return 1
		fi
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="aggregation-required"
		print_error "Refusing to publish ${tag_name}: protected main has a different tree from the signed release commit"
		print_info "Create a newly reviewed exact-tip aggregation release; no tag or package channel was mutated"
		return 1
	fi
	_version_manager_require_aggregate_fence || return 1
	# GH#34434: release-tool push; skip only the dependency-bound repo-verify guard.
	if ! push_output=$(AIDEVOPS_PREPUSH_REPO_VERIFY=0 git -C "$REPO_ROOT" push origin \
		"refs/tags/${tag_name}:refs/tags/${tag_name}" 2>&1); then
		print_error "Failed to publish preserved ${tag_name} after main became reachable"
		_version_manager_print_push_rejection "$push_output"
		return 1
	fi
	_version_manager_classify_remote_tag "$tag_name" || return 1
	[[ "$_VERSION_MANAGER_REMOTE_TAG_STATE" == "$_VERSION_MANAGER_TAG_STATE_MATCHING" ]] || return 1
	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="tag-pushed"
	return 0
}

# GH#34753: GitHub rejects annotated tag objects at non-refs/tags refs
# ("fatal error in commit_refs"). The signed tag therefore travels as the exact
# raw bytes in blob `tag` of an unsigned commit envelope whose only parent is
# the tagged release commit. Content addressing keeps the guarantee: recovery
# accepts only bytes whose tag hash equals the pinned provenance object.
_version_manager_build_staged_tag_envelope() {
	local tag_object="$1"
	local release_commit="$2"
	local bytes_file="" blob="" tree="" commit_time=""

	_VERSION_MANAGER_STAGED_TAG_ENVELOPE=""
	bytes_file=$(mktemp) || return 1
	if ! git -C "$REPO_ROOT" cat-file tag "$tag_object" >"$bytes_file" ||
		! blob=$(git -C "$REPO_ROOT" hash-object -w "$bytes_file"); then
		rm -f "$bytes_file"
		return 1
	fi
	rm -f "$bytes_file"
	tree=$(printf '100644 blob %s\ttag\n' "$blob" | git -C "$REPO_ROOT" mktree) || return 1
	commit_time=$(git -C "$REPO_ROOT" log -1 --format=%ct "$release_commit") || return 1
	# Fixed identity and time make the envelope reproducible across hosts.
	_VERSION_MANAGER_STAGED_TAG_ENVELOPE=$(GIT_AUTHOR_NAME="aidevops release staging" \
		GIT_AUTHOR_EMAIL="release-staging@aidevops.invalid" \
		GIT_AUTHOR_DATE="${commit_time} +0000" \
		GIT_COMMITTER_NAME="aidevops release staging" \
		GIT_COMMITTER_EMAIL="release-staging@aidevops.invalid" \
		GIT_COMMITTER_DATE="${commit_time} +0000" \
		git -C "$REPO_ROOT" commit-tree --no-gpg-sign -p "$release_commit" \
		-m "aidevops release tag staging ${tag_object}" "$tree") || return 1
	return 0
}

# Restore the tag carried by a fetched staging envelope; callers must compare
# _VERSION_MANAGER_STAGED_TAG_OBJECT with their pinned provenance object.
_version_manager_decode_staged_tag() {
	local envelope="$1"
	local bytes_file=""

	_VERSION_MANAGER_STAGED_TAG_OBJECT=""
	[[ "$(git -C "$REPO_ROOT" cat-file -t "$envelope" 2>/dev/null)" == "commit" ]] || return 1
	bytes_file=$(mktemp) || return 1
	if ! git -C "$REPO_ROOT" cat-file blob "${envelope}:tag" >"$bytes_file" 2>/dev/null ||
		! _VERSION_MANAGER_STAGED_TAG_OBJECT=$(git -C "$REPO_ROOT" hash-object -t tag -w "$bytes_file"); then
		rm -f "$bytes_file"
		_VERSION_MANAGER_STAGED_TAG_OBJECT=""
		return 1
	fi
	rm -f "$bytes_file"
	return 0
}

_version_manager_stage_protected_tag() {
	local tag_name="$1"
	local tag_object="$2"
	local staging_ref="refs/aidevops/release-tags/${tag_name}" existing="" fetched=""
	local release_commit=""
	existing=$(git -C "$REPO_ROOT" ls-remote origin "$staging_ref") || return 1
	if [[ -n "$existing" ]]; then
		git -C "$REPO_ROOT" fetch --no-tags origin "$staging_ref" --quiet || return 1
		fetched=$(git -C "$REPO_ROOT" rev-parse FETCH_HEAD) || return 1
		_version_manager_decode_staged_tag "$fetched" || return 1
		[[ "$_VERSION_MANAGER_STAGED_TAG_OBJECT" == "$tag_object" ]]
		return $?
	fi
	release_commit=$(git -C "$REPO_ROOT" rev-parse "${tag_object}^{commit}") || return 1
	_version_manager_build_staged_tag_envelope "$tag_object" "$release_commit" || return 1
	_version_manager_require_aggregate_fence || return 1
	# The empty lease is create-only CAS, not permission to replace an object.
	AIDEVOPS_PREPUSH_REPO_VERIFY=0 git -C "$REPO_ROOT" push --force-with-lease="${staging_ref}:" \
		origin "${_VERSION_MANAGER_STAGED_TAG_ENVELOPE}:${staging_ref}" || return 1
	return 0
}

_version_manager_queue_protected_main_release() {
	local version="$1"
	local tag_name="v${version}"
	local repo=""
	local release_commit=""
	local release_parent=""
	local tag_object=""
	local branch_name=""

	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT=""
	_VERSION_MANAGER_PROTECTED_PR_NUMBER=""
	_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH=""
	VERSION_MANAGER_PRESERVE_RELEASE_STATE=1
	export VERSION_MANAGER_PRESERVE_RELEASE_STATE
	repo=$(_version_manager_protected_repo_slug) || {
		print_error "Cannot resolve repository for protected-main release recovery"
		return 1
	}
	_version_manager_local_tag_identity "$tag_name" || return 1
	tag_object="$_VERSION_MANAGER_LOCAL_TAG_OBJECT"
	release_commit="$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
	release_parent=$(git -C "$REPO_ROOT" rev-parse "${release_commit}^" 2>/dev/null) || return 1
	branch_name=$(_version_manager_protected_release_branch_name "$version") || return 1
	_VERSION_MANAGER_PROTECTED_RELEASE_BRANCH="$branch_name"

	_version_manager_prepare_protected_release_head "$version" "$release_commit" \
		"$release_parent" "$branch_name" || return 1
	_version_manager_local_tag_identity "$tag_name" || return 1
	if [[ "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" != "$tag_object" ||
		"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" != "$release_commit" ]]; then
		print_error "Protected release recovery changed immutable tag provenance"
		return 1
	fi

	if [[ "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" == "main-reachable" ]]; then
		_version_manager_publish_reachable_tag "$tag_name" || return 1
		return 0
	fi
	# Preserve the original signed object on a fetchable, non-publication ref
	# before the PR can merge. Never force a competing object at this name.
	_version_manager_stage_protected_tag "$tag_name" "$tag_object" || return 1
	_version_manager_create_or_reuse_protected_pr "$repo" "$version" "$branch_name" \
		"$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD" "$tag_object" "$release_commit" || return 1
	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="$_VERSION_MANAGER_RELEASE_RESULT_QUEUED"
	return 0
}

_version_manager_verify_protected_pr_state() {
	local pr_state="$1"
	local merged_at="$2"

	case "$pr_state" in
	"$_VERSION_MANAGER_PR_STATE_OPEN") [[ -z "$merged_at" ]] || return 1 ;;
	"$_VERSION_MANAGER_PR_STATE_CLOSED")
		if [[ ! "$merged_at" =~ $_VERSION_MANAGER_TIMESTAMP_REGEX ]]; then
			print_error "Protected release PR #${_VERSION_MANAGER_PROTECTED_PR_NUMBER} lacks valid merge evidence"
			return 1
		fi
		;;
	*) return 1 ;;
	esac
	return 0
}

_version_manager_actions_incident_active() {
	[[ "${AIDEVOPS_SKIP_GITHUB_ACTIONS_STATUS:-0}" != "1" ]] || return 1
	local helper="${AIDEVOPS_GH_STATUS_HELPER:-${SCRIPT_DIR}/gh-status-helper.sh}"
	local status_rc=0
	[[ -x "$helper" ]] || return 1
	"$helper" check-actions --json >/dev/null 2>&1 || status_rc=$?
	[[ "$status_rc" -eq 1 ]]
	return $?
}

_version_manager_zero_job_startup_failures() {
	local repo="$1"
	local pr_head="$2"
	local runs_json="" candidates="" run_id="" total="" found=1

	runs_json=$(gh api -X GET "repos/${repo}/actions/runs" \
		-f head_sha="$pr_head" -f per_page=100 2>/dev/null) || return 1
	candidates=$(jq -r --arg head "$pr_head" '
		(.workflow_runs // [])
		| map(select(.head_sha == $head))
		| group_by(.workflow_id)
		| map(max_by(.run_number // 0))
		| .[]
		| select(.status == "completed" and .conclusion == "startup_failure")
		| .id' <<<"$runs_json" 2>/dev/null) || return 1
	while IFS= read -r run_id; do
		[[ "$run_id" =~ ^[0-9]+$ ]] || continue
		total=$(gh api -X GET "repos/${repo}/actions/runs/${run_id}/jobs" \
			-f per_page=1 --jq '.total_count' 2>/dev/null) || continue
		[[ "$total" == "0" ]] || continue
		printf '%s\n' "$run_id"
		found=0
	done <<<"$candidates"
	return "$found"
}

_version_manager_reopen_protected_pr_once() {
	local repo="$1"
	local pr_number="$2"
	local pr_head="$3"
	local state_dir="$4"
	local reopen_guard="${state_dir}/${repo//\//-}-${pr_number}-${pr_head}-reopen"

	mkdir -p "$state_dir" 2>/dev/null || return 1
	mkdir "$reopen_guard" 2>/dev/null || return 1
	#aidevops:trust-boundary — PR identity and collaborator ownership were verified by _version_manager_lookup_protected_pr.
	gh pr close "$pr_number" --repo "$repo" >/dev/null 2>&1 || return 1
	if gh pr reopen "$pr_number" --repo "$repo" >/dev/null 2>&1 ||
		gh pr reopen "$pr_number" --repo "$repo" >/dev/null 2>&1; then
		printf 'PROTECTED_RELEASE_CI_RECOVERY=reopened pr=%s head=%s\n' "$pr_number" "${pr_head:0:12}"
		return 0
	fi
	print_error "Protected release PR #${pr_number} was closed for CI recovery but reopen failed; reopen manually"
	return 1
}

_version_manager_recover_protected_pr_startup_failures() {
	local repo="$1"
	local pr_number="$2"
	local pr_head="$3"
	local mode="$4"
	local runs="" run_id="" count=0 rerun_ok=0 rerun_failed=0
	local state_root="${AIDEVOPS_TEMP_DIR:-${HOME:+$HOME/.aidevops/.agent-workspace/tmp}}"
	local state_dir="${AIDEVOPS_RELEASE_STARTUP_RECOVERY_STATE_DIR:-${state_root:+$state_root/release-startup-failure-recovery}}"

	if _version_manager_actions_incident_active; then
		printf 'ACTIONS_INCIDENT=active\n'
		return 0
	fi
	runs=$(_version_manager_zero_job_startup_failures "$repo" "$pr_head") || return 0
	count=$(printf '%s\n' "$runs" | grep -cE '^[0-9]+$' || true)
	[[ "$count" -gt 0 ]] || return 0
	printf 'ZERO_JOB_STARTUP_FAILURES=%s\n' "$count"
	[[ "$mode" == "$_VERSION_MANAGER_MODE_RECONCILE" && -n "$state_dir" ]] || return 0
	mkdir -p "$state_dir" 2>/dev/null || return 0
	while IFS= read -r run_id; do
		[[ "$run_id" =~ ^[0-9]+$ ]] || continue
		mkdir "${state_dir}/${repo//\//-}-${pr_number}-${pr_head}-${run_id}" 2>/dev/null || continue
		if gh run rerun "$run_id" --repo "$repo" >/dev/null 2>&1; then
			rerun_ok=$((rerun_ok + 1))
		else
			rerun_failed=$((rerun_failed + 1))
		fi
	done <<<"$runs"
	if [[ "$rerun_ok" -gt 0 ]]; then
		printf 'PROTECTED_RELEASE_CI_RECOVERY=rerun count=%s pr=%s\n' "$rerun_ok" "$pr_number"
	fi
	if [[ "$rerun_failed" -gt 0 ]]; then
		_version_manager_reopen_protected_pr_once "$repo" "$pr_number" "$pr_head" "$state_dir" || true
	fi
	return 0
}

#aidevops:trust-boundary — retries must not accept a replacement merge
# with the same parents after an interrupted branch was pinned (GH#42742).
_version_manager_verify_interrupted_pin() {
	local lane="$1"
	local tag_name="$2"
	local pr_head="$3"
	[[ -n "$lane" ]] || return 0
	jq -e --arg tag "$tag_name" --arg head "$pr_head" \
		--arg object "$_VERSION_MANAGER_LOCAL_TAG_OBJECT" --arg commit "$_VERSION_MANAGER_LOCAL_TAG_COMMIT" '
		.preserved_tag_recovery.protected_head == null or
		(.tag == $tag and (.preserved_tag_recovery |
			.protected_head == $head and .tag_object == $object and .release_commit == $commit))
	' <<<"$lane" >/dev/null || return 1
	return 0
}

_version_manager_reconcile_protected_release_tag() {
	local repo="$1"
	local tag_name="$2"
	local mode="$3"
	local lane="${4:-}"
	local version="${tag_name#v}"
	local branch_name=""
	local pr_state=""
	local merged_at=""
	local pr_head=""
	local remote_branch_head=""
	local release_parent=""
	local current_main=""

	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT=""
	[[ "$mode" == "status" || "$mode" == "$_VERSION_MANAGER_MODE_RECONCILE" ]] || return 1
	_version_manager_classify_remote_tag "$tag_name" || return 1
	if [[ "$_VERSION_MANAGER_REMOTE_TAG_STATE" == "$_VERSION_MANAGER_TAG_STATE_MATCHING" ]]; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="remote-tag-present"
		return 0
	fi
	[[ "$_VERSION_MANAGER_REMOTE_TAG_STATE" == "$_VERSION_MANAGER_TAG_STATE_ABSENT" ]] || return 1

	_version_manager_fetch_origin_main "$mode" || return 1
	release_parent=$(git -C "$REPO_ROOT" rev-parse \
		"${_VERSION_MANAGER_LOCAL_TAG_COMMIT}^" 2>/dev/null) || return 1
	current_main=$(git -C "$REPO_ROOT" rev-parse origin/main 2>/dev/null) || return 1
	branch_name=$(_version_manager_protected_release_branch_name "$version") || return 1
	_version_manager_find_protected_release_pr "$repo" "$branch_name" || return 1
	if [[ -z "$_VERSION_MANAGER_PROTECTED_PR_NUMBER" ]]; then
		_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="$_VERSION_MANAGER_RELEASE_PR_MISSING"
		printf 'Protected release PR is not yet queued for preserved %s\n' "$tag_name"
		return 0
	fi
	pr_head=$(jq -r '.head.sha // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	_version_manager_verify_protected_pr_head "$pr_head" || return 1
	_version_manager_verify_interrupted_pin "$lane" "$tag_name" "$pr_head" || return 1
	_version_manager_verify_protected_pr_identity "$repo" "$branch_name" "$version" \
		"$_VERSION_MANAGER_LOCAL_TAG_OBJECT" "$_VERSION_MANAGER_LOCAL_TAG_COMMIT" || return 1
	pr_state=$(jq -r '.state // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	merged_at=$(jq -r '.merged_at // ""' <<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	_version_manager_verify_protected_pr_state "$pr_state" "$merged_at" || return 1
	_version_manager_remote_branch_head "$branch_name" || return 1
	remote_branch_head="$_VERSION_MANAGER_PROTECTED_RELEASE_HEAD"
	if [[ -n "$remote_branch_head" && "$remote_branch_head" != "$pr_head" ]]; then
		print_error "Protected release PR head no longer matches its remote branch"
		return 1
	fi
	if [[ -n "$remote_branch_head" ]]; then
		_version_manager_fetch_recovery_branch "$branch_name" || return 1
	elif [[ "$pr_state" == "$_VERSION_MANAGER_PR_STATE_OPEN" ]]; then
		print_error "Open protected release PR head no longer has its remote branch"
		return 1
	elif ! git -C "$REPO_ROOT" cat-file -e "${pr_head}^{commit}" 2>/dev/null; then
		print_error "Merged protected release PR head is unavailable for verification"
		return 1
	fi
	_version_manager_verify_recovery_head "$pr_head" \
		"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" "$release_parent" "$current_main" || return 1
	if ! git -C "$REPO_ROOT" merge-base --is-ancestor \
		"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" "$pr_head"; then
		print_error "Protected release PR does not contain the signed release commit"
		return 1
	fi
	if [[ "$pr_state" == "$_VERSION_MANAGER_PR_STATE_CLOSED" ]]; then
		_version_manager_fetch_origin_main "$mode" || return 1
		if ! git -C "$REPO_ROOT" merge-base --is-ancestor \
			"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" origin/main; then
			print_error "Merged protected release PR did not preserve release ancestry"
			return 1
		fi
		if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$pr_head" origin/main; then
			print_error "Merged protected release PR head is not reachable from main"
			return 1
		fi
		if [[ "$mode" == "$_VERSION_MANAGER_MODE_RECONCILE" ]]; then
			_version_manager_publish_reachable_tag "$tag_name" || return 1
			printf 'release:queued tag=%s correlation=%s\n' \
				"$tag_name" "$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
		else
			_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="tag-ready"
		fi
		return 0
	fi
	#aidevops:trust-boundary — GH#42046: run startup_failure recovery (which may
	# close+reopen the PR and clear GitHub native auto-merge) BEFORE queuing exact
	# merge so a reopened provenance-verified protected PR always ends armed.
	_version_manager_recover_protected_pr_startup_failures \
		"$repo" "$_VERSION_MANAGER_PROTECTED_PR_NUMBER" "$pr_head" "$mode"
	if [[ "$mode" == "$_VERSION_MANAGER_MODE_RECONCILE" ]]; then
		_version_manager_queue_exact_merge "$repo" "$branch_name" "$pr_head" \
			"$_VERSION_MANAGER_PROTECTED_PR_NUMBER" "$version" \
			"$_VERSION_MANAGER_LOCAL_TAG_OBJECT" \
			"$_VERSION_MANAGER_LOCAL_TAG_COMMIT" || return 1
	fi
	_VERSION_MANAGER_PROTECTED_RELEASE_RESULT="pr-pending"
	printf 'release:queued pr=%s tag=%s head=%s\n' \
		"$_VERSION_MANAGER_PROTECTED_PR_NUMBER" "$tag_name" "$pr_head"
	return 0
}

_version_manager_verify_protected_release_supersession() {
	local repo="$1"
	local source_tag="$2"
	local successor_commit="$3"
	local source_tag_object=""
	local source_commit=""
	local protected_pr=""
	local protected_head=""
	local protected_merged_at=""

	_VERSION_MANAGER_PROTECTED_SUPERSESSION_JSON=""
	[[ "$successor_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	_version_manager_reconcile_protected_release_tag "$repo" "$source_tag" status \
		>/dev/null || return 1
	[[ "$_VERSION_MANAGER_PROTECTED_RELEASE_RESULT" == "tag-ready" ]] || return 1

	source_tag_object="$_VERSION_MANAGER_LOCAL_TAG_OBJECT"
	source_commit="$_VERSION_MANAGER_LOCAL_TAG_COMMIT"
	protected_pr="$_VERSION_MANAGER_PROTECTED_PR_NUMBER"
	protected_head=$(jq -r '.head.sha // ""' \
		<<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	protected_merged_at=$(jq -r '.merged_at // ""' \
		<<<"$_VERSION_MANAGER_PROTECTED_PR_JSON") || return 1
	[[ "$source_tag_object" =~ ^[0-9a-f]{40}$ && "$source_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$protected_pr" =~ ^[0-9]+$ && "$protected_head" =~ ^[0-9a-f]{40}$ ]] || return 1
	[[ "$protected_merged_at" =~ $_VERSION_MANAGER_TIMESTAMP_REGEX ]] || return 1
	git -C "$REPO_ROOT" merge-base --is-ancestor "$source_commit" "$successor_commit" || return 1
	git -C "$REPO_ROOT" merge-base --is-ancestor "$protected_head" "$successor_commit" || return 1

	_VERSION_MANAGER_PROTECTED_SUPERSESSION_JSON=$(jq -cn \
		--arg source_tag "$source_tag" --arg source_tag_object "$source_tag_object" \
		--arg source_commit "$source_commit" --argjson protected_pr "$protected_pr" \
		--arg protected_head "$protected_head" --arg protected_merged_at "$protected_merged_at" \
		'{source_tag:$source_tag,source_tag_object:$source_tag_object,
		  source_commit:$source_commit,protected_pr:$protected_pr,
		  protected_head:$protected_head,protected_merged_at:$protected_merged_at}') || return 1
	return 0
}
