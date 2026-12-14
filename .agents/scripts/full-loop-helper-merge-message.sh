#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Full-Loop Merge Message -- squash subjects and immutable merge bodies
# =============================================================================
# Extracted verbatim from full-loop-helper-merge.sh (GH#40972).
# Owns subject normalization, body snapshots and release-aggregation binding.
#
# Usage: source "${SCRIPT_DIR}/full-loop-helper-merge-message.sh"
# Dependencies: full-loop-helper-merge.sh and its transport/policy libraries;
# shared-constants.sh for diagnostics and GitHub write wrappers.

# Include guard
[[ -n "${_FULL_LOOP_MERGE_MESSAGE_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_MERGE_MESSAGE_LIB_LOADED=1

# Defensive SCRIPT_DIR fallback
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
fi

# Resolve one authoritative Conventional Commit type from the reviewed PR's
# commit metadata. Every commit must be conventional and use the same type;
# mixed, WIP, or otherwise ambiguous histories deliberately produce no type.
_merge_resolve_conventional_type_from_commits() {
	local pr_json="$1"
	printf '%s\n' "$pr_json" | jq -r '
		[.commits[]?.messageHeadline // empty] as $headlines
		| [$headlines[]
			| try capture("^(?<type>feat|fix|docs|refactor|perf|test|chore|style|build|ci|security)(\\([^()[:cntrl:]]+\\))?!?:[[:space:]]+[^[:space:]]").type catch empty
		] as $types
		| ($types | unique) as $unique
		| if ($headlines | length) > 0
			and ($types | length) == ($headlines | length)
			and ($unique | length) == 1
		then $unique[0]
		else empty
		end
	'
	return 0
}

# Preserve an audit entry in the canonical summary before repairing a legacy
# prefix. Never overwrite a foreign comment or fabricate verification evidence.
_merge_record_subject_repair() {
	local pr_number="$1" repo="$2" issue="$3"
	local login="" comments="" summary="" comment_id="" body_file="" rc=0
	local note="Title repair: replaced an invalid task prefix with GH#${issue}:; description unchanged."
	login=$(_flm_gh_read gh api user --jq .login) || return 1
	comments=$(_flm_gh_read gh api "repos/${repo}/issues/${pr_number}/comments?per_page=100" --paginate --slurp) || return 1
	# A previous runner may own the canonical comment, or a raw-created legacy
	# PR may have none. Do not make either case another permanent title stall.
	if jq -e --arg login "$login" --arg note "$note" '
		any(.[][]; .user.login == $login and (.body | contains($note)))' <<<"$comments" >/dev/null; then
		return 0
	fi
	summary=$(jq -r --arg login "$login" '
		[.[][] | select(.user.login == $login and (.body | contains("<!-- MERGE_SUMMARY -->")))]
		| if length == 1 then .[0] else empty end' <<<"$comments") || return 1
	body_file=$(mktemp "${AIDEVOPS_TEMP_DIR:-${TMPDIR:-/tmp}}/subject-repair.XXXXXXXX") || return 1
	if [[ -n "$summary" ]]; then
		comment_id=$(jq -er '.id' <<<"$summary") || rc=1
		jq -r --arg note "$note" '.body + "\n\n" + $note' <<<"$summary" >"$body_file" || rc=1
		if [[ "$rc" -eq 0 ]]; then
			bash "${SCRIPT_DIR}/gh-write-helper.sh" pr comment-edit "$comment_id" --repo "$repo" \
				--target "$pr_number" --body-file "$body_file" >/dev/null || rc=1
		fi
	else
		printf '### Merge summary: title repair\n\n%s\n\nNo implementation or verification evidence is changed; all merge gates are rechecked.\n' "$note" >"$body_file"
		gh_pr_comment "$pr_number" --repo "$repo" --body-file "$body_file" >/dev/null || rc=1
	fi
	rm -f "$body_file"
	return "$rc"
}

# Resolve the reviewed PR title used as the explicit squash-commit subject.
# Accepted forms match this repository's PR/commit history: a task-prefixed
# title (tNNN:/GH#NNN:) or a Conventional Commit type with optional scope and
# breaking marker. A task-prefixed prose title inherits a category only when
# every reviewed PR commit carries the same authoritative conventional type.
# Legacy invented prefixes may be repaired with a single linked local issue;
# all other invalid titles fail before any merge mutation.
_merge_resolve_squash_subject() {
	local pr_number="$1"
	local repo="$2"
	local pr_json=""
	local subject=""
	local task_body=""
	local conventional_type=""
	local commit_pages=""
	local linked_issue="" repaired_subject=""
	local conventional_ere='^(feat|fix|docs|refactor|perf|test|chore|style|build|ci|security|plan)(\([^()[:cntrl:]]+\))?!?:[[:space:]]+[^[:space:]].*$'
	local task_ere='^(t[0-9]+|GH#[0-9]+):[[:space:]]+[^[:space:]].*$'

	# GraphQL commit nodes can require Git database authority beyond PR read
	# access. Use the same repo-routed PR surface as the exact-head guard below,
	# without switching credentials or retrying a denied GraphQL read.
	pr_json=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json title) || {
		print_error "Could not retrieve PR #${pr_number} title and commit metadata for squash-subject validation"
		return 1
	}
	subject=$(printf '%s\n' "$pr_json" | jq -r '.title // empty') || return 1
	if ! _full_loop_valid_squash_subject "$subject"; then
		linked_issue=$(_merge_linked_issue_numbers "$pr_number" "$repo" "" authoritative) || return 1
		if ! repaired_subject=$(_full_loop_normalize_subject "$subject" "$linked_issue"); then
			print_error "PR #${pr_number} title is not a valid squash subject; refusing merge"
			print_error "Use GH#<linked issue>: or a conventional title before retrying."
			return 1
		fi
		_merge_record_subject_repair "$pr_number" "$repo" "$linked_issue" || return 1
		gh_pr_edit_safe "$pr_number" --repo "$repo" --title "$repaired_subject" >/dev/null || return 1
		print_info "Repaired PR #${pr_number} task prefix to GH#${linked_issue}:" >&2
		# Title metadata may be approval-bound. A repair is not authority to
		# merge under the old approval or skip title-triggered CI/review gates.
		_merge_pre_merge_gate_with_admission_retry "$pr_number" "$repo" >&2 || return 1
		subject="$repaired_subject"
	fi
	commit_pages=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}/commits?per_page=100" \
		--paginate --slurp) || {
		print_error "Could not retrieve PR #${pr_number} commit metadata for squash-subject validation"
		return 1
	}
	# Incomplete/malformed evidence must not silently become an untyped history.
	# Commit messages can exceed argv limits; keep the unbounded pages on stdin.
	pr_json=$(jq -e --arg title "$subject" '
		def is_array: [arrays] | length == 1;
		def is_string: type == "string";
		. as $pages
		| if ($pages | is_array | not) or ($pages | length) == 0
			or any($pages[]; is_array | not) then
			error("invalid PR commit pages")
		else [$pages[][]] as $commits
			| if ($commits | length) == 0 or any($commits[];
				(.sha | is_string | not) or (.sha | length) == 0
				or (.commit.message | is_string | not)) then
				error("invalid PR commit metadata")
			else {title: $title, commits: [$commits[] |
				{messageHeadline: (.commit.message | split("\n")[0])}]}
			end
		end' <<<"$commit_pages") || {
		print_error "Invalid PR #${pr_number} commit metadata for squash-subject validation"
		return 1
	}
	if [[ "$subject" =~ $task_ere ]]; then
		task_body="${subject#*: }"
		if [[ ! "$task_body" =~ $conventional_ere ]]; then
			conventional_type=$(_merge_resolve_conventional_type_from_commits "$pr_json")
			if [[ -n "$conventional_type" ]]; then
				subject="${subject%%:*}: ${conventional_type}: ${task_body}"
				task_body="${conventional_type}: ${task_body}"
			fi
		fi
	fi
	if ! _full_loop_valid_squash_subject "$subject"; then
		print_error "PR #${pr_number} title is not a valid squash subject; refusing merge"
		print_error "Use a task-prefixed or conventional title before retrying."
		return 1
	fi
	# Match GitHub's default squash subject: the `(#PR)` suffix is the verified
	# hint release snapshots use when GitHub drops the commit-to-PR association.
	[[ "$subject" == *"(#${pr_number})" ]] || subject+=" (#${pr_number})"

	printf '%s\n' "$subject"
	return 0
}

_merge_resolve_subject_for_method() {
	local pr_number="$1"
	local repo="$2"
	local merge_method="$3"
	[[ "$merge_method" == "--squash" ]] || return 0
	_merge_resolve_squash_subject "$pr_number" "$repo"
	return $?
}

FULL_LOOP_CI_SKIP_GUARDED_METHOD="squash"
FULL_LOOP_CI_SKIP_PAGE_QUERY="?per_page=100"

# Detect GitHub Actions skip directives ([skip ci], [ci skip], [no ci],
# [skip actions], [actions skip], skip-checks: true) in text on stdin.
_merge_text_has_ci_skip_directive() {
	grep -Eiq '\[(skip ci|ci skip|no ci|skip actions|actions skip)\]|^[[:space:]]*skip-checks:[[:space:]]*true' && return 0
	return 1
}

# Print the PR commit messages GitHub's default squash body would inherit.
# Malformed or incomplete pages are a read failure, never an empty history.
_merge_read_pr_commit_messages() {
	local pr_number="$1" repo="$2" pages=""
	pages=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}/commits${FULL_LOOP_CI_SKIP_PAGE_QUERY}" --paginate --slurp) || return 1
	jq -er '((arrays | select(length > 0 and ([.[] | arrays] | length) == length) | [.[][]]
		| select(length > 0 and ([.[] | (.commit.message)? | strings] | length) == length))
		// error("malformed PR commit list"))
		| map(.commit.message) | join("\n")' <<<"$pages" || return 1
	return 0
}

