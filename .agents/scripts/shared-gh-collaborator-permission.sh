#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Shared GitHub collaborator permission lookup helper
# =============================================================================

[[ -n "${_SHARED_GH_COLLABORATOR_PERMISSION_LOADED:-}" ]] && return 0
_SHARED_GH_COLLABORATOR_PERMISSION_LOADED=1

_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE="unknown"
_AIDEVOPS_GH_COLLAB_APP_PREFERRED_ROUTE="app-preferred"
_AIDEVOPS_GH_COLLAB_GH_FALLBACK_ROUTE="gh-fallback"
_AIDEVOPS_GH_COLLAB_API_FAILURE_REASON="api-failure"
_AIDEVOPS_GH_COLLAB_UNEXPECTED_HTTP_REASON="unexpected-http"

#######################################
# Decide whether an issue actor has maintainer-equivalent repository authority.
#
# OWNER and MEMBER are authoritative webhook associations. COLLABORATOR is
# ambiguous because GitHub also emits it for read/triage collaborators, so it
# must be backed by the authenticated per-repository permission endpoint.
# CONTRIBUTOR and NONE are ambiguous in the other direction: GitHub reports a
# private organization member (even an org admin with repository admin) as
# CONTRIBUTOR or NONE (GH#24546, GH#34644). Those associations therefore use
# the same permission lookup; only admin/maintain/write grants trust, and a
# lookup failure stays unknown (rc=2) so callers fail closed without mutation.
# Installation-authenticated REST may report a user-repository owner as
# COLLABORATOR with permission=none; that anomaly receives a second, canonical
# repository-identity check. Remaining associations (FIRST_TIMER,
# FIRST_TIME_CONTRIBUTOR, MANNEQUIN, unknown values) are confirmed
# non-maintainer inputs and do not spend an additional API request.
#
# Globals written:
#   AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL
#   AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
#
# Args: $1=repo_slug owner/repo, $2=user login, $3=author association
# Returns: 0=trusted, 1=confirmed untrusted, 2=lookup/argument failure.
#######################################
_gh_actor_has_repo_write_authority() {
	local repo_slug="$1"
	local user="$2"
	local association="${3:-NONE}"
	local permission_value=""
	local repo_owner="${repo_slug%%/*}"

	AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	export AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL AIDEVOPS_GH_ACTOR_AUTHORITY_REASON

	#aidevops:trust-boundary -- bare COLLABORATOR must never authorize worker input.
	# CONTRIBUTOR/NONE never authorize by association either; they are trusted
	# only when the authenticated per-repository permission is write or higher.
	case "$association" in
	OWNER | MEMBER)
		AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL="$association"
		AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="trusted-association"
		export AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
		return 0
		;;
	COLLABORATOR | CONTRIBUTOR | NONE)
		if [[ -z "$repo_slug" || -z "$user" ]]; then
			if [[ "$association" != "COLLABORATOR" ]]; then
				# Without an identity there is nothing to elevate: the
				# association alone remains a confirmed untrusted input.
				AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="untrusted-association:${association}"
				export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
				return 1
			fi
			AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="missing-collaborator-identity"
			export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
			return 2
		fi
		if ! _gh_collaborator_permission_lookup "$repo_slug" "$user" permission_value; then
			AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="permission-lookup-failed:${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE}"
			export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
			return 2
		fi
		AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL="$permission_value"
		export AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL
		case "$permission_value" in
		admin | maintain | write)
			AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="trusted-permission"
			export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
			return 0
			;;
		*)
			#aidevops:trust-boundary -- login/slug text alone is not authority.
			# Require canonical repository metadata before repairing the known
			# installation-auth owner anomaly (reported as COLLABORATOR only).
			local user_lower="" repo_owner_lower=""
			user_lower=$(printf '%s' "$user" | tr '[:upper:]' '[:lower:]')
			repo_owner_lower=$(printf '%s' "$repo_owner" | tr '[:upper:]' '[:lower:]')
			if [[ "$association" == "COLLABORATOR" && "$user_lower" == "$repo_owner_lower" ]]; then
				local repository_owner_rc=0
				_gh_repository_owner_matches_actor "$repo_slug" "$user" || repository_owner_rc=$?
				if [[ "$repository_owner_rc" -eq 0 ]]; then
					AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL="OWNER"
					AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="trusted-repository-owner"
					export AIDEVOPS_GH_ACTOR_AUTHORITY_LEVEL AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
					return 0
				fi
				if [[ "$repository_owner_rc" -eq 2 ]]; then
					AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="repository-owner-lookup-failed:${AIDEVOPS_GH_REPO_OWNER_REASON:-$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE}"
					export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
					return 2
				fi
			fi
			AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="insufficient-permission:${permission_value:-none}"
			export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
			return 1
			;;
		esac
		;;
	*)
		AIDEVOPS_GH_ACTOR_AUTHORITY_REASON="untrusted-association:${association:-NONE}"
		export AIDEVOPS_GH_ACTOR_AUTHORITY_REASON
		return 1
		;;
	esac

	return 1
}

