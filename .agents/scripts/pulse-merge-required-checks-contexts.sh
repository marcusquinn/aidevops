#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# pulse-merge-required-checks-contexts.sh — Branch protection, ruleset contexts and per-pass caching.
# Sourced by pulse-merge-required-checks.sh; shares its constants and helpers.

[[ -n "${_PULSE_MERGE_REQUIRED_CHECKS_CONTEXTS_LOADED:-}" ]] && return 0
_PULSE_MERGE_REQUIRED_CHECKS_CONTEXTS_LOADED=1

_pmrc_required_contexts_timeout_seconds() {
	local timeout_seconds="${AIDEVOPS_PULSE_REQUIRED_CONTEXTS_TIMEOUT_SECONDS:-30}"
	local deadline="${_PMP_MERGE_PASS_DEADLINE_EPOCH:-0}"
	local now_epoch="" remaining_seconds=""
	[[ "$timeout_seconds" =~ ^[0-9]+$ && "$timeout_seconds" -ge 1 && "$timeout_seconds" -le 120 ]] || timeout_seconds=30
	if [[ "$deadline" =~ ^[0-9]+$ && "$deadline" -gt 0 ]]; then
		now_epoch=$(date +%s) || return 1
		remaining_seconds=$((deadline - now_epoch))
		[[ "$remaining_seconds" -ge 1 ]] || return 1
		[[ "$remaining_seconds" -lt "$timeout_seconds" ]] && timeout_seconds="$remaining_seconds"
	fi
	printf '%s' "$timeout_seconds"
	return 0
}

_pmrc_cache_key() {
	local raw_key="$1"
	local safe_key=""
	safe_key=$(printf '%s' "$raw_key" | tr -c '[:alnum:]._-' '_')
	[[ -n "$safe_key" ]] || safe_key="empty"
	printf '%s\n' "$safe_key"
	return 0
}

# Collision-free cache key component for a branch name (GH#43083). The lossy
# sanitiser maps "release/a" and "release_a" together; hex-encode the raw bytes.
_pmrc_branch_cache_key() {
	local raw_branch="$1"
	local hex_key=""
	hex_key=$(printf '%s' "$raw_branch" | od -An -v -tx1 | tr -d ' \n')
	[[ -n "$hex_key" ]] || hex_key="empty"
	printf '%s\n' "$hex_key"
	return 0
}

_pmrc_private_plan_feature_unavailable() {
	local response="$1"
	[[ "$response" == *"Upgrade to GitHub Pro or make this repository public to enable this feature."* ]] || return 1
	[[ "$response" == *"HTTP 403"* ]] || return 1
	return 0
}

_pmrc_rulesets_list_schema_valid() {
	local rulesets_json="$1"
	printf '%s' "$rulesets_json" | jq -e \
		--arg active "$PMRC_RULESET_ACTIVE" \
		--arg array "$PMRC_JSON_ARRAY" \
		--arg branch "$PMRC_RULESET_BRANCH" \
		--arg disabled "$PMRC_RULESET_DISABLED" \
		--arg evaluate "$PMRC_RULESET_EVALUATE" \
		--arg number "$PMRC_JSON_NUMBER" \
		--arg obj "$PMRC_JSON_OBJECT" \
		--arg push "$PMRC_RULESET_PUSH" \
		--arg string "$PMRC_JSON_STRING" \
		--arg tag "$PMRC_RULESET_TAG" '
		type == $array and
		all(.[];
			type == $obj and
			(.id | type == $number and . > 0) and
			(.enforcement as $value |
				($value | type == $string) and
				([$active, $disabled, $evaluate] | index($value) != null)) and
			(.target as $value |
				($value | type == $string) and
				([$branch, $push, $tag] | index($value) != null)))
	' >/dev/null 2>&1
	return $?
}

