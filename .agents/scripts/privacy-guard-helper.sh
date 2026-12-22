#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# privacy-guard-helper.sh — Shared library for private-reference guards.
#
# Enumerates private repo slugs from ~/.config/aidevops/repos.json and scans
# free-form text or git diff content that would leak a private repository name
# or local/private path into a public target.
#
# This file is sourced by:
#   - .agents/hooks/privacy-guard-pre-push.sh (the actual git pre-push hook)
#   - .agents/scripts/test-privacy-guard.sh   (the test harness)
#
# It is NOT intended to be executed directly — it is a library. Functions
# exit the caller via `return`, never `exit`, to preserve the hook's control
# flow.
#
# Functions exported:
#   privacy_is_target_public <remote_url>        exit 0 public, 1 private, 2 unknown
#   privacy_enumerate_private_slugs [out_file]   writes one slug per line
#   privacy_scan_text <text> <slugs_file>        scans text bodies/titles
#   privacy_scan_diff <base_sha> <head_sha>      writes "file:line: hit" to stdout
#   privacy_scan_paths                           list of path globs scanned
#   privacy_log <level> <msg>                    tagged stderr log
#
# Cache: ~/.aidevops/cache/repo-privacy.json (TTL 10m)
# Repos: ~/.config/aidevops/repos.json

# nounset only when executed directly: as a sourced library it would leak into
# every caller's shell, and under zsh it breaks 0-based array reads (GH#41138).
[[ "${BASH_SOURCE[0]:-}" == "${0:-}" ]] && set -u
# Do NOT set -e here — callers may source this file and we don't want our
# early returns to abort their scripts unexpectedly.

# =============================================================================
# Configuration
# =============================================================================

PRIVACY_REPOS_CONFIG="${PRIVACY_REPOS_CONFIG:-${HOME:-}/.config/aidevops/repos.json}"
PRIVACY_CACHE_FILE="${PRIVACY_CACHE_FILE:-${HOME:-}/.aidevops/cache/repo-privacy.json}"
PRIVACY_CACHE_TTL="${PRIVACY_CACHE_TTL:-600}" # 10 minutes
# GitHub's private=false response is the only affirmative public visibility.
PRIVACY_PUBLIC_VISIBILITY="false"
# Private-slug enumeration needs last-known visibility, not push-time
# freshness: nothing on the enumeration path refreshes the cache, so a short
# TTL turns every known-public repo "private" minutes after its last probe.
PRIVACY_ENUM_PUBLIC_TTL="${PRIVACY_ENUM_PUBLIC_TTL:-604800}" # 7 days
# Optional local-only inventory. One `person: value`, `client: value`, or
# `repo: owner/repo` entry per line; tabs are also accepted after the class.
PRIVACY_ENTITY_CONFIG="${PRIVACY_ENTITY_CONFIG:-${HOME:-}/.aidevops/configs/privacy-guard-private-entities.txt}"
# Paths whose diffs we scan. Default to the full repository because aidevops is
# public and private names/paths must not land in code, docs, tests, or plans.
# Override with PRIVACY_SCAN_GLOBS_TEXT as a newline/colon/comma-separated list.
PRIVACY_SCAN_GLOBS=(
	"."
)
PRIVACY_SCAN_GLOBS_TEXT="${PRIVACY_SCAN_GLOBS_TEXT:-}"
# Require a left token boundary so credential-looking substrings inside words or
# filenames (for example, task-coordinator.sh) are not treated as secrets.
PRIVACY_CREDENTIAL_PREFIX_ERE='(^|[^A-Za-z0-9_-])(sk-|GOCSPX-|ghp_|gho_|ghs_|ghu_|github_pat_|glpat-|xoxb-|xoxp-|AIza)[A-Za-z0-9_-]{10,}'

# =============================================================================
# Logging
# =============================================================================

#######################################
# Emit a tagged log line to stderr.
# Arguments:
#   $1 - level (INFO/WARN/ERROR/BLOCK)
#   $@ - message
#######################################
privacy_log() {
	local level="$1"
	shift
	printf '[privacy-guard][%s] %s\n' "$level" "$*" >&2
	return 0
}

# =============================================================================
# Target-privacy lookup
# =============================================================================

#######################################
# Given a git remote URL, parse owner/repo and ask gh whether it is public.
# Caches positive + negative results to ~/.aidevops/cache/repo-privacy.json
# with a 10-minute TTL to keep hook latency under 500ms on warm cache.
# Arguments:
#   $1 - remote URL (https://github.com/owner/repo.git or git@github.com:owner/repo.git)
# Returns:
#   0 if public, 1 if private, 2 if unknown (fail-open: hook allows push).
#######################################
privacy_is_target_public() {
	local url="$1"
	local slug=""
	local gh_bin="${PRIVACY_GH_BIN:-gh}"

	# Extract owner/repo from either SSH or HTTPS form, strip optional .git
	if [[ "$url" =~ github\.com[:/]([^/]+/[^/]+) ]]; then
		slug="${BASH_REMATCH[1]%.git}"
	else
		privacy_log WARN "Non-GitHub remote ($url) — fail-open, allowing push"
		return 2
	fi

	# Cache hit?
	# NOTE: use `.private | tostring` — NOT `.private // ""`. The `//` operator
	# treats `false` as null-ish and would collapse every public cache entry
	# to an empty string (t1969 regression: cached public → cache miss →
	# unnecessary gh probe). `tostring` returns "true", "false", or "null".
	mkdir -p "$(dirname "$PRIVACY_CACHE_FILE")" 2>/dev/null || true
	if [[ -f "$PRIVACY_CACHE_FILE" ]]; then
		local cached_ts cached_private now
		cached_ts=$(jq -r --arg slug "$slug" '.[$slug].checked_at // ""' "$PRIVACY_CACHE_FILE" 2>/dev/null)
		cached_private=$(jq -r --arg slug "$slug" '.[$slug].private | tostring' "$PRIVACY_CACHE_FILE" 2>/dev/null)
		now=$(date +%s)
		if [[ -n "$cached_ts" && "$cached_private" != "null" ]]; then
			local age=$((now - cached_ts))
			if [[ "$age" -lt "$PRIVACY_CACHE_TTL" ]]; then
				if [[ "$cached_private" == "$PRIVACY_PUBLIC_VISIBILITY" ]]; then
					return 0
				else
					return 1
				fi
			fi
		fi
	fi

	# Cold probe via gh
	if ! command -v "$gh_bin" >/dev/null 2>&1; then
		privacy_log WARN "gh CLI not installed — fail-open, allowing push to $slug"
		return 2
	fi
	# Use `.private | tostring` — NOT `.private // "unknown"`. The `//` operator
	# treats `false` as null-ish, so `.private // "unknown"` returns "unknown"
	# for every public repo. `tostring` returns "true", "false", or "null".
	# Do not gate this request on `gh auth status`: gh validates credentials via
	# REST /user and reports an authenticated token as "invalid" when that REST
	# resource is rate-limited. Query the required property directly, then fall
	# back to GraphQL because its quota is independent from REST core quota.
	# Both probes name github.com, the only host this function parses, so an
	# ambient GH_HOST cannot answer (or cache) for a different repository.
	local is_private owner repo graphql_query
	owner="${slug%%/*}"
	repo="${slug#*/}"
	# shellcheck disable=SC2016 # GraphQL variables must reach gh literally.
	graphql_query='query($owner:String!,$name:String!){repository(owner:$owner,name:$name){isPrivate}}'
	if ! is_private=$("$gh_bin" api "repos/${slug}" --jq '.private | tostring' --hostname github.com 2>/dev/null); then
		is_private=$("$gh_bin" api graphql \
			-f "query=${graphql_query}" \
			-f "owner=${owner}" -f "name=${repo}" \
			--jq '.data.repository.isPrivate | tostring' --hostname github.com 2>/dev/null) || {
			privacy_log WARN "gh REST and GraphQL privacy probes failed for $slug — fail-open"
			return 2
		}
	fi

	case "$is_private" in
	true)
		_privacy_cache_write "$slug" "true"
		return 1
		;;
	false)
		_privacy_cache_write "$slug" "$PRIVACY_PUBLIC_VISIBILITY"
		return 0
		;;
	*)
		privacy_log WARN "gh returned unexpected privacy value ($is_private) for $slug — fail-open"
		return 2
		;;
	esac
}