#######################################
# Decide whether a comment that contains a key was written by an account with
# repository write authority (GH#38021).
#
# Keyed audit comments are deduplicated by reading them back. Read through a
# GitHub App installation, a private organization member's comment reports
# CONTRIBUTOR, so an association-only test never finds the runner's own comment
# and the comment is posted again. Each distinct author is resolved once through
# _gh_actor_has_repo_write_authority.
#
# Args: $1=repo_slug owner/repo, $2=comments JSON (one array or concatenated
#       pages), $3=key text
# Returns: 0=an author with write authority posted the key, 1=no comment has the
#          key or every author is confirmed without write authority,
#          2=unreadable input, or a lookup failed and no author was confirmed.
#######################################
_gh_keyed_comment_has_write_author() {
	local repo_slug="$1"
	local comments_json="$2"
	local key="$3"
	local authors="" association="" login="" authority_rc=0 unknown=0

	[[ -n "$repo_slug" && -n "$key" ]] || return 2
	# Association first: it is never empty, so a deleted author (no login) cannot
	# shift fields when read splits on the tab.
	authors=$(printf '%s' "$comments_json" | jq -rs --arg key "$key" '
		flatten | map(select(type == "object" and ((.body // "") | contains($key)))
			| [(.author_association // "NONE"), (.user.login // "")])
		| unique | .[] | @tsv' 2>/dev/null) || return 2
	[[ -n "$authors" ]] || return 1
	#aidevops:trust-boundary -- a comment suppresses a repeat only when its author
	# is confirmed to hold write authority; an unconfirmed author never does.
	# The list is read on fd 3 so a lookup that reads stdin cannot consume it.
	while IFS=$'\t' read -r association login <&3; do
		authority_rc=0
		_gh_actor_has_repo_write_authority "$repo_slug" "$login" "$association" || authority_rc=$?
		[[ "$authority_rc" -ne 0 ]] || return 0
		[[ "$authority_rc" -eq 1 ]] || unknown=1
	done 3<<<"$authors"
	[[ "$unknown" -eq 0 ]] || return 2
	return 1
}

#######################################
# Verify that an actor is the current owner of a canonical user repository.
#
# A matching slug prefix is only a candidate signal: repositories can be
# transferred or renamed and old REST paths may redirect. This check requires
# the response's canonical full_name to equal the requested slug and its owner
# to be a User whose current login exactly matches the issue actor.
#
# Globals written:
#   AIDEVOPS_GH_REPO_OWNER_REASON
#
# Args: $1=repo_slug owner/repo, $2=actor login
# Returns: 0=owner match, 1=canonical non-match, 2=lookup/argument failure.
#######################################
_gh_repository_owner_matches_actor() {
	local repo_slug="$1"
	local user="$2"
	local repository_json=""
	local repository_identity=""
	local canonical_slug=""
	local owner_login=""
	local owner_type=""
	local requested_slug_lower=""
	local canonical_slug_lower=""
	local user_lower=""
	local owner_login_lower=""

	AIDEVOPS_GH_REPO_OWNER_REASON="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	export AIDEVOPS_GH_REPO_OWNER_REASON

	if [[ ! "$repo_slug" =~ ^[^/]+/[^/]+$ || -z "$user" ]]; then
		AIDEVOPS_GH_REPO_OWNER_REASON="invalid-repository-identity"
		export AIDEVOPS_GH_REPO_OWNER_REASON
		return 2
	fi
	if ! declare -F _rest_api_call >/dev/null 2>&1; then
		AIDEVOPS_GH_REPO_OWNER_REASON="rest-helper-unavailable"
		export AIDEVOPS_GH_REPO_OWNER_REASON
		return 2
	fi

	repository_json=$(AIDEVOPS_GH_QUOTA_COST=1 \
		AIDEVOPS_GH_ROUTE_DECISION="repository-owner-identity-rest" \
		_rest_api_call read gh api "/repos/${repo_slug}" 2>/dev/null) || repository_json=""
	if [[ -z "$repository_json" ]]; then
		AIDEVOPS_GH_REPO_OWNER_REASON="api-failure"
		export AIDEVOPS_GH_REPO_OWNER_REASON
		return 2
	fi

	repository_identity=$(printf '%s' "$repository_json" | jq -r \
		'[.full_name // "", .owner.login // "", .owner.type // ""] | @tsv' 2>/dev/null) || repository_identity=""
	IFS=$'\t' read -r canonical_slug owner_login owner_type <<<"$repository_identity"
	if [[ -z "$canonical_slug" || -z "$owner_login" || -z "$owner_type" ]]; then
		AIDEVOPS_GH_REPO_OWNER_REASON="malformed-response"
		export AIDEVOPS_GH_REPO_OWNER_REASON
		return 2
	fi
	requested_slug_lower=$(printf '%s' "$repo_slug" | tr '[:upper:]' '[:lower:]')
	canonical_slug_lower=$(printf '%s' "$canonical_slug" | tr '[:upper:]' '[:lower:]')
	user_lower=$(printf '%s' "$user" | tr '[:upper:]' '[:lower:]')
	owner_login_lower=$(printf '%s' "$owner_login" | tr '[:upper:]' '[:lower:]')
	if [[ "$canonical_slug_lower" == "$requested_slug_lower" && "$owner_login_lower" == "$user_lower" && "$owner_type" == "User" ]]; then
		AIDEVOPS_GH_REPO_OWNER_REASON="matched"
		export AIDEVOPS_GH_REPO_OWNER_REASON
		return 0
	fi

	AIDEVOPS_GH_REPO_OWNER_REASON="canonical-owner-mismatch"
	export AIDEVOPS_GH_REPO_OWNER_REASON
	return 1
}

#######################################
# Request collaborator permission with the requested authentication route.
#
# Args: $1=route, $2=permission endpoint path
# Returns: status from the selected API call.
#######################################
_gh_collaborator_permission_request() {
	local auth_route="$1"
	local perm_url="$2"
	local etag="${3:-}"
	local -a cond_args=()

	# Conditional request: GitHub answers 304 (free of primary quota) when the
	# verdict is unchanged; the verdict is still confirmed by GitHub every run.
	if [[ -n "$etag" ]]; then
		cond_args=(-H "If-None-Match: ${etag}")
	fi

	if [[ "$auth_route" == "$_AIDEVOPS_GH_COLLAB_GH_FALLBACK_ROUTE" ]]; then
		if declare -F _gh_with_timeout >/dev/null 2>&1; then
			AIDEVOPS_GH_QUOTA_COST=1 \
				AIDEVOPS_GH_ROUTE_DECISION="collaborator-permission-gh-fallback" \
				_gh_with_timeout read gh api -i ${cond_args[@]+"${cond_args[@]}"} "$perm_url"
			return $?
		fi
		AIDEVOPS_GH_QUOTA_COST=1 \
			AIDEVOPS_GH_ROUTE_DECISION="collaborator-permission-gh-fallback" \
			gh api -i ${cond_args[@]+"${cond_args[@]}"} "$perm_url"
		return $?
	fi

	AIDEVOPS_GH_QUOTA_COST=1 \
		AIDEVOPS_GH_ROUTE_DECISION="collaborator-permission-rest" \
		_rest_api_call read gh api -i ${cond_args[@]+"${cond_args[@]}"} "$perm_url"
	return $?
}

#######################################
# ETag store for conditional permission lookups. One private file per
# repo|user|route holding: key, etag, permission (one per line).
# Directory 700, files 600, symlinks never followed.
#######################################
_gh_collaborator_etag_dir() {
	printf '%s' "${HOME}/.aidevops/cache/gh-collaborator-permission-etags"
	return 0
}

# Args: $1=lowercase repo|user|route key. Output: store file path.
_gh_collaborator_etag_file() {
	local key="$1"
	local digest=""
	digest=$(printf '%s' "$key" | cksum | tr ' ' '-') || return 1
	[[ -n "$digest" ]] || return 1
	printf '%s/%s' "$(_gh_collaborator_etag_dir)" "$digest"
	return 0
}

# Returns 0 when the store directory is usable (created 700, not a symlink).
_gh_collaborator_etag_dir_ready() {
	local dir=""
	dir=$(_gh_collaborator_etag_dir)
	[[ ! -L "$dir" ]] || return 1
	if [[ ! -d "$dir" ]]; then
		(umask 077 && mkdir -p "$dir") 2>/dev/null || return 1
	fi
	[[ -d "$dir" && ! -L "$dir" && -O "$dir" ]] || return 1
	chmod 700 "$dir" 2>/dev/null || return 1
	return 0
}

# Args: $1=key, $2=etag var, $3=permission var. Returns 0 only for a valid entry.
_gh_collaborator_etag_load() {
	local key="$1"
	local etag_var="$2"
	local perm_var="$3"
	# Locals are prefixed: bash dynamic scope would shadow caller output names.
	local _ld_file="" _ld_key="" _ld_etag="" _ld_perm=""

	_ld_file=$(_gh_collaborator_etag_file "$key") || return 1
	[[ -f "$_ld_file" && ! -L "$_ld_file" && -O "$_ld_file" ]] || return 1
	{
		IFS= read -r _ld_key &&
			IFS= read -r _ld_etag &&
			IFS= read -r _ld_perm
	} <"$_ld_file" 2>/dev/null || return 1
	[[ "$_ld_key" == "$key" ]] || return 1
	[[ "$_ld_etag" =~ ^(W/)?\"[^\"[:space:]]+\"$ ]] || return 1
	case "$_ld_perm" in
	admin | maintain | write | triage | read | none) ;;
	*) return 1 ;;
	esac
	printf -v "$etag_var" '%s' "$_ld_etag"
	printf -v "$perm_var" '%s' "$_ld_perm"
	return 0
}

# Args: $1=key, $2=etag, $3=permission. Best effort; never fails the lookup.
_gh_collaborator_etag_store() {
	local key="$1"
	local etag="$2"
	local perm="$3"
	local file="" tmp=""

	[[ "$etag" =~ ^(W/)?\"[^\"[:space:]]+\"$ ]] || return 0
	case "$perm" in
	admin | maintain | write | triage | read | none) ;;
	*) return 0 ;;
	esac
	_gh_collaborator_etag_dir_ready || return 0
	file=$(_gh_collaborator_etag_file "$key") || return 0
	[[ ! -L "$file" ]] || return 0
	tmp=$(umask 077 && mktemp "$(_gh_collaborator_etag_dir)/.tmp.XXXXXX" 2>/dev/null) || return 0
	if printf '%s\n%s\n%s\n' "$key" "$etag" "$perm" >"$tmp" 2>/dev/null && chmod 600 "$tmp" 2>/dev/null && mv -f "$tmp" "$file" 2>/dev/null; then
		return 0
	fi
	rm -f "$tmp" 2>/dev/null || true
	return 0
}

# Args: $1=key. Drops a stale entry.
_gh_collaborator_etag_forget() {
	local key="$1"
	local file=""

	file=$(_gh_collaborator_etag_file "$key") || return 0
	[[ -f "$file" || -L "$file" ]] && rm -f "$file" 2>/dev/null
	return 0
}

# Emit the confirmed non-collaborator verdict (HTTP 404 maps to "none").
# Args: $1=optional output variable
_gh_collaborator_permission_not_collaborator() {
	local out_var="${1:-}"

	AIDEVOPS_GH_COLLAB_PERMISSION_REASON="not-collaborator"
	export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
	if [[ -n "$out_var" ]]; then
		printf -v "$out_var" '%s' "none"
	else
		printf '%s\n' "none"
	fi
	return 0
}

#######################################
# Look up a repository collaborator permission through App-aware REST routing.
#
# GitHub App installation auth is preferred when configured. If that route
# cannot produce a trustworthy verdict, retry once with the authenticated gh
# credential; a confirmed 404 remains a final non-collaborator verdict.
# Without App routing, retry transient API/HTTP failures once on the same route
# after a short backoff; parsed verdicts and malformed responses are not retried.
# Callers can inspect the status globals after a non-zero return to distinguish
# transient lookup failures from confirmed non-collaborators.
#
# Globals written:
#   AIDEVOPS_GH_COLLAB_PERMISSION_HTTP
#   AIDEVOPS_GH_COLLAB_PERMISSION_REASON
#
# Args: $1=repo_slug owner/repo, $2=user login, $3=optional output variable,
#       $4=internal auth route (app-preferred|gh-fallback), $5=same-route retry used
# Output: permission value (admin|maintain|write|triage|read|none) on lookup success.
# Returns: 0=lookup succeeded (404 maps to none), 2=lookup/API/parse failure,
#          75=transport admission deferred (no permission verdict).
#######################################
# Only use caller-provided scratch files inside the framework temp root. Resolve
# parent directories physically so a symlinked directory cannot escape it.
_gh_collaborator_scratch_file_safe() {
	local file="$1"
	local root="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local parent=""
	[[ -n "$file" && -f "$file" && ! -L "$file" && -O "$file" ]] || return 1
	root=$(cd "$root" && pwd -P) || return 1
	parent=$(cd "$(dirname "$file")" && pwd -P) || return 1
	case "$parent/" in
	"$root/"*) return 0 ;;
	esac
	return 1
}

_gh_collaborator_permission_lookup() {
	local repo_slug="$1"
	local user="$2"
	local out_var="${3:-}"
	local _gcp_route="${4:-}"
	local _gcp_retry="${5:-0}"
	local _gcp_key="" _gcp_entry="" _gcp_cached="" _gcp_fresh="" _gcp_rc=0

	# Only the top-level default-_gcp_route call is memoized (GH#38242).
	if [[ -z "$repo_slug" || -z "$user" || -n "$_gcp_route" || "$_gcp_retry" != "0" ]]; then
		_gh_collaborator_permission_lookup_uncached "$@"
		return $?
	fi

	_gcp_key=$(printf '%s|%s' "$repo_slug" "$user" | tr '[:upper:]' '[:lower:]')
	while IFS= read -r _gcp_entry; do
		if [[ "${_gcp_entry%%=*}" == "$_gcp_key" ]]; then
			_gcp_cached="${_gcp_entry#*=}"
		fi
	done <<<"$_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO"
	local _gcp_file="${AIDEVOPS_GH_COLLAB_MEMO_FILE:-}"
	if ! _gh_collaborator_scratch_file_safe "$_gcp_file"; then
		_gcp_file=""
	fi
	if [[ -z "$_gcp_cached" && -n "$_gcp_file" ]]; then
		while IFS= read -r _gcp_entry; do
			if [[ "${_gcp_entry%%=*}" == "$_gcp_key" ]]; then
				case "${_gcp_entry#*=}" in
				admin | maintain | write | triage | read | none) _gcp_cached="${_gcp_entry#*=}" ;;
				esac
			fi
		done <"$_gcp_file"
	fi
	if [[ -n "$_gcp_cached" ]]; then
		if _gh_collaborator_scratch_file_safe "${AIDEVOPS_GH_COLLAB_STATS_FILE:-}"; then
			printf 'hit\n' >>"$AIDEVOPS_GH_COLLAB_STATS_FILE" || true
		fi
		AIDEVOPS_GH_COLLAB_PERMISSION_HTTP="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
		AIDEVOPS_GH_COLLAB_PERMISSION_REASON="ok"
		export AIDEVOPS_GH_COLLAB_PERMISSION_HTTP AIDEVOPS_GH_COLLAB_PERMISSION_REASON
		if [[ -n "$out_var" ]]; then
			printf -v "$out_var" '%s' "$_gcp_cached"
		else
			printf '%s\n' "$_gcp_cached"
		fi
		return 0
	fi

	if _gh_collaborator_scratch_file_safe "${AIDEVOPS_GH_COLLAB_STATS_FILE:-}"; then
		printf 'miss %s\n' "$_gcp_key" >>"$AIDEVOPS_GH_COLLAB_STATS_FILE" || true
	fi
	_gh_collaborator_permission_lookup_uncached "$repo_slug" "$user" _gcp_fresh || _gcp_rc=$?
	if [[ "$_gcp_rc" -eq 0 ]]; then
		case "$_gcp_fresh" in
		admin | maintain | write | triage | read | none)
			_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO="${_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO}${_gcp_key}=${_gcp_fresh}"$'\n'
			if [[ -n "$_gcp_file" ]]; then
				printf '%s=%s\n' "$_gcp_key" "$_gcp_fresh" >>"$_gcp_file" || true
			fi
			;;
		esac
		if [[ -n "$out_var" ]]; then
			printf -v "$out_var" '%s' "$_gcp_fresh"
		else
			printf '%s\n' "$_gcp_fresh"
		fi
	fi
	return "$_gcp_rc"
}

# Per-process memo of successful lookups: newline-delimited "repo|login=perm",
# lowercase keys. Optional per-run scratch sharing survives command substitution;
# the routine deletes it on exit, so the next run observes revocation.
# Failures, deferrals and fallback/retry routes are never memoized.
_AIDEVOPS_GH_COLLAB_PERMISSION_MEMO=""

# Split a `gh api -i` response into status, JSON body and ETag header.
# Args: $1=response, $2=status var, $3=body var, $4=etag var
# Returns: 0 always.
_gh_collaborator_permission_parse_response() {
	local _pr_response="$1"
	local _pr_status_var="$2"
	local _pr_body_var="$3"
	local _pr_etag_var="$4"
	local _pr_line="" _pr_status="" _pr_body="" _pr_etag="" _pr_in_body=0

	while IFS= read -r _pr_line; do
		_pr_line="${_pr_line%$'\r'}"
		case "$_pr_line" in
		HTTP/*)
			_pr_status="${_pr_line#* }"
			_pr_status="${_pr_status%% *}"
			;;
		[Ee][Tt]ag:*)
			if [[ "$_pr_in_body" -eq 0 ]]; then
				_pr_etag="${_pr_line#*:}"
				_pr_etag="${_pr_etag#"${_pr_etag%%[![:space:]]*}"}"
			fi
			;;
		"")
			_pr_in_body=1
			;;
		\{* | \[*)
			_pr_in_body=1
			_pr_body="${_pr_body}${_pr_line}"$'\n'
			;;
		*)
			if [[ "$_pr_in_body" -eq 1 ]]; then
				_pr_body="${_pr_body}${_pr_line}"$'\n'
			fi
			;;
		esac
	done <<<"$_pr_response"
	printf -v "$_pr_status_var" '%s' "$_pr_status"
	printf -v "$_pr_body_var" '%s' "$_pr_body"
	printf -v "$_pr_etag_var" '%s' "$_pr_etag"
	return 0
}

# Resolve an HTTP 304: return the stored verdict, or fail closed without one.
# Args: $1=route, $2=repo, $3=user, $4=out var, $5=stored permission,
#       $6=etag key, $7=same-route retry used
# Returns: 0=stored verdict emitted, else resolve_failure status.
_gh_collaborator_permission_resolve_not_modified() {
	# Prefixed locals: printf -v writes the caller's output name through bash
	# dynamic scope, so a plain local (e.g. perm) would swallow the verdict.
	local _nm_route="$1"
	local _nm_repo="$2"
	local _nm_login="$3"
	local _nm_out_var="$4"
	local _nm_perm="$5"
	local _nm_key="$6"
	local _nm_retry_used="$7"

	AIDEVOPS_GH_COLLAB_PERMISSION_HTTP="304"
	export AIDEVOPS_GH_COLLAB_PERMISSION_HTTP
	case "$_nm_perm" in
	admin | maintain | write | triage | read | none)
		_gh_collaborator_permission_emit_ok "$_nm_route" "$_nm_out_var" "$_nm_perm"
		return 0
		;;
	esac
	_gh_collaborator_etag_forget "$_nm_key"
	_gh_collaborator_permission_resolve_failure "$_nm_route" "$_nm_repo" "$_nm_login" "$_nm_out_var" "$_AIDEVOPS_GH_COLLAB_UNEXPECTED_HTTP_REASON" "$_nm_retry_used"
	return $?
}

# Emit a confirmed permission verdict and its success reason.
# Args: $1=route, $2=optional output variable, $3=permission
_gh_collaborator_permission_emit_ok() {
	local _eo_route="$1"
	local _eo_out_var="${2:-}"
	local _eo_perm="$3"

	if [[ "$_eo_route" == "$_AIDEVOPS_GH_COLLAB_GH_FALLBACK_ROUTE" ]]; then
		AIDEVOPS_GH_COLLAB_PERMISSION_REASON="gh-fallback-ok"
	else
		AIDEVOPS_GH_COLLAB_PERMISSION_REASON="ok"
	fi
	export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
	if [[ -n "$_eo_out_var" ]]; then
		printf -v "$_eo_out_var" '%s' "$_eo_perm"
	else
		printf '%s\n' "$_eo_perm"
	fi
	return 0
}

# GH#38562: `gh api -i` on the REST route prints a 304's status line and
# headers to stdout; a bare gh prints nothing and reports it on stderr. Either
# shape is a 304 only for a sent ETag, a failed transport and an empty body.
# Args: $1=transport rc, $2=sent ETag, $3=parsed body, $4=parsed HTTP status,
#       $5=1 when stderr reported "gh: HTTP 304"
# Returns: 0=not modified, 1=otherwise.
_gh_collaborator_permission_is_not_modified() {
	local _inm_rc="$1"
	local _inm_etag="$2"
	local _inm_body="$3"
	local _inm_status="$4"
	local _inm_stderr_304="$5"

	[[ "$_inm_rc" -ne 0 && -n "$_inm_etag" && -z "${_inm_body//[[:space:]]/}" ]] || return 1
	[[ "$_inm_status" == "304" ]] && return 0
	[[ -z "$_inm_status" && "$_inm_stderr_304" -eq 1 ]] && return 0
	return 1
}

_gh_collaborator_permission_err_file() {
	local err_path=""
	err_path=$(umask 077 && mktemp "${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}/gh-collab-err.XXXXXX" 2>/dev/null) || err_path=""
	if [[ -z "$err_path" ]]; then
		err_path=$(umask 077 && mktemp "${TMPDIR:-/tmp}/gh-collab-err.XXXXXX" 2>/dev/null) || err_path=""
	fi
	printf '%s' "$err_path"
	return 0
}

_gh_collaborator_permission_run_request() {
	local auth_route="$1"
	local perm_url="$2"
	local stored_etag="$3"
	local err_file="$4"
	if [[ -n "$err_file" ]]; then
		_gh_collaborator_permission_request "$auth_route" "$perm_url" "$stored_etag" 2>"$err_file"
		return $?
	fi
	_gh_collaborator_permission_request "$auth_route" "$perm_url" "$stored_etag"
	return $?
}

_gh_collaborator_permission_finish_err() {
	local err_file="$1"
	local rc="$2"
	local not_mod_var="$3"
	[[ -n "$err_file" ]] || return 0
	if grep -qE '^gh: HTTP 304([[:space:]]|$)' "$err_file" 2>/dev/null; then
		printf -v "$not_mod_var" '%s' 1
	fi
	# Preserve local-admission deferral diagnostics (retry_at=...) so callers
	# such as _merge_with_admission_retry can wait and retry instead of failing
	# immediately on a short pacing slot.
	if [[ "$rc" -eq 75 && -s "$err_file" ]]; then
		cat "$err_file" >&2
	fi
	rm -f "$err_file" 2>/dev/null || true
	return 0
}

_gh_collaborator_permission_lookup_uncached() {
	local repo_slug="$1"
	local user="$2"
	local out_var="${3:-}"
	local perm_url="/repos/${repo_slug}/collaborators/${user}/permission"
	local api_response="" rc=0 http_status="" body=""
	local auth_route="${4:-$_AIDEVOPS_GH_COLLAB_APP_PREFERRED_ROUTE}"
	local same_route_retry_used="${5:-0}"
	# Keep the internal value distinct from caller-selected output names. Bash
	# uses dynamic scope, so a local named permission_value would shadow the
	# common caller output variable and silently return an empty permission.
	local resolved_permission=""
	local etag_key="" stored_etag="" stored_perm="" err_file="" response_etag="" not_modified=0 stderr_not_modified=0

	AIDEVOPS_GH_COLLAB_PERMISSION_HTTP="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	AIDEVOPS_GH_COLLAB_PERMISSION_REASON="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	export AIDEVOPS_GH_COLLAB_PERMISSION_HTTP AIDEVOPS_GH_COLLAB_PERMISSION_REASON

	if [[ -z "$repo_slug" || -z "$user" ]]; then
		AIDEVOPS_GH_COLLAB_PERMISSION_REASON="missing-argument"
		export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
		return 2
	fi

	# Conditional lookup keyed by repo|user|route; a 304 is GitHub confirming the
	# stored verdict now. Capture stderr independently of ETag dir readiness so
	# local-admission deferral diagnostics (rc=75) are preserved on fallback too.
	etag_key=$(printf '%s|%s|%s' "$repo_slug" "$user" "$auth_route" | tr '[:upper:]' '[:lower:]')
	err_file=$(_gh_collaborator_permission_err_file)
	if _gh_collaborator_etag_dir_ready; then
		_gh_collaborator_etag_load "$etag_key" stored_etag stored_perm || stored_etag=""
	fi
	[[ -n "$err_file" ]] || stored_etag=""
	# GH#38798: callers needing a fresh verdict skip the conditional request.
	[[ "${AIDEVOPS_GH_COLLAB_SKIP_ETAG:-0}" != "1" ]] || stored_etag=""

	# stdout only: stderr diagnostics (e.g. "[gh-cooldown] ...") start with "["
	# and would be parsed as body, turning a 200 into malformed-response.
	api_response=$(_gh_collaborator_permission_run_request "$auth_route" "$perm_url" "$stored_etag" "$err_file")
	rc=$?
	_gh_collaborator_permission_finish_err "$err_file" "$rc" stderr_not_modified
	_gh_collaborator_permission_parse_response "$api_response" http_status body response_etag
	_gh_collaborator_permission_is_not_modified "$rc" "$stored_etag" "$body" "$http_status" "$stderr_not_modified" && not_modified=1

	[[ -n "$http_status" ]] && AIDEVOPS_GH_COLLAB_PERMISSION_HTTP="$http_status"
	export AIDEVOPS_GH_COLLAB_PERMISSION_HTTP

	if [[ "$http_status" == "404" ]]; then
		_gh_collaborator_etag_forget "$etag_key"
		_gh_collaborator_permission_not_collaborator "$out_var"
		return 0
	fi

	# No HTTP permission verdict exists when admission has deferred the read.
	# Preserve the transport status; auth fallback/retry must not bypass pacing.
	if [[ "$rc" -eq 75 ]]; then
		AIDEVOPS_GH_COLLAB_PERMISSION_REASON="github-api-read-deferred"
		export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
		return 75
	fi

	# 304 reuses only a stored verdict; without one it fails closed.
	#aidevops:trust-boundary -- 304 is never a grant by itself.
	if [[ "$not_modified" -eq 1 ]]; then
		_gh_collaborator_permission_resolve_not_modified "$auth_route" "$repo_slug" "$user" "$out_var" "$stored_perm" "$etag_key" "$same_route_retry_used"
		return $?
	fi

	if [[ "$rc" -ne 0 ]]; then
		_gh_collaborator_permission_resolve_failure "$auth_route" "$repo_slug" "$user" "$out_var" "$_AIDEVOPS_GH_COLLAB_API_FAILURE_REASON" "$same_route_retry_used"
		return $?
	fi

	if [[ "$http_status" != "200" ]]; then
		_gh_collaborator_permission_resolve_failure "$auth_route" "$repo_slug" "$user" "$out_var" "$_AIDEVOPS_GH_COLLAB_UNEXPECTED_HTTP_REASON" "$same_route_retry_used"
		return $?
	fi

	resolved_permission=$(printf '%s' "$body" | jq -r '.permission // .role_name // ""' 2>/dev/null) || resolved_permission=""
	if [[ -z "$resolved_permission" ]]; then
		resolved_permission=$(printf '%s' "$api_response" | sed -nE 's/^[[:space:]]*\{?[[:space:]]*"(permission|role_name)"[[:space:]]*:[[:space:]]*"(admin|maintain|write|triage|read|none)".*/\2/p' | tail -1) || resolved_permission=""
	fi
	case "$resolved_permission" in
	admin | maintain | write | triage | read | none)
		if [[ -n "$response_etag" ]]; then
			_gh_collaborator_etag_store "$etag_key" "$response_etag" "$resolved_permission"
		else
			_gh_collaborator_etag_forget "$etag_key"
		fi
		_gh_collaborator_permission_emit_ok "$auth_route" "$out_var" "$resolved_permission"
		return 0
		;;
	*)
		_gh_collaborator_permission_resolve_failure "$auth_route" "$repo_slug" "$user" "$out_var" "malformed-response" "$same_route_retry_used"
		return $?
		;;
	esac
}

#######################################
# Retry an uncertain App-routed permission read with authenticated gh auth.
#
# Args: $1=repo_slug, $2=user login, $3=output variable
# Returns: 0=retry produced a verdict, 2=both routes were uncertain,
#          3=GitHub App routing was not configured, 75=retry admission deferred.
#######################################
_gh_collaborator_permission_retry_with_gh() {
	local repo_slug="$1"
	local user="$2"
	local out_var="${3:-}"
	local retry_rc=0

	if ! declare -F github_app_is_configured >/dev/null 2>&1 || ! github_app_is_configured; then
		return 3
	fi

	_gh_collaborator_permission_lookup_uncached "$repo_slug" "$user" "$out_var" "$_AIDEVOPS_GH_COLLAB_GH_FALLBACK_ROUTE" || retry_rc=$?
	if [[ "$retry_rc" -eq 0 ]]; then
		return 0
	fi
	[[ "$retry_rc" -ne 75 ]] || return 75

	AIDEVOPS_GH_COLLAB_PERMISSION_REASON="app-and-gh-${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-api-failure}"
	export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
	return 2
}

#######################################
# Resolve an uncertain permission read without weakening the fail-closed guard.
#
# Args: $1=route, $2=repo_slug, $3=user, $4=output variable, $5=failure reason,
#       $6=same-route retry used
# Returns: 0=confirmed retry verdict, 2=uncertain, 75=admission deferred.
#######################################
_gh_collaborator_permission_resolve_failure() {
	local auth_route="$1"
	local repo_slug="$2"
	local user="$3"
	local out_var="$4"
	local failure_reason="$5"
	local same_route_retry_used="${6:-0}"
	local retry_rc=3

	if [[ "$auth_route" == "$_AIDEVOPS_GH_COLLAB_APP_PREFERRED_ROUTE" && "$same_route_retry_used" == "0" ]]; then
		retry_rc=0
		_gh_collaborator_permission_retry_with_gh "$repo_slug" "$user" "$out_var" || retry_rc=$?
		# 75 = admission deferred: propagate without a permission verdict.
		[[ "$retry_rc" -eq 0 || "$retry_rc" -eq 2 || "$retry_rc" -eq 75 ]] && return "$retry_rc"
		if [[ "$retry_rc" -eq 3 && ( "$failure_reason" == "$_AIDEVOPS_GH_COLLAB_API_FAILURE_REASON" || "$failure_reason" == "$_AIDEVOPS_GH_COLLAB_UNEXPECTED_HTTP_REASON" ) ]]; then
			#aidevops:trust-boundary -- retry uncertainty only, never a parsed verdict.
			sleep 1
			_gh_collaborator_permission_lookup_uncached "$repo_slug" "$user" "$out_var" "$auth_route" 1
			return $?
		fi
	fi

	AIDEVOPS_GH_COLLAB_PERMISSION_REASON="$failure_reason"
	export AIDEVOPS_GH_COLLAB_PERMISSION_REASON
	return 2
}

#######################################
# Verify the authenticated GitHub user may write repo state.
#
# Public issue comments can succeed for non-collaborators, so callers must not
# infer authorization from a successful write. This guard checks the current
# auth identity against the collaborator permission API before any automated
# comment, close, label, approval, merge, or dispatch claim.
#
# Globals written:
#   AIDEVOPS_GH_WRITE_PERMISSION_USER
#   AIDEVOPS_GH_WRITE_PERMISSION_LEVEL
#   AIDEVOPS_GH_WRITE_PERMISSION_REASON
#
# Args: $1=repo_slug owner/repo
# Returns: 0=admin/maintain/write, 1=read/triage/none/unknown/failure.
#######################################
_gh_active_credential_into() {
	local destination="$1" auth_host="${2:-${GH_HOST:-github.com}}" resolved_auth_token=""
	case "$auth_host" in
	github.com|*.ghe.com) resolved_auth_token="${GH_TOKEN:-${GITHUB_TOKEN:-}}" ;;
	*) resolved_auth_token="${GH_ENTERPRISE_TOKEN:-${GITHUB_ENTERPRISE_TOKEN:-}}" ;;
	esac
	[[ -n "$resolved_auth_token" ]] || resolved_auth_token=$(gh auth token --hostname "$auth_host" 2>/dev/null) || resolved_auth_token=""
	printf -v "$destination" '%s' "$resolved_auth_token"
	[[ -n "$resolved_auth_token" ]] || return 1
	return 0
}