_pmrc_branch_ruleset_detail_schema_valid() {
	local detail="$1"
	local expected_id="$2"
	printf '%s' "$detail" | jq -e \
		--arg active "$PMRC_RULESET_ACTIVE" \
		--arg array "$PMRC_JSON_ARRAY" \
		--arg branch "$PMRC_RULESET_BRANCH" \
		--argjson expected_id "$expected_id" \
		--arg obj "$PMRC_JSON_OBJECT" \
		--arg number "$PMRC_JSON_NUMBER" \
		--arg required_status_checks "required_status_checks" \
		--arg string "$PMRC_JSON_STRING" '
		type == $obj and
		(.id | type == $number and . == $expected_id) and
		.enforcement == $active and
		.target == $branch and
		(.conditions.ref_name.include | type == $array) and
		all(.conditions.ref_name.include[]; type == $string) and
		((.conditions.ref_name.exclude // []) | type == $array) and
		all((.conditions.ref_name.exclude // [])[]; type == $string) and
		(.rules | type == $array) and
		all(.rules[];
			type == $obj and (.type | type == $string) and
			(if .type == $required_status_checks then
				(.parameters.required_status_checks | type == $array) and
				all(.parameters.required_status_checks[];
					type == $obj and
					((.context // .name // "") | type == $string and length > 0))
			else true end))
	' >/dev/null 2>&1
	return $?
}

#######################################
# Return whether a repository-ruleset ref pattern applies to the default branch.
# Rulesets may use exact refs, GitHub tokens, or simple branch globs.
#
# Args: $1=pattern, $2=default_branch
# Returns: 0=matches default branch, 1=does not match
#######################################
_ruleset_ref_matches_default_branch() {
	local pattern="$1"
	local default_branch="$2"
	local default_ref="refs/heads/${default_branch}"
	local branch_pattern="${pattern}"

	case "$pattern" in
	"~ALL" | "~DEFAULT_BRANCH" | "$default_ref" | "$default_branch")
		return 0
		;;
	esac
	case "$pattern" in
	refs/heads/*)
		branch_pattern="${pattern#refs/heads/}"
		;;
	esac

	case "$pattern" in
	*"*"*)
		# shellcheck disable=SC2254 # Intentionally treat ruleset branch globs as patterns.
		case "$default_ref" in
		$pattern)
			return 0
			;;
		esac
		# shellcheck disable=SC2254 # Intentionally treat ruleset branch globs as patterns.
		case "$default_branch" in
		$branch_pattern)
			return 0
			;;
		esac
		;;
	esac

	return 1
}

#######################################
# Resolve required status check contexts from active repository rulesets that
# match the default branch.
#
# Args: $1=repo_slug, $2=default_branch
# Stdout: newline-delimited contexts
# Returns: 0=resolved, 1=API/parse error
#######################################
_pmrc_emit_local_deferral() {
	local diagnostics="$1" line=""
	while IFS= read -r line; do
		case "$line" in
		'[gh-transport] error_kind=github-api-read-deferred attempted=false deferred_by=local_admission '*)
			printf '%s\n' "$line" >&2
			;;
		esac
	done <<<"$diagnostics"
	return 0
}

_required_contexts_from_rulesets_for_default_branch() {
	local repo_slug="$1"
	local default_branch="$2"
	local rulesets_json="" rulesets_rc=0

	rulesets_json=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets" 2>&1) || rulesets_rc=$?
	if [[ "$rulesets_rc" -ne 0 ]]; then
		_pmrc_emit_local_deferral "$rulesets_json"
		if _pmrc_private_plan_feature_unavailable "$rulesets_json"; then
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: rulesets unavailable for ${repo_slug} on the private plan (HTTP 403) — empty contexts (GH#29484)"
			return 0
		fi
		aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: rulesets list failed for ${repo_slug} — caller will fail closed (GH#23019)"
		return 1
	fi
	if ! _pmrc_rulesets_list_schema_valid "$rulesets_json"; then
		aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#23019, GH#28864)"
		return 1
	fi
	[[ "$rulesets_json" != "[]" ]] || return 0

	local active_ids=""
	active_ids=$(printf '%s' "$rulesets_json" | jq -r \
		--arg active "$PMRC_RULESET_ACTIVE" --arg branch "$PMRC_RULESET_BRANCH" \
		'.[] | select(.enforcement == $active and .target == $branch) | .id' 2>/dev/null) || {
		aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: rulesets list parse failed for ${repo_slug} — caller will fail closed (GH#23019)"
		return 1
	}
	[[ -n "$active_ids" ]] || return 0

	local contexts_tmp=""
	contexts_tmp=$(mktemp) || {
		aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: mktemp failed for ${repo_slug} — caller will fail closed (GH#23019)"
		return 1
	}

	local id="" detail="" include_patterns="" exclude_patterns="" pattern=""
	local matches_default=0 excluded_default=0 contexts=""
	while IFS= read -r id; do
		[[ -n "$id" ]] || continue
		detail=$(_pmrc_gh_read gh api "repos/${repo_slug}/rulesets/${id}" 2>&1) || {
			_pmrc_emit_local_deferral "$detail"
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: ruleset detail ${id} failed for ${repo_slug} — caller will fail closed (GH#23019)"
			rm -f "$contexts_tmp"
			return 1
		}
		if ! _pmrc_branch_ruleset_detail_schema_valid "$detail" "$id"; then
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: ruleset detail ${id} parse failed for ${repo_slug} — caller will fail closed (GH#23019, GH#28864)"
			rm -f "$contexts_tmp"
			return 1
		fi

		include_patterns=$(printf '%s' "$detail" | jq -r '.conditions.ref_name.include // [] | .[]' 2>/dev/null) || {
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: ruleset detail ${id} parse failed for ${repo_slug} — caller will fail closed (GH#23019)"
			rm -f "$contexts_tmp"
			return 1
		}
		exclude_patterns=$(printf '%s' "$detail" | jq -r '.conditions.ref_name.exclude // [] | .[]' 2>/dev/null) || {
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: ruleset detail ${id} exclude parse failed for ${repo_slug} — caller will fail closed (GH#23019)"
			rm -f "$contexts_tmp"
			return 1
		}

		matches_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			if _ruleset_ref_matches_default_branch "$pattern" "$default_branch"; then
				matches_default=1
				break
			fi
		done <<<"$include_patterns"
		[[ "$matches_default" -eq 1 ]] || continue

		excluded_default=0
		while IFS= read -r pattern; do
			[[ -n "$pattern" ]] || continue
			if _ruleset_ref_matches_default_branch "$pattern" "$default_branch"; then
				excluded_default=1
				break
			fi
		done <<<"$exclude_patterns"
		[[ "$excluded_default" -eq 0 ]] || continue

		contexts=$(printf '%s' "$detail" | jq -r '.rules[]? | select(.type == "required_status_checks") | (.parameters.required_status_checks // [])[]? | (.context // .name // empty)' 2>/dev/null) || {
			aidevops_log_line "[pulse-merge] _required_contexts_from_rulesets_for_default_branch: required-check parse failed for ruleset ${id} in ${repo_slug} — caller will fail closed (GH#23019)"
			rm -f "$contexts_tmp"
			return 1
		}
		[[ -n "$contexts" ]] && printf '%s\n' "$contexts" >>"$contexts_tmp"
	done <<<"$active_ids"

	if [[ -s "$contexts_tmp" ]]; then
		sort -u "$contexts_tmp"
	fi
	rm -f "$contexts_tmp"
	return 0
}

#######################################
# Extract a bounded HTTP status hint from captured gh diagnostics. Only the
# three-digit status is returned so logs never carry response bodies.
#
# Args: $1=captured stdout+stderr of a failed read
# Stdout: status code, or "none"
#######################################
_pmrc_http_status_hint() {
	local response="$1"
	local status="none"
	if [[ "$response" =~ \(HTTP\ ([1-5][0-9][0-9])\) ]]; then
		status="${BASH_REMATCH[1]}"
	elif [[ "$response" =~ HTTP(/[0-9.]+)?[[:space:]:]+([1-5][0-9][0-9]) ]]; then
		status="${BASH_REMATCH[2]}"
	elif [[ "$response" =~ \"status\"[[:space:]]*:[[:space:]]*\"?([1-5][0-9][0-9]) ]]; then
		status="${BASH_REMATCH[1]}"
	fi
	printf '%s' "$status"
	return 0
}

#######################################
# Resolve classic requirements from the readable branch metadata endpoint after
# the classic settings read failed. Settings may be hidden from a collaborator
# even on a protected branch, and rulesets alone cannot prove classic
# requirements are absent (GH#34965). The branch read is independent evidence:
# any non-authoritative shape fails closed.
#
# Args: $1=repo_slug, $2=default_branch, $3=classified (1|0),
#       $4=sanitized failure detail for unclassified settings failures
# Stdout: compact classic requirements JSON ({contexts:[...]} / {checks:[...]})
# Returns: 0=resolved, 1=unresolved (caller fails closed)
#######################################
_pmrc_classic_requirements_from_branch_metadata() {
	local repo_slug="$1"
	local default_branch="$2"
	local classified="$3"
	local failure_detail="$4"
	local branch_resp="" requirements=""
	local unresolved_prefix="branch protection API failed for ${repo_slug} (${failure_detail}) and"
	local unresolved_suffix="caller will fail closed (t2922, GH#37026)"
	if [[ "$classified" == 1 ]]; then
		unresolved_prefix="branch metadata"
		unresolved_suffix="caller will fail closed (GH#34965)"
	fi

	branch_resp=$(_pmrc_gh_read gh api "repos/${repo_slug}/branches/${default_branch}" 2>&1) || {
		_pmrc_emit_local_deferral "$branch_resp"
		if [[ "$classified" == 1 ]]; then
			aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch metadata unavailable for ${repo_slug} — ${unresolved_suffix}"
		else
			aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: ${unresolved_prefix} branch metadata unavailable — ${unresolved_suffix}"
		fi
		return 1
	}
	requirements=$(printf '%s' "$branch_resp" | jq -ce \
		--arg array "$PMRC_JSON_ARRAY" --arg obj "$PMRC_JSON_OBJECT" --arg string "$PMRC_JSON_STRING" '
		if type != $obj then error("invalid branch")
		elif .protected == false then {contexts: []}
		elif .protected == true then
			.protection.required_status_checks |
			if type == $obj and
				((.contexts | type == $array) or (.checks | type == $array)) and
				(.contexts == null or (.contexts | type == $array and all(.[]; type == $string and length > 0))) and
				(.checks == null or (.checks | type == $array and all(.[]; type == $obj and (.context | type == $string and length > 0))))
			then . else error("unknown classic requirements") end
		else error("unknown protection state") end
	' 2>/dev/null) || {
		if [[ "$classified" == 1 ]]; then
			aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch metadata cannot resolve classic requirements for ${repo_slug} — ${unresolved_suffix}"
		else
			aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: ${unresolved_prefix} branch metadata cannot resolve classic requirements — ${unresolved_suffix}"
		fi
		return 1
	}
	if [[ "$classified" != 1 ]]; then
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch protection settings read failed for ${repo_slug} (${failure_detail}); branch metadata resolved classic requirements (GH#37026)"
	fi
	printf '%s\n' "$requirements"
	return 0
}

#######################################
# Classify a failed classic settings read and recover classic requirements from
# branch metadata when that is safe.
#
# Local admission/cooldown deferrals (exit 75) and timeouts (exit 124) never
# reached a classifiable HTTP response: log them as deferrals and spend no
# further read. Every other failure falls back to branch metadata. GH#37026:
# the production transport stack can return exit 1 without the 404 markers
# GH#36866 matched, so the fallback must not depend on matching error text.
#
# Args: $1=repo_slug, $2=default_branch, $3=settings read exit code,
#       $4=captured stdout+stderr of the settings read
# Stdout: compact classic requirements JSON
# Returns: 0=resolved, 1=unresolved (caller fails closed)
#######################################
_pmrc_classic_requirements_after_settings_failure() {
	local repo_slug="$1"
	local default_branch="$2"
	local protection_rc="$3"
	local protection_resp="$4"
	local http_status="" classified=0

	_pmrc_emit_local_deferral "$protection_resp"
	http_status=$(_pmrc_http_status_hint "$protection_resp")
	case "$protection_rc" in
	75)
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch protection read deferred locally for ${repo_slug} (exit 75, no HTTP response) — caller will fail closed until the next cycle (GH#37026)"
		return 1
		;;
	124)
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch protection read timed out for ${repo_slug} (exit 124) — caller will fail closed until the next cycle (GH#37026)"
		return 1
		;;
	esac

	# GH#36866: accept the JSON body's own 404 markers as well as gh's stderr.
	if [[ "$http_status" == 404 ]] ||
		grep -qiE 'HTTP 404|Not Found|Branch not protected' <<<"$protection_resp"; then
		classified=1
	elif _pmrc_private_plan_feature_unavailable "$protection_resp"; then
		classified=1
	fi
	_pmrc_classic_requirements_from_branch_metadata "$repo_slug" "$default_branch" "$classified" \
		"exit ${protection_rc}, http_status=${http_status}"
	return $?
}

#######################################
# Resolve required status check contexts for a repository's default branch from
# classic branch protection plus active matching repository rulesets.
#
# Args: $1=repo_slug
# Stdout: newline-delimited contexts; empty means no configured required checks
# Returns: 0=resolved, 1=API/parse error
#######################################
_required_contexts_for_default_branch_uncached() {
	local repo_slug="$1"
	local target_branch="${2:-}"
	local default_branch="" default_branch_rc=0
	if [[ -n "$target_branch" ]]; then
		# Non-default PR base: resolve requirements for that branch itself.
		default_branch="$target_branch"
	else
		default_branch=$(_pmrc_gh_read gh api "repos/${repo_slug}" --jq '.default_branch' 2>&1) || default_branch_rc=$?
	fi
	if [[ "$default_branch_rc" -ne 0 || -z "$default_branch" ]]; then
		_pmrc_emit_local_deferral "$default_branch"
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: failed to resolve default branch for ${repo_slug} (read_exit=${default_branch_rc}, output_bytes=${#default_branch}) — caller will fail closed (t2922)"
		return 1
	fi

	local protection_resp="" protection_rc=0
	protection_resp=$(AIDEVOPS_GH_QUOTA_COST=1 \
		AIDEVOPS_GH_ROUTE_DECISION="pulse-branch-protection-required-contexts-rest" \
		_pmrc_gh_read gh api \
		"repos/${repo_slug}/branches/${default_branch}/protection/required_status_checks" \
		2>&1) || protection_rc=$?
	if [[ "$protection_rc" -ne 0 ]]; then
		protection_resp=$(_pmrc_classic_requirements_after_settings_failure \
			"$repo_slug" "$default_branch" "$protection_rc" "$protection_resp") || return 1
	fi

	local classic_contexts="" ruleset_contexts=""
	classic_contexts=$(printf '%s' "$protection_resp" | jq -r '(.contexts // [])[], (.checks // [])[].context? // empty' 2>/dev/null) || {
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: branch protection parse failed for ${repo_slug} — caller will fail closed (t2922)"
		return 1
	}
	ruleset_contexts=$(_required_contexts_from_rulesets_for_default_branch "$repo_slug" "$default_branch") || return 1
	if [[ -n "$ruleset_contexts" ]]; then
		aidevops_log_line "[pulse-merge] _required_contexts_for_default_branch: active rulesets add required contexts for ${repo_slug} (GH#23019)"
	fi

	printf '%s\n%s\n' "$classic_contexts" "$ruleset_contexts" | awk 'NF && !seen[$0]++'
	return 0
}

_required_contexts_for_default_branch() {
	local repo_slug="$1"
	local target_branch="${2:-}"
	local cache_dir="${AIDEVOPS_PULSE_REQUIRED_CONTEXTS_CACHE_DIR:-}"
	local cache_key="" cache_body_file="" cache_rc_file="" cache_rc=""
	local contexts="" rc=0 timeout_seconds=""

	if [[ -n "$cache_dir" && -d "$cache_dir" ]]; then
		cache_key=$(_pmrc_cache_key "$repo_slug")
		[[ -z "$target_branch" ]] || cache_key="${cache_key}@$(_pmrc_branch_cache_key "$target_branch")"
		cache_body_file="${cache_dir}/${cache_key}.body"
		cache_rc_file="${cache_dir}/${cache_key}.rc"
		if [[ -f "$cache_rc_file" && -f "$cache_body_file" ]]; then
			cache_rc=$(<"$cache_rc_file")
			[[ "$cache_rc" =~ ^[0-9]+$ ]] || cache_rc=1
			if [[ "$cache_rc" -ne 0 && -f "${cache_body_file}.error" ]]; then
				_pmrc_emit_local_deferral "$(<"${cache_body_file}.error")"
			fi
			if [[ "$cache_rc" -eq 0 && -s "$cache_body_file" ]]; then
				while IFS= read -r contexts; do
					printf '%s\n' "$contexts"
				done <"$cache_body_file"
			fi
			return "$cache_rc"
		fi
	fi

	timeout_seconds=$(_pmrc_required_contexts_timeout_seconds) || return 1
	if [[ -n "$cache_body_file" ]]; then
		contexts=$(AIDEVOPS_GH_READ_TIMEOUT="$timeout_seconds" _required_contexts_for_default_branch_uncached "$repo_slug" "$target_branch" 2>"${cache_body_file}.error") || rc=$?
		[[ "$rc" -eq 0 ]] || _pmrc_emit_local_deferral "$(<"${cache_body_file}.error")"
	else
		contexts=$(AIDEVOPS_GH_READ_TIMEOUT="$timeout_seconds" _required_contexts_for_default_branch_uncached "$repo_slug" "$target_branch") || rc=$?
	fi
	if [[ "$rc" -eq 0 && -n "$cache_body_file" && -n "$cache_rc_file" ]]; then
		printf '%s\n' "$rc" >"$cache_rc_file"
		if [[ -n "$contexts" ]]; then
			printf '%s\n' "$contexts" >"$cache_body_file"
		else
			: >"$cache_body_file"
		fi
	fi
	if [[ "$rc" -eq 0 && -n "$contexts" ]]; then
		printf '%s\n' "$contexts"
	fi
	return "$rc"
}

#######################################
# Resolve required contexts for a PR's actual base branch (GH#42841). A PR to a
# non-default base is gated by that base's rules; default-branch contexts never
# report there. A failed or malformed base lookup keeps the default-branch
# behaviour so callers never become less strict than before.
# Args: $1=repo_slug, $2=PR number
# Stdout: newline-delimited contexts; empty means none required
# Returns: 0=resolved, 1=API/parse error
#######################################
_required_contexts_for_pr_base() {
	local repo_slug="$1"
	local pr_number="$2"
	local base_ref=""
	if [[ "$pr_number" =~ ^[0-9]+$ ]]; then
		base_ref=$(_pmrc_gh_read gh api "repos/${repo_slug}/pulls/${pr_number}" --jq '.base.ref // ""' 2>/dev/null) || base_ref=""
	fi
	[[ "$base_ref" =~ ^[A-Za-z0-9._/-]+$ ]] || base_ref=""
	_required_contexts_for_default_branch "$repo_slug" "$base_ref"
	return $?
}
