#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Transactional recovery for a signed release tag that never reached a remote.

[[ -n "${_FULL_LOOP_RELEASE_AGGREGATE_RECOVERY_LOADED:-}" ]] && return 0
_FULL_LOOP_RELEASE_AGGREGATE_RECOVERY_LOADED=1

# shellcheck source=./shared-worktree-create.sh
source "${BASH_SOURCE[0]%/*}/shared-worktree-create.sh"

_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT=""
_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED=""
_FULL_LOOP_AGGREGATE_RECOVERY_PREVIOUS_AUTH=""
_FULL_LOOP_AGGREGATE_RECOVERY_LANE_SNAPSHOT=""
_FULL_LOOP_AGGREGATE_RECOVERY_TAG_SOURCE_JSON=""
_FULL_LOOP_AGGREGATE_RECOVERY_EXISTING_CONTEXT="none"
# Optional reviewed aggregate merge commit behind main (GH#34710); empty = exact tip.
_FULL_LOOP_AGGREGATE_RECOVERY_PIN="${_FULL_LOOP_AGGREGATE_RECOVERY_PIN:-}"
_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_PR=""
_FULL_LOOP_FAILED_PREPUBLICATION_SOURCE_MERGE=""
_FULL_LOOP_FAILED_PREPUBLICATION_TAG=""
_FULL_LOOP_RESERVED_RECOVERY_PHASE=""
_FULL_LOOP_RESERVED_RECOVERY_LANE_SOURCES=""
_FULL_LOOP_RESERVED_RECOVERY_FAILED_PREPUBLICATION="false"
_FULL_LOOP_AGGREGATE_RECOVERY_MANIFEST_JQ='sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")'
_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX='^[0-9a-f]{40}$'
_FULL_LOOP_AGGREGATE_RECOVERY_JSON_STRING_TYPE="string"
_FULL_LOOP_AGGREGATE_RECOVERY_PHASE="aggregation-recovery"
_FULL_LOOP_AGGREGATE_COMMIT_PHASE="aggregate-publication-committing"
_FULL_LOOP_FAILED_PREPUBLICATION_PHASE="reconcile-required"
_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX="refs/tags/"
_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH="main"
_FULL_LOOP_RECOVERY_STATE_ABSENT="absent"

_FULL_LOOP_RECOVERY_TRUE="true"

# Function groups live in sub-libraries sourced here (large-file split, GH#41585).
# shellcheck source=./full-loop-release-aggregate-recovery-validate.sh
source "${BASH_SOURCE[0]%/*}/full-loop-release-aggregate-recovery-validate.sh"
# shellcheck source=./full-loop-release-aggregate-recovery-prepare.sh
source "${BASH_SOURCE[0]%/*}/full-loop-release-aggregate-recovery-prepare.sh"
# shellcheck source=./full-loop-release-aggregate-recovery-publish.sh
source "${BASH_SOURCE[0]%/*}/full-loop-release-aggregate-recovery-publish.sh"

