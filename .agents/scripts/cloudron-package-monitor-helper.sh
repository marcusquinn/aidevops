#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Monitor registered Cloudron packages and file package-local findings.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit 1
# shellcheck source=shared-constants.sh
source "${SCRIPT_DIR}/shared-constants.sh"
# shellcheck source=cloudron-package-release-lib.sh
source "${SCRIPT_DIR}/cloudron-package-release-lib.sh"
# shellcheck source=terminal-blocker-circuit.sh
source "${SCRIPT_DIR}/terminal-blocker-circuit.sh"

REPOS_FILE="${AIDEVOPS_REPOS_FILE:-${HOME}/.config/aidevops/repos.json}"
_CLOUDRON_MONITOR_JSON_TYPE_ARRAY=array
_CLOUDRON_MONITOR_JSON_TYPE_STRING=string
_CLOUDRON_MONITOR_JSON_TYPE_OBJECT=object
_CLOUDRON_MONITOR_SOURCE_TAGS=tags
_CLOUDRON_MONITOR_SOURCE_COMMITS=commits
_CLOUDRON_MONITOR_GH_TIMEOUT_DEFAULT=90
_CLOUDRON_MONITOR_DEFAULT_MANIFEST=CloudronManifest.json
_CLOUDRON_MONITOR_APPROVAL_LABEL=release-approval-required

_cloudron_monitor_error() {
	local message="$1"
	printf 'ERROR: %s\n' "$message" >&2
	return 1
}

_cloudron_monitor_deferred() {
	local expires_at=""
	expires_at="$(_gh_secondary_cooldown_expires_at 2>/dev/null || true)"
	[[ "$expires_at" =~ ^[0-9]+$ ]] || expires_at="unknown"
	printf 'DEFERRED: GitHub API cooldown active until epoch %s.\n' "$expires_at" >&2
	return 75
}