# Inherited commit text reaches the squash commit only when no body is sent.
# The generated closing-intent body (GH#42536) drops it, so report dropped
# directives visibly instead of refusing. Args: pr_number repo body_file
# Prints "inherited PR commit messages" when the merge must be refused.
_merge_check_inherited_ci_skip() {
	local pr_number="$1" repo="$2" merge_body_file="${3:-}"
	local commit_messages=""
	if [[ -n "$merge_body_file" && "${FULL_LOOP_MERGE_BODY_GENERATED:-0}" != "1" ]]; then
		return 0
	fi
	if ! commit_messages=$(_merge_read_pr_commit_messages "$pr_number" "$repo"); then
		[[ -n "$merge_body_file" ]] || {
			print_error "Could not read PR #${pr_number} commit messages to check for CI-skip directives; refusing merge"
			return 1
		}
		print_warning "Could not read PR #${pr_number} commit messages for CI-skip directives; the generated squash body carries closing intent only"
		return 0
	fi
	_merge_text_has_ci_skip_directive <<<"$commit_messages" || return 0
	if [[ -n "$merge_body_file" ]]; then
		print_warning "PR #${pr_number} commit messages contain a GitHub Actions skip directive; the generated squash body carries closing intent only, so it is not inherited and push-triggered workflows will run"
		return 0
	fi
	printf '%s\n' "inherited PR commit messages"
	return 0
}