_full_loop_successor_manifest_from_body() {
	local stale_pr="$1"
	local body="$2"
	local raw_identity=""
	local raw_sources=""
	local parsed=""
	local parsed_identity=""
	local parsed_sources=""
	local manifest=""
	raw_identity=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$body") || return 1
	raw_sources=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$body") || return 1
	# This is Markdown PR text, not a mailed patch: its normal signature divider
	# must not hide the final immutable trailer block.
	parsed=$(git -C "$REPO_ROOT" interpret-trailers --parse --no-divider <<<"$body") || return 1
	parsed_identity=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$parsed") || return 1
	parsed_sources=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$parsed") || return 1
	[[ "$raw_identity" == "$stale_pr" && "$parsed_identity" == "$stale_pr" &&
		"$raw_sources" == "$parsed_sources" && -n "$raw_sources" ]] || {
		printf 'Successor aggregation refused: PR #%s needs one final immutable source manifest\n' "$stale_pr" >&2
		return 1
	}
	manifest=$(awk 'BEGIN { first=1 }
		/^[0-9]+@[0-9a-f]{40}$/ { if (!first) printf ","; printf "%s", $0; first=0; next }
		{ exit 2 }
		END { if (first) exit 2 }' <<<"$raw_sources") || return 1
	release_authorization_manifest_string "$manifest"
	return $?
}

_full_loop_successor_source_for_commit() {
	local repo="$1"
	local commit_sha="$2"
	local pulls_json=""
	local source=""
	[[ "$commit_sha" =~ $_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX ]] || return 1
	pulls_json=$(gh api "repos/${repo}/commits/${commit_sha}/pulls" 2>/dev/null) || return 1
	source=$(jq -er --arg commit "$commit_sha" --arg main "$_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH" '
		[.[] | select(.merged_at != null and .base.ref == $main and .merge_commit_sha == $commit)]
		| if length == 1 then "\(.[0].number)@\(.[0].merge_commit_sha)" else error("ambiguous merged PR") end
	' <<<"$pulls_json" 2>/dev/null) || return 1
	[[ "$source" =~ ^[0-9]+@[0-9a-f]{40}$ ]] || return 1
	printf '%s\n' "$source"
	return 0
}

_full_loop_successor_complete_manifest() {
	local repo="$1"
	local stale_head="$2"
	local stale_manifest="$3"
	local lane_manifest="$4"
	local commit_sha=""
	local source=""
	local source_lines=""
	local compare_commits=""
	local normalized=""
	[[ "$stale_head" =~ $_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX ]] || return 1
	source_lines=$(tr ',' '\n' <<<"${stale_manifest},${lane_manifest}") || return 1
	compare_commits=$(gh api "repos/${repo}/compare/${stale_head}...main" --jq '.commits[].sha' 2>/dev/null) || return 1
	[[ -n "$compare_commits" ]] || {
		printf 'Successor aggregation refused: stale aggregate already represents the current main tip\n' >&2
		return 1
	}
	while IFS= read -r commit_sha; do
		[[ -n "$commit_sha" ]] || continue
		source=$(_full_loop_successor_source_for_commit "$repo" "$commit_sha") || {
			printf 'Successor aggregation refused: main commit %s has no unique merged-main PR provenance\n' "$commit_sha" >&2
			return 1
		}
		source_lines+=$'\n'"$source"
	done <<<"$compare_commits"
	normalized=$(jq -Rrsc '
		split("\n") | map(select(length > 0)
			| if test("^[0-9]+@[0-9a-f]{40}$") then capture("^(?<pr>[0-9]+)@(?<merge>[0-9a-f]{40})$")
			else error("malformed source") end
			| {pr:(.pr|tonumber),merge:.merge})
		| group_by(.pr)
		| if any(.[]; (map(.merge)|unique|length) != 1) then error("conflicting source") else . end
		| map(.[0]) | sort_by(.pr) | map("\(.pr)@\(.merge)") | join(",")
	' <<<"$source_lines") || return 1
	[[ -n "$normalized" ]] || return 1
	printf '%s\n' "$normalized"
	return 0
}

# Return a verified successor SHA, 2 for an explicit 404, or 1 for uncertainty.
# The branch override is local to this read; later CAS still targets the lane.
_full_loop_successor_branch_head() {
	local repo="$1"
	local branch_name="$2"
	local _AIDEVOPS_RELEASE_LANE_BRANCH="$branch_name"
	local head="" read_rc=0
	head=$(_release_lane_remote_head "$repo") || read_rc=$?
	if [[ "$read_rc" -eq 2 ]]; then
		return 2
	fi
	if [[ "$read_rc" -ne 0 || ! "$head" =~ $_FULL_LOOP_AGGREGATE_RECOVERY_SHA40_REGEX ]]; then
		printf 'Successor aggregation refused: branch identity is unavailable or malformed\n' >&2
		return 1
	fi
	printf '%s\n' "$head"
	return 0
}

_full_loop_successor_create_commit() {
	local repo="$1"
	local parent="$2"
	local message="$3"
	local tree_sha=""
	local payload=""
	local commit_sha=""
	tree_sha=$(gh api "repos/${repo}/git/commits/${parent}" --jq '.tree.sha // empty' 2>/dev/null) || return 1
	[[ "$tree_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	payload=$(jq -cn --arg message "$message" --arg tree "$tree_sha" --arg parent "$parent" \
		'{message:$message,tree:$tree,parents:[$parent]}') || return 1
	commit_sha=$(gh api "repos/${repo}/git/commits" --method POST --input - --jq '.sha // empty' \
		<<<"$payload" 2>/dev/null) || return 1
	[[ "$commit_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	printf '%s\n' "$commit_sha"
	return 0
}

_full_loop_successor_body() {
	local stale_pr="$1"
	local base_sha="$2"
	local successor_pr="$3"
	local manifest="$4"
	local source=""
	printf "## Summary\n\nMetadata-only successor for stale release aggregation PR #%s at exact main tip \`%s\`.\n\n" \
		"$stale_pr" "$base_sha"
	printf 'Review, required checks, and guarded merge remain explicit.\n\n'
	printf 'Aidevops-Release-Aggregator-PR: %s\n' "$successor_pr"
	while IFS= read -r source; do
		[[ -n "$source" ]] || continue
		printf 'Aidevops-Release-Aggregates: %s\n' "$source"
	done < <(tr ',' '\n' <<<"$manifest")
	return 0
}

_full_loop_successor_final_message() {
	local successor_pr="$1"
	local manifest="$2"
	local source=""
	printf 'chore(release): bind refreshed exact-tip aggregation\n\n'
	printf 'Aidevops-Release-Aggregator-PR: %s\n' "$successor_pr"
	while IFS= read -r source; do
		[[ -n "$source" ]] || continue
		printf 'Aidevops-Release-Aggregates: %s\n' "$source"
	done < <(tr ',' '\n' <<<"$manifest")
	return 0
}

# Create or adopt the one draft successor for a stale metadata-only aggregate.
# PR allocation deliberately precedes the sole terminal trailer commit.
#aidevops:trust-boundary
_full_loop_release_refresh_aggregate() {
	local repo="$1"
	local stale_pr="$2"
	local stale_json=""
	local stale_body=""
	local stale_head=""
	local stale_manifest=""
	local lane_manifest=""
	local base_sha=""
	local branch_name=""
	local owner="${repo%%/*}"
	local branch_head=""
	local branch_head_rc=0
	local initial_commit=""
	local successor_json=""
	local successor_pr=""
	local body=""
	local final_message=""
	local branch_message=""
	local final_commit=""
	local payload=""
	local merge_sha=""
	# Phase helpers share these caller-local transaction values via Bash scope.
	# Each phase reports its own refusal before returning failure.
	_full_loop_successor_prepare_refresh "$repo" "$stale_pr" || return 1
	_full_loop_successor_allocate_refresh "$repo" "$stale_pr" || return 1
	_full_loop_successor_finish_refresh "$repo" "$stale_pr"
	return $?
}

# Populate the caller-local stale manifest and exact main tip without mutation.
_full_loop_successor_prepare_refresh() {
	local repo="$1"
	local stale_pr="$2"
	[[ "$stale_pr" =~ ^[0-9]+$ ]] || {
		printf 'Successor aggregation refused: stale PR number must be numeric\n' >&2
		return 1
	}
	git -C "$REPO_ROOT" fetch origin main --quiet || {
		printf 'Successor aggregation refused: cannot fetch origin/main\n' >&2
		return 1
	}
	base_sha=$(git -C "$REPO_ROOT" rev-parse origin/main) || {
		printf 'Successor aggregation refused: cannot resolve origin/main\n' >&2
		return 1
	}
	stale_json=$(gh api "repos/${repo}/pulls/${stale_pr}" 2>/dev/null) || {
		printf 'Successor aggregation refused: cannot read stale PR #%s\n' "$stale_pr" >&2
		return 1
	}
	if jq -e '.merged_at != null' <<<"$stale_json" >/dev/null 2>&1; then
		merge_sha=$(jq -r '.merge_commit_sha // "unknown"' <<<"$stale_json")
		printf 'Successor aggregation refused: #%s already merged as %s; open a successor from that merge commit\x27s trailers at the current main tip\n' "$stale_pr" "$merge_sha" >&2
		return 1
	fi
	jq -e '.state == "open"' <<<"$stale_json" >/dev/null 2>&1 || {
		printf 'Successor aggregation refused: stale PR #%s is not open (closed unmerged or state unavailable)\n' "$stale_pr" >&2
		return 1
	}
	jq -e --arg main "$_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH" '.base.ref == $main' <<<"$stale_json" >/dev/null || {
		printf 'Successor aggregation refused: stale PR #%s does not target main\n' "$stale_pr" >&2
		return 1
	}
	jq -e --argjson stale "$stale_pr" --arg main "$_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH" '
		.number == $stale and .state == "open" and .base.ref == $main
		and (.head.sha | test("^[0-9a-f]{40}$"))
	' <<<"$stale_json" >/dev/null || {
		printf 'Successor aggregation refused: stale PR identity or head SHA is invalid\n' >&2
		return 1
	}
	stale_body=$(jq -er '.body // ""' <<<"$stale_json") || {
		printf 'Successor aggregation refused: cannot read stale PR body\n' >&2
		return 1
	}
	stale_head=$(jq -er '.head.sha' <<<"$stale_json") || {
		printf 'Successor aggregation refused: cannot read stale PR head\n' >&2
		return 1
	}
	[[ "$stale_head" != "$base_sha" ]] || {
		printf 'Successor aggregation refused: stale head already equals the current main tip\n' >&2
		return 1
	}
	stale_manifest=$(_full_loop_successor_manifest_from_body "$stale_pr" "$stale_body") || {
		printf 'Successor aggregation refused: stale PR body has no valid source manifest\n' >&2
		return 1
	}
	release_lane_read "$repo" || {
		printf 'Successor aggregation refused: cannot read release lane\n' >&2
		return 1
	}
	lane_manifest=$(jq -er '.expected_sources' <<<"$_AIDEVOPS_RELEASE_LANE_JSON") || {
		printf 'Successor aggregation refused: cannot read release lane source manifest\n' >&2
		return 1
	}
	lane_manifest=$(_full_loop_recovery_resolve_lane_authorization "$lane_manifest" "$stale_manifest") || {
		printf 'Successor aggregation refused: reserved lane intent does not match the reviewed source manifest\n' >&2
		return 1
	}
	_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED=$(_full_loop_successor_complete_manifest \
		"$repo" "$stale_head" "$stale_manifest" "$lane_manifest") || {
		printf 'Successor aggregation refused: cannot resolve complete source manifest\n' >&2
		return 1
	}
	release_authorization_subset "$lane_manifest" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || {
		printf 'Successor aggregation refused: source manifest does not contain lane authorization\n' >&2
		return 1
	}
	return 0
}

# Preserve allocation order and publish the branch/PR identities to the caller.
_full_loop_successor_allocate_refresh() {
	local repo="$1"
	local stale_pr="$2"
	branch_name="release/aggregate-successor-${stale_pr}-${base_sha:0:12}"
	release_lane_begin_aggregate_successor "$repo" "$stale_pr" "$base_sha" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" "$branch_name" || {
		printf 'Successor aggregation refused: cannot claim successor release lane\n' >&2
		return 1
	}
	branch_head=$(_full_loop_successor_branch_head "$repo" "$branch_name") || branch_head_rc=$?
	[[ "$branch_head_rc" -eq 0 || "$branch_head_rc" -eq 2 ]] || {
		printf 'Successor aggregation refused: cannot resolve successor branch head\n' >&2
		return 1
	}
	if [[ "$branch_head_rc" -eq 2 ]]; then
		initial_commit=$(_full_loop_successor_create_commit "$repo" "$base_sha" \
			"chore(release): open successor aggregation for #${stale_pr}") || {
			printf 'Successor aggregation refused: cannot create initial successor commit\n' >&2
			return 1
		}
		payload=$(jq -cn --arg ref "refs/heads/${branch_name}" --arg sha "$initial_commit" '{ref:$ref,sha:$sha}') || {
			printf 'Successor aggregation refused: cannot encode successor branch payload\n' >&2
			return 1
		}
		gh api "repos/${repo}/git/refs" --method POST --input - <<<"$payload" >/dev/null 2>&1 || {
			printf 'Successor aggregation refused: cannot create successor branch ref\n' >&2
			return 1
		}
		branch_head="$initial_commit"
	fi
	git -C "$REPO_ROOT" fetch origin "$branch_name" --quiet || {
		printf 'Successor aggregation refused: cannot fetch successor branch\n' >&2
		return 1
	}
	git -C "$REPO_ROOT" merge-base --is-ancestor "$base_sha" FETCH_HEAD || {
		printf 'Successor aggregation refused: successor branch fails main ancestry fence\n' >&2
		return 1
	}
	[[ "$(git -C "$REPO_ROOT" rev-parse "${base_sha}^{tree}")" == "$(git -C "$REPO_ROOT" rev-parse 'FETCH_HEAD^{tree}')" ]] || {
		printf 'Successor aggregation refused: successor branch tree differs from main\n' >&2
		return 1
	}
	successor_json=$(gh api "repos/${repo}/pulls?state=open&head=${owner}:${branch_name}&base=main" 2>/dev/null) || {
		printf 'Successor aggregation refused: cannot look up successor PR\n' >&2
		return 1
	}
	jq -e 'length <= 1' <<<"$successor_json" >/dev/null || {
		printf 'Successor aggregation refused: successor PR lookup is ambiguous or malformed\n' >&2
		return 1
	}
	successor_pr=$(jq -er 'if length == 1 then .[0].number else empty end' <<<"$successor_json" 2>/dev/null || true)
	if [[ -z "$successor_pr" ]]; then
		payload=$(jq -cn --arg title "chore(release): refresh aggregation after #${stale_pr}" \
			--arg head "$branch_name" --arg main "$_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH" \
			'{title:$title,head:$head,base:$main,draft:true,body:"Successor allocation pending immutable trailer commit."}') || {
			printf 'Successor aggregation refused: cannot encode successor PR payload\n' >&2
			return 1
		}
		successor_pr=$(gh api "repos/${repo}/pulls" --method POST --input - --jq '.number // empty' \
			<<<"$payload" 2>/dev/null) || {
			printf 'Successor aggregation refused: cannot create successor PR\n' >&2
			return 1
		}
	else
		jq -e --arg main "$_FULL_LOOP_AGGREGATE_RECOVERY_MAIN_BRANCH" \
			'.[0].draft == true and .[0].base.ref == $main' <<<"$successor_json" >/dev/null || {
			printf 'Successor aggregation refused: existing successor PR must be draft and target main\n' >&2
			return 1
		}
	fi
	[[ "$successor_pr" =~ ^[0-9]+$ ]] || {
		printf 'Successor aggregation refused: successor PR number is invalid\n' >&2
		return 1
	}
	release_lane_bind_aggregate_successor_pr "$repo" "$successor_pr" || {
		printf 'Successor aggregation refused: cannot bind successor PR to release lane\n' >&2
		return 1
	}
	return 0
}

# Finish the same caller-local transaction only after its PR number is bound.
_full_loop_successor_finish_refresh() {
	local repo="$1"
	local stale_pr="$2"
	body=$(_full_loop_successor_body "$stale_pr" "$base_sha" "$successor_pr" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED") || {
		printf 'Successor aggregation refused: cannot build successor PR body\n' >&2
		return 1
	}
	final_message=$(_full_loop_successor_final_message "$successor_pr" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED") || {
		printf 'Successor aggregation refused: cannot build final trailer commit message\n' >&2
		return 1
	}
	branch_message=$(gh api "repos/${repo}/git/commits/${branch_head}" --jq '.message // empty' 2>/dev/null) || {
		printf 'Successor aggregation refused: cannot read successor branch commit message\n' >&2
		return 1
	}
	if [[ "$branch_message" != "$final_message" ]]; then
		final_commit=$(_full_loop_successor_create_commit "$repo" "$branch_head" "$final_message") || {
			printf 'Successor aggregation refused: cannot create final trailer commit\n' >&2
			return 1
		}
		payload=$(jq -cn --arg sha "$final_commit" '{sha:$sha,force:false}') || {
			printf 'Successor aggregation refused: cannot encode final branch update\n' >&2
			return 1
		}
		gh api "repos/${repo}/git/refs/heads/${branch_name}" --method PATCH --input - <<<"$payload" >/dev/null 2>&1 || {
			printf 'Successor aggregation refused: cannot advance successor branch ref\n' >&2
			return 1
		}
		branch_head="$final_commit"
	fi
	payload=$(jq -cn --arg body "$body" '{body:$body}') || {
		printf 'Successor aggregation refused: cannot encode successor PR body update\n' >&2
		return 1
	}
	gh api "repos/${repo}/pulls/${successor_pr}" --method PATCH --input - <<<"$payload" >/dev/null 2>&1 || {
		printf 'Successor aggregation refused: cannot update successor PR body\n' >&2
		return 1
	}
	release_lane_finish_aggregate_successor "$repo" "$successor_pr" "$branch_head" || {
		printf 'Successor aggregation refused: cannot finish successor release lane transaction\n' >&2
		return 1
	}
	printf 'release:aggregate-successor draft_pr=%s stale_pr=%s exact_tip=%s\n' \
		"$successor_pr" "$stale_pr" "$base_sha"
	printf 'Review and guarded merge remain explicit; no release or publication was authorized.\n'
	return 0
}

_full_loop_release_recover_aggregate() {
	local repo="$1"
	local source_pr="$2"
	local tag_name="$3"
	local expected_sources="$4"
	local prepared_rc=0
	local recovery_rc=0
	local transition_rc=0
	local current_tag_object=""
	local tag_sources=""
	_full_loop_recovery_validate_existing_tag "$repo" "$source_pr" "$tag_name" || return 1
	_full_loop_recovery_prepare_existing_context "$repo" "$source_pr" "$tag_name" "$expected_sources" || return 1
	case "$_FULL_LOOP_AGGREGATE_RECOVERY_EXISTING_CONTEXT" in
	remote-publication)
		_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name"
		return $?
		;;
	transaction)
		current_tag_object=$(git -C "$REPO_ROOT" rev-parse \
			"${_FULL_LOOP_AGGREGATE_RECOVERY_TAG_REF_PREFIX}${tag_name}") || return 1
		if [[ "$current_tag_object" == "$_FULL_LOOP_AGGREGATE_RECOVERY_OLD_TAG_OBJECT" ]]; then
			# GH#34749: the fenced transaction never replaced its provisional
			# tag, so rerun the idempotent prepare/version-manager path.
			printf 'Retrying fenced aggregate recovery for PR #%s: %s is still the provisional tag\n' \
				"$source_pr" "$tag_name" >&2
		elif _full_loop_recovery_tag_is_bound_to_current_aggregate "$tag_name"; then
			transition_rc=0
			_full_loop_recovery_transition_durable_publication "$repo" "$source_pr" "$tag_name" || transition_rc=$?
			if [[ "$transition_rc" -eq 0 ]]; then
				_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name"
				return $?
			fi
			[[ "$transition_rc" -eq 8 ]] || return 1
			transition_rc=0
			_full_loop_recovery_resume_committing_queue "$repo" "$source_pr" "$tag_name" || transition_rc=$?
			case "$transition_rc" in
			0)
				_full_loop_recovery_resume_publication "$repo" "$source_pr" "$tag_name"
				return $?
				;;
			8)
				_full_loop_recovery_report_pending_commit "$source_pr" "$tag_name"
				return $?
				;;
			*) return 1 ;;
			esac
		fi
		;;
	none) ;;
	*) return 1 ;;
	esac
	_full_loop_recovery_prepare_aggregate "$repo" "$source_pr" "$expected_sources" || return 1
	_full_loop_recovery_validate_receipt "$repo" "$source_pr" "$tag_name" \
		"$_FULL_LOOP_AGGREGATE_RECOVERY_TAG_SOURCE_JSON" || return 1
	tag_sources=$(_full_loop_recovery_tag_sources) || return 1
	_full_loop_recovery_resume_prepared_state "$repo" "$source_pr" "$tag_name" "$tag_sources" || prepared_rc=$?
	case "$prepared_rc" in
	0 | 8) return "$prepared_rc" ;;
	2) ;;
	*) return 1 ;;
	esac
	release_authorization_subset "$tag_sources" "$_FULL_LOOP_AGGREGATE_RECOVERY_EXPECTED" || return 1
	_full_loop_recovery_verify_channels_absent "$repo" "$tag_name" || return 1
	_full_loop_recovery_begin_state_transaction "$repo" "$source_pr" "$tag_name" || return 1
	_full_loop_recovery_run_version_manager "$repo" "$source_pr" "$tag_name" || recovery_rc=$?
	if [[ "$recovery_rc" -ne 0 && "$recovery_rc" -ne 8 ]]; then
		_full_loop_recovery_handle_failed_version_manager "$repo" "$source_pr" "$tag_name"
		return $?
	fi
	_full_loop_recovery_finish_version_manager "$repo" "$source_pr" "$tag_name"
	return $?
}
