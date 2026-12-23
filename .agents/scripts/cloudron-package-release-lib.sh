#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Release preparation and validation primitives for managed Cloudron packages.

[[ -n "${_CLOUDRON_PACKAGE_RELEASE_LIB_LOADED:-}" ]] && return 0
_CLOUDRON_PACKAGE_RELEASE_LIB_LOADED=1

# shellcheck source=portable-stat.sh
source "${BASH_SOURCE[0]%/*}/portable-stat.sh"

CLOUDRON_PINNED_BASE_IMAGE="cloudron/base:6.0.2@sha256:3b2c72e405f6e04abd52d22fc285e08710df9e6bdaef3c1850b0c27f00d5bc7b"
CLOUDRON_PREVIOUS_BASE_IMAGE="cloudron/base:6.0.1@sha256:7b1e729960c3ca312d26e886917ba89483241bba0219ff292858e10d9d5768ee"
CLOUDRON_LEGACY_BASE_IMAGE="cloudron/base:5.1.0@sha256:1c0666c9abe9e2090d33686826d4e97769b799124573118d41e0d7485135748e"
CLOUDRON_PINNED_NODE_IMAGE="cloudron/node-base:24-20260920@sha256:d984683ec59bf2379130bf41cf3c2b6bc0453f327297d7183525cb05424e7b34"
CLOUDRON_PINNED_PHP85_IMAGE="cloudron/php-base:8.5-20260920@sha256:a59a4334fbf50ebfdf8f6cc5527e099e4586349a1aefc546e85f7401ea366d65"
CLOUDRON_PINNED_PHP84_IMAGE="cloudron/php-base:8.4-20260920@sha256:e9352b5fba7ad0a231b8a9e454034400a3a34a7fe1800425f634d32ffcae4a52"

_cloudron_release_error() {
	local message="$1"
	printf 'ERROR: %s\n' "$message" >&2
	return 1
}

# The managed catalog workflow pushes its catalog commit and tag with the
# per-run job token. CLOUDRON_RELEASE_PAT is needed only when rules on main
# block a direct push by that token (required PRs, status checks, deployments
# or restricted updates). Returns 0 = PAT required, 1 = not required,
# 2 = rules could not be read. Classic branch protection is not inspected.
cloudron_publication_pat_required() {
	local slug="$1" rules=""
	rules=$(gh api "repos/${slug}/rules/branches/main") || return 2
	jq -e 'type == "array"' <<<"$rules" >/dev/null 2>&1 || return 2
	if jq -e 'any(.[]; .type == "pull_request" or .type == "required_status_checks" or .type == "required_deployments" or .type == "update")' <<<"$rules" >/dev/null; then
		return 0
	fi
	return 1
}