# Fail closed when the squash commit that GitHub will create would carry a
# CI-skip directive (subject, caller body file, or inherited PR commit
# messages when no body is sent) without explicit authorization. Intentional
# skips need --allow-ci-skip=REASON.
# Args: pr_number repo merge_method squash_subject merge_body_file
_merge_guard_ci_skip_directives() {
	local pr_number="$1" repo="$2" merge_method="$3"
	local squash_subject="${4:-}" merge_body_file="${5:-}"
	local source=""
	[[ "${merge_method#--}" == "$FULL_LOOP_CI_SKIP_GUARDED_METHOD" ]] || return 0
	[[ -z "${FULL_LOOP_MERGE_CI_SKIP_REASON:-}" ]] || {
		print_warning "CI-skip directives explicitly allowed for PR #${pr_number}: ${FULL_LOOP_MERGE_CI_SKIP_REASON}"
		return 0
	}
	if [[ -n "$squash_subject" ]] && _merge_text_has_ci_skip_directive <<<"$squash_subject"; then
		source="subject"
	elif [[ -n "$merge_body_file" ]] && _merge_text_has_ci_skip_directive <"$merge_body_file"; then
		source="squash body"
	else
		source=$(_merge_check_inherited_ci_skip "$pr_number" "$repo" "$merge_body_file") || return 1
	fi
	[[ -n "$source" ]] || return 0
	print_error "PR #${pr_number} squash merge would carry a GitHub Actions skip directive (${source}); push-triggered delivery would not run"
	if [[ "$source" == "subject" ]]; then
		print_error "Retitle the PR without [skip ci]/[ci skip]/[no ci]/[skip actions]/[actions skip], or pass --allow-ci-skip=\"<reason, 20+ characters>\" if the skip is intentional"
	else
		print_error "Supply a reviewed clean body: --body-file PATH (without skip directives or skip-checks: true), or pass --allow-ci-skip=\"<reason, 20+ characters>\" if the skip is intentional"
	fi
	return 1
}