_gh_current_user_allows_repo_write() {
	local repo_slug="$1"
	local current_user=""
	local current_permission=""
	local host="${GH_HOST:-github.com}" credential=""
	local fingerprint="" user_key="" permission_key=""

	AIDEVOPS_GH_WRITE_PERMISSION_USER=""
	AIDEVOPS_GH_WRITE_PERMISSION_LEVEL="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	AIDEVOPS_GH_WRITE_PERMISSION_REASON="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
	export AIDEVOPS_GH_WRITE_PERMISSION_USER AIDEVOPS_GH_WRITE_PERMISSION_LEVEL AIDEVOPS_GH_WRITE_PERMISSION_REASON

	if [[ -z "$repo_slug" ]]; then
		AIDEVOPS_GH_WRITE_PERMISSION_REASON="missing-repo"
		export AIDEVOPS_GH_WRITE_PERMISSION_REASON
		return 1
	fi

	# #aidevops:trust-boundary — key only by the actual credential, never login.
	# Resolve keychain auth again on every guard and pin the exact same credential
	# for both reads. Rotation therefore cannot reuse another token's authority.
	_gh_active_credential_into credential "$host" || true
	if [[ -n "$credential" ]]; then
		fingerprint=$(printf '%s\0%s' "$host" "$credential" | python3 -c 'import hashlib,sys; print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest())') || fingerprint=""
	fi
	if [[ "$fingerprint" =~ ^[a-f0-9]{64}$ ]]; then
		user_key="_GH_WRITE_USER_${fingerprint}"
		current_user="${!user_key:-}"
		permission_key=$(printf '%s\0%s' "$fingerprint" "$repo_slug" | python3 -c 'import hashlib,sys; print("_GH_WRITE_PERMISSION_" + hashlib.sha256(sys.stdin.buffer.read()).hexdigest())') || permission_key=""
	fi
	if [[ -z "$current_user" ]]; then
		if [[ -n "$credential" ]]; then
			current_user=$(GH_HOST="$host" GH_TOKEN="$credential" GH_ENTERPRISE_TOKEN="$credential" gh api user --jq '.login // ""') || current_user=""
		else
			current_user=$(gh api user --jq '.login // ""') || current_user=""
		fi
		[[ -z "$user_key" || -z "$current_user" ]] || printf -v "$user_key" '%s' "$current_user"
	fi
	AIDEVOPS_GH_WRITE_PERMISSION_USER="$current_user"
	export AIDEVOPS_GH_WRITE_PERMISSION_USER
	if [[ -z "$current_user" ]]; then
		AIDEVOPS_GH_WRITE_PERMISSION_REASON="current-user-lookup-failed"
		export AIDEVOPS_GH_WRITE_PERMISSION_REASON
		return 1
	fi

	[[ -z "$permission_key" ]] || current_permission="${!permission_key:-}"
	if [[ -z "$current_permission" ]] && ! GH_HOST="$host" GH_TOKEN="$credential" GH_ENTERPRISE_TOKEN="$credential" _gh_collaborator_permission_lookup "$repo_slug" "$current_user" current_permission; then
		AIDEVOPS_GH_WRITE_PERMISSION_LEVEL="$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE"
		AIDEVOPS_GH_WRITE_PERMISSION_REASON="permission-lookup-failed:${AIDEVOPS_GH_COLLAB_PERMISSION_REASON:-$_AIDEVOPS_GH_PERMISSION_UNKNOWN_VALUE}"
		export AIDEVOPS_GH_WRITE_PERMISSION_LEVEL AIDEVOPS_GH_WRITE_PERMISSION_REASON
		return 1
	fi
	[[ -z "$permission_key" ]] || printf -v "$permission_key" '%s' "$current_permission"

	AIDEVOPS_GH_WRITE_PERMISSION_LEVEL="$current_permission"
	export AIDEVOPS_GH_WRITE_PERMISSION_LEVEL
	case "$current_permission" in
	admin | maintain | write)
		AIDEVOPS_GH_WRITE_PERMISSION_REASON="allowed"
		export AIDEVOPS_GH_WRITE_PERMISSION_REASON
		return 0
		;;
	*)
		AIDEVOPS_GH_WRITE_PERMISSION_REASON="insufficient-permission:${current_permission:-none}"
		export AIDEVOPS_GH_WRITE_PERMISSION_REASON
		return 1
		;;
	esac
}