cloudron_package_is_semver() {
	local version="$1"
	[[ "$version" =~ ^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]
	return $?
}

_cloudron_release_preserve_mode() {
	local source_file="$1"
	local target_file="$2"
	local mode=""
	mode=$(_file_perms "$source_file" 2>/dev/null || true)
	if [[ -n "$mode" ]]; then
		chmod "$mode" "$target_file" || return 1
	fi
	return 0
}

_cloudron_release_cleanup() {
	local file_path=""
	for file_path in "$@"; do
		[[ -z "$file_path" ]] || rm -f "$file_path"
	done
	return 0
}

_cloudron_release_dockerfile() {
	local repo_path="$1"
	if [[ -f "${repo_path}/Dockerfile" ]]; then
		printf '%s\n' "${repo_path}/Dockerfile"
		return 0
	fi
	if [[ -f "${repo_path}/Dockerfile.cloudron" ]]; then
		printf '%s\n' "${repo_path}/Dockerfile.cloudron"
		return 0
	fi
	return 1
}

# Print "<line>TAB<image>" for each external FROM source (skips flags, internal stage refs, scratch).
_cloudron_release_from_sources() {
	local dockerfile="$1"
	awk '
		toupper($(1)) == "FROM" {
			i = 2
			while (i <= NF && $i ~ /^--/) i++
			image = (i <= NF ? $i : "<missing>")
			key = tolower(image)
			if (!(key in stages) && key != "scratch") print NR "\t" image
			if (i + 2 <= NF && toupper($(i + 1)) == "AS") stages[tolower($(i + 2))] = 1
		}
	' "$dockerfile"
	return 0
}

# Classify one Docker source. Returns 0 available, 1 definitively unavailable,
# 2 indeterminate (no docker, network error, timeout, rate limit).
_cloudron_release_inspect_source() {
	local image="$1"
	local output=""
	command -v docker >/dev/null 2>&1 || return 2
	[[ "$image" != *'$'* ]] || return 2
	if command -v timeout >/dev/null 2>&1; then
		output=$(timeout 60 docker manifest inspect "$image" 2>&1 >/dev/null) && return 0
	else
		output=$(docker manifest inspect "$image" 2>&1 >/dev/null) && return 0
	fi
	if printf '%s\n' "$output" | grep -Eiq 'toomanyrequests|rate limit|timeout|timed out|temporar|connection|network|no such host'; then
		return 2
	fi
	if printf '%s\n' "$output" | grep -Eiq 'no such manifest|manifest unknown|name unknown|denied|unauthorized'; then
		return 1
	fi
	return 2
}

# Print findings for definitively unavailable pinned Docker sources; indeterminate
# results become stderr warnings only. Returns 1 when any finding was printed.
cloudron_package_unavailable_sources() {
	local dockerfile="$1"
	local line=""
	local image=""
	local rc=0
	local found=0
	while IFS=$'\t' read -r line image; do
		[[ -n "$image" ]] || continue
		rc=0
		_cloudron_release_inspect_source "$image" || rc=$?
		case "$rc" in
		1)
			printf '%s\n' "- Pinned Docker source is unavailable: ${image} (Dockerfile line ${line}); replace it with an available source."
			found=1
			;;
		2) printf 'Warning: could not verify Docker source %s (Dockerfile line %s).\n' "$image" "$line" >&2 ;;
		esac
	done < <(_cloudron_release_from_sources "$dockerfile")
	[[ "$found" -eq 0 ]] && return 0
	return 1
}