_merge_describe_flags() {
	local merge_method="$1"
	local has_admin="$2"
	local has_auto="$3"
	local squash_subject="$4"
	local merge_body_file="$5"
	local merge_desc="$merge_method"
	[[ "$has_admin" -eq 1 ]] && merge_desc+=" --admin"
	[[ "$has_auto" -eq 1 ]] && merge_desc+=" --auto"
	[[ -n "$squash_subject" ]] && merge_desc+=" ${FULL_LOOP_MERGE_SUBJECT_FLAG} <validated>"
	[[ -n "$merge_body_file" ]] && merge_desc+=" ${FULL_LOOP_MERGE_BODY_FILE_FLAG} <validated>"
	printf '%s\n' "$merge_desc"
	return 0
}

_merge_snapshot_body_file() {
	local source_file="$1"
	local temp_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local snapshot_file=""
	[[ -f "$source_file" && -r "$source_file" ]] || {
		print_error "Merge body file changed or became unreadable before transport"
		return 1
	}
	(umask 077 && mkdir -p "$temp_dir") || return 1
	snapshot_file=$(umask 077 && mktemp "${temp_dir%/}/full-loop-merge-body.XXXXXX") || return 1
	if ! cp -- "$source_file" "$snapshot_file"; then
		rm -f "$snapshot_file"
		return 1
	fi
	printf '%s\n' "$snapshot_file"
	return 0
}

_merge_remove_body_snapshot() {
	local snapshot_file="$1"
	[[ -z "$snapshot_file" ]] || rm -f "$snapshot_file"
	return 0
}