#######################################
# Write a slug -> {private, checked_at} entry to the privacy cache.
# Arguments:
#   $1 - slug
#   $2 - privacy string (true|false)
#######################################
_privacy_cache_write() {
	local slug="$1"
	local private="$2"
	local now tmp
	now=$(date +%s)

	mkdir -p "$(dirname "$PRIVACY_CACHE_FILE")" 2>/dev/null || true
	tmp=$(mktemp "${PRIVACY_CACHE_FILE}.XXXXXX" 2>/dev/null) || return 0
	# shellcheck disable=SC2016 # jq variables must reach jq literally.
	local -a jq_args=(--arg slug "$slug" --arg private "$private" --argjson now "$now"
		'.[$slug] = {private: ($private == "true"), checked_at: $now}')
	# t18917: a sudo-run caller can leave the cache root-owned (unreadable) or
	# it can be corrupt; either way the merge fails and the cache would never
	# recover. Rebuild from an empty object instead. The mv below replaces an
	# unreadable file because the cache directory is user-owned.
	if ! { [[ -r "$PRIVACY_CACHE_FILE" ]] && jq "${jq_args[@]}" "$PRIVACY_CACHE_FILE" >"$tmp" 2>/dev/null; }; then
		if ! printf '{}\n' | jq "${jq_args[@]}" >"$tmp" 2>/dev/null; then
			rm -f "$tmp"
			return 0
		fi
	fi
	if ! mv -f "$tmp" "$PRIVACY_CACHE_FILE" 2>/dev/null; then
		rm -f "$tmp"
		return 0
	fi
	# Hand a sudo-written cache back to the real user (approval-helper.sh pattern).
	if [[ -n "${SUDO_USER:-}" && "$(id -u)" -eq 0 ]]; then
		chown "$SUDO_USER" "$PRIVACY_CACHE_FILE" 2>/dev/null || true
	fi
	return 0
}

# =============================================================================
# Private-slug enumeration
# =============================================================================