# Detect cloudron/base:6.0.x stages that run apt-get update before removing the
# expired packages.redis.io APT source or refreshing its signing keyring (GH#43145).
_cloudron_release_redis_apt_finding() {
	local dockerfile="$1"
	if awk '
		function check_run(cmd,    apt_pos, fix_pos) {
			if (!in_base60 || redis_handled) return
			apt_pos = match(cmd, /(^|[ \t;&|("'"'"'])apt-get([ \t]+(-[A-Za-z0-9=_-]+|[A-Za-z0-9_.:\/-]+=[A-Za-z0-9_.:\/-]+))*[ \t]+update([ \t;&|)"'"'"']|$)/)
			fix_pos = match(cmd, /((rm|mv|unlink)[ \t]+[^;&|]*|>[ \t]*)\/etc\/apt\/sources\.list\.d\/(redis\.list|redis\.\*|\*)|\/usr\/share\/keyrings\/redis-archive-keyring\.gpg/)
			if (fix_pos > 0 && (apt_pos == 0 || fix_pos < apt_pos)) {
				redis_handled = 1
				if (current_stage != "") stage_handled[current_stage] = 1
				return
			}
			if (apt_pos > 0) {
				found = 1
			}
		}
		function process_instruction(instr,    n, parts, i, image, key, alias_name) {
			sub(/^[ \t]+/, "", instr)
			if (instr == "") return
			n = split(instr, parts, /[ \t]+/)
			if (parts[1] ~ /^[Ff][Rr][Oo][Mm]$/) {
				i = 2
				while (i <= n && parts[i] ~ /^--/) i++
				image = (i <= n ? parts[i] : "")
				key = tolower(image)
				if (key in stage_base60) {
					in_base60 = stage_base60[key]
					redis_handled = stage_handled[key]
				} else {
					sub(/^docker\.io\//, "", key)
					in_base60 = (key ~ /^cloudron\/base:6\.0\./ ? 1 : 0)
					redis_handled = 0
				}
				current_stage = ""
				if (i + 2 <= n && toupper(parts[i + 1]) == "AS") {
					alias_name = tolower(parts[i + 2])
					current_stage = alias_name
					stage_base60[alias_name] = in_base60
					stage_handled[alias_name] = redis_handled
				}
				return
			}
			if (parts[1] ~ /^[Rr][Uu][Nn]$/) {
				sub(/^[Rr][Uu][Nn][ \t]+/, "", instr)
				check_run(instr)
			}
		}
		{
			line = $0
			sub(/\r$/, "", line)
			if (line ~ /^[ \t]*#/) next
			if (buf != "") {
				sub(/^[ \t]+/, "", line)
				buf = buf " " line
			} else {
				buf = line
			}
			if (buf ~ /\\[ \t]*$/) {
				sub(/\\[ \t]*$/, "", buf)
				next
			}
			process_instruction(buf)
			buf = ""
		}
		END {
			if (buf != "") process_instruction(buf)
			exit(found ? 0 : 1)
		}
	' "$dockerfile"; then
		printf '%s\n' "- Dockerfile uses cloudron/base:6.0.x and runs apt-get update without removing /etc/apt/sources.list.d/redis.list (or refreshing /usr/share/keyrings/redis-archive-keyring.gpg), which fails with NO_PUBKEY 1DAFBC586C45B649; open a non-release Dockerfile fix PR to run \`rm -f /etc/apt/sources.list.d/redis.list\` before \`apt-get update\` or drop redundant \`apt-get\` calls (cloudron-app-packaging.md, GH#43145)."
		return 1
	fi
	return 0
}

# Print actionable compatibility findings and return non-zero when any exist.
# The release policy permits the exact legacy pin; audits still report its upgrade.
cloudron_package_compatibility_findings() {
	local repo_path="${1:-.}"
	local manifest_rel="${2:-CloudronManifest.json}"
	local policy="${3:-audit}"
	local manifest_path="${repo_path}/${manifest_rel}"
	local findings=0

	if ! command -v jq >/dev/null 2>&1; then
		printf '%s\n' '- jq is required to validate CloudronManifest.json.'
		return 1
	fi
	if [[ ! -f "$manifest_path" ]]; then
		printf '%s\n' "- ${manifest_rel} is missing."
		return 1
	fi
	if ! jq empty "$manifest_path" >/dev/null 2>&1; then
		printf '%s\n' "- ${manifest_rel} is not valid JSON."
		return 1
	fi
	if ! jq -e '
		def nonempty_string: type == "string" and length > 0;
		type == "object" and
		(.id | nonempty_string) and
		(.title | nonempty_string) and
		(.version | nonempty_string) and
		(.healthCheckPath | nonempty_string) and
		(.httpPort | type == "number" and . > 0) and
		(.manifestVersion == 2)
	' "$manifest_path" >/dev/null 2>&1; then
		printf '%s\n' '- CloudronManifest.json is missing required package fields or manifestVersion is not 2.'
		findings=$((findings + 1))
	fi
	local package_version=""
	package_version=$(jq -r '.version // empty' "$manifest_path")
	if ! cloudron_package_is_semver "$package_version"; then
		printf '%s\n' "- Package version '${package_version:-missing}' is not semantic versioning."
		findings=$((findings + 1))
	fi

	local dockerfile=""
	if ! dockerfile=$(_cloudron_release_dockerfile "$repo_path"); then
		printf '%s\n' '- Dockerfile or Dockerfile.cloudron is missing.'
		findings=$((findings + 1))
	else
		local final_from=""
		local final_image=""
		final_from=$(awk 'toupper($1) == "FROM" { line = $0 } END { print line }' "$dockerfile")
		final_image=$(printf '%s\n' "$final_from" | awk '{ i = 2; while (i <= NF && $i ~ /^--/) i++; if (i <= NF) print $i }')
		case "$final_image" in
		"$CLOUDRON_PINNED_BASE_IMAGE" | "$CLOUDRON_PINNED_NODE_IMAGE" | "$CLOUDRON_PINNED_PHP85_IMAGE" | "$CLOUDRON_PINNED_PHP84_IMAGE") ;;
		"$CLOUDRON_PREVIOUS_BASE_IMAGE")
			if [[ "$policy" != "release" ]]; then
				printf '%s\n' "- Upgrade base image to ${CLOUDRON_PINNED_BASE_IMAGE} (or the pinned Node/PHP variant). The exact 6.0.1 pin remains release-compatible during transition."
				findings=$((findings + 1))
			fi
			;;
		"$CLOUDRON_LEGACY_BASE_IMAGE")
			if [[ "$policy" != "release" ]]; then
				printf '%s\n' "- Upgrade base image to ${CLOUDRON_PINNED_BASE_IMAGE} (or the pinned Node/PHP variant); review minBoxVersion against the official packages' 9.1.0 baseline and migrate removed Node, Apache, pip/venv and mongosh dependencies. The exact 5.1.0 pin remains release-compatible during transition."
				findings=$((findings + 1))
			fi
			;;
		*)
			printf '%s\n' "- Final Docker stage must use ${CLOUDRON_PINNED_BASE_IMAGE} or a documented current SHA-pinned Cloudron Node/PHP variant."
			findings=$((findings + 1))
			;;
		esac
		local source_findings=""
		if ! source_findings=$(cloudron_package_unavailable_sources "$dockerfile"); then
			printf '%s\n' "$source_findings"
			findings=$((findings + 1))
		fi
		if [[ "$policy" != release ]]; then
			local redis_apt_finding=""
			if ! redis_apt_finding=$(_cloudron_release_redis_apt_finding "$dockerfile"); then
				printf '%s\n' "$redis_apt_finding"
				findings=$((findings + 1))
			fi
		fi
	fi

	if jq -e '(.packageUrl // "") != "" and .packageUrl == .packagerUrl' "$manifest_path" >/dev/null 2>&1; then
		printf '%s\n' '- packagerUrl equals packageUrl; set packagerUrl to the maintainer profile so the Community Apps "By" link is correct (cloudron-app-publishing-skill.md).'
		findings=$((findings + 1))
	fi

	[[ "$findings" -eq 0 ]] && return 0
	return 1
}