# Release provenance later reads merge commit trailers with `git
# interpret-trailers --parse`. Reject aggregation content whose raw trailers
# would be hidden by a non-terminal signature divider before it reaches any
# merge transport.
_merge_validate_release_aggregation_content() {
	local content="$1"
	local expected_pr="${2:-}"
	local raw_aggregator=""
	local raw_aggregates=""
	local parsed_trailers=""
	local parsed_aggregator=""
	local parsed_aggregates=""

	raw_aggregator=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$content") || return 1
	raw_aggregates=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$content") || return 1
	[[ -n "$raw_aggregator" || -n "$raw_aggregates" ]] || return 0

	parsed_trailers=$(git interpret-trailers --parse <<<"$content") || return 1
	parsed_aggregator=$(awk '/^Aidevops-Release-Aggregator-PR: / { print substr($0, 33) }' <<<"$parsed_trailers") || return 1
	parsed_aggregates=$(awk '/^Aidevops-Release-Aggregates: / { print substr($0, 30) }' <<<"$parsed_trailers") || return 1
	if ! awk '
		/^[0-9]+@[0-9a-f]{40}$/ {
			if (seen[$0]++) exit 2
			next
		}
		{ exit 2 }
	' <<<"$raw_aggregates"; then
		print_error "Release-aggregation source trailers must be unique immutable PR@MERGE_SHA entries."
		return 1
	fi
	if [[ "$raw_aggregator" != "$parsed_aggregator" || "$raw_aggregates" != "$parsed_aggregates" ||
		! "$parsed_aggregator" =~ ^[0-9]+$ || -z "$parsed_aggregates" ||
		(-n "$expected_pr" && "$parsed_aggregator" != "$expected_pr") ]]; then
		print_error "Release-aggregation trailers must be a terminal parseable block; place any signature footer and --- before the Aidevops-Release trailers."
		return 1
	fi
	return 0
}

_merge_validate_release_aggregation_body() {
	local body_file="$1"
	local expected_pr="${2:-}"
	local content=""
	content=$(<"$body_file") || return 1
	_merge_validate_release_aggregation_content "$content" "$expected_pr"
	return $?
}

_merge_release_aggregation_manifest() {
	local content="$1"
	awk '/^Aidevops-Release-Aggregator-PR: |^Aidevops-Release-Aggregates: / { print }' <<<"$content"
	return 0
}

# Bind an aggregation merge body to the immutable manifest on the exact PR
# head verified by the pre-merge gate. Select that SHA from the PR commit read
# surface: Git database reads require Contents authority that a PR reader need
# not have. Keep the same repo-routed identity, with no credential fallback.
_merge_validate_verified_head_aggregation_binding() {
	local pr_number="$1"
	local repo="$2"
	local verified_head_sha="$3"
	local merge_body_file="${4:-}"
	local commit_pages=""
	local head_message=""
	local head_manifest=""
	local body_content=""
	local body_manifest=""

	commit_pages=$(_flm_gh_read gh api "repos/${repo}/pulls/${pr_number}/commits?per_page=100" \
		--paginate --slurp) || {
		print_error "Merge blocked: unable to inspect the exact verified PR head commit for a release-aggregation manifest; refresh remote evidence and retry."
		return 1
	}
	# A moved PR, truncated list, ambiguous match or malformed response is not
	# evidence of an absent manifest. Never substitute the latest commit/message.
	head_message=$(jq -er --arg sha "$verified_head_sha" '
		if type != "array" or any(.[]; type != "array") then
			error("invalid PR commit pages")
		else
			[.[][] | select(.sha == $sha)] |
			if length == 1 and (.[0].commit.message | type) == "string" then
				.[0].commit.message
			else error("missing or ambiguous verified PR head message") end
		end' <<<"$commit_pages") || {
		print_error "Merge blocked: PR commit evidence does not identify one exact verified head message; refresh remote evidence and retry."
		return 1
	}
	head_manifest=$(_merge_release_aggregation_manifest "$head_message") || return 1
	[[ -n "$head_manifest" ]] || return 0

	if ! _merge_validate_release_aggregation_content "$head_message" "$pr_number"; then
		print_error "Merge blocked: the exact verified PR head contains an invalid release-aggregation manifest; repair the head manifest and refresh review evidence."
		return 1
	fi
	if [[ -z "$merge_body_file" ]]; then
		print_error "Merge blocked: the exact verified PR head contains a release-aggregation manifest, but no --body-file was supplied; provide the identical terminal manifest and retry."
		return 1
	fi
	body_content=$(<"$merge_body_file") || {
		print_error "Merge blocked: the immutable merge body snapshot became unreadable before manifest binding."
		return 1
	}
	body_manifest=$(_merge_release_aggregation_manifest "$body_content") || return 1
	if [[ "$head_manifest" != "$body_manifest" ]]; then
		print_error "Merge blocked: the exact verified PR head and squash merge body release-aggregation manifests differ; regenerate --body-file from the verified head manifest and retry."
		return 1
	fi
	return 0
}