#######################################
# Enumerate private repo slugs from repos.json. A slug is considered private
# if ANY of these conditions hold:
#   - mirror_upstream is set (mirrors are private by design)
#   - local_only: true (no remote, definitionally not public)
#   - the slug's owner is the current gh user AND the repo is private on GH
#
# Also: cached private visibility (repo-privacy.json) or `private: true`;
# unknown visibility on pulse-enabled repos fails closed.
# We do NOT probe every slug with gh api — that would cost N network calls
# on every push. Users who want additional slugs covered can add them to
# ~/.aidevops/configs/privacy-guard-extra-slugs.txt (one per line).
#
# Arguments:
#   $1 - (optional) output file path. If omitted, writes to stdout.
#######################################
privacy_enumerate_private_slugs() {
	local out_file="${1:-}"

	if [[ ! -f "$PRIVACY_REPOS_CONFIG" ]]; then
		privacy_log WARN "repos.json not found at $PRIVACY_REPOS_CONFIG"
		return 1
	fi

	local slugs
	slugs=$(jq -r '
		.initialized_repos[]?
		| select(
			(.mirror_upstream // null) != null and (.mirror_upstream // "") != ""
			or (.local_only // false) == true
		)
		| .slug // empty
	' "$PRIVACY_REPOS_CONFIG" 2>/dev/null)

	# Ordinary private repos: cached GitHub visibility (never a live API call).
	# A repos.json `private: true` field always counts, whatever the cache says.
	# Unknown visibility (no cache entry, or a public entry older than
	# PRIVACY_ENUM_PUBLIC_TTL) fails closed only for pulse-enabled repos;
	# known-public entries stay out so self-references and the public site name
	# in signature footers remain allowed. Cached private entries remain
	# protected even after expiry.
	# A non-numeric TTL would make jq reject --argjson and silently drop this
	# whole class of slugs, so fall back to the documented default instead.
	local enum_ttl="$PRIVACY_ENUM_PUBLIC_TTL"
	if [[ ! "$enum_ttl" =~ ^[0-9]{1,10}$ ]]; then
		privacy_log WARN "PRIVACY_ENUM_PUBLIC_TTL must be whole seconds; using 604800"
		enum_ttl=604800
	fi
	local cache_json='{}'
	if [[ -r "$PRIVACY_CACHE_FILE" ]]; then
		cache_json=$(jq -c 'if type == "object" then . else {} end' "$PRIVACY_CACHE_FILE" 2>/dev/null) || cache_json='{}'
		[[ -n "$cache_json" ]] || cache_json='{}'
	fi
	local vis_slugs
	# shellcheck disable=SC2016 # jq variables must reach jq literally.
	vis_slugs=$(jq -r --argjson cache "$cache_json" \
		--argjson now "$(date +%s)" --argjson ttl "$enum_ttl" '
		.initialized_repos[]?
		| select((.slug // "") != "")
		| . as $r
		| (($cache[$r.slug] // null)
			| if .private == false and ($now - (.checked_at // 0)) >= $ttl
			  then null else . end) as $c
		| select(
			($r.private // false) == true
			or ($c != null and ($c.private // false) == true)
			or ($c == null and ($r.pulse // false) == true)
		)
		| .slug
	' "$PRIVACY_REPOS_CONFIG" 2>/dev/null || true)
	if [[ -n "$vis_slugs" ]]; then
		slugs=$(printf '%s\n%s\n' "$slugs" "$vis_slugs")
	fi

	# Also include extra user-configured slugs
	local extra_file="$HOME/.aidevops/configs/privacy-guard-extra-slugs.txt"
	if [[ -f "$extra_file" ]]; then
		local extras
		extras=$(grep -vE '^\s*(#|$)' "$extra_file" 2>/dev/null || true)
		if [[ -n "$extras" ]]; then
			slugs=$(printf '%s\n%s\n' "$slugs" "$extras")
		fi
	fi

	# De-dupe while preserving order via awk
	slugs=$(printf '%s\n' "$slugs" | awk 'NF && !seen[$0]++')

	if [[ -n "$out_file" ]]; then
		printf '%s\n' "$slugs" >"$out_file"
	else
		printf '%s\n' "$slugs"
	fi
	return 0
}

#######################################
# Enumerate private publication entities as `class<TAB>value` records.
# Repository values are derived from the existing slug inventory; person and
# client aliases are optional local-only configuration and are never logged.
# Arguments:
#   $1 - output file path
#######################################
privacy_enumerate_private_entities() {
	local out_file="$1"
	local slugs_file entity class value

	[[ -z "$out_file" ]] && return 1
	slugs_file=$(mktemp) || return 1
	if ! privacy_enumerate_private_slugs "$slugs_file"; then
		rm -f "$slugs_file"
		return 1
	fi
	: >"$out_file" || {
		rm -f "$slugs_file"
		return 1
	}
	while IFS= read -r entity || [[ -n "$entity" ]]; do
		[[ -z "$entity" ]] && continue
		printf 'repo\t%s\n' "$entity" >>"$out_file"
	done <"$slugs_file"
	rm -f "$slugs_file"

	if [[ -f "$PRIVACY_ENTITY_CONFIG" ]]; then
		while IFS= read -r entity || [[ -n "$entity" ]]; do
			[[ -z "$entity" || "$entity" == \#* ]] && continue
			if [[ "$entity" == *$'\t'* ]]; then
				class="${entity%%$'\t'*}"
				value="${entity#*$'\t'}"
			else
				class="${entity%%:*}"
				value="${entity#*:}"
			fi
			class="${class//[[:space:]]/}"
			value="${value#"${value%%[![:space:]]*}"}"
			value="${value%"${value##*[![:space:]]}"}"
			case "$class" in
			person | client | repo) [[ -n "$value" ]] && printf '%s\t%s\n' "$class" "$value" >>"$out_file" ;;
			esac
		done <"$PRIVACY_ENTITY_CONFIG"
	fi
	return 0
}

#######################################
# Emit the literal match forms for one inventory entity, most specific first:
# the full value, then the bare basename of a slug-shaped repo value at or
# above PRIVACY_BARE_BASENAME_MIN_LEN. The scanner and the redactor both use
# these forms, so redacted text always passes the scan (GH#41065).
# Arguments: $1=class $2=value
# Output: lines of "<aidevops-marker-exempt 0|1>\t<literal>"
#######################################
_privacy_entity_match_forms() {
	local class="$1"
	local value="$2"
	local basename="${value##*/}"
	local marker_exempt=0

	printf '0\t%s\n' "$value"
	[[ "$class" == "repo" && "$basename" != "$value" ]] || return 0
	[[ ${#basename} -ge "$PRIVACY_BARE_BASENAME_MIN_LEN" ]] || return 0
	# Framework signature markers are not references to a repo named aidevops.
	[[ "$basename" == "aidevops" ]] && marker_exempt=1
	printf '%s\t%s\n' "$marker_exempt" "$basename"
	return 0
}

#######################################
# Build the boundary-anchored regex for one literal match form. A side is
# anchored only when the literal's edge is [A-Za-z0-9-], so `owner/foo` no
# longer matches inside `owner/foo-config`; other edges keep substring
# strictness. Mode `ere` is for grep/git grep; mode `perl` returns the same
# pattern with a captured left boundary and a lookahead right boundary, so a
# global substitution redacts adjacent occurrences.
# Arguments: $1=literal $2=ere|perl
#######################################
_privacy_entity_form_regex() {
	local literal="$1"
	local mode="$2"
	local escaped left="" right=""
	local boundary='[^a-zA-Z0-9-]'

	escaped=$(printf '%s' "$literal" | sed -E 's/[][(){}.^$*+?|\\]/\\&/g') || return 1
	[[ "$literal" =~ ^[a-zA-Z0-9-] ]] && left="(^|${boundary})"
	[[ "$literal" =~ [a-zA-Z0-9-]$ ]] && right="(${boundary}|\$)"
	if [[ "$mode" == "perl" ]]; then
		[[ -z "$left" ]] && left="()"
		[[ -n "$right" ]] && right="(?=${boundary}|\$)"
	fi
	printf '%s%s%s' "$left" "$escaped" "$right"
	return 0
}

#######################################
# Lowercase text (Bash 3.2 safe; no ${var,,}). Used for case-insensitive
# literal prefilters. Matching itself uses grep -i / perl /i (GH#41552).
# Arguments: $1=text
#######################################
_privacy_lower() {
	local text="$1"
	printf '%s' "$text" | LC_ALL=C tr '[:upper:]' '[:lower:]'
	return 0
}

#######################################
# Swap framework signature markers so matching the aidevops basename ignores
# them. Mode `scan` blanks them; `mask` and `unmask` round-trip them through
# control-character sentinels for redaction.
# Arguments: $1=text $2=scan|mask|unmask
#######################################
_privacy_swap_aidevops_markers() {
	local text="$1"
	local mode="$2"
	local sig='<!-- aidevops:sig -->'
	local qlty='<!-- aidevops:skipped-check:qlty-out-of-credits -->'
	local sentinel=$'\x1e'
	case "$mode" in
	scan)
		text="${text//"$sig"/ }"
		text="${text//"$qlty"/ }"
		;;
	mask)
		text="${text//"$sig"/${sentinel}1${sentinel}}"
		text="${text//"$qlty"/${sentinel}2${sentinel}}"
		;;
	unmask)
		text="${text//"${sentinel}1${sentinel}"/$sig}"
		text="${text//"${sentinel}2${sentinel}"/$qlty}"
		;;
	*) return 1 ;;
	esac
	printf '%s' "$text"
	return 0
}

#######################################
# Scan text with a tagged entity inventory without emitting matched values.
# Arguments:
#   $1 - text content
#   $2 - entity file from privacy_enumerate_private_entities
#   $3 - optional precomputed aidevops script basename allowlist
#   $4 - optional target slug; $5 - verified public tree; $6 - tree repository
# Output: generic hit classes only
#######################################
privacy_scan_public_text() {
	local text="$1"
	local entities_file="$2"
	local aidevops_script_basenames_provided="${3+x}"
	local aidevops_script_basenames="${3:-}"
	local target_repo="${4:-}"
	local public_tree="${5:-}"
	local tree_repo="${6:-.}"
	local hits=0 class value secret_hits path_hits marker_exempt literal pattern scan_text lower_text lower_literal

	[[ -f "$entities_file" ]] || return 2
	[[ -z "$text" ]] && return 0
	lower_text=$(_privacy_lower "$text")
	path_hits=$(privacy_scan_local_paths "$text" "$target_repo")
	case $? in
	1) printf '%s\n' '[local-path]'; hits=$((hits + 1)) ;;
	2) return 2 ;;
	esac
	if [[ -n "$aidevops_script_basenames_provided" ]]; then
		secret_hits=$(privacy_scan_secret_material_text "$text" "$aidevops_script_basenames")
	else
		secret_hits=$(privacy_scan_secret_material_text "$text")
	fi
	if [[ $? -eq 1 ]]; then
		printf '%s\n' "$secret_hits"
		hits=$((hits + 1))
	fi
	while IFS=$'\t' read -r class value || [[ -n "$class" ]]; do
		[[ -z "$class" || -z "$value" ]] && continue
		# The first matching form decides: a hit, or a verified-public exemption.
		while IFS=$'\t' read -r marker_exempt literal; do
			lower_literal=$(_privacy_lower "$literal")
			[[ "$lower_text" == *"$lower_literal"* ]] || continue
			scan_text="$text"
			[[ "$marker_exempt" == 1 ]] && scan_text=$(_privacy_swap_aidevops_markers "$scan_text" scan)
			pattern=$(_privacy_entity_form_regex "$literal" ere) || return 2
			LC_ALL=C grep -qiE -e "$pattern" <<<"$scan_text" || continue
			if [[ -n "$public_tree" ]] && LC_ALL=C git -C "$tree_repo" grep -Iqi -E -e "$pattern" "$public_tree" -- 2>/dev/null; then
				break
			fi
			printf '[private-%s]\n' "$class"
			hits=$((hits + 1))
			break
		done < <(_privacy_entity_match_forms "$class" "$value")
	done <"$entities_file"
	[[ "$hits" -gt 0 ]] && return 1
	return 0
}

#######################################
# Resolve the API-verified current default commit; never trust local branch refs.
# Reuse matching clone objects or fetch into a separate bare object cache.
# Output is a tab-separated repository path and commit, or nothing on failure.
#######################################
privacy_resolve_public_tree() {
	local repo="$1"
	local path="." remote_url commit top cache registered=""
	local gh_bin="${PRIVACY_GH_BIN:-gh}"
	local live_private=""
	[[ "$repo" =~ ^[a-zA-Z0-9_.-]+/[a-zA-Z0-9_.-]+$ ]] || return 1
	# The commits endpoint defaults to the repository's current default branch,
	# including after a rename. Failure must not fall back to stale local refs.
	commit=$("$gh_bin" api "repos/${repo}/commits?per_page=1" --jq '.[0].sha' 2>/dev/null) || return 1
	[[ "$commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	# Authenticated commit reads can succeed after a public-to-private change.
	# Do not exempt content based on the visibility probe's potentially stale cache.
	live_private=$("$gh_bin" api "repos/${repo}" --jq '.private | tostring' 2>/dev/null) || return 1
	[[ "$live_private" == "$PRIVACY_PUBLIC_VISIBILITY" ]] || return 1
	if [[ -f "$PRIVACY_REPOS_CONFIG" ]]; then
		registered=$(jq -r --arg slug "$repo" 'first(.initialized_repos[]? | select(.slug == $slug) | .path) // empty' "$PRIVACY_REPOS_CONFIG" 2>/dev/null) || registered=""
	fi
	for path in "." "$registered"; do
		[[ -n "$path" ]] || continue
		[[ "$path" == \~/* ]] && path="$HOME/${path#\~/}"
		remote_url=$(git -C "$path" remote get-url origin 2>/dev/null) || continue
		if [[ "$remote_url" =~ ^(https://github\.com/|ssh://git@github\.com/|git@github\.com:)([^/]+/[^/]+)$ ]] && [[ "${BASH_REMATCH[2]%.git}" == "$repo" ]]; then
			git -C "$path" cat-file -e "${commit}^{commit}" 2>/dev/null || continue
			top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null) || continue
			printf '%s\t%s\n' "$top" "$commit"
			return 0
		fi
	done
	# No usable clone is required. Keep network-fetched objects out of user
	# worktrees and fetch the exact verified SHA, not a possibly renamed branch.
	cache="$(dirname "$PRIVACY_CACHE_FILE")/public-trees/${repo}.git"
	mkdir -p "$cache" 2>/dev/null || return 1
	git init --bare -q "$cache" 2>/dev/null || return 1
	if ! git -C "$cache" cat-file -e "${commit}^{commit}" 2>/dev/null; then
		GIT_TERMINAL_PROMPT=0 git -C "$cache" -c credential.helper= fetch --quiet --depth=1 \
			"https://github.com/${repo}.git" "$commit" 2>/dev/null || return 1
	fi
	git -C "$cache" cat-file -e "${commit}^{commit}" 2>/dev/null || return 1
	printf '%s\t%s\n' "$cache" "$commit"
	return 0
}

#######################################
# Drop legacy slug-scan hits already tracked in the target repo's verified
# default-branch tree. Local-path labels and unmatched hits are always kept.
# Arguments: $1=hit lines from privacy_scan_text $2=target owner/repo
# Output: remaining hits. Returns 1 if any remain, else 0.
#######################################
privacy_filter_slug_hits_by_public_tree() {
	local hits="$1"
	local repo="$2"
	local tree_result tree_repo="" public_tree="" line token escaped boundary_re remaining=0

	tree_result=$(privacy_resolve_public_tree "$repo") || tree_result=""
	[[ -n "$tree_result" ]] && IFS=$'\t' read -r tree_repo public_tree <<<"$tree_result"
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ -z "$line" ]] && continue
		if [[ -n "$public_tree" && "$line" != \[* ]]; then
			if [[ "$line" == *" (basename of "* || "$line" != */* ]]; then
				token="${line%% (basename of *}"
				escaped=$(printf '%s' "$token" | sed -E 's/[][(){}.^$*+?|\\]/\\&/g')
				boundary_re="(^|[^a-zA-Z0-9-])${escaped}([^a-zA-Z0-9-]|\$)"
				if git -C "$tree_repo" grep -Iq -E -e "$boundary_re" "$public_tree" -- 2>/dev/null; then
					continue
				fi
			elif git -C "$tree_repo" grep -Iq -F -e "$line" "$public_tree" -- 2>/dev/null; then
				continue
			fi
		fi
		printf '%s\n' "$line"
		remaining=1
	done <<<"$hits"
	[[ "$remaining" -eq 1 ]] && return 1
	return 0
}

#######################################
# Replace one boundary-anchored literal form with its generic label.
# Arguments: $1=text $2=literal $3=label
#######################################
_privacy_redact_entity_form() {
	local text="$1"
	local literal="$2"
	local label="$3"
	local pattern

	pattern=$(_privacy_entity_form_regex "$literal" perl) || return 1
	# shellcheck disable=SC2016  # Perl reads the pattern and label from its environment
	printf '%s' "$text" | PRIVACY_REDACT_PATTERN="$pattern" PRIVACY_REDACT_LABEL="$label" \
		LC_ALL=C perl -0777 -pe 'BEGIN { $re = qr/$ENV{PRIVACY_REDACT_PATTERN}/mi; $label = $ENV{PRIVACY_REDACT_LABEL}; } s/$re/$1$label/g' ||
		return 1
	return 0
}

#######################################
# Redact tagged private entities in locally previewed text with the scanner's
# match forms and boundaries, so the redacted text passes the same scan.
# Arguments: $1=text $2=entity inventory $3=optional public target slug
#######################################
privacy_redact_public_text() {
	local text="$1"
	local entities_file="$2"
	local class value marker_exempt literal redacted="$text" lower_redacted lower_literal
	[[ -f "$entities_file" ]] || return 1
	redacted=$(privacy_redact_local_paths "$redacted" "${3:-}") || return 1
	while IFS=$'\t' read -r class value || [[ -n "$class" ]]; do
		[[ -z "$class" || -z "$value" ]] && continue
		while IFS=$'\t' read -r marker_exempt literal; do
			lower_redacted=$(_privacy_lower "$redacted")
			lower_literal=$(_privacy_lower "$literal")
			[[ "$lower_redacted" == *"$lower_literal"* ]] || continue
			[[ "$marker_exempt" == 1 ]] && redacted=$(_privacy_swap_aidevops_markers "$redacted" mask)
			redacted=$(_privacy_redact_entity_form "$redacted" "$literal" "[private-${class}]") || return 1
			[[ "$marker_exempt" == 1 ]] && redacted=$(_privacy_swap_aidevops_markers "$redacted" unmask)
		done < <(_privacy_entity_match_forms "$class" "$value")
	done <"$entities_file"
	printf '%s' "$redacted"
	return 0
}

#######################################
# Build a public-safe copy of text from the local entity inventory.
# Arguments: $1=text
#######################################
privacy_redact_public_text_from_inventory() {
	local text="$1"
	local entities_file redacted

	entities_file=$(mktemp) || return 1
	if ! privacy_enumerate_private_entities "$entities_file"; then
		rm -f "$entities_file"
		return 1
	fi
	redacted=$(privacy_redact_public_text "$text" "$entities_file") || {
		rm -f "$entities_file"
		return 1
	}
	rm -f "$entities_file"
	printf '%s' "$redacted"
	return 0
}

#######################################
# Replace local filesystem paths before rendering text for a public surface.
# Mirrors privacy_scan_local_paths() so callers can preserve useful dashboard
# data without bypassing the public-write privacy guard.
# Arguments: $1=text $2=optional public target slug
#######################################
privacy_redact_local_paths() {
	local text="$1"
	local target_repo="${2:-}"
	local folders='Git|Projects|Code|src|work|dev'
	if [[ -n "$target_repo" ]]; then
		text=$(_privacy_transform_git_paths "$text" "$target_repo" redact) || return 1
		folders='Projects|Code|src|work|dev'
	fi
	# shellcheck disable=SC2016  # sed expressions intentionally use single quotes
	printf '%s' "$text" | sed -E \
		-e 's%(^|[[:space:]`"(:=])/Users/[^[:space:]`")]*%\1[local-path]%g' \
		-e 's%(^|[[:space:]`"(:=])/home/[^[:space:]`")]*%\1[local-path]%g' \
		-e "s%(^|[[:space:]\`\"(:=])~/(${folders})/[^[:space:]\`\")]*%\\1[local-path]%g" \
		-e 's%(^|[[:space:]`"(:=])file:///(Users|home)/[^[:space:]`")]*%\1[local-path]%g'
	return 0
}

#######################################
# Fail closed before a GitHub write when its public target or content is unsafe.
# Arguments: $1=repo slug, $2=free-form public text
#######################################
privacy_guard_public_write() {
	local repo="$1"
	local text="$2"
	local target_status entities_file hits scan_rc public_tree="" tree_repo="" tree_result=""

	if [[ -z "$repo" || ! "$repo" =~ ^[^/[:space:]]+/[^/[:space:]]+$ ]]; then
		# GH#39801: a missing target is a caller error, not a visibility failure.
		printf '[privacy-guard][BLOCK] Public-write target repository is missing or malformed (expected OWNER/REPO; pass --repo).\n' >&2
		return 1
	fi
	if privacy_is_target_public "https://github.com/${repo}.git"; then
		target_status=0
	else
		target_status=$?
	fi
	if [[ "$target_status" -eq 1 ]]; then
		return 0
	fi
	if [[ "$target_status" -ne 0 ]]; then
		printf '[privacy-guard][BLOCK] Public-write target privacy could not be established.\n' >&2
		return 1
	fi
	entities_file=$(mktemp) || return 1
	if ! privacy_enumerate_private_entities "$entities_file"; then
		rm -f "$entities_file"
		printf '[privacy-guard][BLOCK] Private entity inventory could not be loaded.\n' >&2
		return 1
	fi
	tree_result=$(privacy_resolve_public_tree "$repo") || tree_result=""
	if [[ -n "$tree_result" ]]; then
		IFS=$'\t' read -r tree_repo public_tree <<<"$tree_result"
	fi
	hits=$(privacy_scan_public_text "$text" "$entities_file" "$(_privacy_aidevops_script_reference_basenames)" "$repo" "$public_tree" "${tree_repo:-.}")
	scan_rc=$?
	rm -f "$entities_file"
	if [[ "$scan_rc" -eq 1 ]]; then
		printf '[privacy-guard][BLOCK] Public write contains private material: %s\n' "${hits//$'\n'/, }" >&2
		return 1
	fi
	if [[ "$scan_rc" -ne 0 ]]; then
		printf '[privacy-guard][BLOCK] Private entity scan failed.\n' >&2
		return 1
	fi
	return 0
}

# =============================================================================
# Free-form text scanning (used by gh PATH shim — t2876)
# =============================================================================

#######################################
# Minimum basename length for bare-basename matching. Basenames shorter than
# this are matched only as full slug form (owner/basename) to avoid false
# positives on common short tokens (web, app, api, mvp). Override via env.
#######################################
PRIVACY_BARE_BASENAME_MIN_LEN="${PRIVACY_BARE_BASENAME_MIN_LEN:-6}"

#######################################
# Scan text for full private slug matches.
# Arguments:
#   $1 - text content to scan
#   $2 - file containing newline-separated private slugs
# Output:
#   One matching owner/basename slug per line.
# Returns:
#   0 if no hits, 1 if at least one hit, 2 on setup error.
#######################################
privacy_scan_full_slugs() {
	local text="$1"
	local slugs_file="$2"
	local full_slugs_tmp
	local matched_full_slugs
	local match
	local hits=0

	full_slugs_tmp=$(mktemp) || return 2
	grep '/' "$slugs_file" 2>/dev/null >"$full_slugs_tmp" || true
	if [[ -s "$full_slugs_tmp" ]]; then
		matched_full_slugs=$(printf '%s' "$text" | grep -oiF -f "$full_slugs_tmp" 2>/dev/null | sort -u || true)
		if [[ -n "$matched_full_slugs" ]]; then
			while IFS= read -r match; do
				[[ -z "$match" ]] && continue
				printf '%s\n' "$match"
				hits=$((hits + 1))
			done <<< "$matched_full_slugs"
		fi
	fi
	rm -f "$full_slugs_tmp"

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

#######################################
# Check whether a slug was already emitted as a full-slug match.
# Arguments:
#   $1 - owner/basename slug
#   $2 - newline-separated full slug matches
# Returns:
#   0 if already matched, 1 otherwise.
#######################################
privacy_slug_already_matched() {
	local slug="$1"
	local matched_full_slugs="$2"

	local lower_matched lower_slug
	lower_matched=$(_privacy_lower "$matched_full_slugs")
	lower_slug=$(_privacy_lower "$slug")
	if [[ -n "$matched_full_slugs" && $'\n'"${lower_matched}"$'\n' == *$'\n'"${lower_slug}"$'\n'* ]]; then
		return 0
	fi
	return 1
}

#######################################
# Scan text for bare private basename matches.
# Arguments:
#   $1 - text content to scan
#   $2 - file containing newline-separated private slugs
#   $3 - newline-separated full slug matches to skip
# Output:
#   One matching basename line per hit.
# Returns:
#   0 if no hits, 1 if at least one hit.
#######################################
privacy_scan_bare_basenames() {
	local text="$1"
	local slugs_file="$2"
	local matched_full_slugs="$3"
	local slug owner basename escaped_basename
	local hits=0
	local framework_text="$text"
	local scan_text
	# Only these literal metadata tokens identify the framework, not a private
	# repository. Do not exempt arbitrary aidevops comments or their payloads.
	# Full-slug, local-path and secret scans continue to inspect the original.
	# Preserve word boundaries for prose immediately beside either marker.
	framework_text="${framework_text//<!-- aidevops:sig -->/ }"
	framework_text="${framework_text//<!-- aidevops:skipped-check:qlty-out-of-credits -->/ }"

	while IFS= read -r slug || [[ -n "$slug" ]]; do
		# Skip blanks and comment lines.
		[[ -z "$slug" || "$slug" == \#* ]] && continue
		# Trim leading/trailing whitespace.
		slug="${slug#"${slug%%[![:space:]]*}"}"
		slug="${slug%"${slug##*[![:space:]]}"}"
		[[ -z "$slug" ]] && continue

		if [[ "$slug" == */* ]]; then
			owner="${slug%/*}"
			basename="${slug##*/}"
		else
			owner=""
			basename="$slug"
		fi
		[[ -z "$basename" ]] && continue

		if [[ -n "$owner" ]] && privacy_slug_already_matched "$slug" "$matched_full_slugs"; then
			continue
		fi

		if [[ ${#basename} -ge "$PRIVACY_BARE_BASENAME_MIN_LEN" ]]; then
			scan_text="$text"
			if [[ "$basename" == "aidevops" ]]; then
				scan_text="$framework_text"
			fi
			escaped_basename=$(printf '%s' "$basename" | sed -E 's/[][(){}.^$*+?|\\]/\\&/g')
			if printf '%s' "$scan_text" | grep -qiE "(^|[^a-zA-Z0-9-])${escaped_basename}([^a-zA-Z0-9-]|$)" 2>/dev/null; then
				if [[ -n "$owner" ]]; then
					printf '%s (basename of %s)\n' "$basename" "$slug"
				else
					printf '%s\n' "$basename"
				fi
				hits=$((hits + 1))
			fi
		fi
	done <"$slugs_file"

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

#######################################
# Scan free-form text content (issue/PR body, title, gh api -f body=value)
# for private repo references and local/private path leaks. Used by
# .agents/scripts/gh PATH shim before letting a write reach a public repo.
#
# Two match forms per slug:
#   1. Full slug "owner/basename" — fixed-string match, low FP risk.
#   2. Bare "basename" with word boundaries — only when len >= MIN_LEN
#      (default 6) so common tokens like "app"/"web"/"api" don't trigger.
#
# Arguments:
#   $1 - text content to scan
#   $2 - file containing newline-separated private slugs (output of
#        privacy_enumerate_private_slugs)
# Output:
#   One line per hit on stdout, format:
#     "owner/basename"                    (full slug form match)
#     "basename (basename of owner/basename)"  (bare basename form match)
# Local/private path detection emits generic labels instead of the raw path so
# the block message does not repeat the sensitive value.
# Returns:
#   0 if no hits, 1 if at least one hit, 2 on argument/setup error.
#######################################
privacy_scan_text() {
	local text="$1"
	local slugs_file="$2"
	local hits=0
	local matched_full_slugs=""
	local full_slug_rc=0
	local basename_hits=""
	local basename_rc=0

	if [[ -z "$slugs_file" || ! -f "$slugs_file" ]]; then
		return 2
	fi
	# Empty text — nothing to scan.
	if [[ -z "$text" ]]; then
		return 0
	fi

	# Phase 0: local/private path matching. Keep output generic to avoid
	# re-printing the path in stderr or GitHub comments.
	local path_hits
	path_hits=$(privacy_scan_local_paths "$text")
	local path_rc=$?
	if [[ "$path_rc" -eq 1 ]]; then
		printf '%s\n' "$path_hits"
		hits=$((hits + 1))
	elif [[ "$path_rc" -eq 2 ]]; then
		return 2
	fi

	# Empty slug list still allows local path scanning above.
	if [[ ! -s "$slugs_file" ]]; then
		if [[ "$hits" -gt 0 ]]; then
			return 1
		fi
		return 0
	fi

	# Phase 1: Full-slug fixed-string matching — single grep -F -f pass over all
	# owner/repo entries at once. Reduces O(N) grep forks (one per slug) to one
	# call regardless of slug count. Only lines with '/' are full slugs; single-
	# token (legacy) entries are handled exclusively in Phase 2 below.
	matched_full_slugs=$(privacy_scan_full_slugs "$text" "$slugs_file")
	full_slug_rc=$?
	if [[ "$full_slug_rc" -eq 1 ]]; then
		printf '%s\n' "$matched_full_slugs"
		hits=$((hits + 1))
	elif [[ "$full_slug_rc" -eq 2 ]]; then
		return 2
	fi

	# Phase 2: Bare-basename word-boundary matching — per-slug loop.
	# Word-boundary patterns are slug-specific (variable basename length guard,
	# per-slug output format) and require per-slug ERE calls. Full slugs already
	# emitted in Phase 1 are skipped to prevent duplicate hits.
	basename_hits=$(privacy_scan_bare_basenames "$text" "$slugs_file" "$matched_full_slugs")
	basename_rc=$?
	if [[ "$basename_rc" -eq 1 ]]; then
		printf '%s\n' "$basename_hits"
		hits=$((hits + 1))
	fi

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

#######################################
# Scan text for local/private path patterns. Emits generic labels only.
# Built-in patterns catch common macOS/Linux home and repo paths. Optional
# configured ERE patterns live in ~/.aidevops/configs/privacy-guard-private-path-patterns.txt.
# Arguments:
#   $1 - text content to scan
# Returns:
#   0 if no hits, 1 if at least one hit, 2 on setup error.
#######################################
_privacy_transform_git_paths() {
	local text="$1" target_repo="$2" mode="$3"
	printf '%s' "$text" | awk -v slug="$target_repo" -v mode="$mode" '
	BEGIN { split(slug, parts, "/"); repo=parts[2]; valid=(length(parts[1]) && length(repo) && !parts[3]) }
	{
		line=$0; out=""
		while (match(line, /(^|[[:space:]`"\047(:=])~\/Git\/[^[:space:]`"\047)]*/)) {
			prefix=substr(line, 1, RSTART-1); token=substr(line, RSTART, RLENGTH)
			boundary=""; if (substr(token,1,1)!="~") { boundary=substr(token,1,1); token=substr(token,2) }
			path=substr(token,7); n=split(path, p, "/")
			allowed=valid && (p[1]==repo || (n>=2 && p[2]==repo))
			for (i=1; i<=n; i++) if (p[i]==".." || p[i]==".") allowed=0
			if (allowed) {
				if (mode=="scan") { token="[public-repo-path]"; print "[privacy-scan][ALLOW] public repository path" > "/dev/stderr" }
			} else if (mode=="redact") token="[local-path]"
			out=out prefix boundary token; line=substr(line,RSTART+RLENGTH)
		}
		printf "%s%s", out line, (NR ? ORS : "")
	}' || return 1
	return 0
}

privacy_scan_local_paths() {
	local text="$1"
	local target_repo="${2:-}"
	[[ -z "$text" ]] && return 0
	local builtin_text="$text"
	if [[ -n "$target_repo" ]]; then
		builtin_text=$(_privacy_transform_git_paths "$text" "$target_repo" scan) || return 2
	fi

	local hits=0
	local emitted_builtin=0
	local builtin_patterns=(
		'(^|[[:space:]`"'\''(:=])/Users/[^[:space:]`"'\'')]*'
		'(^|[[:space:]`"'\''(:=])/home/[^[:space:]`"'\'')]*'
		'(^|[[:space:]`"'\''(:=])~/(Git|Projects|Code|src|work|dev)/[^[:space:]`"'\'')]*'
		'(^|[[:space:]`"'\''(:=])file:///(Users|home)/[^[:space:]`"'\'')]*'
	)
	local pattern
	for pattern in "${builtin_patterns[@]}"; do
		if printf '%s' "$builtin_text" | grep -qE "$pattern" 2>/dev/null; then
			if [[ "$emitted_builtin" -eq 0 ]]; then
				printf '[local-path]\n'
				emitted_builtin=1
				hits=$((hits + 1))
			fi
		fi
	done

	local patterns_file="$HOME/.aidevops/configs/privacy-guard-private-path-patterns.txt"
	if [[ -f "$patterns_file" ]]; then
		local configured_hit=0
		while IFS= read -r pattern || [[ -n "$pattern" ]]; do
			[[ -z "$pattern" || "$pattern" == \#* ]] && continue
			if printf '%s' "$text" | grep -qE "$pattern" 2>/dev/null; then
				configured_hit=1
			fi
		done <"$patterns_file"
		if [[ "$configured_hit" -eq 1 ]]; then
			printf '[configured-private-path]\n'
			hits=$((hits + 1))
		fi
	fi

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

# =============================================================================
# Secret-material scanning (private-key / credential content)
# =============================================================================

#######################################
# List aidevops script basenames that look credential-like and may be redacted.
# Output:
#   newline-delimited basenames
#######################################
_privacy_aidevops_script_reference_basenames() {
	local source_path="${BASH_SOURCE[0]:-$0}"
	local script_dir=""
	local script_path basename

	script_dir=$(cd "$(dirname "$source_path")" 2>/dev/null && pwd -P) || script_dir=""
	if [[ -z "$script_dir" ]]; then
		return 0
	fi

	for script_path in "$script_dir"/*.sh "$script_dir"/*.mjs \
		"$script_dir"/*/*.sh "$script_dir"/*/*.mjs; do
		[[ -f "$script_path" ]] || continue
		basename="${script_path##*/}"
		if [[ ! "$basename" =~ $PRIVACY_CREDENTIAL_PREFIX_ERE ]]; then
			continue
		fi
		printf '%s\n' "$basename"
	done

	return 0
}

#######################################
# Redact aidevops script file references before credential-prefix scanning.
#
# Some aidevops helper basenames legitimately contain substrings such as
# "sk-" when they are written as `.agents/scripts/...` file references. Those
# are filenames, not credential values. Keep the allowlist narrow by only
# redacting references to shell or Node helper basenames that actually exist
# beside this helper (or one directory below it, matching
# `.agents/scripts/tests/...`).
# Arguments:
#   $1 - text content to redact
#   $2 - optional newline-delimited precomputed basename allowlist
# Output:
#   text with allowed script references replaced by a neutral marker
#######################################
_privacy_redact_aidevops_script_references() {
	local text="$1"
	local basenames_provided="${2+x}"
	local basenames_text="${2:-}"
	local redacted="$text"
	local basename

	if [[ -z "$basenames_provided" ]]; then
		basenames_text=$(_privacy_aidevops_script_reference_basenames)
	fi
	if [[ -z "$basenames_text" ]]; then
		printf '%s' "$redacted"
		return 0
	fi

	while IFS= read -r basename || [[ -n "$basename" ]]; do
		[[ -z "$basename" ]] && continue
		redacted="${redacted//.agents\/scripts\/$basename/[aidevops-script-reference]}"
		redacted="${redacted//.\/\.agents\/scripts\/$basename/[aidevops-script-reference]}"
		redacted="${redacted//\`$basename\`/[aidevops-script-reference]}"
		redacted="${redacted//\"$basename\"/[aidevops-script-reference]}"
		redacted="${redacted// $basename/ [aidevops-script-reference]}"
		redacted="${redacted//$'\n'$basename/$'\n'[aidevops-script-reference]}"
	done <<<"$basenames_text"

	printf '%s' "$redacted"
	return 0
}

#######################################
# Scan free-form text for private-key material or obvious credential values.
# Arguments:
#   $1 - text content to scan
#   $2 - optional precomputed aidevops script basename allowlist
# Output: one finding label per hit class
# Returns: 0 no hits, 1 hit(s)
#######################################
privacy_scan_secret_material_text() {
	local text="$1"
	local basenames_provided="${2+x}"
	local basenames_text="${2:-}"
	local hits=0
	local scan_text

	if [[ -z "$text" ]]; then
		return 0
	fi
	# Command substitution strips trailing newlines, and gh-shim bodies always end
	# with one. The sentinel keeps them, so the advisory below reports only an
	# actual script-reference redaction (GH#38082).
	if [[ -n "$basenames_provided" ]]; then
		scan_text=$(_privacy_redact_aidevops_script_references "$text" "$basenames_text" && printf '.')
	else
		scan_text=$(_privacy_redact_aidevops_script_references "$text" && printf '.')
	fi
	scan_text="${scan_text%.}"
	if [[ "$scan_text" != "$text" ]]; then
		printf '%s\n' '[privacy-scan][ALLOW] aidevops script file reference' >&2
	fi

	if printf '%s' "$scan_text" | grep -qE -- '-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----'; then
		printf '%s\n' 'private-key PEM block'
		hits=$((hits + 1))
	fi
	if printf '%s' "$scan_text" | grep -qE -- "$PRIVACY_CREDENTIAL_PREFIX_ERE"; then
		printf '%s\n' 'credential token prefix'
		hits=$((hits + 1))
	fi

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

#######################################
# Stream a conservative candidate diff in one process. Synthetic one-line hunk
# headers retain original line numbers for the authoritative scanners below.
# Optional $3 lists ordinals (nth added line) selected by custom inventories.
#######################################
_privacy_builtin_candidate_diff() {
	local diff_text="$1"
	local mode="$2"
	local extras_file="${3:-}"
	printf '%s\n' "$diff_text" | awk -v credentials="$PRIVACY_CREDENTIAL_PREFIX_ERE" -v mode="$mode" -v debug="${PRIVACY_GUARD_DEBUG:-0}" -v extras="$extras_file" '
		BEGIN { if (extras != "") while ((getline n < extras) > 0) extra[n + 0] = 1 }
		/^\+\+\+ b\// { pem = 0; print; next }
		/^\+\+\+ / { next }
		/^@@ / {
			header = $0
			sub(/^@@ -[^+]*\+/, "", header)
			split(header, fields, /[, ]/)
			line = fields[1] + 0
			next
		}
		/^\+/ {
			text = substr($0, 2)
			ordinal++
			if (text ~ /-----BEGIN[[:space:]][A-Z0-9[:space:]]*PRIVATE[[:space:]]KEY-----/) pem = 1
			candidate = pem || text ~ credentials || index(text, "PRIVATE") || (ordinal in extra)
			if (mode == "public" && (index(text, "/" "Users/") || index(text, "/" "home/") || index(text, "~/") || index(text, "file://"))) candidate = 1
			if (candidate) {
				candidates++
				printf "@@ -0,0 +%d,1 @@\n", line
				print
			}
			if (text ~ /-----END[[:space:]][A-Z0-9[:space:]]*PRIVATE[[:space:]]KEY-----/) pem = 0
			line++
			next
		}
		/^ / { line++ }
		END { if (debug == 1) printf "[privacy-guard][INFO] %s filter: %d diff lines, %d candidate lines\n", mode, NR, candidates > "/dev/stderr" }
	'
	return $?
}

#######################################
# Select added-line ordinals matching custom inventories in two batched grep
# passes (literal entity values, configured path regexes) instead of per-line
# subprocesses. The authoritative per-line scanner still runs on candidates.
# Arguments: $1=diff text $2=entity file $3=path-pattern file $4=output file
# Returns: 0 ok, 1 unsupported rules (caller must fall back to full scan),
#          2 error
#######################################
_privacy_custom_candidate_ordinals() {
	local diff_text="$1"
	local entities_file="$2"
	local patterns_file="$3"
	local out_file="$4"
	local work texts values patterns class value pattern rc

	work=$(mktemp -d) || return 2
	texts="${work}/texts"
	values="${work}/values"
	patterns="${work}/patterns"
	: >"$values"
	: >"$patterns"
	if ! : >"$out_file"; then
		rm -rf "$work"
		return 2
	fi
	if ! printf '%s\n' "$diff_text" | awk '/^\+\+\+ / { next } /^\+/ { print substr($0, 2) }' >"$texts"; then
		rm -rf "$work"
		return 2
	fi
	while IFS=$'\t' read -r class value || [[ -n "$class" ]]; do
		[[ -z "$class" || -z "$value" ]] && continue
		printf '%s\n' "$value" >>"$values"
		if [[ "$class" == "repo" && ${#value} -ge "$PRIVACY_BARE_BASENAME_MIN_LEN" ]]; then
			printf '%s\n' "${value##*/}" >>"$values"
		fi
	done <"$entities_file"
	if [[ -f "$patterns_file" ]]; then
		while IFS= read -r pattern || [[ -n "$pattern" ]]; do
			[[ -z "$pattern" || "$pattern" == \#* ]] && continue
			printf '%s\n' "$pattern" >>"$patterns"
		done <"$patterns_file"
	fi
	if [[ -s "$values" ]]; then
		grep -anF -f "$values" "$texts" 2>/dev/null | cut -d: -f1 >>"$out_file"
		rc=${PIPESTATUS[0]}
		if [[ "$rc" -gt 1 ]]; then
			rm -rf "$work"
			return 1
		fi
	fi
	if [[ -s "$patterns" ]]; then
		grep -anE -f "$patterns" "$texts" 2>/dev/null | cut -d: -f1 >>"$out_file"
		rc=${PIPESTATUS[0]}
		if [[ "$rc" -gt 1 ]]; then
			rm -rf "$work"
			return 1
		fi
	fi
	rm -rf "$work"
	return 0
}

#######################################
# Resolve the origin default-branch ref, verified to name a commit (GH#41419).
# refs/remotes/origin/HEAD can outlive a default-branch rename and dangle;
# trusting it made merge-base fail and silently widened scans to the empty
# tree. Falls back to origin/main, then origin/master.
# Outputs: full ref name on stdout; a dangling-pointer warning on stderr
# Returns: 0 resolved, 1 no verified default ref
#######################################
privacy_resolve_default_remote_ref() {
	local head_ref="" candidate=""
	head_ref=$(git symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null) || head_ref=""
	[[ "$head_ref" == refs/remotes/origin/* ]] || head_ref=""
	if [[ -n "$head_ref" ]]; then
		if git rev-parse --verify --quiet "${head_ref}^{commit}" >/dev/null 2>&1; then
			printf '%s\n' "$head_ref"
			return 0
		fi
		privacy_log WARN "origin/HEAD points at missing ${head_ref#refs/remotes/}; run canonical-recovery-helper.sh follow-default --repo <canonical-checkout> --issue <N> --confirm FOLLOW_CANONICAL_DEFAULT"
	fi
	for candidate in refs/remotes/origin/main refs/remotes/origin/master; do
		if git rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
			printf '%s\n' "$candidate"
			return 0
		fi
	done
	return 1
}

#######################################
# Diff base for a new-branch push: the merge base with the verified default
# ref, or the empty tree when none is known (full scan, GH#20225).
# Note (GH#43397): privacy-guard-pre-push.sh resolves verified-public remotes
# itself and passes an explicit commit or empty-tree SHA so unverified/private
# origin refs cannot bypass a public push.
# Arguments: $1=head SHA
# Outputs: base commit or empty-tree SHA
#######################################
_privacy_new_branch_diff_base() {
	local head_sha="$1"
	local default_ref="" diff_base=""
	default_ref=$(privacy_resolve_default_remote_ref) || default_ref=""
	if [[ -n "$default_ref" ]]; then
		diff_base=$(git merge-base "$head_sha" "$default_ref" 2>/dev/null) || diff_base=""
	fi
	[[ -n "$diff_base" ]] || diff_base=$(git hash-object -t tree /dev/null)
	printf '%s\n' "$diff_base"
	return 0
}

#######################################
# Scan all added diff lines for private-key material.
# Arguments:
#   $1 - base SHA (remote tip); may be all zeros for a new branch push
#   $2 - head SHA (local tip)
# Writes: "file:line: finding" lines to stdout
# Returns: 0 no hits, 1 hit(s)
#######################################
privacy_scan_secret_material_diff() {
	local base_sha="$1"
	local head_sha="$2"
	local diff_base="$base_sha"

	if [[ "$base_sha" =~ ^0+$ ]]; then
		diff_base=$(_privacy_new_branch_diff_base "$head_sha")
	fi

	local diff_output
	diff_output=$(git diff --unified=0 --no-color "$diff_base" "$head_sha" 2>/dev/null) || return 0
	[[ -z "$diff_output" ]] && return 0
	diff_output=$(_privacy_builtin_candidate_diff "$diff_output" secret) || return 2

	local hits=0 current_file="" line_num=0 in_pem=0
	local aidevops_script_basenames
	aidevops_script_basenames=$(_privacy_aidevops_script_reference_basenames)
	while IFS= read -r line; do
		case "$line" in
		"+++ b/"*) current_file="${line#+++ b/}"; line_num=0; in_pem=0 ;;
		"--- "*) ;;
		"@@ "*)
			local rest="${line#@@ -*+}"
			local new_start="${rest%% *}"
			line_num="${new_start%,*}"
			;;
		"+"*)
			[[ "$line" == "+++ "* ]] && continue
			local added="${line:1}"
			local scan_added="$added"
			# Redaction only affects credential-like script references. Avoid a
			# subshell on every ordinary added line, without skipping PEM state.
			if [[ "$added" =~ $PRIVACY_CREDENTIAL_PREFIX_ERE ]]; then
				scan_added=$(_privacy_redact_aidevops_script_references "$added" "$aidevops_script_basenames")
			fi
			if [[ "$scan_added" != "$added" ]]; then
				printf '%s:%s: [privacy-scan][ALLOW] aidevops script file reference\n' "$current_file" "$line_num" >&2
			fi
			if [[ "$scan_added" =~ -----BEGIN[[:space:]][A-Z0-9[:space:]]*PRIVATE[[:space:]]KEY----- ]]; then
				printf '%s:%s: private-key PEM block\n' "$current_file" "$line_num"
				hits=$((hits + 1))
				in_pem=1
			elif [[ "$in_pem" -eq 1 ]]; then
				printf '%s:%s: private-key PEM block content\n' "$current_file" "$line_num"
				hits=$((hits + 1))
			fi
			if [[ "$scan_added" =~ -----END[[:space:]][A-Z0-9[:space:]]*PRIVATE[[:space:]]KEY----- ]]; then
				in_pem=0
			fi
			if [[ "$scan_added" =~ $PRIVACY_CREDENTIAL_PREFIX_ERE ]]; then
				printf '%s:%s: credential token prefix\n' "$current_file" "$line_num"
				hits=$((hits + 1))
			fi
			line_num=$((line_num + 1))
			;;
		" "*) line_num=$((line_num + 1)) ;;
		esac
	done <<<"$diff_output"

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

# =============================================================================
# Diff scanning
# =============================================================================

#######################################
# Build a `git diff` path filter from PRIVACY_SCAN_GLOBS suitable for
# `git diff -- <pathspecs>`. Outputs pathspec args one per line.
#######################################
_privacy_pathspec_args() {
	local glob
	if [[ -n "$PRIVACY_SCAN_GLOBS_TEXT" ]]; then
		local normalized
		normalized=$(printf '%s' "$PRIVACY_SCAN_GLOBS_TEXT" | sed 's/[,:]/\
/g')
		while IFS= read -r glob || [[ -n "$glob" ]]; do
			[[ -z "$glob" ]] && continue
			if [[ "$glob" == */ ]]; then
				printf '%s**\n' "$glob"
			else
				printf '%s\n' "$glob"
			fi
		done <<<"$normalized"
		return 0
	fi
	for glob in "${PRIVACY_SCAN_GLOBS[@]}"; do
		# Glob ending with / → match everything under that directory
		if [[ "$glob" == */ ]]; then
			printf '%s**\n' "$glob"
		else
			printf '%s\n' "$glob"
		fi
	done
	return 0
}

#######################################
# Scan the diff between two SHAs for added lines matching any private slug or
# local/private path. Only lines added (prefix '+') in PRIVACY_SCAN_GLOBS are
# considered — we don't flag pre-existing content that has already been
# pushed. Output format: "file:NNN: slug" for each hit.
# Arguments:
#   $1 - base SHA (remote tip); may be 40 zeros for a new branch push
#   $2 - head SHA (local tip)
#   $3 - file containing newline-separated private slugs
# Writes: "file:line: slug" lines to stdout for each hit
# Returns: 0 if no hits, 1 if at least one hit
#######################################
privacy_scan_diff() {
	local base_sha="$1"
	local head_sha="$2"
	local slugs_file="$3"

	if [[ ! -f "$slugs_file" ]]; then
		return 0
	fi

	# Build path filter args for git diff
	local -a pathspecs=()
	while IFS= read -r p; do
		pathspecs+=("$p")
	done < <(_privacy_pathspec_args)

	# If base is all zeros, this is a new branch push — diff against the merge
	# base with the default branch instead (or fall back to empty tree).
	local diff_base="$base_sha"
	if [[ "$base_sha" =~ ^0+$ ]]; then
		diff_base=$(_privacy_new_branch_diff_base "$head_sha")
	fi

	# Produce a unified diff of ADDED lines in the path filter
	local diff_output
	diff_output=$(git diff --unified=0 --no-color "$diff_base" "$head_sha" -- "${pathspecs[@]}" 2>/dev/null) || return 0

	if [[ -z "$diff_output" ]]; then
		return 0
	fi

	# Walk the diff, tracking current file and hunk line counter. Match added
	# lines (those starting with "+" but not "+++") against the centralized
	# free-form scanner so diff and gh-write paths share one policy.
	local hits=0
	local current_file=""
	local line_num=0
	while IFS= read -r line; do
		case "$line" in
		"+++ b/"*)
			current_file="${line#+++ b/}"
			line_num=0
			;;
		"--- "*) ;;
		"@@ "*)
			# @@ -old,oldc +new,newc @@ — extract new start
			local rest="${line#@@ -*+}"
			local new_start="${rest%% *}"
			new_start="${new_start%,*}"
			line_num="$new_start"
			;;
		"+"*)
			# Skip the "+++ b/..." which we already handled
			[[ "$line" == "+++ "* ]] && continue
			local added="${line:1}"
			local matching_hits hit
			matching_hits=$(privacy_scan_text "$added" "$slugs_file")
			local scan_rc=$?
			if [[ "$scan_rc" -eq 1 ]]; then
				while IFS= read -r hit; do
					[[ -z "$hit" ]] && continue
					printf '%s:%s: %s\n' "$current_file" "$line_num" "$hit"
					hits=$((hits + 1))
				done <<<"$matching_hits"
			fi
			line_num=$((line_num + 1))
			;;
		" "*)
			line_num=$((line_num + 1))
			;;
		esac
	done <<<"$diff_output"

	if [[ "$hits" -gt 0 ]]; then
		return 1
	fi
	return 0
}

#######################################
# Append <path> at the verified public tip to <out>; print "1" when it exists.
# A read failure returns 2 so callers stay fail-closed.
_privacy_append_public_blob() {
	local public_head="$1"
	local path="$2"
	local out="$3"
	local entry=""
	entry=$(git ls-tree "$public_head" -- ":(literal)$path" 2>/dev/null) || return 2
	[[ -n "$entry" ]] || return 0
	git show "${public_head}:${path}" >>"$out" 2>/dev/null || return 2
	printf '1\n'
	return 0
}

#######################################
# Print the TODO.md a todo/done/YYYY-MM.md archive file receives rows from.
_privacy_archive_source_path() {
	local path="$1"
	local dir="${path%/*}"
	[[ "$path" == */*.md ]] || return 1
	case "$dir" in
	todo/done) printf 'TODO.md\n' ;;
	*/todo/done) printf '%s/TODO.md\n' "${dir%/todo/done}" ;;
	*) return 1 ;;
	esac
	return 0
}

#######################################
# Write the verified public lines that additions to <path> may repeat to <out>;
# print a non-empty marker when any exist. Read failures return 2.
# #aidevops:trust-boundary — GH#41673: todo-archive-helper.sh moves closed rows
# verbatim out of TODO.md, so a todo/done/ archive file also matches its sibling
# TODO.md at the same verified public tip. No other file borrows another file's
# public lines, and a row that was never public is still scanned.
_privacy_load_public_lines() {
	local public_head="$1"
	local path="$2"
	local out="$3"
	local present="" archived="" source_path=""
	: >"$out" || return 2
	present=$(_privacy_append_public_blob "$public_head" "$path" "$out") || return 2
	if source_path=$(_privacy_archive_source_path "$path"); then
		# Keep both files' line boundaries distinct for exact-line matching.
		printf '\n' >>"$out" || return 2
		archived=$(_privacy_append_public_blob "$public_head" "$source_path" "$out") || return 2
		present="${present}${archived}"
	fi
	printf '%s\n' "$present"
	return 0
}

#######################################
# Replace already-public additions with context lines, preserving line counters.
# Quoted/unrecognized paths receive no exemption. Blob bytes stay in a file so
# shell command substitution cannot remove NUL bytes and create false matches.
_privacy_exclude_public_lines() {
	local diff_output="$1"
	local public_head="$2"
	local line current_file="" public_tree="" loaded=0 scratch in_hunk=0
	scratch=$(mktemp -d) || return 2
	while IFS= read -r line; do
		if [[ "$line" == "diff --git "* ]]; then
			current_file=""
			in_hunk=0
			loaded=0
		elif [[ "$line" == "@@ "* ]]; then
			in_hunk=1
		elif [[ "$in_hunk" -eq 0 && "$line" == "+""++ b/"* ]]; then
			current_file="${line#+""++ b/}"
			loaded=0
		elif [[ "$in_hunk" -eq 0 && "$line" == "+""++ "* ]]; then
			current_file=""
			loaded=0
		elif [[ "$in_hunk" -eq 1 && "$line" == "+"* ]]; then
			if [[ -n "$current_file" ]]; then
				if [[ "$loaded" -eq 0 ]]; then
					if ! public_tree=$(_privacy_load_public_lines "$public_head" "$current_file" "${scratch}/blob"); then
						rm -rf "$scratch"
						return 2
					fi
					loaded=1
				fi
				if [[ -n "$public_tree" ]] && grep -aFx -- "${line:1}" "${scratch}/blob" >/dev/null; then
					line=" ${line:1}"
				fi
			fi
		fi
		printf '%s\n' "$line"
	done <<<"$diff_output"
	rm -rf "$scratch"
	return 0
}

#######################################
# Do not approve a filtered scan if custom rules appeared or changed during it.
_privacy_public_inventory_unchanged() {
	local entities_file="$1"
	local configured_paths="$2"
	local filtered="$3"
	local snap_dir="$4"
	[[ -f "$entities_file" ]] || return 1
	[[ "$filtered" -eq 1 && (-s "$entities_file" || -s "$configured_paths") ]] && return 1
	if [[ "$filtered" -eq 2 ]]; then
		local current_paths="$configured_paths" snap_paths="${snap_dir}/paths"
		[[ -f "$current_paths" ]] || current_paths=/dev/null
		[[ -f "$snap_paths" ]] || snap_paths=/dev/null
		cmp -s "$entities_file" "${snap_dir}/entities" && cmp -s "$current_paths" "$snap_paths" || return 1
	fi
	return 0
}

#######################################
# Scan added diff lines with the tagged public-entity scanner. Output contains
# file/line context and generic hit classes only.
# Arguments: $1=base SHA $2=head SHA $3=tagged entity inventory
# Optional $4=verified public default tip: exclude identical lines in the same file.
#######################################
privacy_scan_public_diff() {
	local base_sha="$1"
	local head_sha="$2"
	local entities_file="$3"
	local public_head="${4:-}"
	local target_repo="${5:-}"
	local diff_base="$base_sha" diff_output
	local current_file="" line_num=0 hits=0 line added matching_hits scan_rc hit
	local aidevops_script_basenames
	local configured_paths="$HOME/.aidevops/configs/privacy-guard-private-path-patterns.txt"
	local filtered=0 snap_dir="" extras_file="" ordinals_rc

	[[ -f "$entities_file" ]] || return 2
	if [[ "$base_sha" =~ ^0+$ ]]; then
		diff_base=$(_privacy_new_branch_diff_base "$head_sha")
	fi
	diff_output=$(git diff --unified=0 --no-color "$diff_base" "$head_sha" -- . 2>/dev/null) || return 2
	# Keep raw file boundaries intact before the candidate filter drops headers.
	if [[ -n "$public_head" ]]; then
		diff_output=$(_privacy_exclude_public_lines "$diff_output" "$public_head") || return 2
	fi
	if [[ ! -s "$entities_file" && ! -s "$configured_paths" ]]; then
		diff_output=$(_privacy_builtin_candidate_diff "$diff_output" public) || return 2
		filtered=1
	else
		# Custom inventories: batch candidate selection against a snapshot;
		# unsupported rules (e.g. an invalid regex) fall back to the full scan.
		snap_dir=$(mktemp -d) || return 2
		extras_file="${snap_dir}/ordinals"
		if ! cp "$entities_file" "${snap_dir}/entities" 2>/dev/null; then
			rm -rf "$snap_dir"
			return 2
		fi
		if [[ -f "$configured_paths" ]] && ! cp "$configured_paths" "${snap_dir}/paths" 2>/dev/null; then
			rm -rf "$snap_dir"
			return 2
		fi
		_privacy_custom_candidate_ordinals "$diff_output" "${snap_dir}/entities" "${snap_dir}/paths" "$extras_file"
		ordinals_rc=$?
		if [[ "$ordinals_rc" -eq 0 ]]; then
			if ! diff_output=$(_privacy_builtin_candidate_diff "$diff_output" public "$extras_file"); then
				rm -rf "$snap_dir"
				return 2
			fi
			filtered=2
		elif [[ "$ordinals_rc" -ne 1 ]]; then
			rm -rf "$snap_dir"
			return 2
		fi
	fi
	aidevops_script_basenames=$(_privacy_aidevops_script_reference_basenames)
	while IFS= read -r line; do
		case "$line" in
		"+""++ b/"*)
			current_file="${line#+""++ b/}"
			line_num=0
			;;
		"@@ "*)
			local rest="${line#@@ -*+}"
			local new_start="${rest%% *}"
			line_num="${new_start%,*}"
			;;
		"+"*)
			[[ "$line" == "+""++ " ]] && continue
			added="${line:1}"
			matching_hits=$(privacy_scan_public_text "$added" "$entities_file" "$aidevops_script_basenames" "$target_repo" "$public_head")
			scan_rc=$?
			if [[ "$scan_rc" -eq 1 ]]; then
				while IFS= read -r hit; do
					[[ -n "$hit" ]] && printf '%s:%s: %s\n' "$current_file" "$line_num" "$hit"
				done <<<"$matching_hits"
				hits=$((hits + 1))
			elif [[ "$scan_rc" -ne 0 ]]; then
				[[ -n "$snap_dir" ]] && rm -rf "$snap_dir"
				return 2
			fi
			line_num=$((line_num + 1))
			;;
		" "*) line_num=$((line_num + 1)) ;;
		esac
	done <<<"$diff_output"
	if ! _privacy_public_inventory_unchanged "$entities_file" "$configured_paths" "$filtered" "$snap_dir"; then
		[[ -n "$snap_dir" ]] && rm -rf "$snap_dir"
		return 2
	fi
	[[ -n "$snap_dir" ]] && rm -rf "$snap_dir"
	[[ "$hits" -gt 0 ]] && return 1
	return 0
}