_cloudron_monitor_response_bodies() {
	local response_text="$1"
	printf '%s\n' "$response_text" | awk '
		{
			line = $0
			sub(/\r$/, "", line)
			if (line ~ /^HTTP\//) { in_headers = 1; next }
			if (in_headers && line == "") { in_headers = 0; next }
			if (!in_headers) { print line }
		}
	'
	return 0
}

_cloudron_monitor_fetch_releases() {
	local upstream_slug="$1"
	local source="${2:-releases}"
	local endpoint="/repos/${upstream_slug}/${source}?per_page=100"
	local read_timeout="${AIDEVOPS_CLOUDRON_MONITOR_GH_TIMEOUT:-$_CLOUDRON_MONITOR_GH_TIMEOUT_DEFAULT}"
	local response=""
	local api_rc=0
	[[ "$read_timeout" =~ ^[1-9][0-9]*$ ]] || {
		_cloudron_monitor_error "AIDEVOPS_CLOUDRON_MONITOR_GH_TIMEOUT must be a positive integer."
		return 1
	}
	response=$(AIDEVOPS_GH_READ_TIMEOUT="$read_timeout" _gh_with_timeout read gh api -i "$endpoint" --paginate --jq '.' 2>/dev/null) || api_rc=$?
	if [[ "$api_rc" -eq 75 ]] || _gh_secondary_cooldown_active; then
		_cloudron_monitor_deferred
		return $?
	fi
	if [[ "$api_rc" -ne 0 ]]; then
		_cloudron_monitor_error "Could not fetch paginated GitHub $source for $upstream_slug."
		return 1
	fi
	if ! _cloudron_monitor_response_bodies "$response" | jq -sc '
		if all(.[]; type == "array") then
			add // []
		else
			error("expected release page arrays")
		end
	'; then
		_cloudron_monitor_error "Could not normalize paginated GitHub $source for $upstream_slug."
		return 1
	fi
	return 0
}

# Fetch the target manifest from the remote default branch. The commit SHA is
# captured before the content request so a finding cannot silently describe a
# stale registered checkout.
_cloudron_monitor_fetch_remote_manifest() {
	local slug="$1"
	local manifest_rel="$2"
	local repository_json=""
	local default_branch=""
	local commit_sha=""
	local encoded_manifest=""
	local manifest=""
	repository_json=$(gh api "/repos/${slug}") || _cloudron_monitor_error "Could not resolve the remote default branch for $slug." || return 1
	default_branch=$(jq -er '.default_branch | select(type == "string" and length > 0)' <<<"$repository_json") || _cloudron_monitor_error "Remote default branch is missing for $slug." || return 1
	commit_sha=$(gh api "/repos/${slug}/commits/${default_branch}" --jq '.sha') || _cloudron_monitor_error "Could not resolve the remote default-branch commit for $slug." || return 1
	[[ "$commit_sha" =~ ^[0-9A-Fa-f]{40}$ ]] || _cloudron_monitor_error "Remote default-branch commit SHA is invalid for $slug." || return 1
	encoded_manifest=$(gh api "/repos/${slug}/contents/${manifest_rel}?ref=${commit_sha}" --jq '.content') || _cloudron_monitor_error "Could not fetch the remote manifest for $slug at ${commit_sha}." || return 1
	manifest=$(printf '%s' "$encoded_manifest" | tr -d '\n' | base64 -D 2>/dev/null) ||
		manifest=$(printf '%s' "$encoded_manifest" | tr -d '\n' | base64 --decode 2>/dev/null) ||
		_cloudron_monitor_error "Remote manifest content could not be decoded for $slug." || return 1
	jq -e 'type == "object"' <<<"$manifest" >/dev/null 2>&1 || _cloudron_monitor_error "Remote manifest is not valid JSON for $slug." || return 1
	printf '%s\n%s\n' "$commit_sha" "$manifest"
	return 0
}

_cloudron_monitor_require_tools() {
	command -v jq >/dev/null 2>&1 || _cloudron_monitor_error "jq is required." || return 1
	command -v gh >/dev/null 2>&1 || _cloudron_monitor_error "GitHub CLI is required." || return 1
	[[ -f "$REPOS_FILE" ]] || _cloudron_monitor_error "repos.json not found: $REPOS_FILE" || return 1
	jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" \
		'.initialized_repos | type == $array_type' "$REPOS_FILE" >/dev/null 2>&1 || _cloudron_monitor_error "repos.json has no initialized_repos array." || return 1
	return 0
}

_cloudron_monitor_component_newer() {
	local candidate="$1"
	local current="$2"
	if [[ "${#candidate}" -ne "${#current}" ]]; then
		[[ "${#candidate}" -gt "${#current}" ]]
		return $?
	fi
	[[ "$candidate" > "$current" ]]
	return $?
}

_cloudron_monitor_version_newer() {
	local candidate="${1#v}"
	local current="${2#v}"
	cloudron_package_is_semver "$candidate" || return 1
	cloudron_package_is_semver "$current" || return 0
	local candidate_core="${candidate%%[-+]*}"
	local current_core="${current%%[-+]*}"
	local candidate_major=0 candidate_minor=0 candidate_patch=0
	local current_major=0 current_minor=0 current_patch=0
	IFS=. read -r candidate_major candidate_minor candidate_patch <<<"$candidate_core"
	IFS=. read -r current_major current_minor current_patch <<<"$current_core"
	if [[ "$candidate_major" != "$current_major" ]]; then
		_cloudron_monitor_component_newer "$candidate_major" "$current_major"
		return $?
	fi
	if [[ "$candidate_minor" != "$current_minor" ]]; then
		_cloudron_monitor_component_newer "$candidate_minor" "$current_minor"
		return $?
	fi
	if [[ "$candidate_patch" != "$current_patch" ]]; then
		_cloudron_monitor_component_newer "$candidate_patch" "$current_patch"
		return $?
	fi
	if [[ "$candidate" != *-* && "$current" == *-* ]]; then
		return 0
	fi
	return 1
}

_cloudron_monitor_tag_version() {
	local tag="$1"
	local prefixes_json="$2"
	local prefix=""
	local version=""
	while IFS= read -r prefix; do
		[[ "$tag" == "$prefix"* ]] || continue
		version="${tag#"$prefix"}"
		cloudron_package_is_semver "$version" || continue
		[[ "${version%%+*}" != *-* ]] || continue
		printf '%s\n' "$version"
		return 0
	done < <(jq -r '.[]' <<<"$prefixes_json")
	return 1
}

_cloudron_monitor_latest_release_version() {
	local releases_json="$1"
	local prefixes_json="$2"
	local upstream_slug="$3"
	local source="${4:-releases}"
	local stable_tags=""
	local tag=""
	local version=""
	local latest_version=""

	[[ -n "$releases_json" ]] || _cloudron_monitor_error "GitHub returned an empty $source response for $upstream_slug." || return 1
	if ! stable_tags=$(jq -r \
		--arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" \
		--arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" --arg source "$source" --arg tags_source "$_CLOUDRON_MONITOR_SOURCE_TAGS" '
		if type != $array_type then
			error("expected a release array")
		else
			.[]
			| select(type == "object" and ($source == $tags_source or (.draft != true and .prerelease != true)))
			| (if $source == $tags_source then .name else .tag_name end)
			| select(type == $string_type)
		end
	' <<<"$releases_json"); then
		_cloudron_monitor_error "GitHub $source response for $upstream_slug was not a valid array." || return 1
	fi

	while IFS= read -r tag; do
		[[ -n "$tag" ]] || continue
		version=$(_cloudron_monitor_tag_version "$tag" "$prefixes_json") || continue
		if [[ -z "$latest_version" ]] || _cloudron_monitor_version_newer "$version" "$latest_version"; then
			latest_version="$version"
		fi
	done <<<"$stable_tags"

	[[ -n "$latest_version" ]] || _cloudron_monitor_error "No stable semantic $source tag for $upstream_slug matches cloudron_package.upstream_tag_prefixes ${prefixes_json}; configure the tag streams or publish a matching stable release." || return 1
	printf '%s\n' "$latest_version"
	return 0
}

_cloudron_monitor_release_commit() {
	local upstream_slug="$1" tag="$2" release_ref="" object_type="" release_sha="" depth=0
	release_ref=$(gh api "repos/${upstream_slug}/git/ref/tags/${tag}") || return 1
	object_type=$(jq -r '.object.type // empty' <<<"$release_ref") || return 1
	release_sha=$(jq -r '.object.sha // empty' <<<"$release_ref") || return 1
	while [[ "$object_type" == tag && "$depth" -lt 10 ]]; do
		[[ "$release_sha" =~ ^[a-f0-9]{40}$ ]] || return 1
		depth=$((depth + 1))
		release_ref=$(gh api "repos/${upstream_slug}/git/tags/${release_sha}") || return 1
		object_type=$(jq -r '.object.type // empty' <<<"$release_ref") || return 1
		release_sha=$(jq -r '.object.sha // empty' <<<"$release_ref") || return 1
	done
	[[ "$object_type" == commit && "$release_sha" =~ ^[a-f0-9]{40}$ ]] || _cloudron_monitor_error "Release tag $tag does not resolve to a commit." || return 1
	printf '%s\n' "$release_sha"
	return 0
}

# Some upstreams publish a desktop release before the package's source image is
# qualified. Keep exact source verification; after 48 hours surface missing
# qualification as a durable finding instead of silently waiting forever.
# source_slug defaults to upstream_slug. source_pin.path and source_pin.regex
# resolve exactly one captured 40-hex revision from the release commit's tree.
_cloudron_monitor_upstream_image_ready() {
	local entry="$1" upstream_slug="$2" releases_json="$3" prefixes_json="$4" version="$5" source="${6:-releases}"
	local image="" signer="" annotation="" eligibility_type="" tag="" candidate="" release_sha=""
	local commit="" source_sha="" image_ref="" manifest="" digest="" proof=""
	local source_slug="" pin_path="" pin_regex="" pin_content="" wait_rc=3
	image=$(jq -r '.cloudron_package.upstream_image.repository // empty' <<<"$entry") || return 1
	signer=$(jq -r '.cloudron_package.upstream_image.signer_workflow // empty' <<<"$entry") || return 1
	annotation=$(jq -r '.cloudron_package.upstream_image.qualification_annotation // empty' <<<"$entry") || return 1
	eligibility_type=$(jq -r '.cloudron_package.upstream_image.eligibility_predicate_type // empty' <<<"$entry") || return 1
	source_slug=$(jq -r --arg upstream "$upstream_slug" '.cloudron_package.upstream_image.source_slug // $upstream' <<<"$entry") || return 1
	pin_path=$(jq -r '.cloudron_package.upstream_image.source_pin.path // empty' <<<"$entry") || return 1
	pin_regex=$(jq -r '.cloudron_package.upstream_image.source_pin.regex // empty' <<<"$entry") || return 1
	[[ "$image" =~ ^ghcr\.io/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ &&
		"$source_slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ &&
		"$signer" == "$source_slug"/.github/workflows/* &&
		"$signer" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/\.github/workflows/[A-Za-z0-9_.-]+\.ya?ml$ &&
		"$annotation" =~ ^[A-Za-z0-9_.-]+$ &&
		(-z "$eligibility_type" || "$eligibility_type" =~ ^https://[A-Za-z0-9._/-]+$) ]] ||
		_cloudron_monitor_error "Invalid upstream_image repository, signer_workflow, qualification_annotation or eligibility_predicate_type for $upstream_slug." || return 1
	[[ ( -z "$pin_path" && -z "$pin_regex" && "$source_slug" == "$upstream_slug" ) ||
		( "$pin_path" =~ ^[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*$ && "$pin_path" != *..* && -n "$pin_regex" ) ]] ||
		_cloudron_monitor_error "upstream_image.source_pin requires a safe path and regex when using another source_slug." || return 1
	command -v docker >/dev/null 2>&1 || _cloudron_monitor_error "Docker Buildx is required for upstream_image monitoring." || return 1
	while IFS= read -r tag; do
		[[ "$tag" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
		candidate=$(_cloudron_monitor_tag_version "$tag" "$prefixes_json") || continue
		[[ "$candidate" == "$version" ]] && break
	done < <(jq -r --arg object_type "$_CLOUDRON_MONITOR_JSON_TYPE_OBJECT" \
		--arg source "$source" --arg tags_source "$_CLOUDRON_MONITOR_SOURCE_TAGS" '.[] | select(type == $object_type and ($source == $tags_source or (.draft != true and .prerelease != true))) | (if $source == $tags_source then .name else .tag_name end) | select(type == "string")' <<<"$releases_json")
	[[ "$candidate" == "$version" && "$tag" =~ ^[A-Za-z0-9_.-]+$ ]] || _cloudron_monitor_error "No stable tag resolves upstream v$version." || return 1
	release_sha=$(_cloudron_monitor_release_commit "$upstream_slug" "$tag") || return 1
	commit=$(gh api "repos/${upstream_slug}/commits/${release_sha}") || return 1
	# The immutable release commit date also works for upstream_source=tags.
	wait_rc=$(jq -er '(.commit.committer.date | fromdateiso8601) as $released |
		if now - $released >= 172800 then 4 else 3 end' <<<"$commit") ||
		_cloudron_monitor_error "Release $tag has no valid commit date for the bounded image wait." || return 1
	if [[ -n "$pin_path" ]]; then
		pin_content=$(gh api "repos/${upstream_slug}/contents/${pin_path}?ref=${release_sha}" --jq '.content' | tr -d '\n' | base64 --decode) || return 1
		source_sha=$(jq -ner --arg content "$pin_content" --arg regex "$pin_regex" '
			[$content | match($regex; "g") | .captures | select(length == 1) | .[0].string] |
			select(length == 1) | .[0] | select(test("^[a-f0-9]{40}$"))') ||
			_cloudron_monitor_error "Release $tag source_pin must capture exactly one 40-hex revision." || return 1
	else
		source_sha=$(jq -r 'if (.parents | length) == 1 then .parents[0].sha else empty end' <<<"$commit") || return 1
		[[ "$source_sha" =~ ^[a-f0-9]{40}$ ]] || _cloudron_monitor_error "Release $tag is not a one-parent release commit." || return 1
	fi
	image_ref="${image}:sha-${source_sha:0:7}"
	if ! manifest=$(docker buildx imagetools inspect "$image_ref" --format '{{json .Manifest}}' 2>&1); then
		[[ "$manifest" == *"not found"* ]] || _cloudron_monitor_error "Could not inspect upstream image $image_ref." || return 1
		printf 'WAITING %s: release-parent image %s is not published.\n' "$upstream_slug" "$image_ref" >&2
		return "$wait_rc"
	fi
	digest=$(jq -er --arg revision "$source_sha" --arg annotation "$annotation" '
		select(.mediaType == "application/vnd.oci.image.index.v1+json")
		| select(.annotations["org.opencontainers.image.revision"] == $revision and .annotations[$annotation] == "success")
		| select(any(.manifests[]; .platform.os == "linux" and .platform.architecture == "amd64")
		  and any(.manifests[]; .platform.os == "linux" and .platform.architecture == "arm64"))
		| .digest | select(test("^sha256:[a-f0-9]{64}$"))' <<<"$manifest") || {
		printf 'WAITING %s: %s lacks the qualified multi-architecture release-parent index.\n' "$upstream_slug" "$image_ref" >&2
		return "$wait_rc"
	}
	proof=$(gh attestation verify "oci://${image}@${digest}" --repo "$source_slug" \
		--signer-workflow "$signer" --source-digest "$source_sha" \
		--predicate-type 'https://slsa.dev/provenance/v1' --format json 2>/dev/null) || {
		printf 'WAITING %s: %s has no matching upstream provenance attestation.\n' "$upstream_slug" "$image_ref" >&2
		return "$wait_rc"
	}
	jq -e --arg image "$image" --arg digest "${digest#sha256:}" --arg revision "$source_sha" '
		any(.[]; any(.verificationResult.statement.subject[]?; .name == $image and .digest.sha256 == $digest)
		  and .verificationResult.signature.certificate.sourceRepositoryDigest == $revision)' <<<"$proof" >/dev/null || {
		printf 'WAITING %s: source provenance does not match the release-parent index.\n' "$upstream_slug" >&2
		return "$wait_rc"
	}
	if [[ -n "$eligibility_type" ]]; then
		proof=$(gh attestation verify "oci://${image}@${digest}" --repo "$source_slug" \
			--signer-workflow "$signer" --source-digest "$source_sha" \
			--predicate-type "$eligibility_type" --format json 2>/dev/null) || {
			printf 'WAITING %s: %s has no matching deployment-eligibility attestation.\n' "$upstream_slug" "$image_ref" >&2
			return "$wait_rc"
		}
		jq -e --arg image "$image" --arg digest "${digest#sha256:}" --arg revision "$source_sha" \
			--arg upstream "$source_slug" --arg workflow "${signer#"$source_slug"/}" '
			any(.[]; any(.verificationResult.statement.subject[]?; .name == $image and .digest.sha256 == $digest)
			  and .verificationResult.signature.certificate.sourceRepositoryDigest == $revision
			  and .verificationResult.statement.predicate.eligible == true
			  and .verificationResult.statement.predicate.source.sha == $revision
			  and .verificationResult.statement.predicate.source.repository == $upstream
			  and .verificationResult.statement.predicate.build.workflow == $workflow
			  and .verificationResult.statement.predicate.qualification.conclusion == "success")' <<<"$proof" >/dev/null || {
			printf 'WAITING %s: deployment eligibility does not match the release-parent index.\n' "$upstream_slug" >&2
			return "$wait_rc"
		}
	fi
	printf '%s %s %s %s %s\n' "$tag" "$image_ref" "$digest" "$source_sha" "$release_sha"
	return 0
}

_cloudron_monitor_has_authority() {
	local slug="$1"
	local permission=""
	permission=$(gh repo view "$slug" --json viewerPermission --jq '.viewerPermission') || return 1
	case "$permission" in
	ADMIN | MAINTAIN) return 0 ;;
	*) return 1 ;;
	esac
}

_cloudron_monitor_issue_exists() {
	local slug="$1"
	local fingerprint="$2"
	local issue_number=""
	_CLOUDRON_MONITOR_ISSUE_NUMBER=""
	if ! issue_number=$(gh issue list --repo "$slug" --state all --search "${fingerprint} in:body" --limit 1 --json number --jq '.[0].number // empty'); then
		return 2
	fi
	_CLOUDRON_MONITOR_ISSUE_NUMBER="$issue_number"
	[[ -n "$issue_number" ]]
	return $?
}

# A previously blocked issue gets one trusted retry only on positive, immutable
# source proof. Never retry a permission hold or a claimed/paused issue.
_cloudron_monitor_rearm_ready_issue() {
	local slug="$1" issue_number="$2" proof="$3" issue="" comments="" marker="" blocker="" circuit="" retry=""
	local body_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" body_file=""
	local comment_wrapper="${CLOUDRON_PACKAGE_COMMENT_WRAPPER:-gh_issue_comment}"
	[[ "$issue_number" =~ ^[0-9]+$ ]] || return 1
	issue=$(gh api "repos/${slug}/issues/${issue_number}") || return 1
	jq -e --arg approval "$_CLOUDRON_MONITOR_APPROVAL_LABEL" '.state == "open" and (.assignees | length == 0) and
		([.labels[].name] | index("auto-dispatch") != null and index("status:available") != null
		 and index("hold-for-review") == null and index("no-auto-dispatch") == null
		 and index($approval) == null and index("status:in-review") == null)' \
		<<<"$issue" >/dev/null || return 0
	comments=$(terminal_blocker_fetch_trusted_comments "$issue_number" "$slug") || return 1
	blocker=$(_terminal_blocker_hash 'v2:target_code_blocker') || return 1
	marker="aidevops:cloudron-source-ready ${proof// /-}"
	# aidevops:trust-boundary — an untrusted collaborator cannot suppress the
	# eventual retry by copying the public source-proof marker into a comment.
	if jq -e --arg marker "$marker" 'any(.[];
		(.author_association == "OWNER" or .author_association == "MEMBER") and (.body | contains($marker)))' \
		<<<"$comments" >/dev/null; then
		return 0
	fi
	# aidevops:trust-boundary — only the latest OWNER/MEMBER circuit may be
	# re-armed. A newer permission hold or an existing trusted retry wins.
	circuit=$(_terminal_blocker_latest_marker "$comments" 'aidevops:terminal-blocker-circuit revision=') || return 1
	[[ -n "$circuit" ]] || return 0
	jq -e --arg blocker "$blocker" '.body | contains("blocker=" + $blocker)' <<<"$circuit" >/dev/null || return 0
	retry=$(_terminal_blocker_latest_retry_comment "$comments") || return 1
	if _terminal_blocker_retry_after "$retry" "$circuit"; then
		return 0
	fi
	_cloudron_monitor_has_authority "$slug" || return 1
	command -v "$comment_wrapper" >/dev/null 2>&1 || return 1
	mkdir -p "$body_dir"
	body_file=$(mktemp "${body_dir}/cloudron-source-ready.XXXXXX") || return 1
	printf '<!-- %s -->\nVerified upstream source image for the existing package task: %s. Recheck the pinned source and package preflight before changing code.\n\nterminal-blocker-circuit:retry\n' \
		"$marker" "$proof" >"$body_file"
	if ! "$comment_wrapper" "$issue_number" --repo "$slug" --body-file "$body_file" >/dev/null; then
		rm -f "$body_file"
		return 1
	fi
	rm -f "$body_file"
	return 0
}

# Reuse the approval helper's signature, trust and freshness checks in isolation:
# sourcing it in the monitor shell would replace main and shared globals.
_cloudron_monitor_active_policy() {
	local slug="$1"
	(
		# shellcheck source=cloudron-release-approval-helper.sh
		source "${SCRIPT_DIR}/cloudron-release-approval-helper.sh"
		release_policy_active "$slug"
	) || return 1
	return 0
}

# True when the policy authorises upstreamLicense.url substitution
# (mirrors check_manifest_fields in cloudron_routine_bump.py).
_cloudron_monitor_policy_allows_license_url() {
	local policy="$1"
	jq -e '(.license_version_url == true) or (.license_commit_url == true) or ([.release_identity | objects] | length > 0)' <<<"$policy" >/dev/null
	return $?
}

# Print guidance only for the verified policy's file classes.
_cloudron_monitor_policy_brief() {
	local number="$1" policy="$2" fingerprint="${3:-}"
	local manifest_rule="Increment only the package patch version and update upstreamVersion; change no other manifest fields."
	local pinned_rule="Pinned files and check files may change only by whole-token old→new version substitution (preserve existing comment text, ruler widths and whitespace verbatim). Pinned files and the companion verify file may additionally update commit/digest pins only with the proofs required by the signed policy. Check files may additionally insert only lines fully matching the policy's check_insertion_pattern; do not edit digest or commit assertions there."
	if _cloudron_monitor_policy_allows_license_url "$policy"; then
		manifest_rule="Increment the package patch version and update upstreamVersion; additionally update upstreamLicense.url only to the new version or commit the policy permits; change no other manifest fields."
	fi
	if [[ "$fingerprint" == compatibility-* ]]; then
		manifest_rule="Base image bump: increment only the package patch version; leave upstreamVersion and every other manifest field identical."
		pinned_rule="Pinned files may change only the final \`FROM cloudron/base:<old-tag>@<old-digest>\` line to the framework's \`CLOUDRON_PINNED_BASE_IMAGE\` (same major version only; a major base transition needs a per-release \`sudo aidevops approve\`). Check files may change only by whole-token old→new package version, base version and base digest substitution plus inserted lines fully matching the policy's check_insertion_pattern."
	fi
	if [[ "$fingerprint" == secondary-upstream-* ]]; then
		manifest_rule="Secondary image bump: increment only the package patch version; leave upstreamVersion and every other manifest field identical."
		pinned_rule="Pinned files may change only the matching \`FROM <image>:<old-tag>@<old-digest>\` line to \`FROM <image>:<new-tag>@<new-digest>\` (the digest the registry resolves for the new tag). Check files may change only by whole-token old→new package and secondary-image version substitution plus inserted lines fully matching the policy's check_insertion_pattern."
	fi
	cat <<EOF
## Standing release policy #${number}

- ${manifest_rule}
- ${pinned_rule}
- Changelogs: additions only. Do not edit README, docs, scripts or any other file outside Files Scope, even to refresh derived values. Optional runtime script improvements (for example helper scripts shipped in the package) belong in a separate follow-up issue/PR, not in a routine upstream bump; bundle them only when required for compatibility or safety, and expect that doing so intentionally requires a per-release \`sudo aidevops approve\`.
- If \`catalog / preflight\` fails due to a pre-existing \`Dockerfile\` or base-image build break (such as \`packages.redis.io\` \`NO_PUBKEY 1DAFBC586C45B649\`), do not silently bundle the Dockerfile fix into the routine upstream bump PR without calling it out — either file a separate non-release \`auto-dispatch\` build-fix issue in the same repo first (so the upstream bump stays \`ROUTINE_BUMP\` under the standing policy once rebased), or if bundled, explicitly report the \`check-policy\` \`NOT_ROUTINE\` reason on the PR before requesting approval.
- Keep the PR's closing reference to this upstream finding issue; the routine classifier requires exactly one open, trusted finding.
- After running \`cloudron-release-approval-helper.sh request <repo> <pr>\` (once checks pass), run \`cloudron-release-approval-helper.sh check-policy <repo> <pr>\` and fix any unintended \`NOT_ROUTINE\` formatting drift before handoff.
EOF
	if [[ "$fingerprint" != secondary-upstream-* ]] && jq -e '.catalog_baseline.file // empty' <<<"$policy" >/dev/null; then
		printf "\n- In \`%s\`, append exactly one \`<base version> <sha256>\` line, computed as in the repository test/package-test.sh: \`jq -cS '.versions[\"<base version>\"].manifest' CloudronVersions.json | shasum -a 256\`. Use the base package version and preserve all existing lines. Do not edit CloudronVersions.json.\n" \
			"$(jq -r '.catalog_baseline.file' <<<"$policy")"
	fi
	return 0
}

# Print canonical Files Scope lines: one exact repository-relative path per
# line with nothing after it, as required by the gh_create_issue scope gate
# (GH#32880/GH#33243). Descriptions belong in the sibling File notes section.
_cloudron_monitor_files_scope() {
	local manifest_rel="$1"
	local repo_path="${2:-}"
	local configured_dockerfile="${3:-}"
	local dockerfile="Dockerfile"
	local has_changelog=false
	local tick='`'
	[[ -n "$repo_path" && ! -f "${repo_path}/Dockerfile" && -f "${repo_path}/Dockerfile.cloudron" ]] && dockerfile="Dockerfile.cloudron"
	[[ -z "$configured_dockerfile" ]] || dockerfile="$configured_dockerfile"
	printf -- "- ${tick}%s${tick}\n" "$manifest_rel" "$dockerfile"
	if [[ -n "$repo_path" && -f "${repo_path}/CHANGELOG" ]]; then
		printf -- "- ${tick}%s${tick}\n" "CHANGELOG"
		has_changelog=true
	fi
	if [[ "$has_changelog" == false || -f "${repo_path}/CHANGELOG.md" ]]; then
		printf -- "- ${tick}%s${tick}\n" "CHANGELOG.md"
	fi
	if [[ -n "$repo_path" && -f "${repo_path}/test/package-test.sh" ]]; then
		printf -- "- ${tick}%s${tick}\n" "test/package-test.sh"
	fi
	return 0
}

# Ensure the finding label exists in the package repo. gh_create_issue only
# provisions its own managed labels, so type:maintenance is created here.
# Read-first: a repo that already has the label sees no write.
_cloudron_monitor_ensure_label() {
	local slug="$1"
	local label_name="${2:-type:maintenance}"
	local label_description="${3:-Upstream or platform maintenance}"
	local snapshot=""
	snapshot=$(_gh_managed_label_names_snapshot "$slug" 2>/dev/null) ||
		_cloudron_monitor_error "Could not list labels in ${slug}; not filing a finding without label ${label_name}." || return 1
	if _gh_managed_label_snapshot_has "$snapshot" "$label_name"; then
		return 0
	fi
	_gh_managed_label_create_runner "$slug" "$label_name" "$label_description" "ededed" ||
		_cloudron_monitor_error "Could not create label ${label_name} in ${slug}; not filing the finding without it." || return 1
	return 0
}

_cloudron_monitor_create_issue() {
	local slug="$1"
	local title="$2"
	local fingerprint="$3"
	local summary="$4"
	local verification="$5"
	local manifest_rel="${6:-CloudronManifest.json}"
	local repo_path="${7:-}"
	local dockerfile_rel="${8:-}"
	local files_scope=""
	local package_test_note=""
	local active_policy="" policy_number="" policy="" policy_section=""
	local file_notes="" release_note=""
	local body_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
	local body_file=""
	local issue_wrapper="${CLOUDRON_PACKAGE_ISSUE_WRAPPER:-gh_create_issue}"
	command -v "$issue_wrapper" >/dev/null 2>&1 || _cloudron_monitor_error "gh_create_issue wrapper is required for managed issue writes." || return 1
	_cloudron_monitor_ensure_label "$slug" "type:maintenance" || return 1
	mkdir -p "$body_dir"
	body_file=$(mktemp "${body_dir}/cloudron-package-monitor.XXXXXX") || return 1
	files_scope=$(_cloudron_monitor_files_scope "$manifest_rel" "$repo_path" "$dockerfile_rel")
	if [[ -n "$repo_path" && -f "${repo_path}/test/package-test.sh" ]]; then
		package_test_note="- \`test/package-test.sh\`: version and digest assertions that must track the bump."
	fi
	file_notes="- \`${manifest_rel}\`: package and upstream version metadata.
- Dockerfile: final Cloudron base image and packaged upstream artifacts.
- \`CHANGELOG\` (Cloudron format) and/or \`CHANGELOG.md\`: package release notes before any version bump.
${package_test_note}"
	release_note="- Prepare and verify the release PR, then run \`cloudron-release-approval-helper.sh request <repo> <pr>\`; do not merge. Merge and publication happen only after signed maintainer approval of the release issue."
	if [[ "$fingerprint" == upstream-v* || "$fingerprint" == upstream-commit-* || "$fingerprint" == secondary-upstream-* || "$fingerprint" == compatibility-* ]]; then
		active_policy=$(_cloudron_monitor_active_policy "$slug") || active_policy=""
		# aidevops:trust-boundary — compatibility briefs follow a policy only when it opts in
		# and the finding actually names the framework-pinned base image.
		if [[ "$fingerprint" == compatibility-* && -n "$active_policy" ]]; then
			if ! jq -e '.base_image_updates == true' <<<"${active_policy#*$'\t'}" >/dev/null ||
				[[ -z "${CLOUDRON_PINNED_BASE_IMAGE:-}" || "$summary" != *"$CLOUDRON_PINNED_BASE_IMAGE"* ]]; then
				active_policy=""
			fi
		fi
	fi
	if [[ -n "$active_policy" ]]; then
		IFS=$'\t' read -r policy_number policy <<<"$active_policy"
		local omit_verifier=0 omit_baseline=0
		[[ "$fingerprint" == secondary-upstream-* || "$fingerprint" == compatibility-* ]] && omit_verifier=1
		[[ "$fingerprint" == secondary-upstream-* ]] && omit_baseline=1
		files_scope=$(jq -r --argjson omit_verifier "$omit_verifier" --argjson omit_baseline "$omit_baseline" \
			'(.companion_image.verify_file // null) as $verifier | ["CloudronManifest.json"] + (.changelog_files // []) + (.pinned_files // []) + (.check_files // []) + (if $omit_verifier == 1 then [] else [$verifier] end) + (if $omit_baseline == 1 then [] else [.catalog_baseline.file] end) | map(select(. != null and ($omit_verifier != 1 or . != $verifier))) | unique[] | "- `\(.)`"' <<<"$policy") || return 1
		policy_section=$(_cloudron_monitor_policy_brief "$policy_number" "$policy" "$fingerprint") || return 1
		file_notes='- Manifest: package patch version and upstreamVersion only, unless the policy section below permits more.
- Changelogs: additions only; pinned files: version tokens and policy-proven pins only.
- Check files (including test/package-test.sh when listed): version tokens only, plus check_insertion_pattern lines; never refresh digest/commit assertions.
- Companion verify file: only the policy-listed, proven constants; catalog baseline: append-only as specified below.'
		release_note="- Prepare and verify the release PR, then run \`cloudron-release-approval-helper.sh request <repo> <pr>\`; do not merge. r924 merges and publishes automatically when the PR is a routine bump under the verified standing policy; otherwise a signed maintainer approval of the release issue is needed."
	fi
	cat >"$body_file" <<EOF
<!-- aidevops:cloudron-package-monitor ${fingerprint} -->
<!-- aidevops:brief-schema=v2 -->
## What

${summary}

The monitor did not build, publish, tag, deploy, or modify package source.

## Files Scope

${files_scope}

## File notes

${file_notes}

## Acceptance criteria

- Reproduce and assess the finding against current upstream and Cloudron packaging guidance.
- Update package source and tests only when the finding remains actionable.
- Run the package release preflight before proposing a tag.
${release_note}

## Verification

${verification}
EOF
	# Append nothing for the legacy path, preserving its exact brief bytes.
	[[ -z "$policy_section" ]] || printf '\n%s\n' "$policy_section" >>"$body_file"
	if "$issue_wrapper" --repo "$slug" --title "$title" --body-file "$body_file" \
		--label "type:maintenance" --label "tier:standard" --label "auto-dispatch" >/dev/null; then
		rm -f "$body_file"
		printf 'Created Cloudron package finding in %s: %s\n' "$slug" "$title"
		return 0
	fi
	rm -f "$body_file"
	return 1
}

# All comments go through the managed wrapper, which supplies the signature.
_cloudron_monitor_comment() {
	local slug="$1" issue_number="$2" body="$3"
	local wrapper="${CLOUDRON_PACKAGE_COMMENT_WRAPPER:-gh_issue_comment}"
	local body_dir="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}" body_file="" rc=0
	command -v "$wrapper" >/dev/null 2>&1 || return 1
	mkdir -p "$body_dir" || return 1
	body_file=$(mktemp "${body_dir}/cloudron-supersede.XXXXXX") || return 1
	printf '%s\n' "$body" >"$body_file"
	"$wrapper" "$issue_number" --repo "$slug" --body-file "$body_file" >/dev/null || rc=$?
	rm -f "$body_file"
	return "$rc"
}

# Retry cleanup on deduplicated runs too: a transient API failure after filing
# must not permanently strand the older findings. Never infer safety on error.
_cloudron_monitor_supersede_upstream() {
	local slug="$1" fingerprint="$2" new_number="$3"
	local newest="" new_url="" pages="" candidates="" number="" issue="" old="" timeline="" prs=""
	local closing_link="" referenced_link=""
	local retained="" comments="" marker="aidevops:cloudron-upstream-retained ${fingerprint}"
	[[ "$fingerprint" == upstream-v* || "$fingerprint" == upstream-commit-* ]] || return 0
	[[ "$new_number" =~ ^[1-9][0-9]*$ ]] || return 1
	_cloudron_monitor_has_authority "$slug" || return 1
	newest=$(gh api "repos/${slug}/issues/${new_number}") || return 1
	jq -e --arg state open '.state == $state' <<<"$newest" >/dev/null || return 0
	new_url=$(jq -er --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" '.html_url | select(type == $string_type and startswith("https://"))' <<<"$newest") || return 1
	pages=$(gh api "repos/${slug}/issues?state=open&per_page=100" --paginate --slurp) || return 1
	candidates=$(jq -er --argjson newest "$new_number" --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" '
		if type == $array_type and all(.[]; type == $array_type) then
			[.[][] | select(.pull_request == null and .number < $newest)
			 | select((.body // "") | test("(?m)^<!-- aidevops:cloudron-package-monitor upstream-(v[0-9]+\\.[0-9]+\\.[0-9]+|commit-[a-f0-9]{40}) -->$"))
			 | .number] | @tsv
		else error("Invalid issue pages") end' <<<"$pages") || return 1
	for number in $candidates; do
		# Refresh ownership immediately before deciding; list snapshots may be stale.
		issue=$(gh api "repos/${slug}/issues/${number}") || return 1
		# aidevops:trust-boundary — copied markers on outsider-authored issues
		# never authorize closure. Require a trusted author and exact own-line marker.
		jq -e --arg state open '.state == $state and .pull_request == null and
			(.author_association | test("^(OWNER|MEMBER)$"))' <<<"$issue" >/dev/null || continue
		old=$(jq -r '(.body // "") | capture("(?m)^<!-- aidevops:cloudron-package-monitor (?<fingerprint>upstream-(v[0-9]+\\.[0-9]+\\.[0-9]+|commit-[a-f0-9]{40})) -->$").fingerprint' <<<"$issue") || return 1
		case "$fingerprint:$old" in
		upstream-v*:upstream-v*)
			_cloudron_monitor_version_newer "${fingerprint#upstream-v}" "${old#upstream-v}" || continue ;;
		upstream-commit-*:upstream-commit-*) [[ "$old" != "$fingerprint" ]] || continue ;;
		*) continue ;;
		esac
		jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" '(.assignees | type == $array_type) and (.labels | type == $array_type)' <<<"$issue" >/dev/null || return 1
		if ! jq -e '(.assignees | length == 0) and
			all(.labels[]; .name != "status:in-progress" and .name != "status:claimed")' <<<"$issue" >/dev/null; then
			retained="${retained} #${number} (claimed or assigned);"
			continue
		fi
		# Check both explicit closing links and ordinary cross-references, including
		# drafts/conflicted PRs. Complete pagination is required before any closure.
		prs=$(gh pr list --repo "$slug" --state open --limit 1000 --json closingIssuesReferences) || return 1
		jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" 'type == $array_type and length < 1000 and all(.[];
			(.closingIssuesReferences | type == $array_type) and (.closingIssuesReferences | length < 100))' <<<"$prs" >/dev/null || return 1
		timeline=$(gh api "repos/${slug}/issues/${number}/timeline?per_page=100" --paginate --slurp) || return 1
		jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" 'type == $array_type and all(.[]; type == $array_type)' <<<"$timeline" >/dev/null || return 1
		# Capture booleans without -e: an evaluation error must not be confused
		# with a valid false result. Historical connected/disconnected events are
		# covered by the current closingIssuesReferences projection above.
		closing_link=$(jq -r --argjson number "$number" 'any(.[]; any(.closingIssuesReferences[]; .number == $number))' <<<"$prs") || return 1
		referenced_link=$(jq -r 'any(.[][]; .event == "cross-referenced" and
			.source.issue.pull_request != null and .source.issue.state != "closed")' <<<"$timeline") || return 1
		if [[ "$closing_link" == true || "$referenced_link" == true ]]; then
			retained="${retained} #${number} (linked PR);"
			continue
		fi
		_cloudron_monitor_comment "$slug" "$number" "Superseded by ${new_url}. This older upstream finding is unassigned, unclaimed, and has no open linked PR." || return 1
		gh issue close "$number" --repo "$slug" --reason 'not planned' >/dev/null || return 1
	done
	if [[ -n "$retained" ]]; then
		comments=$(terminal_blocker_fetch_trusted_comments "$new_number" "$slug") || return 1
		# aidevops:trust-boundary — only trusted notes suppress a duplicate note.
		if ! jq -e --arg marker "$marker" 'any(.[];
			(.author_association | test("^(OWNER|MEMBER)$")) and (.body | contains($marker)))' <<<"$comments" >/dev/null; then
			_cloudron_monitor_comment "$slug" "$new_number" "<!-- ${marker} -->
Older upstream findings were left open to preserve active work:${retained} Coordinate these findings before starting overlapping package updates." || return 1
		fi
	fi
	return 0
}

# Reporting only: a stale fingerprint is not permission to retry, edit labels,
# close a PR, or publish. The caller has just verified that main still needs
# this upstream version, including when a linked PR was already merged.
_cloudron_monitor_stalled_upstream() {
	local slug="$1" fingerprint="$2" number="$3"
	local issue="" approvals="" timeline="" closing="" prs="" pr="" snapshot="" reason=""
	[[ "$fingerprint" == upstream-* ]] || return 0
	[[ "$number" =~ ^[1-9][0-9]*$ ]] || return 1
	issue=$(gh api "repos/${slug}/issues/${number}") || return 1
	jq -e --arg approval "$_CLOUDRON_MONITOR_APPROVAL_LABEL" '.state == "open" and ([.labels[].name] |
		(index("hold-for-review") != null or index("status:in-review") != null)
		and index($approval) == null)' <<<"$issue" >/dev/null || return 0
	# Conservative: leave every open release-approval request to its own routine,
	# even if a legacy request has no parseable PR metadata. No writes occur here.
	approvals=$(gh api "repos/${slug}/issues?state=open&labels=${_CLOUDRON_MONITOR_APPROVAL_LABEL}&per_page=100" --paginate --slurp) || return 1
	jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" 'type == $array_type and all(.[]; type == $array_type)' <<<"$approvals" >/dev/null || return 1
	jq -e 'any(.[][]; .pull_request == null)' <<<"$approvals" >/dev/null && return 0
	# Locked issues may lack cross-reference events even when a PR closes them.
	# Paginate issue-scoped links, including closed/merged PRs, independently of
	# repository PR counts. Timeline links remain necessary for ordinary references.
	# shellcheck disable=SC2016 # GraphQL variables are literal, not shell expansions.
	closing=$(gh api graphql --paginate --slurp -F owner="${slug%/*}" -F name="${slug#*/}" -F number="$number" -f query='
		query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
			repository(owner: $owner, name: $name) {
				issue(number: $number) {
					closedByPullRequestsReferences(first: 100, after: $endCursor, includeClosedPrs: true) {
						nodes { number repository { nameWithOwner } }
						pageInfo { hasNextPage endCursor }
					}
				}
			}
		}') || return 1
	jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" 'type == $array_type and length > 0 and all(.[];
		.errors == null and (.data.repository.issue.closedByPullRequestsReferences.nodes | type == $array_type))' <<<"$closing" >/dev/null || return 1
	timeline=$(gh api "repos/${slug}/issues/${number}/timeline?per_page=100" --paginate --slurp) || return 1
	prs=$(jq -r --arg repo "https://api.github.com/repos/${slug}" --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" \
		--argjson closing "$closing" --arg slug "$slug" '
		if type == $array_type and all(.[]; type == $array_type) then
			([.[][] | select(.event == "cross-referenced") | .source.issue
			 | select(.repository_url == $repo and .pull_request != null)
			 | .number] + [$closing[].data.repository.issue.closedByPullRequestsReferences.nodes[]
			 | select(.repository.nameWithOwner == $slug) | .number])
			 | map(select(type == "number" and . > 0 and floor == .)) | unique | .[]
		else error("Invalid timeline pages") end' <<<"$timeline") || return 1
	for pr in $prs; do
		snapshot=$(gh pr view "$pr" --repo "$slug" --json state,mergeable,labels) || return 1
		jq -e --arg approval "$_CLOUDRON_MONITOR_APPROVAL_LABEL" 'any(.labels[]; .name == $approval)' <<<"$snapshot" >/dev/null && continue
		reason=$(jq -r 'if .state == "MERGED" then "merged but upstream finding remains outstanding"
			elif .state == "CLOSED" then "closed without resolving upstream finding"
			elif .state == "OPEN" and .mergeable == "CONFLICTING" then "conflicting"
			else empty end' <<<"$snapshot") || return 1
		[[ -n "$reason" ]] || continue
		printf 'FINDING %s issue #%s PR #%s: stranded %s (%s); holds remain authoritative; reassess current source and request signed release approval before merge.\n' \
			"$slug" "$number" "$pr" "$fingerprint" "$reason"
	done
	return 0
}

_cloudron_monitor_apply_finding() {
	local apply="$1"
	local slug="$2"
	local title="$3"
	local fingerprint="$4"
	local summary="$5"
	local verification="$6"
	local manifest_rel="${7:-CloudronManifest.json}"
	local repo_path="${8:-}"
	local source_proof="${9:-}"
	local dockerfile_rel="${10:-}"
	local exists_rc=0
	local stalled=""
	if _cloudron_monitor_issue_exists "$slug" "$fingerprint"; then
		stalled=$(_cloudron_monitor_stalled_upstream "$slug" "$fingerprint" "$_CLOUDRON_MONITOR_ISSUE_NUMBER") || return 1
		if [[ "$apply" == true && -n "$source_proof" ]]; then
			_cloudron_monitor_rearm_ready_issue "$slug" "$_CLOUDRON_MONITOR_ISSUE_NUMBER" "$source_proof" || return 1
		fi
		if [[ -n "$stalled" ]]; then
			printf '%s\n' "$stalled"
		else
			printf 'Already handled in %s: %s\n' "$slug" "$fingerprint"
		fi
		if [[ "$apply" == true ]]; then
			_cloudron_monitor_supersede_upstream "$slug" "$fingerprint" "$_CLOUDRON_MONITOR_ISSUE_NUMBER" || return 1
		fi
		return 0
	else
		exists_rc=$?
	fi
	[[ "$exists_rc" -ne 2 ]] || _cloudron_monitor_error "Could not check issue deduplication for $slug." || return 1
	if [[ "$apply" != true ]]; then
		printf 'FINDING %s %s\n' "$slug" "$title"
		return 0
	fi
	_cloudron_monitor_has_authority "$slug" || _cloudron_monitor_error "ADMIN or MAINTAIN issue authority is required for $slug." || return 1
	_cloudron_monitor_create_issue "$slug" "$title" "$fingerprint" "$summary" "$verification" "$manifest_rel" "$repo_path" "$dockerfile_rel" || return 1
	if [[ "$fingerprint" == upstream-* ]]; then
		_cloudron_monitor_issue_exists "$slug" "$fingerprint" || return 1
		_cloudron_monitor_supersede_upstream "$slug" "$fingerprint" "$_CLOUDRON_MONITOR_ISSUE_NUMBER" || return 1
	fi
	return 0
}

# Commit mode: follow a branch head for upstreams that publish no releases or
# tags. The manifest upstreamVersion is a hex SHA prefix (>= 7 characters).
_cloudron_monitor_commit_entry() {
	local entry="$1" apply="$2" slug="$3" upstream_slug="$4" package_title="$5"
	local remote_commit_sha="$6" remote_manifest="$7" manifest_rel="$8" repo_path="$9"
	local current_version="" branch="" head_json="" head_sha="" head_date="" head_msg=""
	current_version=$(jq -r '.upstreamVersion // empty' <<<"$remote_manifest") || return 1
	[[ "$current_version" =~ ^[0-9a-fA-F]{7,40}$ ]] ||
		_cloudron_monitor_error "upstreamVersion for $slug must be a hex commit SHA prefix of at least 7 characters when upstream_source is commits." || return 1
	branch=$(jq -r '.cloudron_package.upstream_branch // empty' <<<"$entry") || return 1
	if [[ -z "$branch" ]]; then
		head_json=$(gh api "/repos/${upstream_slug}") ||
			_cloudron_monitor_error "Could not resolve the default branch for $upstream_slug." || return 1
		branch=$(jq -r '.default_branch // empty' <<<"$head_json") || return 1
	fi
	[[ "$branch" =~ ^[A-Za-z0-9._][A-Za-z0-9._/-]*$ && "$branch" != *..* ]] ||
		_cloudron_monitor_error "Invalid upstream branch for $upstream_slug." || return 1
	head_json=$(gh api "/repos/${upstream_slug}/commits/${branch}") ||
		_cloudron_monitor_error "Could not read the ${branch} head commit for $upstream_slug." || return 1
	head_sha=$(jq -er --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" '.sha | select(type == $string_type and test("^[0-9a-fA-F]{40}$"))' <<<"$head_json") ||
		_cloudron_monitor_error "Upstream head SHA is invalid for $upstream_slug." || return 1
	head_sha=$(printf '%s' "$head_sha" | tr 'A-F' 'a-f')
	current_version=$(printf '%s' "$current_version" | tr 'A-F' 'a-f')
	[[ "$head_sha" != "$current_version"* ]] || return 0
	head_date=$(jq -r '.commit.committer.date // .commit.author.date // "unknown date"' <<<"$head_json") || return 1
	head_msg=$(jq -r '.commit.message // "" | split("\n")[0]' <<<"$head_json") || return 1
	local fingerprint="upstream-commit-${head_sha}"
	local title="${package_title} upstream commit ${head_sha:0:7} is available"
	local summary="" verification=""
	# shellcheck disable=SC2016 # literal Markdown backticks
	printf -v summary 'Upstream `%s` branch `%s` head is `%s` (%s): %s. Remote default-branch manifest commit `%s` records `%s`.' \
		"$upstream_slug" "$branch" "$head_sha" "$head_date" "$head_msg" "$remote_commit_sha" "$current_version"
	printf -v verification "Run \`cloudron-package-helper.sh preflight-release v<package-version>\` after updating and testing the package."
	_cloudron_monitor_apply_finding "$apply" "$slug" "$title" "$fingerprint" "$summary" "$verification" "$manifest_rel" "$repo_path"
	return $?
}

# Preserve an unresolved outage across successive releases. The release age is
# an immediate fallback on first observation; a newer release must not restart
# an already running deadline. Clear only on positive proof or a caught-up package.
_cloudron_monitor_image_wait() {
	local entry="$1" ready_rc="$2" key="" first="" now="" state_file=""
	local state_dir="${HOME}/.aidevops/cache/cloudron-image-waits"
	key=$(jq -c '[.slug, .cloudron_package.upstream_slug, .cloudron_package.upstream_image]' <<<"$entry" | cksum | awk '{print $1}') || return 1
	state_file="${state_dir}/${key}"
	_CLOUDRON_MONITOR_IMAGE_WAIT_FINGERPRINT=""
	if [[ "$ready_rc" -eq 0 ]]; then
		rm -f "$state_file" || return 1
		return 0
	fi
	[[ "$ready_rc" -eq 3 || "$ready_rc" -eq 4 ]] || return "$ready_rc"
	now=$(date +%s) || return 1
	mkdir -p "$state_dir" || return 1
	if [[ ! -f "$state_file" ]]; then
		# Noclobber protects the earliest observation from overlapping scans.
		( set -C; printf '%s\n' "$now" >"$state_file" ) 2>/dev/null || [[ -f "$state_file" ]] || return 1
	fi
	read -r first <"$state_file" || return 1
	[[ "$first" =~ ^[1-9][0-9]{0,11}$ ]] || _cloudron_monitor_error "Invalid image wait timestamp." || return 1
	_CLOUDRON_MONITOR_IMAGE_WAIT_FINGERPRINT="image-wait-${key}-${first}"
	[[ "$ready_rc" -ne 4 && $((now - first)) -lt 172800 ]] || return 4
	return 3
}

_cloudron_monitor_primary_entry() {
	local entry="$1"
	local apply="$2"
	local slug=""
	local repo_path=""
	local manifest_rel=""
	local upstream_slug=""
	local monitor_enabled=""
	local tag_prefixes=""
	local upstream_source=""
	slug=$(jq -r '.slug // empty' <<<"$entry")
	repo_path=$(jq -r '.path // empty' <<<"$entry")
	manifest_rel=$(jq -r --arg manifest "$_CLOUDRON_MONITOR_DEFAULT_MANIFEST" '.cloudron_package.manifest // $manifest' <<<"$entry")
	upstream_slug=$(jq -r '.cloudron_package.upstream_slug // empty' <<<"$entry")
	monitor_enabled=$(jq -r 'if (.cloudron_package.monitor_upstream | type) == "boolean" then .cloudron_package.monitor_upstream else ((.cloudron_package.upstream_slug // "") != "") end' <<<"$entry")
	[[ "$monitor_enabled" == true ]] || return 0
	upstream_source=$(jq -r '.cloudron_package.upstream_source // "releases"' <<<"$entry") || return 1
	[[ "$upstream_source" == releases || "$upstream_source" == "$_CLOUDRON_MONITOR_SOURCE_TAGS" || "$upstream_source" == "$_CLOUDRON_MONITOR_SOURCE_COMMITS" ]] || _cloudron_monitor_error "cloudron_package.upstream_source for $slug must be releases, tags or commits." || return 1
	[[ "$slug" == */* && "$upstream_slug" == */* ]] || _cloudron_monitor_error "Cloudron upstream monitoring requires target and upstream slugs." || return 1
	[[ "$manifest_rel" != /* && "$manifest_rel" != *..* ]] || _cloudron_monitor_error "Unsafe manifest path configured for $slug." || return 1
	repo_path="${repo_path/#\~/$HOME}"
	local remote_manifest_result=""
	local remote_commit_sha=""
	local remote_manifest=""
	remote_manifest_result=$(_cloudron_monitor_fetch_remote_manifest "$slug" "$manifest_rel") || return $?
	remote_commit_sha="${remote_manifest_result%%$'\n'*}"
	remote_manifest="${remote_manifest_result#*$'\n'}"
	local package_title=""
	if ! package_title=$(jq -er --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" \
		'.title | select(type == $string_type and test("\\S"))' <<<"$remote_manifest"); then
		_cloudron_monitor_error "Manifest title is missing or blank for registered Cloudron package $slug." || return 1
	fi
	if [[ "$upstream_source" == "$_CLOUDRON_MONITOR_SOURCE_COMMITS" ]]; then
		_cloudron_monitor_commit_entry "$entry" "$apply" "$slug" "$upstream_slug" "$package_title" "$remote_commit_sha" "$remote_manifest" "$manifest_rel" "$repo_path"
		return $?
	fi
	tag_prefixes=$(jq -c '.cloudron_package.upstream_tag_prefixes as $prefixes | if $prefixes == null then ["v", ""] else $prefixes end' <<<"$entry") || return 1
	jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" \
		'type == $array_type and length > 0 and all(.[]; type == $string_type and all(explode[]; . >= 32 and . != 127))' <<<"$tag_prefixes" >/dev/null 2>&1 ||
		_cloudron_monitor_error "cloudron_package.upstream_tag_prefixes for $slug must be a non-empty array of strings; control characters are forbidden." || return 1
	local releases_json=""
	releases_json=$(_cloudron_monitor_fetch_releases "$upstream_slug" "$upstream_source") || return $?
	local latest_version=""
	latest_version=$(_cloudron_monitor_latest_release_version "$releases_json" "$tag_prefixes" "$upstream_slug" "$upstream_source") || return 1
	local current_version=""
	current_version=$(jq -r '.upstreamVersion // empty' <<<"$remote_manifest") || return 1
	if [[ -n "$current_version" ]] && ! _cloudron_monitor_version_newer "$latest_version" "$current_version"; then
		_cloudron_monitor_image_wait "$entry" 0 || return 1
		return 0
	fi
	local source_proof="" ready_rc=0
	if jq -e '.cloudron_package.upstream_image != null' <<<"$entry" >/dev/null; then
		source_proof=$(_cloudron_monitor_upstream_image_ready "$entry" "$upstream_slug" "$releases_json" "$tag_prefixes" "$latest_version" "$upstream_source") || ready_rc=$?
		if [[ "$ready_rc" -eq 0 || "$ready_rc" -eq 3 || "$ready_rc" -eq 4 ]]; then
			local wait_rc=0
			_cloudron_monitor_image_wait "$entry" "$ready_rc" || wait_rc=$?
			ready_rc="$wait_rc"
		fi
		[[ "$ready_rc" -ne 3 ]] || return 0
		if [[ "$ready_rc" -eq 4 ]]; then
			_cloudron_monitor_apply_finding "$apply" "$slug" "${package_title} upstream v${latest_version} image qualification is overdue" \
				"$_CLOUDRON_MONITOR_IMAGE_WAIT_FINGERPRINT" \
				"Upstream ${upstream_slug} v${latest_version} is newer than the packaged version, but its configured source image remains unavailable or unqualified at least 48 hours after the release commit or the first unresolved image wait. Check upstream_image source, path-filtered builds, qualification and attestations. Do not update or publish the package without qualified source proof." \
				"Re-run cloudron-package-monitor-helper.sh upstream and verify the configured source image and provenance before proposing any package change." "$manifest_rel" "$repo_path"
			return $?
		fi
		[[ "$ready_rc" -eq 0 ]] || return "$ready_rc"
	fi
	local fingerprint="upstream-v${latest_version}"
	local title="${package_title} upstream v${latest_version} is available"
	local summary=""
	local verification=""
	printf -v summary "Upstream package \`%s\` released \`v%s\`; remote default-branch manifest commit \`%s\` records \`%s\`." \
		"$upstream_slug" "$latest_version" "$remote_commit_sha" "${current_version:-no upstreamVersion}"
	if [[ -n "$source_proof" ]]; then
		summary="${summary}

Qualified source image: \`${source_proof}\`. Use this exact source (the configured release-tree pin, or the release parent by default); do not substitute an unverified main image."
	fi
	printf -v verification "Run \`cloudron-package-helper.sh preflight-release v<package-version>\` after updating and testing the package."
	_cloudron_monitor_apply_finding "$apply" "$slug" "$title" "$fingerprint" "$summary" "$verification" "$manifest_rel" "$repo_path" "$source_proof"
	return $?
}

# Resolve "<image>:<tag>" through the approval helper's anonymous registry
# resolver, in isolation (sourcing it here would replace main and globals).
_cloudron_monitor_registry_digest() {
	local image="$1" tag="$2"
	(
		# shellcheck source=cloudron-release-approval-helper.sh
		source "${SCRIPT_DIR}/cloudron-release-approval-helper.sh"
		release_registry_digest "$image" "$tag"
	) || return 1
	return 0
}

# Print the tag of the first digest-pinned FROM reference in $1 (Dockerfile
# text) whose canonical image equals $2; empty when absent.
_cloudron_monitor_dockerfile_image_tag() {
	local dockerfile="$1" image="$2" ref="" name="" tag="" first=""
	while IFS= read -r ref; do
		[[ "$ref" == *:* ]] || continue
		name="${ref%:*}"
		tag="${ref##*:}"
		[[ "$tag" != */* ]] || continue
		first="${name%%/*}"
		case "$first" in
		*.* | *:*) ;;
		*) if [[ "$name" == */* ]]; then name="docker.io/${name}"; else name="docker.io/library/${name}"; fi ;;
		esac
		if [[ "$name" == "$image" ]]; then
			printf '%s\n' "$tag"
			return 0
		fi
	done < <(sed -nE 's/^FROM[[:space:]]+(--[^[:space:]]+[[:space:]]+)*([^[:space:]@]+)@sha256:[a-f0-9]{64}.*/\2/p' <<<"$dockerfile")
	return 0
}

# One independently versioned secondary upstream image (cloudron_package.secondary_upstreams[]).
# Emits a finding only when a newer stable release exists and the registry
# resolves its image tag to a digest.
_cloudron_monitor_secondary_one() {
	local entry="$1" secondary="$2" apply="$3" package_title="$4" remote_commit_sha="$5" manifest_rel="$6" repo_path="$7"
	local slug="" upstream_slug="" image="" source="" prefixes="" dockerfile_rel="" encoded="" dockerfile=""
	local current_tag="" current_version="" old_prefix="" releases_json="" latest_version="" digest=""
	slug=$(jq -r '.slug // empty' <<<"$entry") || return 1
	upstream_slug=$(jq -r '.upstream_slug // empty' <<<"$secondary") || return 1
	image=$(jq -r '.image // empty' <<<"$secondary") || return 1
	source=$(jq -r '.upstream_source // "releases"' <<<"$secondary") || return 1
	[[ "$upstream_slug" =~ ^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_][A-Za-z0-9_.-]*$ ]] &&
		[[ "$image" =~ ^(ghcr\.io|docker\.io)(/[a-z0-9][a-z0-9._-]*){2,4}$ ]] &&
		[[ "$source" == releases || "$source" == "$_CLOUDRON_MONITOR_SOURCE_TAGS" ]] ||
		_cloudron_monitor_error "cloudron_package.secondary_upstreams for $slug needs upstream_slug owner/repo, a docker.io or ghcr.io image, and upstream_source releases or tags." || return 1
	prefixes=$(jq -c '.upstream_tag_prefixes as $p | if $p == null then ["v", ""] else $p end' <<<"$secondary") || return 1
	jq -e --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" \
		'type == "array" and length > 0 and all(.[]; type == $string_type and all(explode[]; . >= 32 and . != 127))' <<<"$prefixes" >/dev/null 2>&1 ||
		_cloudron_monitor_error "secondary upstream_tag_prefixes for $slug must be a non-empty array of strings." || return 1
	dockerfile_rel=$(jq -r '.dockerfile // "Dockerfile"' <<<"$secondary") || return 1
	[[ "$dockerfile_rel" != /* && "$dockerfile_rel" != *..* ]] || _cloudron_monitor_error "Unsafe secondary Dockerfile path configured for $slug." || return 1
	encoded=$(gh api "/repos/${slug}/contents/${dockerfile_rel}?ref=${remote_commit_sha}" --jq '.content') ||
		_cloudron_monitor_error "Could not fetch ${dockerfile_rel} for $slug at ${remote_commit_sha}." || return 1
	dockerfile=$(printf '%s' "$encoded" | tr -d '\n' | base64 --decode 2>/dev/null) ||
		_cloudron_monitor_error "Remote ${dockerfile_rel} could not be decoded for $slug." || return 1
	current_tag=$(_cloudron_monitor_dockerfile_image_tag "$dockerfile" "$image")
	[[ -n "$current_tag" ]] || _cloudron_monitor_error "No digest-pinned FROM ${image} found in ${dockerfile_rel} for $slug." || return 1
	current_version=$(_cloudron_monitor_tag_version "$current_tag" "$prefixes") ||
		_cloudron_monitor_error "Secondary image tag ${current_tag} for $slug does not match upstream_tag_prefixes." || return 1
	old_prefix="${current_tag%"$current_version"}"
	releases_json=$(_cloudron_monitor_fetch_releases "$upstream_slug" "$source") || return $?
	latest_version=$(_cloudron_monitor_latest_release_version "$releases_json" "$prefixes" "$upstream_slug" "$source") || return 1
	_cloudron_monitor_version_newer "$latest_version" "$current_version" || return 0
	digest=$(_cloudron_monitor_registry_digest "$image" "${old_prefix}${latest_version}") || {
		printf 'WAITING %s: %s:%s has no registry digest yet.\n' "$upstream_slug" "$image" "${old_prefix}${latest_version}" >&2
		return 0
	}
	local fingerprint="secondary-upstream-${upstream_slug}-${latest_version}"
	local title="${package_title} secondary upstream ${upstream_slug} v${latest_version} is available"
	local summary="" verification=""
	# shellcheck disable=SC2016 # literal Markdown backticks
	printf -v summary 'Secondary upstream `%s` released `v%s`; image `%s:%s` resolves to `%s`. The package pins `%s:%s`. This is an independently versioned image: leave `upstreamVersion` unchanged and bump only the package patch version.' \
		"$upstream_slug" "$latest_version" "$image" "${old_prefix}${latest_version}" "$digest" "$image" "$current_tag"
	printf -v verification "Run \`cloudron-package-helper.sh preflight-release v<package-version>\` after updating and testing the secondary image bump."
	_cloudron_monitor_apply_finding "$apply" "$slug" "$title" "$fingerprint" "$summary" "$verification" "$manifest_rel" "$repo_path" "" "$dockerfile_rel"
	return $?
}

_cloudron_monitor_secondary_entries() {
	local entry="$1" apply="$2" slug="" manifest_rel="" repo_path="" result="" commit="" manifest="" title="" secondary="" rc=0 worst=0
	jq -e --arg array_type "$_CLOUDRON_MONITOR_JSON_TYPE_ARRAY" '(.cloudron_package.secondary_upstreams // []) | type == $array_type' <<<"$entry" >/dev/null ||
		_cloudron_monitor_error "cloudron_package.secondary_upstreams must be an array." || return 1
	jq -e '(.cloudron_package.secondary_upstreams // []) | length > 0' <<<"$entry" >/dev/null || return 0
	slug=$(jq -r '.slug // empty' <<<"$entry") || return 1
	jq -e '[.cloudron_package.secondary_upstreams[].upstream_slug | ascii_downcase?] | length == (unique | length)' <<<"$entry" >/dev/null ||
		_cloudron_monitor_error "cloudron_package.secondary_upstreams for $slug must not repeat an upstream_slug (findings are deduplicated per upstream release)." || return 1
	manifest_rel=$(jq -r --arg manifest "$_CLOUDRON_MONITOR_DEFAULT_MANIFEST" '.cloudron_package.manifest // $manifest' <<<"$entry") || return 1
	repo_path=$(jq -r '.path // empty' <<<"$entry") || return 1
	repo_path="${repo_path/#\~/$HOME}"
	[[ "$slug" == */* && "$manifest_rel" != /* && "$manifest_rel" != *..* ]] || _cloudron_monitor_error "Invalid secondary monitor configuration for $slug." || return 1
	result=$(_cloudron_monitor_fetch_remote_manifest "$slug" "$manifest_rel") || return $?
	commit=$(printf '%s\n' "$result" | sed -n 1p)
	manifest=$(printf '%s\n' "$result" | awk 'NR > 1 { print }')
	title=$(jq -er --arg string_type "$_CLOUDRON_MONITOR_JSON_TYPE_STRING" '.title | select(type == $string_type and test("\\S"))' <<<"$manifest") ||
		_cloudron_monitor_error "Manifest title is missing or blank for registered Cloudron package $slug." || return 1
	while IFS= read -r secondary; do
		rc=0
		_cloudron_monitor_secondary_one "$entry" "$secondary" "$apply" "$title" "$commit" "$manifest_rel" "$repo_path" || rc=$?
		[[ "$rc" -ne 75 ]] || return 75
		[[ "$rc" -eq 0 ]] || worst="$rc"
	done < <(jq -c '.cloudron_package.secondary_upstreams[]' <<<"$entry")
	return "$worst"
}

_cloudron_monitor_upstream_entry() {
	local entry="$1" apply="$2" rc=0 monitor_enabled=""
	monitor_enabled=$(jq -r '.cloudron_package.monitor_upstream != false' <<<"$entry") || return 1
	[[ "$monitor_enabled" == true ]] || return 0
	_cloudron_monitor_primary_entry "$entry" "$apply" || rc=$?
	[[ "$rc" -ne 75 ]] || return 75
	_cloudron_monitor_secondary_entries "$entry" "$apply" || rc=$?
	return "$rc"
}

_cloudron_monitor_decode_base64() {
	local encoded="$1"
	printf '%s' "$encoded" | tr -d '\r\n' | base64 -D 2>/dev/null ||
		printf '%s' "$encoded" | tr -d '\r\n' | base64 --decode 2>/dev/null
	return $?
}

# Fetch Dockerfile (or Dockerfile.cloudron fallback on 404) at the exact remote
# default-branch commit into $3. Returns 0 + prints filename, 2 when neither
# file exists remotely, or 1 on API/decode failure (fail closed).
_cloudron_monitor_fetch_remote_dockerfile() {
	local slug="$1" commit_sha="$2" snapshot_dir="$3"
	local candidate="" encoded="" err_file="" err_text="" rc=0
	err_file=$(mktemp) || return 1
	for candidate in Dockerfile Dockerfile.cloudron; do
		rc=0
		encoded=$(gh api "/repos/${slug}/contents/${candidate}?ref=${commit_sha}" --jq '.content' 2>"$err_file") || rc=$?
		if [[ "$rc" -eq 0 && -n "$encoded" ]]; then
			if _cloudron_monitor_decode_base64 "$encoded" >"${snapshot_dir}/${candidate}"; then
				rm -f "$err_file"
				printf '%s\n' "$candidate"
				return 0
			fi
			rm -f "$err_file"
			_cloudron_monitor_error "Remote ${candidate} content could not be decoded for ${slug}." || return 1
		fi
		err_text=$(<"$err_file")
		if [[ "$err_text" == *"404"* || "$err_text" == *"Not Found"* ]]; then
			continue
		fi
		rm -f "$err_file"
		_cloudron_monitor_error "Could not fetch remote ${candidate} for ${slug} at ${commit_sha}." || return 1
	done
	rm -f "$err_file"
	return 2
}

# GH#43532: audit the remote default branch at a captured commit SHA instead of
# the read-only local canonical checkout, which stays behind origin/main until
# explicitly synchronized and caused false-positive compatibility issues.
_cloudron_monitor_compatibility_entry() {
	local entry="$1"
	local apply="$2"
	local slug=""
	local repo_path=""
	local manifest_rel=""
	local monitor_enabled=""
	slug=$(jq -r '.slug // empty' <<<"$entry")
	repo_path=$(jq -r '.path // empty' <<<"$entry")
	manifest_rel=$(jq -r --arg manifest "$_CLOUDRON_MONITOR_DEFAULT_MANIFEST" '.cloudron_package.manifest // $manifest' <<<"$entry")
	monitor_enabled=$(jq -r 'if (.cloudron_package.monitor_compatibility | type) == "boolean" then .cloudron_package.monitor_compatibility else true end' <<<"$entry")
	[[ "$monitor_enabled" == true ]] || return 0
	[[ "$slug" == */* ]] || _cloudron_monitor_error "Cloudron compatibility monitoring requires a target slug." || return 1
	[[ "$manifest_rel" != /* && "$manifest_rel" != *..* ]] || _cloudron_monitor_error "Unsafe manifest path configured for $slug." || return 1
	repo_path="${repo_path/#\~/$HOME}"
	local remote_manifest_result="" remote_commit_sha="" remote_manifest=""
	remote_manifest_result=$(_cloudron_monitor_fetch_remote_manifest "$slug" "$manifest_rel") || return $?
	remote_commit_sha="${remote_manifest_result%%$'\n'*}"
	remote_manifest="${remote_manifest_result#*$'\n'}"
	local snapshot_dir="" dockerfile_rel="" fetch_rc=0 findings="" find_rc=0
	snapshot_dir=$(mktemp -d) || return 1
	mkdir -p "$(dirname "${snapshot_dir}/${manifest_rel}")" || {
		rm -rf "$snapshot_dir"
		return 1
	}
	printf '%s\n' "$remote_manifest" >"${snapshot_dir}/${manifest_rel}" || {
		rm -rf "$snapshot_dir"
		return 1
	}
	dockerfile_rel=$(_cloudron_monitor_fetch_remote_dockerfile "$slug" "$remote_commit_sha" "$snapshot_dir") || fetch_rc=$?
	if [[ "$fetch_rc" -ne 0 && "$fetch_rc" -ne 2 ]]; then
		rm -rf "$snapshot_dir"
		return "$fetch_rc"
	fi
	findings=$(cloudron_package_compatibility_findings "$snapshot_dir" "$manifest_rel") || find_rc=$?
	rm -rf "$snapshot_dir"
	[[ "$find_rc" -ne 0 ]] || return 0
	[[ -n "$findings" ]] || return 1
	local checksum=""
	checksum=$(printf '%s\n' "$findings" | cksum | awk '{ print $1 }')
	local fingerprint="compatibility-${checksum}"
	local title="Cloudron package compatibility audit found actionable drift"
	local summary=""
	local verification=""
	# shellcheck disable=SC2016 # literal Markdown backticks
	printf -v summary 'The weekly compatibility audit at remote default-branch commit `%s` reported:\n\n%s' "$remote_commit_sha" "$findings"
	printf -v verification "Run \`cloudron-package-helper.sh check-compatibility\` and the package-specific test suite."
	_cloudron_monitor_apply_finding "$apply" "$slug" "$title" "$fingerprint" "$summary" "$verification" "$manifest_rel" "$repo_path" "" "$dockerfile_rel"
	return $?
}

# Reuse the existing publication authority, never infer it from registry metadata.
# A successful dispatch leaves a per-version receipt; failed dispatches may retry.
_cloudron_monitor_publication_secret() {
	local entry="$1" slug="" enabled="" secrets="" pat_rc=0
	slug=$(jq -er '.slug | select(test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$entry") || return 1
	enabled=$(gh api "/repos/${slug}/actions/variables" --paginate --jq '.variables[] | select(.name == "CLOUDRON_PUBLICATION_ENABLED") | .value') || return 1
	[[ "$enabled" == true ]] || return 0
	# The job token publishes unless rules on main block its direct push.
	cloudron_publication_pat_required "$slug" || pat_rc=$?
	[[ "$pat_rc" -ne 1 ]] || return 0
	[[ "$pat_rc" -ne 2 ]] || _cloudron_monitor_error "Could not read branch rules for main in $slug." || return 1
	secrets=$(gh secret list --repo "$slug" --json name) || _cloudron_monitor_error "Could not verify CLOUDRON_RELEASE_PAT in $slug." || return 1
	if ! jq -e 'any(.[]; .name == "CLOUDRON_RELEASE_PAT")' <<<"$secrets" >/dev/null; then
		printf 'FINDING %s: missing CLOUDRON_RELEASE_PAT, which main branch rules (required PRs or checks) need for the catalog push; publication blocked. Relax those rules or configure a fine-grained PAT with Contents write access; see cloudron-app-publishing-skill.md.\n' "$slug"
		return 3
	fi
	return 0
}

_cloudron_monitor_reconcile_entry() {
	local entry="$1" apply="$2" slug="" enabled="" repository="" remote="" sha="" version="" catalog="" runs=""
	local state_dir="${HOME}/.aidevops/cache/cloudron-catalog-reconcile" receipt=""
	slug=$(jq -er '.slug | select(test("^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"))' <<<"$entry") || return 1
	enabled=$(gh api "/repos/${slug}/actions/variables" --paginate --jq '.variables[] | select(.name == "CLOUDRON_PUBLICATION_ENABLED") | .value') || return 1
	[[ "$enabled" == true ]] || return 0
	repository=$(gh api "/repos/${slug}") || return 1
	[[ "$(jq -r '.default_branch' <<<"$repository")" == main ]] || return 0
	remote=$(_cloudron_monitor_fetch_remote_manifest "$slug" "$_CLOUDRON_MONITOR_DEFAULT_MANIFEST") || return $?
	sha="${remote%%$'\n'*}"
	version=$(jq -er '.version' <<<"${remote#*$'\n'}") || return 1
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	catalog=$(gh api "/repos/${slug}/contents/CloudronVersions.json?ref=${sha}" --jq '.content | @base64d') || return 1
	jq -e --arg object_type "$_CLOUDRON_MONITOR_JSON_TYPE_OBJECT" '.versions | type == $object_type' <<<"$catalog" >/dev/null || return 1
	if jq -e --arg version "$version" '.versions | has($version)' <<<"$catalog" >/dev/null; then
		return 0
	fi
	runs=$(gh api "/repos/${slug}/actions/workflows/cloudron-catalog-publish.yml/runs?branch=main&per_page=100" --paginate --jq '[.workflow_runs[] | select(.status != "completed")] | length') || return 1
	# Each paginated count must be zero, including queued/waiting/requested runs.
	[[ -n "$runs" && "${runs//[$'\n'0]/}" == "" ]] || return 0
	printf 'FINDING %s: manifest v%s is absent from the publication catalog.\n' "$slug" "$version"
	[[ "$apply" == true ]] || return 0
	_cloudron_monitor_has_authority "$slug" || return 1
	mkdir -p "$state_dir/${slug%/*}" || return 1
	receipt="$state_dir/${slug}-v${version}"
	if ! mkdir "$receipt" 2>/dev/null; then
		[[ -d "$receipt" ]] || return 1
		return 0
	fi
	# aidevops:trust-boundary — dispatch only the enabled main publication path.
	if ! gh workflow run cloudron-catalog-publish.yml --repo "$slug" --ref main; then
		rmdir "$receipt"
		return 1
	fi
	printf 'Dispatched catalog reconciliation for %s v%s.\n' "$slug" "$version"
	return 0
}

_cloudron_monitor_worker_reserve_allows() {
	local mode="${1:-monitor}"
	[[ "${AIDEVOPS_IGNORE_WORKER_RESERVE:-0}" == "1" ]] && return 0
	(
		if ! declare -F pulse_rest_core_priority_snapshot >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" ]]; then
			# shellcheck source=./pulse-rate-limit-circuit-breaker.sh
			# shellcheck disable=SC1091  # sibling helper resolved at runtime
			source "${SCRIPT_DIR}/pulse-rate-limit-circuit-breaker.sh" || true
		fi
		if ! declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1 && [[ -f "${SCRIPT_DIR}/shared-gh-budget-policy.sh" ]]; then
			# shellcheck source=./shared-gh-budget-policy.sh
			# shellcheck disable=SC1091  # sibling helper resolved at runtime
			source "${SCRIPT_DIR}/shared-gh-budget-policy.sh" || true
		fi
		if declare -F gh_budget_worker_reserve_allows >/dev/null 2>&1; then
			gh_budget_worker_reserve_allows || exit 1
		fi
		exit 0
	) || {
		printf '[cloudron-package-monitor] Deferring %s scan: REST-core worker reserve active\n' "$mode" >&2
		return 1
	}
	return 0
}

_cloudron_monitor_run() {
	local mode="$1"
	local apply="$2"
	local failures=0
	local entry=""
	local entry_rc=0
	local secret_rc=0
	_cloudron_monitor_worker_reserve_allows "$mode" || return 0
	while IFS= read -r entry; do
		_cloudron_monitor_worker_reserve_allows "$mode" || break
		entry_rc=0
		secret_rc=0
		_cloudron_monitor_publication_secret "$entry" || secret_rc=$?
		# One finding per repository per scan, in either mode. Never dispatch a
		# reconciliation with a missing or unverified publication credential.
		[[ "$secret_rc" -ne 75 ]] || return 75
		if [[ "$secret_rc" -ne 0 && "$secret_rc" -ne 3 ]]; then
			failures=$((failures + 1))
		fi
		if [[ "$mode" == "upstream" ]]; then
			if [[ "$secret_rc" -eq 0 ]]; then
				_cloudron_monitor_reconcile_entry "$entry" "$apply" || entry_rc=$?
			fi
			[[ "$entry_rc" -eq 0 ]] || failures=$((failures + 1))
			[[ "$entry_rc" -ne 75 ]] || return 75
			entry_rc=0
			_cloudron_monitor_upstream_entry "$entry" "$apply" || entry_rc=$?
		else
			_cloudron_monitor_compatibility_entry "$entry" "$apply" || entry_rc=$?
		fi
		if [[ "$entry_rc" -eq 75 ]]; then
			return 75
		fi
		[[ "$entry_rc" -eq 0 ]] || failures=$((failures + 1))
	done < <(jq -c '.initialized_repos[] | select(.maintenance != false and .app_type == "cloudron-package")' "$REPOS_FILE")
	[[ "$failures" -eq 0 ]] || return 1
	return 0
}

# Report-only onboarding audit for one registry entry. Prints one SETUP line per
# gap and returns 3 when any were printed, 1 when the label check failed.
_cloudron_monitor_setup_entry() {
	local entry="$1"
	local slug="" repo_path="" gaps=0 failed=0
	slug=$(jq -r '.slug // empty' <<<"$entry")
	repo_path=$(jq -r '.path // empty' <<<"$entry")
	repo_path="${repo_path/#\~/$HOME}"
	local manifest_rel=""
	manifest_rel=$(jq -r --arg manifest "$_CLOUDRON_MONITOR_DEFAULT_MANIFEST" '.cloudron_package.manifest // $manifest' <<<"$entry")
	[[ "$manifest_rel" != /* && "$manifest_rel" != *..* ]] || return 0
	[[ -n "$repo_path" && -f "${repo_path}/${manifest_rel}" ]] || return 0
	if [[ "$(jq -r '.app_type // empty' <<<"$entry")" != "cloudron-package" ]]; then
		printf 'SETUP %s: app_type is not cloudron-package; fix: aidevops init (in a linked worktree)\n' "$slug"
		gaps=$((gaps + 1))
	fi
	if [[ ! -f "${repo_path}/.aidevops.json" ]]; then
		printf 'SETUP %s: missing .aidevops.json; fix: aidevops init\n' "$slug"
		gaps=$((gaps + 1))
	fi
	if [[ "$(jq -r '.maintenance' <<<"$entry")" == "false" ]]; then
		printf 'SETUP %s: maintenance is off; fix: aidevops repos maintenance on %s\n' "$slug" "$slug"
		gaps=$((gaps + 1))
	fi
	if [[ "$(jq -r '.pulse' <<<"$entry")" != "true" ]]; then
		printf 'SETUP %s: pulse is off; fix: aidevops repos pulse on %s\n' "$slug" "$slug"
		gaps=$((gaps + 1))
	fi
	if [[ -z "$(jq -r '.cloudron_package.upstream_slug // empty' <<<"$entry")" ]]; then
		printf 'SETUP %s: cloudron_package.upstream_slug is not set; fix: set cloudron_package.upstream_slug (reference/repos-json-fields.md)\n' "$slug"
		gaps=$((gaps + 1))
	fi
	if [[ "$(jq -r '.cloudron_package.monitor_upstream' <<<"$entry")" == "false" ]]; then
		printf 'SETUP %s: cloudron_package.monitor_upstream is false; fix: set cloudron_package.monitor_upstream to true (reference/repos-json-fields.md)\n' "$slug"
		gaps=$((gaps + 1))
	fi
	local label_out="" label_rc=0
	label_out=$(gh api "repos/${slug}/labels/auto-dispatch" 2>&1) || label_rc=$?
	if [[ "$label_rc" -ne 0 ]]; then
		if [[ "$label_out" == *"404"* || "$label_out" == *"Not Found"* ]]; then
			printf 'SETUP %s: auto-dispatch label is missing; fix: label-sync-helper.sh sync --repo %s\n' "$slug" "$slug"
			gaps=$((gaps + 1))
		else
			printf 'SETUP %s: could not verify labels\n' "$slug"
			failed=1
		fi
	fi
	[[ "$failed" -eq 0 ]] || return 1
	[[ "$gaps" -eq 0 ]] || return 3
	return 0
}

# Gaps alone return 0 so the weekly routine is not marked failed.
_cloudron_monitor_setup_run() {
	local failures=0 entry="" entry_rc=0
	_cloudron_monitor_worker_reserve_allows "setup" || return 0
	while IFS= read -r entry; do
		_cloudron_monitor_worker_reserve_allows "setup" || break
		entry_rc=0
		_cloudron_monitor_setup_entry "$entry" || entry_rc=$?
		[[ "$entry_rc" -eq 0 || "$entry_rc" -eq 3 ]] || failures=$((failures + 1))
	done < <(jq -c '.initialized_repos[] | select((.local_only // false) != true and (.slug // "") != "")' "$REPOS_FILE")
	[[ "$failures" -eq 0 ]] || return 1
	return 0
}

show_help() {
	cat <<'HELP'
Cloudron Package Monitor

Usage:
  cloudron-package-monitor-helper.sh upstream [--apply]
  cloudron-package-monitor-helper.sh compatibility [--apply]
  cloudron-package-monitor-helper.sh setup

The setup audit (also run first by compatibility) is report-only: it prints
SETUP lines for onboarding gaps in manifest-bearing registered repositories.

Without --apply, findings are reported without creating issues. With --apply,
deduplicated issues are created in each registered package repository after an
ADMIN/MAINTAIN permission check. The daily upstream check also reports enabled
main versions missing from the catalog; --apply dispatches the existing catalog
workflow once per version when no run is active. No package source is changed.
HELP
	return 0
}

main() {
	local mode="${1:-help}"
	local apply=false
	[[ "${2:-}" == "--apply" ]] && apply=true
	case "$mode" in
	upstream | compatibility)
		_cloudron_monitor_require_tools || return 1
		if [[ "$mode" == "compatibility" ]]; then
			local setup_rc=0
			_cloudron_monitor_setup_run || setup_rc=$?
			[[ "$setup_rc" -eq 0 ]] || _cloudron_monitor_error "Setup audit could not verify every repository." || true
		fi
		_cloudron_monitor_run "$mode" "$apply"
		;;
	setup)
		_cloudron_monitor_require_tools || return 1
		_cloudron_monitor_setup_run
		;;
	help | --help | -h)
		show_help
		;;
	*)
		_cloudron_monitor_error "Unknown command: $mode" || true
		show_help
		return 1
		;;
	esac
	return $?
}

main "$@"