_merge_prepare_aggregation_body_inner() {
	local pr_number="$1"
	local repo="$2"
	local source_body_file="${3:-}"
	local binding_head_sha=""
	FULL_LOOP_MERGE_PREPARED_BODY_FILE=""
	FULL_LOOP_MERGE_BODY_SNAPSHOT=""

	if [[ -n "$source_body_file" ]]; then
		FULL_LOOP_MERGE_BODY_SNAPSHOT=$(_merge_snapshot_body_file "$source_body_file") || return 1
		FULL_LOOP_MERGE_PREPARED_BODY_FILE="$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		if ! _merge_validate_release_aggregation_body "$FULL_LOOP_MERGE_PREPARED_BODY_FILE" "$pr_number"; then
			_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
			return 1
		fi
	fi
	if [[ -z "${FULL_LOOP_VERIFIED_PR_HEAD_SHA:-}" && -z "$FULL_LOOP_MERGE_PREPARED_BODY_FILE" ]]; then
		return 0
	fi
	binding_head_sha=$(_merge_resolve_match_head "$pr_number" "$repo") || {
		_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		print_error "Merge blocked: cannot bind the merge body to an exact remotely verified PR head."
		return 1
	}
	if ! _merge_validate_verified_head_aggregation_binding \
		"$pr_number" "$repo" "$binding_head_sha" "$FULL_LOOP_MERGE_PREPARED_BODY_FILE"; then
		_merge_remove_body_snapshot "$FULL_LOOP_MERGE_BODY_SNAPSHOT"
		return 1
	fi
	return 0
}

# GH#42536: after aggregation binding, a squash merge with no caller body gets
# an explicit body carrying only the PR body's closing intent. GitHub's default
# squash body concatenates commit messages, so a WIP-commit `Resolves #N` would
# close an issue the PR links with `For #N`.
_merge_prepare_verified_head_aggregation_body() {
	local pr_number="$1" repo="$2" source_body_file="${3:-}" merge_method="${4:-}"
	local pr_body=""
	# GH#42957: the CI-skip guard distinguishes this generated body from a
	# caller-reviewed --body-file.
	FULL_LOOP_MERGE_BODY_GENERATED=0
	_merge_prepare_aggregation_body_inner "$pr_number" "$repo" "$source_body_file" || return 1
	[[ "$merge_method" == "--squash" && -z "$FULL_LOOP_MERGE_PREPARED_BODY_FILE" ]] || return 0
	pr_body=$(_flm_gh_read gh pr view "$pr_number" --repo "$repo" --json body --jq '.body // ""') || {
		print_error "Could not read PR #${pr_number} body to build the squash merge body"
		return 1
	}
	# shellcheck source=./gh-closing-reference-lib.sh
	source "${SCRIPT_DIR}/gh-closing-reference-lib.sh" || return 1
	FULL_LOOP_MERGE_BODY_SNAPSHOT=$(_gh_build_squash_body_file "$pr_number" "$pr_body") || return 1
	FULL_LOOP_MERGE_PREPARED_BODY_FILE="$FULL_LOOP_MERGE_BODY_SNAPSHOT"
	FULL_LOOP_MERGE_BODY_GENERATED=1
	return 0
}