_cloudron_release_changelog_path() {
	local repo_path="$1"
	local changelog=""
	changelog=$(jq -r '.changelog | if type == "string" then . else empty end' "${repo_path}/CloudronManifest.json") || return 1
	if [[ "$changelog" == file://* ]]; then
		changelog="${changelog#file://}"
		case "$changelog" in
		"" | /* | .. | ../* | */../* | */..)
			_cloudron_release_error "Changelog must be a repository-relative path without '..' components."
			return 1
			;;
		esac
	else
		changelog="CHANGELOG.md"
	fi
	printf '%s/%s\n' "$repo_path" "$changelog"
	return 0
}

_cloudron_release_changelog_has_version() {
	local changelog_path="$1"
	local package_version="$2"
	awk -v bare="[${package_version}]" -v markdown="## [${package_version}]" '
		$0 == bare || $0 == markdown ||
		index($0, markdown " - ") == 1 { found = 1; exit }
		END { exit(found ? 0 : 1) }
	' "$changelog_path"
	return $?
}

_cloudron_release_changelog_has_notes() {
	local changelog_path="$1"
	local package_version="$2"
	awk -v bare="[${package_version}]" -v markdown="## [${package_version}]" '
		$0 == bare || $0 == markdown ||
		index($0, markdown " - ") == 1 { in_release = 1; next }
		in_release && /^(## )?\[/ { exit }
		in_release && /[^[:space:]]/ { found = 1; exit }
		END { exit(found ? 0 : 1) }
	' "$changelog_path"
	return $?
}

_cloudron_release_write_changelog() {
	local changelog_path="$1"
	local output_path="$2"
	local package_version="$3"
	local notes_file="$4"
	local release_date="$5"
	local first_line=""
	local heading="## [${package_version}] - ${release_date}"
	local format=""
	format=$(awk '/^(## )?\[[0-9]+\.[0-9]+\.[0-9]+[^]]*\]/ { print (substr($0, 1, 1) == "[" ? "cloudron" : "markdown"); exit }' "$changelog_path") || return 1
	if [[ "$format" == cloudron ]]; then
		printf -v heading '[%s]' "$package_version"
	fi

	{
		if IFS= read -r first_line; then
			if [[ "$first_line" == "# Changelog"* ]]; then
				printf '%s\n\n%s\n\n' "$first_line" "$heading"
				cat "$notes_file"
				printf '\n\n'
				cat
			else
				printf '%s\n\n' "$heading"
				cat "$notes_file"
				printf '\n\n%s\n' "$first_line"
				cat
			fi
		else
			printf '%s\n\n' "$heading"
			cat "$notes_file"
			printf '\n'
		fi
	} <"$changelog_path" >"$output_path"
	return $?
}

# Atomically prepare CloudronManifest.json and its changelog without publishing.
# Usage: cloudron_package_prepare_release <package-version> <upstream-version> <notes-file> [repo-path]
cloudron_package_prepare_release() {
	local package_version="${1:-}"
	local upstream_version="${2:-}"
	local notes_file="${3:-}"
	local repo_path="${4:-.}"
	upstream_version="${upstream_version#v}"

	cloudron_package_is_semver "$package_version" || _cloudron_release_error "Package version must be semantic versioning (for example 1.2.3)." || return 1
	cloudron_package_is_semver "$upstream_version" || _cloudron_release_error "Upstream version must be semantic versioning (for example 4.5.6)." || return 1
	[[ -f "$notes_file" ]] || _cloudron_release_error "Release notes file not found: $notes_file" || return 1
	grep -q '[^[:space:]]' "$notes_file" || _cloudron_release_error "Release notes must not be empty." || return 1

	local manifest_path="${repo_path}/CloudronManifest.json"
	local changelog_path=""
	[[ -f "$manifest_path" ]] || _cloudron_release_error "CloudronManifest.json not found." || return 1
	changelog_path=$(_cloudron_release_changelog_path "$repo_path") || return 1
	[[ -f "$changelog_path" ]] || _cloudron_release_error "Changelog not found: $changelog_path" || return 1
	if ! cloudron_package_compatibility_findings "$repo_path" "CloudronManifest.json" release >/dev/null; then
		_cloudron_release_error "Package compatibility validation failed before release preparation." || return 1
	fi
	if _cloudron_release_changelog_has_version "$changelog_path" "$package_version"; then
		_cloudron_release_error "Changelog already contains package version $package_version: $changelog_path" || return 1
	fi

	local manifest_tmp=""
	local changelog_tmp=""
	local manifest_backup=""
	local changelog_backup=""
	manifest_tmp=$(mktemp "${manifest_path}.tmp.XXXXXX") || return 1
	changelog_tmp=$(mktemp "${changelog_path}.tmp.XXXXXX") || {
		rm -f "$manifest_tmp"
		return 1
	}
	manifest_backup=$(mktemp "${manifest_path}.backup.XXXXXX") || {
		rm -f "$manifest_tmp" "$changelog_tmp"
		return 1
	}
	changelog_backup=$(mktemp "${changelog_path}.backup.XXXXXX") || {
		rm -f "$manifest_tmp" "$changelog_tmp" "$manifest_backup"
		return 1
	}

	if ! jq --arg version "$package_version" --arg upstream "$upstream_version" \
		'.version = $version | .upstreamVersion = $upstream' "$manifest_path" >"$manifest_tmp" ||
		! jq empty "$manifest_tmp" >/dev/null 2>&1 ||
		! _cloudron_release_write_changelog "$changelog_path" "$changelog_tmp" "$package_version" "$notes_file" "$(date -u +%Y-%m-%d)" ||
		! _cloudron_release_changelog_has_notes "$changelog_tmp" "$package_version"; then
		_cloudron_release_cleanup "$manifest_tmp" "$changelog_tmp" "$manifest_backup" "$changelog_backup"
		_cloudron_release_error "Failed to prepare validated release files." || return 1
	fi
	if ! _cloudron_release_preserve_mode "$manifest_path" "$manifest_tmp" ||
		! _cloudron_release_preserve_mode "$changelog_path" "$changelog_tmp" ||
		! cp -p "$manifest_path" "$manifest_backup" ||
		! cp -p "$changelog_path" "$changelog_backup"; then
		_cloudron_release_cleanup "$manifest_tmp" "$changelog_tmp" "$manifest_backup" "$changelog_backup"
		return 1
	fi

	if ! mv "$manifest_tmp" "$manifest_path"; then
		_cloudron_release_cleanup "$manifest_tmp" "$changelog_tmp" "$manifest_backup" "$changelog_backup"
		return 1
	fi
	if ! mv "$changelog_tmp" "$changelog_path"; then
		mv "$manifest_backup" "$manifest_path" || true
		mv "$changelog_backup" "$changelog_path" || true
		_cloudron_release_cleanup "$manifest_tmp" "$changelog_tmp"
		_cloudron_release_error "Partial write detected; original release files restored." || return 1
	fi
	_cloudron_release_cleanup "$manifest_backup" "$changelog_backup"
	printf 'Prepared Cloudron package %s for upstream %s. No release was published.\n' "$package_version" "$upstream_version"
	return 0
}

# Validate the package, changelog, and tag before a release is published.
# Usage: cloudron_package_check_release <vX.Y.Z> [repo-path]
cloudron_package_check_release() {
	local release_tag="${1:-${GITHUB_REF_NAME:-}}"
	local repo_path="${2:-.}"
	local manifest_path="${repo_path}/CloudronManifest.json"
	local changelog_path=""
	local findings=""

	if [[ ! "$release_tag" =~ ^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$ ]]; then
		_cloudron_release_error "Release tag must use vX.Y.Z format." || return 1
	fi
	if ! findings=$(cloudron_package_compatibility_findings "$repo_path" "CloudronManifest.json" release); then
		printf '%s\n' "$findings" >&2
		_cloudron_release_error "Cloudron package compatibility validation failed." || return 1
	fi
	local package_version=""
	package_version=$(jq -r '.version // empty' "$manifest_path")
	if [[ "$release_tag" != "v${package_version}" ]]; then
		_cloudron_release_error "Tag $release_tag does not match manifest version $package_version." || return 1
	fi
	changelog_path=$(_cloudron_release_changelog_path "$repo_path") || return 1
	[[ -f "$changelog_path" ]] || _cloudron_release_error "Changelog not found: $changelog_path" || return 1
	_cloudron_release_changelog_has_version "$changelog_path" "$package_version" || _cloudron_release_error "Changelog has no section for $package_version: $changelog_path" || return 1
	_cloudron_release_changelog_has_notes "$changelog_path" "$package_version" || _cloudron_release_error "Changelog section for $package_version is empty: $changelog_path" || return 1
	printf 'Cloudron release validation passed for %s.\n' "$release_tag"
	return 0
}

# Resolve every immutable Docker source without building, tagging, or publishing.
# Usage: cloudron_package_preflight_release <vX.Y.Z> [repo-path]
cloudron_package_preflight_release() {
	local release_tag="${1:-${GITHUB_REF_NAME:-}}"
	local repo_path="${2:-.}"
	local dockerfile=""
	local image=""
	local images=""
	local use_buildx=false

	cloudron_package_check_release "$release_tag" "$repo_path" || return 1
	command -v docker >/dev/null 2>&1 || _cloudron_release_error "Docker is required to validate immutable build sources." || return 1
	dockerfile=$(_cloudron_release_dockerfile "$repo_path") || _cloudron_release_error "Dockerfile or Dockerfile.cloudron is missing." || return 1
	images=$(_cloudron_release_from_sources "$dockerfile" | cut -f2)
	[[ -n "$images" ]] || _cloudron_release_error "No Docker FROM sources found." || return 1
	if docker buildx version >/dev/null 2>&1; then
		use_buildx=true
	fi
	while IFS= read -r image; do
		[[ "$image" == *@sha256:[0-9a-fA-F][0-9a-fA-F]* ]] || _cloudron_release_error "Docker source must use an immutable tag-and-digest reference: $image" || return 1
		if [[ "$use_buildx" == true ]]; then
			docker buildx imagetools inspect "$image" --format '{{json .Manifest.MediaType}}' >/dev/null 2>&1 || _cloudron_release_error "Immutable Docker source is unavailable: $image" || return 1
		else
			docker manifest inspect "$image" >/dev/null 2>&1 || _cloudron_release_error "Immutable Docker source is unavailable: $image" || return 1
		fi
	done <<<"$images"
	printf 'Cloudron release preflight passed for %s. No image, tag, catalog, release, or deployment was mutated.\n' "$release_tag"
	return 0
}
