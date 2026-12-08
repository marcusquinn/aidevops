#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Repo Management Library
# =============================================================================
# Repository registration, discovery, and validation functions extracted from
# aidevops.sh to keep the orchestrator under the 2000-line file-size threshold.
#
# Covers:
#   1. init_repos_file / get_repo_slug / register_repo / get_registered_repos
#   2. Repo defaults, scope, mission-control resolution
#   3. Planning file checks, protected-branch validation
#
# Usage: source "${SCRIPT_DIR}/aidevops-repos-lib.sh"
#
# Dependencies:
#   - INSTALL_DIR, AGENTS_DIR, CONFIG_DIR, REPOS_FILE (set by aidevops.sh)
#   - print_* helpers and utility functions (defined in aidevops.sh before sourcing)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_REPOS_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_REPOS_LIB_LOADED=1

_aidevops_repos_source_worktree_paths() {
	local helper=""
	local sibling_helper="${BASH_SOURCE[0]%/*}/../worktree-paths.sh"
	# Keep the registry lock and its callers on the same installed/source version.
	if [[ -f "$sibling_helper" ]]; then
		helper="$sibling_helper"
	elif [[ -n "${AGENTS_DIR:-}" && -f "${AGENTS_DIR}/scripts/worktree-paths.sh" ]]; then
		helper="${AGENTS_DIR}/scripts/worktree-paths.sh"
	elif [[ -n "${INSTALL_DIR:-}" && -f "${INSTALL_DIR}/.agents/scripts/worktree-paths.sh" ]]; then
		helper="${INSTALL_DIR}/.agents/scripts/worktree-paths.sh"
	elif [[ -f "${HOME}/.aidevops/agents/scripts/worktree-paths.sh" ]]; then
		helper="${HOME}/.aidevops/agents/scripts/worktree-paths.sh"
	fi
	[[ -n "$helper" ]] || return 0
	# shellcheck source=/dev/null
	source "$helper"
	return 0
}

_aidevops_repos_source_worktree_paths


# Initialize repos.json if it doesn't exist
init_repos_file() {
	aidevops_with_registry_lock "$REPOS_FILE" _init_repos_file_locked
	return $?
}

_init_repos_file_locked() {
	if [[ ! -f "$REPOS_FILE" ]]; then
		aidevops_migrate_repos_json_worktree_base_dir "$REPOS_FILE" || return 1
	elif command -v jq &>/dev/null; then
		# Migrate: add git_parent_dirs if missing from existing repos.json
		if ! jq -e '.git_parent_dirs' "$REPOS_FILE" &>/dev/null; then
			local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
			if jq '. + {"git_parent_dirs": ["~/Git"]}' "$REPOS_FILE" >"$temp_file"; then
				mv "$temp_file" "$REPOS_FILE" || return 1
			else
				rm -f "$temp_file"
				return 1
			fi
		fi
		# Migrate: add centralized worktree base directory if missing.
		if declare -F aidevops_migrate_repos_json_worktree_base_dir >/dev/null 2>&1; then
			aidevops_migrate_repos_json_worktree_base_dir "$REPOS_FILE" "~"'/Git/_worktrees' || return 1
		elif ! jq -e '.worktree_base_dir // .worktrees_dir // empty' "$REPOS_FILE" &>/dev/null; then
			local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
			if jq '. + {"worktree_base_dir": "~/Git/_worktrees"}' "$REPOS_FILE" >"$temp_file"; then
				mv "$temp_file" "$REPOS_FILE" || return 1
			else
				rm -f "$temp_file"
				return 1
			fi
		fi
		# Migrate: backfill slug for entries missing it (detect from git remote)
		local needs_slug
		needs_slug=$(jq '[.initialized_repos[] | select(.slug == null or .slug == "")] | length' "$REPOS_FILE" 2>/dev/null) || needs_slug="0"
		if [[ "$needs_slug" -gt 0 ]]; then
			local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
			local repo_path slug
			# Build a map of path->slug for repos missing slugs
			while IFS= read -r repo_path; do
				# Expand ~ to $HOME for git operations
				local expanded_path="${repo_path/#\~/$HOME}"
				slug=$(get_repo_slug "$expanded_path" 2>/dev/null) || slug=""
				if [[ -n "$slug" ]]; then
					jq --arg path "$repo_path" --arg slug "$slug" \
						'(.initialized_repos[] | select(.path == $path and (.slug == null or .slug == ""))) |= . + {slug: $slug}' \
						"$REPOS_FILE" >"$temp_file" && mv "$temp_file" "$REPOS_FILE" || return 1
				fi
			done < <(jq -r '.initialized_repos[] | select(.slug == null or .slug == "") | .path' "$REPOS_FILE" 2>/dev/null)
		fi
		_repos_normalize_feature_names_locked || return 1
	fi
	return 0
}

# GH#40096: registry feature names are hyphenated (`git-workflow`). Older
# registrations copied underscore `.aidevops.json` keys (`git_workflow`), which
# project-config restore and repo-verify readers do not recognise. Rewrite only
# when an underscore name exists; preserve order and drop resulting duplicates.
_repos_normalize_feature_names_locked() {
	jq -e '[.initialized_repos[]?.features? | arrays | .[] | strings | select(contains("_"))] | length > 0' \
		"$REPOS_FILE" &>/dev/null || return 0
	local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if jq '.initialized_repos |= map(
		if (.features | type) == "array" then
			.features |= (map(if type == "string" then gsub("_"; "-") else . end)
				| reduce .[] as $f ([]; if any(.[]; . == $f) then . else . + [$f] end))
		else . end)' "$REPOS_FILE" >"$temp_file"; then
		mv "$temp_file" "$REPOS_FILE" || return 1
		return 0
	fi
	rm -f "$temp_file"
	return 1
}

# Detect GitHub slug (owner/repo) from git remote origin
# Usage: get_repo_slug <path>
get_repo_slug() {
	local repo_path="$1"
	local remote_url
	remote_url=$(git -C "$repo_path" remote get-url origin 2>/dev/null) || return 1
	# Strip protocol/host prefix and .git suffix to get owner/repo
	local slug
	slug=$(echo "$remote_url" | sed 's|.*github\.com[:/]||;s|\.git$||')
	if [[ -n "$slug" && "$slug" == *"/"* ]]; then
		echo "$slug"
		return 0
	fi
	return 1
}

# Check whether a repo name follows mission-control naming.
# Usage: _is_mission_control_repo_name <repo-name>
_is_mission_control_repo_name() {
	local repo_name="$1"
	case "$repo_name" in
	mission-control | *-mission-control | mission-control-*)
		return 0
		;;
	*)
		return 1
		;;
	esac
}

# Resolve mission-control scope from slug and current actor.
# Usage: _resolve_mission_control_scope <owner/repo> <current-login>
# Prints: personal | org (or empty if not mission-control)
_resolve_mission_control_scope() {
	local slug="$1"
	local current_login="$2"

	if [[ -z "$slug" ]] || [[ "$slug" != */* ]]; then
		echo ""
		return 1
	fi

	local owner repo
	owner="${slug%%/*}"
	repo="${slug##*/}"

	if ! _is_mission_control_repo_name "$repo"; then
		echo ""
		return 1
	fi

	if [[ -n "$current_login" && "$owner" == "$current_login" ]]; then
		echo "personal"
		return 0
	fi

	echo "org"
	return 0
}

# Compute default repos.json registration values.
# Usage: _compute_repo_registration_defaults <path> <slug> <local_only> <maintainer>
# Prints eval-safe key=value lines: DEFAULT_PULSE, DEFAULT_PRIORITY
_compute_repo_registration_defaults() {
	local repo_path="$1"
	local slug="$2"
	local is_local_only="$3"
	local maintainer="$4"

	local default_pulse=false
	local default_priority=""

	if [[ "$is_local_only" == "true" ]]; then
		default_pulse=false
	else
		default_pulse=true
	fi

	if [[ "$slug" == */* ]]; then
		local owner repo
		owner="${slug%%/*}"
		repo="${slug##*/}"

		if [[ "$repo" == "$owner" ]] && [[ "$repo_path" == "$HOME/Git/$owner" ]]; then
			default_pulse=false
			default_priority="profile"
		elif _is_mission_control_repo_name "$repo"; then
			default_pulse=true
			if [[ "$owner" == "$maintainer" ]]; then
				default_priority="product"
			else
				default_priority="tooling"
			fi
		fi
	fi

	printf 'DEFAULT_PULSE=%q\n' "$default_pulse"
	printf 'DEFAULT_PRIORITY=%q\n' "$default_priority"
	return 0
}

# Infer the init_scope for a repo when not explicitly set.
# Priority: .aidevops.json > repos.json entry > context inference.
# Returns one of: minimal, standard, public
# Usage: _infer_init_scope <project_root> [is_local_only]
# Pass is_local_only="true" when the caller already has it to avoid redundant I/O.
_infer_init_scope() {
	local project_root="$1"
	local is_local_only="${2:-}"

	# 1. Check .aidevops.json
	if [[ -f "$project_root/.aidevops.json" ]]; then
		local json_scope
		json_scope=$(jq -r '.init_scope // empty' "$project_root/.aidevops.json" 2>/dev/null || echo "")
		if [[ -n "$json_scope" ]]; then
			echo "$json_scope"
			return 0
		fi
	fi

	# 2. Check repos.json entry — single jq pass reads both init_scope and local_only
	if command -v jq &>/dev/null && [[ -f "${REPOS_FILE:-$HOME/.config/aidevops/repos.json}" ]]; then
		local repos_file="${REPOS_FILE:-$HOME/.config/aidevops/repos.json}"
		local canonical_path
		canonical_path=$(cd "$project_root" 2>/dev/null && pwd -P) || canonical_path="$project_root"
		local main_wt
		main_wt=$(git -C "$project_root" worktree list --porcelain 2>/dev/null | awk '/^worktree / {sub(/^worktree /, ""); print; exit}')
		[[ -n "$main_wt" ]] && canonical_path=$(cd "$main_wt" 2>/dev/null && pwd -P) || true
		local repo_data
		repo_data=$(jq -r --arg path "$canonical_path" \
			'.initialized_repos[] | select(.path == $path) | "\(.init_scope // "")|\(.local_only // "false")"' \
			"$repos_file" 2>/dev/null | head -n 1 || echo "")
		if [[ -n "$repo_data" ]]; then
			local repo_scope="${repo_data%|*}"
			local repo_local="${repo_data#*|}"
			if [[ -n "$repo_scope" ]]; then
				echo "$repo_scope"
				return 0
			fi
			# Repo found but no explicit scope — pick up local_only for context inference below
			[[ -z "$is_local_only" ]] && is_local_only="$repo_local"
		fi
	fi

	# 3. Context inference
	# Use pre-computed is_local_only when available; fall back to git remote check
	if [[ "$is_local_only" == "true" ]]; then
		echo "minimal"
		return 0
	fi

	if ! git -C "$project_root" remote get-url origin &>/dev/null 2>&1; then
		echo "minimal"
		return 0
	fi

	# A public GitHub remote gets the public courtesy and security files.
	local remote_url visibility
	remote_url=$(git -C "$project_root" remote get-url origin 2>/dev/null || true)
	if [[ "$remote_url" == *github.com[:/]* ]] && command -v gh &>/dev/null; then
		visibility=$(gh repo view "$remote_url" --json visibility --jq '.visibility' 2>/dev/null || true)
		if [[ "$visibility" == "PUBLIC" ]]; then
			echo "public"
			return 0
		fi
	fi
	# Unknown/private visibility retains the standard default.
	echo "standard"
	return 0
}

# Check whether a given scope level includes a feature tier.
# Scope hierarchy: minimal < standard < public
# Usage: _scope_includes <current_scope> <required_level>
# Returns 0 (true) if current_scope >= required_level, 1 (false) otherwise.
_scope_includes() {
	local current="$1"
	local required="$2"

	# Map scope to numeric level
	local current_level=0 required_level=0
	case "$current" in
		minimal)  current_level=0 ;;
		standard) current_level=1 ;;
		public)   current_level=2 ;;
		*)        current_level=1 ;; # unknown defaults to standard
	esac
	case "$required" in
		minimal)  required_level=0 ;;
		standard) required_level=1 ;;
		public)   required_level=2 ;;
		*)        required_level=1 ;;
	esac

	if [[ $current_level -ge $required_level ]]; then
		return 0
	fi
	return 1
}

# Check whether a repo is marked as an agent source repo in local project
# config or repos.json. Agent source repos use the same organization model as
# the core `.agents/` tree and receive safe template seeding/updating.
# Usage: is_agent_source_repo <project_root>
is_agent_source_repo() {
	local project_root="$1"

	if command -v jq &>/dev/null && [[ -f "$project_root/.aidevops.json" ]]; then
		local project_flag
		project_flag=$(jq -r 'if .agent_source == true or .role == "agent-source" then "true" else "false" end' "$project_root/.aidevops.json" 2>/dev/null || echo "false")
		if [[ "$project_flag" == "true" ]]; then
			return 0
		fi
	fi

	if command -v jq &>/dev/null && [[ -f "${REPOS_FILE:-$HOME/.config/aidevops/repos.json}" ]]; then
		local repos_file="${REPOS_FILE:-$HOME/.config/aidevops/repos.json}"
		local canonical_path
		canonical_path=$(cd "$project_root" 2>/dev/null && pwd -P) || canonical_path="$project_root"
		local repo_flag
		repo_flag=$(jq -r --arg path "$canonical_path" --arg raw_path "$project_root" '
			.initialized_repos // []
			| map(select(.path == $path or .path == $raw_path))
			| if length > 0 and (.[0].agent_source == true or .[0].role == "agent-source") then "true" else "false" end
		' "$repos_file" 2>/dev/null || echo "false")
		if [[ "$repo_flag" == "true" ]]; then
			return 0
		fi
	fi

	return 1
}

# Print registered repo paths marked as agent source repos.
# Usage: get_agent_source_repos
get_agent_source_repos() {
	init_repos_file

	if ! command -v jq &>/dev/null; then
		return 0
	fi

	jq -r '
		.initialized_repos // []
		| .[]
		| select(.agent_source == true or .role == "agent-source")
		| .path // empty
	' "$REPOS_FILE" 2>/dev/null || true
	return 0
}

# Resolve a worktree path to its canonical main-worktree path, if applicable.
# Usage: resolve_canonical_repo_path <path>
# Prints the canonical path to stdout. If the input is already the main
# worktree, a non-git path, or git is unavailable, prints the input unchanged.
#
# Why this exists: `find ~/Git -name .aidevops.json` in auto-discovery and
# similar scans pick up .aidevops.json files that exist in linked worktrees
# (because worktrees inherit the working tree contents), and without this
# guard each worktree gets registered as a separate repo. That's what caused
# tabby-profile-sync to emit a profile for a worktree directory.
resolve_canonical_repo_path() {
	local input_path="$1"
	local common_dir
	common_dir=$(git -C "$input_path" rev-parse --git-common-dir 2>/dev/null) || {
		printf '%s\n' "$input_path"
		return 0
	}
	local own_git_dir
	own_git_dir=$(git -C "$input_path" rev-parse --git-dir 2>/dev/null) || {
		printf '%s\n' "$input_path"
		return 0
	}

	# Resolve both to absolute paths for a reliable comparison.
	# git -C <path> returns paths relative to <path> when they are relative.
	local common_abs own_abs
	if [[ "$common_dir" = /* ]]; then
		common_abs=$(cd "$common_dir" 2>/dev/null && pwd -P)
	else
		common_abs=$(cd "$input_path/$common_dir" 2>/dev/null && pwd -P)
	fi
	if [[ "$own_git_dir" = /* ]]; then
		own_abs=$(cd "$own_git_dir" 2>/dev/null && pwd -P)
	else
		own_abs=$(cd "$input_path/$own_git_dir" 2>/dev/null && pwd -P)
	fi

	if [[ -z "$common_abs" || -z "$own_abs" || "$common_abs" == "$own_abs" ]]; then
		# Main worktree or degraded resolution — pass through.
		printf '%s\n' "$input_path"
		return 0
	fi

	# Linked worktree — ask git for the main worktree's working tree path.
	local main_path
	main_path=$(git -C "$input_path" worktree list --porcelain 2>/dev/null | awk '!found && /^worktree /{sub(/^worktree /, ""); print; found=1}')
	if [[ -n "$main_path" && "$main_path" != "$input_path" && -d "$main_path" ]]; then
		printf '%s\n' "$main_path"
		return 0
	fi

	printf '%s\n' "$input_path"
	return 0
}

_repo_config_has_interface_value() {
	local repo_path="$1"
	local has_interface=""
	if command -v jq &>/dev/null && [[ -f "$repo_path/.aidevops.json" ]]; then
		has_interface=$(jq -r 'if has("has_interface") then .has_interface elif has("interface") then .interface else empty end' "$repo_path/.aidevops.json" 2>/dev/null || echo "")
		case "$has_interface" in
		true | false)
			printf '%s\n' "$has_interface"
			return 0
			;;
		esac
	fi
	printf '\n'
	return 0
}

_init_design_helper_path() {
	local helper="$AGENTS_DIR/scripts/design-guidelines-helper.sh"
	[[ -x "$helper" ]] || helper="$INSTALL_DIR/.agents/scripts/design-guidelines-helper.sh"
	[[ -x "$helper" ]] || return 1
	printf '%s\n' "$helper"
	return 0
}

_init_repo_has_interface() {
	local project_root="$1"
	local helper
	helper=$(_init_design_helper_path) || return 1
	"$helper" detect "$project_root" >/dev/null 2>&1
	return $?
}

_init_scaffold_design_md() {
	local project_root="$1"
	local repo_name="$2"
	local helper
	if [[ -f "$project_root/DESIGN.md" ]]; then
		print_info "DESIGN.md already exists, skipping"
		return 0
	fi
	helper=$(_init_design_helper_path) || {
		print_warning "DESIGN.md helper not found; run aidevops update and retry"
		return 0
	}
	if "$helper" scaffold "$project_root" --force >/dev/null; then
		print_success "Created DESIGN.md for $repo_name (design system skeleton — populate with tools/design/design-md.md)"
	else
		print_warning "DESIGN.md scaffolding failed"
	fi
	return 0
}

_init_scaffold_keywords() {
	local project_root="$1"
	local init_scope="${2:-standard}"
	local helper="$AGENTS_DIR/scripts/keywords-helper.sh"
	[[ -x "$helper" ]] || helper="$INSTALL_DIR/.agents/scripts/keywords-helper.sh"
	if [[ ! -x "$helper" ]]; then
		print_warning "keywords helper not found; run aidevops update, then: aidevops keywords scaffold ."
		return 0
	fi
	if [[ -f "$project_root/context/keywords.md" ]]; then
		print_info "context/keywords.md already exists, skipping"
		return 0
	fi
	if "$helper" scaffold "$project_root" --init-scope "$init_scope" >/dev/null; then
		print_success "Created context/keywords.md search targets (populate with seo/keywords-standard.md)"
	else
		print_warning "context/keywords.md scaffolding failed (retry: aidevops keywords scaffold .)"
	fi
	return 0
}

_repo_registration_maintainer() {
	local maintainer=""
	if command -v gh &>/dev/null; then
		maintainer=$(gh api user --jq '.login' 2>/dev/null) || maintainer=""
	fi
	printf '%s\n' "$maintainer"
	return 0
}

# Resolve an explicit Pulse role from authoritative GitHub repository permission.
# Empty output means permission evidence was unavailable or unrecognized; callers
# must preserve any existing role and avoid persisting a fail-closed downgrade.
_repo_registration_role() {
	local slug="$1"
	local is_local_only="$2"
	local permission=""
	if [[ "$is_local_only" == "true" || -z "$slug" ]] || ! command -v gh &>/dev/null; then
		printf '\n'
		return 0
	fi
	permission=$(gh repo view "$slug" --json viewerPermission --jq '.viewerPermission // empty' 2>/dev/null) || permission=""
	case "$permission" in
	ADMIN | MAINTAIN | WRITE)
		printf 'maintainer\n'
		;;
	READ | TRIAGE | NONE)
		printf 'contributor\n'
		;;
	*)
		printf '\n'
		;;
	esac
	return 0
}

_repo_registration_update_existing() {
	local repo_path="$1"
	local version="$2"
	local features="$3"
	local slug="$4"
	local is_local_only="$5"
	local maintainer="$6"
	local default_pulse="$7"
	local default_priority="$8"
	local default_init_scope="$9"
	local has_interface="${10}"
	local app_type_default="${11}"
	local cloudron_defaults="${12}"
	local cloudron_app_type="${13}"
	local detected_role="${14}"
	local sync_only="${15:-false}"
	local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	jq --arg path "$repo_path" --arg version "$version" --arg features "$features" \
		--arg slug "$slug" --argjson local_only "$is_local_only" --arg maintainer "$maintainer" \
		--arg detected_role "$detected_role" --argjson sync_only "$sync_only" \
		--argjson pulse_default "$default_pulse" --arg priority_default "$default_priority" \
		--arg init_scope_default "$default_init_scope" --arg has_interface "$has_interface" \
		--arg app_type_default "$app_type_default" --argjson cloudron_defaults "$cloudron_defaults" \
		--arg cloudron_app_type "$cloudron_app_type" \
		'(.initialized_repos[] | select(.path == $path)) |= (
			. + {path: $path, version: $version, features: ($features | gsub("_"; "-") | split(",")), updated: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))}
			| if $slug != "" then .slug = $slug else . end
			| if $local_only then .local_only = true else del(.local_only) end
			| if .pulse == null then .pulse = (if $local_only then false else $pulse_default end) else . end
			| if $sync_only then .pulse = false | .maintenance = false else . end
			| if (.priority == null or .priority == "") and $priority_default != "" then .priority = $priority_default else . end
			| if (.maintainer == null or .maintainer == "") and $maintainer != "" then .maintainer = $maintainer else . end
			| if (.role == null or .role == "") and $detected_role != "" then .role = $detected_role else . end
			| if (.init_scope == null or .init_scope == "") then .init_scope = $init_scope_default else . end
			| if $has_interface == "true" then .has_interface = true elif $has_interface == "false" then .has_interface = false else . end
			| if (.app_type == null or .app_type == "") and $app_type_default != "" then .app_type = $app_type_default else . end
			| if .app_type == $cloudron_app_type and $app_type_default == $cloudron_app_type then
				.cloudron_package = ($cloudron_defaults + (if (.cloudron_package | type) == "object" then .cloudron_package else {} end))
				| if .cloudron_package.monitor_upstream == null then .cloudron_package.monitor_upstream = ((.cloudron_package.upstream_slug // "") != "") else . end
			  else . end
		)' \
		"$REPOS_FILE" >"$temp_file" && mv "$temp_file" "$REPOS_FILE"
	return $?
}

# Register a repo in repos.json
# Usage: register_repo <path> <version> <features> [verified-slug] [sync-only: true|false]
# GH#40096: callers pass `.aidevops.json` keys (`code_quality`); both writers
# store the hyphenated registry contract (`code-quality`).
register_repo() {
	aidevops_with_registry_lock "$REPOS_FILE" _register_repo_locked "$@"
	return $?
}

_repo_registration_without_jq() {
	local sync_only="$1"
	if [[ "$sync_only" == "true" ]]; then
		print_warning "jq is required for sync-only registration - automation flags were not changed"
		return 1
	fi
	print_warning "jq not installed - repo tracking disabled"
	return 0
}

_register_repo_locked() {
	local repo_path="$1" version="$2" features="$3"
	local verified_slug="${4:-}"
	local sync_only="${5:-false}"

	init_repos_file || return 1

	# Normalize path (resolve symlinks, remove trailing slash)
	if ! repo_path=$(cd "$repo_path" 2>/dev/null && pwd -P); then
		print_warning "Cannot access path: $repo_path"
		return 1
	fi

	# Resolve linked worktrees to their canonical main-worktree path.
	# Every registration path (cmd_init, auto-discovery, scan) runs through
	# register_repo, so the guard here catches all of them — not just the
	# cmd_init path that previously checked only when WORKTREE_PATH was set.
	local canonical_path
	canonical_path=$(resolve_canonical_repo_path "$repo_path")
	if [[ -n "$canonical_path" && "$canonical_path" != "$repo_path" ]]; then
		print_info "Resolved worktree to canonical repo: $repo_path → $canonical_path"
		if ! repo_path=$(cd "$canonical_path" 2>/dev/null && pwd -P); then
			print_warning "Cannot access canonical path: $canonical_path"
			return 1
		fi
	fi

	if ! command -v jq &>/dev/null; then
		_repo_registration_without_jq "$sync_only"
		return $?
	fi

	# Auto-detect GitHub slug from git remote
	local slug="" is_local_only="false"
	if [[ -n "$verified_slug" ]]; then
		slug="$verified_slug"
	elif ! slug=$(get_repo_slug "$repo_path" 2>/dev/null); then
		slug=""
		# No remote origin — mark as local_only
		if ! git -C "$repo_path" remote get-url origin &>/dev/null; then
			is_local_only="true"
		fi
	fi

	local maintainer="" detected_role=""
	maintainer=$(_repo_registration_maintainer)
	detected_role=$(_repo_registration_role "$slug" "$is_local_only")

	local DEFAULT_PULSE="false"
	local DEFAULT_PRIORITY=""
	eval "$(_compute_repo_registration_defaults "$repo_path" "$slug" "$is_local_only" "$maintainer")"

	local default_init_scope
	default_init_scope=$(_infer_init_scope "$repo_path" "$is_local_only")
	local has_interface
	has_interface=$(_repo_config_has_interface_value "$repo_path")
	local cloudron_app_type="cloudron-package" app_type_default="" cloudron_defaults='{}'
	if [[ -f "${repo_path}/CloudronManifest.json" ]]; then
		app_type_default="$cloudron_app_type"
		cloudron_defaults='{"manifest":"CloudronManifest.json","release_workflow":".github/workflows/cloudron-package-release.yml","monitor_compatibility":true,"upstream_tag_prefixes":["v",""]}'
	fi

	if jq -e --arg path "$repo_path" '.initialized_repos[] | select(.path == $path)' "$REPOS_FILE" &>/dev/null; then
		_repo_registration_update_existing "$repo_path" "$version" "$features" "$slug" \
			"$is_local_only" "$maintainer" "$DEFAULT_PULSE" "$DEFAULT_PRIORITY" \
			"$default_init_scope" "$has_interface" "$app_type_default" "$cloudron_defaults" "$cloudron_app_type" "$detected_role" "$sync_only" || return 1
	else
		local temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
		jq --arg path "$repo_path" --arg version "$version" --arg features "$features" \
			--arg slug "$slug" --arg maintainer "$maintainer" \
			--arg detected_role "$detected_role" --argjson sync_only "$sync_only" \
			--argjson local_only "$is_local_only" --argjson pulse_default "$DEFAULT_PULSE" \
			--arg priority_default "$DEFAULT_PRIORITY" --arg init_scope "$default_init_scope" --arg has_interface "$has_interface" \
			--arg app_type_default "$app_type_default" --argjson cloudron_defaults "$cloudron_defaults" \
			--arg cloudron_app_type "$cloudron_app_type" \
			'.initialized_repos += [(
				{
					path: $path,
					maintainer: $maintainer,
					version: $version,
					features: ($features | gsub("_"; "-") | split(",")),
					pulse: $pulse_default,
					init_scope: $init_scope,
					initialized: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
				}
				| if $slug != "" then . + {slug: $slug} else . end
				| if $detected_role != "" then . + {role: $detected_role} else . end
				| if $local_only then . + {local_only: true, pulse: false} else . end
				| if $sync_only then . + {pulse: false, maintenance: false} else . end
				| if $priority_default != "" then . + {priority: $priority_default} else . end
				| if $has_interface == "true" then . + {has_interface: true} elif $has_interface == "false" then . + {has_interface: false} else . end
				| if $app_type_default != "" then . + {app_type: $app_type_default} else . end
				| if $app_type_default == $cloudron_app_type then
					.cloudron_package = ($cloudron_defaults + {monitor_upstream: false})
				  else . end
			)]' \
			"$REPOS_FILE" >"$temp_file" && mv "$temp_file" "$REPOS_FILE" || return 1
	fi
	_warn_cloudron_missing_upstream "$repo_path" "$app_type_default"
	return 0
}

# Warn (print only) when a Cloudron package has no upstream monitoring slug.
_warn_cloudron_missing_upstream() {
	local repo_path="$1"
	local app_type="$2"
	[[ "$app_type" == "cloudron-package" ]] || return 0
	local upstream=""
	upstream=$(jq -r --arg path "$repo_path" '[.initialized_repos[] | select(.path == $path)][0].cloudron_package.upstream_slug // empty' "$REPOS_FILE" 2>/dev/null) || upstream=""
	if [[ -z "$upstream" ]]; then
		print_warning "Cloudron package registered without upstream monitoring; complete tools/deployment/cloudron-package-onboarding.md"
	fi
	return 0
}

# Get list of registered repos
get_registered_repos() {
	init_repos_file

	if ! command -v jq &>/dev/null; then
		echo "[]"
		return 0
	fi

	jq -r '.initialized_repos[] | .path' "$REPOS_FILE" 2>/dev/null || echo ""
	return 0
}

# Set whether a registered repository participates in recurring maintenance.
# Usage: set_repo_maintenance <slug-or-path> <true|false>
# Disabling maintenance also disables Pulse so all existing pulse selectors
# converge even before they learn the maintenance field directly.
set_repo_maintenance() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_repo_maintenance_locked "$@"
	return $?
}

_set_repo_maintenance_locked() {
	local selector="$1"
	local desired="$2"
	init_repos_file || return 1

	if ! command -v jq &>/dev/null; then
		print_error "jq required for repo management"
		return 1
	fi
	case "$desired" in
	true | false) ;;
	*)
		print_error "Maintenance state must be 'true' or 'false'"
		return 2
		;;
	esac

	if [[ -d "$selector" ]]; then
		selector=$(cd "$selector" 2>/dev/null && pwd -P) || return 1
		selector=$(resolve_canonical_repo_path "$selector")
	fi

	local matches
	matches=$(jq -r --arg selector "$selector" \
		'[.initialized_repos[]? | select(.slug == $selector or .path == $selector)] | length' \
		"$REPOS_FILE" 2>/dev/null) || return 1
	if [[ "$matches" != "1" ]]; then
		print_error "Expected one registered repo matching '$selector'; found $matches"
		return 1
	fi

	local temp_file
	temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if ! jq --arg selector "$selector" --argjson desired "$desired" '
		(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |=
			(if $desired then .maintenance = true
			 else .maintenance = false | .pulse = false
			 end)
	' "$REPOS_FILE" >"$temp_file"; then
		rm -f "$temp_file"
		return 1
	fi
	if ! jq -e '.initialized_repos | type == "array"' "$temp_file" >/dev/null 2>&1; then
		rm -f "$temp_file"
		print_error "Refusing to write an invalid repos.json"
		return 1
	fi
	if ! mv "$temp_file" "$REPOS_FILE"; then
		rm -f "$temp_file"
		return 1
	fi
	return 0
}

# Set Pulse task/issue automation for one registered repository.
# Usage: set_repo_pulse <slug-or-path> <true|false>
# Enabling Pulse requires maintenance; a dormant repository is never
# Pulse-eligible, so resume maintenance first. Other fields are preserved.
set_repo_pulse() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_repo_pulse_locked "$@"
	return $?
}

_set_repo_pulse_locked() {
	local selector="$1"
	local desired="$2"
	local matches="" dormant="" temp_file=""
	case "$desired" in
	true | false) ;;
	*)
		print_error "Pulse state must be 'true' or 'false'"
		return 2
		;;
	esac
	init_repos_file || return 1
	if [[ -d "$selector" ]]; then
		selector=$(cd "$selector" 2>/dev/null && pwd -P) || return 1
		selector=$(resolve_canonical_repo_path "$selector")
	fi
	matches=$(jq -r --arg selector "$selector" \
		'[.initialized_repos[]? | select(.slug == $selector or .path == $selector)] | length' \
		"$REPOS_FILE" 2>/dev/null) || return 1
	if [[ "$matches" != "1" ]]; then
		print_error "Expected one registered repo matching '$selector'; found $matches"
		return 1
	fi
	dormant=$(jq -r --arg selector "$selector" \
		'.initialized_repos[] | select(.slug == $selector or .path == $selector) | .maintenance == false' \
		"$REPOS_FILE") || return 1
	if [[ "$desired" == "true" && "$dormant" == "true" ]]; then
		print_error "Maintenance is paused for '$selector'; run 'aidevops repos maintenance on' first"
		return 1
	fi
	temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if ! jq --arg selector "$selector" --argjson desired "$desired" '
		(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |= (.pulse = $desired)
	' "$REPOS_FILE" >"$temp_file" || ! jq -e '.initialized_repos | type == "array"' "$temp_file" >/dev/null 2>&1; then
		rm -f "$temp_file"
		print_error "Refusing to write an invalid repos.json"
		return 1
	fi
	if ! mv "$temp_file" "$REPOS_FILE"; then
		rm -f "$temp_file"
		return 1
	fi
	return 0
}

# Atomically apply a jq transformation to $REPOS_FILE under the held registry lock.
_repos_apply_jq_locked() {
	local out_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if ! jq "$@" "$REPOS_FILE" >"$out_file" || ! jq -e '.initialized_repos | type == "array"' "$out_file" >/dev/null 2>&1; then
		rm -f "$out_file"
		print_error "Refusing to write malformed repos registry"
		return 1
	fi
	if ! mv "$out_file" "$REPOS_FILE"; then
		rm -f "$out_file"
		return 1
	fi
	return 0
}

# Set the registry-wide Buzz cross-repo default for maintained repositories (GH#42170).
# Usage: set_buzz_cross_repo_default <true|false>
set_buzz_cross_repo_default() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_buzz_cross_repo_default_locked "$@"
	return $?
}

_set_buzz_cross_repo_default_locked() {
	local desired="$1"
	case "$desired" in
	true | false) ;;
	*)
		print_error "Buzz cross-repo default must be 'true' or 'false'"
		return 2
		;;
	esac
	command -v jq &>/dev/null || {
		print_error "jq is required to update buzz cross-repo settings"
		return 1
	}
	init_repos_file || return 1
	# shellcheck disable=SC2016
	_repos_apply_jq_locked --argjson desired "$desired" '.buzz = ((.buzz // {}) + {cross_repo_default: $desired})'
	return $?
}

# Set or clear per-repo Buzz cross-repo routing opt-in/opt-out (GH#42170).
# Usage: set_repo_buzz_cross_repo <slug|path|--all> <on|off|unset>
set_repo_buzz_cross_repo() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_repo_buzz_cross_repo_locked "$@"
	return $?
}

_set_repo_buzz_cross_repo_locked() {
	local selector="$1"
	local state="$2"
	local matches="" jq_filter=""
	case "$state" in
	on | off | unset) ;;
	*)
		print_error "Buzz cross-repo state must be 'on', 'off', or 'unset'"
		return 2
		;;
	esac
	command -v jq &>/dev/null || {
		print_error "jq is required to update buzz cross-repo settings"
		return 1
	}
	init_repos_file || return 1
	if [[ "$selector" == "--all" ]]; then
		case "$state" in
		on)
			#aidevops:trust-boundary: --all on applies only to maintained repos.
			jq_filter='(.initialized_repos[] | select(.role == "maintainer" and .maintenance != false and .local_only != true and .contributed != true)) |= (.buzz_cross_repo = true)'
			;;
		off) jq_filter='(.initialized_repos[]) |= (.buzz_cross_repo = false)' ;;
		unset) jq_filter='(.initialized_repos[]) |= del(.buzz_cross_repo)' ;;
		esac
		_repos_apply_jq_locked "$jq_filter"
		return $?
	fi
	if [[ -d "$selector" ]]; then
		selector=$(cd "$selector" 2>/dev/null && pwd -P) || return 1
		selector=$(resolve_canonical_repo_path "$selector")
	fi
	matches=$(jq -r --arg selector "$selector" \
		'[.initialized_repos[]? | select(.slug == $selector or .path == $selector)] | length' \
		"$REPOS_FILE" 2>/dev/null) || return 1
	if [[ "$matches" != "1" ]]; then
		print_error "Buzz cross-repo target '$selector' matched $matches registered repo(s); expected 1"
		return 1
	fi
	# shellcheck disable=SC2016
	case "$state" in
	on) jq_filter='(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |= (.buzz_cross_repo = true)' ;;
	off) jq_filter='(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |= (.buzz_cross_repo = false)' ;;
	unset) jq_filter='(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |= del(.buzz_cross_repo)' ;;
	esac
	_repos_apply_jq_locked --arg selector "$selector" "$jq_filter"
	return $?
}

_repos_buzz_cross_repo_usage() {
	cat <<'EOF'
Usage: aidevops repos buzz-cross-repo <target> <state>

Configure opt-in Buzz Desktop cross-repo routing in ~/.config/aidevops/repos.json.

Targets & states:
  default <on|off>              Enable/disable registry default for maintained repos
  <slug|path> <on|off|unset>    Override one registered repo (false beats default)
  --all <on|off|unset>          Bulk set (on applies to maintained repos only)
EOF
	return 0
}

_repos_buzz_cross_repo() {
	local target="${1:-}"
	local state="${2:-}"
	case "$target" in
	"" | help | -h | --help)
		_repos_buzz_cross_repo_usage
		return 0
		;;
	default)
		case "$state" in
		on)
			set_buzz_cross_repo_default true || return $?
			print_success "Buzz cross-repo default enabled for maintained repositories"
			;;
		off)
			set_buzz_cross_repo_default false || return $?
			print_success "Buzz cross-repo default disabled"
			;;
		*)
			print_error "Usage: aidevops repos buzz-cross-repo default <on|off>"
			return 2
			;;
		esac
		return 0
		;;
	esac
	if [[ -z "$state" ]]; then
		print_error "Usage: aidevops repos buzz-cross-repo <default|slug|path|--all> <on|off|unset>"
		return 2
	fi
	set_repo_buzz_cross_repo "$target" "$state" || return $?
	print_success "Buzz cross-repo routing set to '${state}' for ${target}"
	return 0
}

# Enable/disable both checkpoint recovery policies without replacing other keys.
set_repo_checkpoint_policy() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_repo_checkpoint_policy_locked "$@"
	return $?
}

_set_repo_checkpoint_policy_locked() {
	local selector="$1" state="$2"
	local desired="false" matches="" slug="" login="" permission=""
	local temp_file=""
	case "$state" in
	on) desired="true" ;;
	off) ;;
	*) print_error "Checkpoint policy must be 'on' or 'off'"; return 2 ;;
	esac
	command -v jq &>/dev/null || { print_error "jq required for repo management"; return 1; }
	init_repos_file || return 1
	if [[ -d "$selector" ]]; then
		selector=$(cd "$selector" 2>/dev/null && pwd -P) || return 1
		selector=$(resolve_canonical_repo_path "$selector") || return 1
	fi
	matches=$(jq --arg selector "$selector" '[.initialized_repos[]?
		| select(.slug == $selector or .path == $selector)] | length' "$REPOS_FILE") || return 1
	if [[ "$matches" != "1" ]]; then
		print_error "Checkpoint policy requires exactly one registered repo for '$selector'; found $matches"
		return 1
	fi
	slug=$(jq -r --arg selector "$selector" '.initialized_repos[]
		| select(.slug == $selector or .path == $selector) | .slug // empty' "$REPOS_FILE") || return 1
	login=$(gh api user --jq '.login' 2>/dev/null) || login=""
	if [[ -z "$login" ]]; then
		print_error "Cannot identify current GitHub login; run gh auth login first"
		return 1
	fi
	if [[ "$desired" == "true" ]]; then
		if [[ -n "$slug" ]]; then
			permission=$(gh api "repos/$slug" --jq '.permissions.push' 2>/dev/null) || permission=""
		fi
		if [[ "$permission" != "true" ]]; then
			print_error "Cannot enable checkpoint policy for '$selector': current login requires verified push permission"
			return 1
		fi
	fi
	temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if ! jq --arg selector "$selector" --arg login "$login" --argjson desired "$desired" '
		(.initialized_repos[] | select(.slug == $selector or .path == $selector)).checkpoint_policy |=
			((. // {}) + {auto_resolve_decisions: $desired,
			 auto_continue_unknown_pending_work: $desired, configured_by: $login})
	' "$REPOS_FILE" >"$temp_file" || ! jq -e '.initialized_repos | type == "array"' "$temp_file" >/dev/null; then
		print_error "Checkpoint policy update produced an invalid registry; not writing it"
		return 1
	fi
	chmod 600 "$temp_file" && mv "$temp_file" "$REPOS_FILE" || return 1
	return 0
}

# Bulk operations deliberately reuse the single-repo permission and locking path.
set_owner_checkpoint_policy() {
	local owner="$1" state="$2"
	local selectors="" selector="" changed=0 skipped=0
	[[ -n "$owner" && "$owner" != */* && "$owner" != -* ]] || {
		print_error "Specify a GitHub owner, not a repository slug"
		return 2
	}
	init_repos_file || return 1
	selectors=$(jq -r --arg prefix "$owner/" '.initialized_repos[]?
		| select(.pulse == true and ((.slug // "") | ascii_downcase | startswith($prefix | ascii_downcase)))
		| .slug' "$REPOS_FILE") || return 1
	while IFS= read -r selector; do
		[[ -n "$selector" ]] || continue
		if set_repo_checkpoint_policy "$selector" "$state"; then
			changed=$((changed + 1))
		else
			skipped=$((skipped + 1))
		fi
	done <<<"$selectors"
	print_info "Checkpoint policy $state for owner $owner: changed=$changed skipped=$skipped (Pulse-enabled repos only)"
	[[ "$skipped" == "0" ]] || return 1
	return 0
}

# Set the explicit Actions capability without changing Pulse or maintenance.
set_repo_actions() {
	aidevops_with_registry_lock "$REPOS_FILE" _set_repo_actions_locked "$@"
	return $?
}

_set_repo_actions_locked() {
	local selector="$1" desired="$2" reason="${3:-}"
	local matches="" temp_file=""
	case "$desired" in
	available | unavailable) ;;
	*) return 1 ;;
	esac
	init_repos_file || return 1
	if [[ -d "$selector" ]]; then
		selector=$(resolve_canonical_repo_path "$selector") || return 1
	fi
	matches=$(jq -r --arg selector "$selector" '[.initialized_repos[]?
		| select(.slug == $selector or .path == $selector)] | length' "$REPOS_FILE") || return 1
	if [[ "$matches" != "1" ]]; then
		print_error "Expected one registered repository; found $matches"
		return 1
	fi
	temp_file="$AIDEVOPS_REGISTRY_TEMP_FILE"
	if ! jq --arg selector "$selector" --arg desired "$desired" --arg reason "$reason" '
		(.initialized_repos[] | select(.slug == $selector or .path == $selector)) |=
			(if $desired == "available" then del(.actions, .actions_reason)
			else .actions = $desired | if $reason != "" then .actions_reason = $reason
				else del(.actions_reason) end end)
	' "$REPOS_FILE" >"$temp_file" || ! jq -e '.initialized_repos | type == "array"' "$temp_file" >/dev/null; then
		rm -f "$temp_file"
		return 1
	fi
	if ! mv "$temp_file" "$REPOS_FILE"; then
		rm -f "$temp_file"
		return 1
	fi
	return 0
}

# Print effective maintenance state for a registered repository.
# Output: maintenance<TAB>pulse<TAB>slug<TAB>path
get_repo_maintenance_state() {
	local selector="$1"
	if [[ -d "$selector" ]]; then
		selector=$(cd "$selector" 2>/dev/null && pwd -P) || return 1
		selector=$(resolve_canonical_repo_path "$selector")
	fi
	jq -r --arg selector "$selector" '
		.initialized_repos[]?
		| select(.slug == $selector or .path == $selector)
		| [(if .maintenance == false then false else true end), (.pulse // false), (.slug // ""), (.path // "")]
		| @tsv
	' "$REPOS_FILE" 2>/dev/null
	return 0
}

# Get the maintainer GitHub username for a repo
# Fallback chain: maintainer field > slug owner > empty string
# Usage: get_repo_maintainer <slug>
get_repo_maintainer() {
	local slug="$1"

	if ! command -v jq &>/dev/null; then
		echo ""
		return 0
	fi

	local maintainer
	maintainer=$(jq -r --arg slug "$slug" \
		'.initialized_repos[] | select(.slug == $slug) | .maintainer // empty' \
		"$REPOS_FILE" 2>/dev/null) || maintainer=""

	if [[ -n "$maintainer" ]]; then
		echo "$maintainer"
		return 0
	fi

	# Fallback: extract owner from slug (owner/repo -> owner)
	if [[ -n "$slug" && "$slug" == *"/"* ]]; then
		echo "${slug%%/*}"
		return 0
	fi

	echo ""
	return 0
}

# Check if a repo needs upgrade (version behind current)
check_repo_needs_upgrade() {
	local repo_path="$1"
	local current_version
	current_version=$(get_version)

	if ! command -v jq &>/dev/null; then
		return 1
	fi

	local repo_version
	repo_version=$(jq -r --arg path "$repo_path" '.initialized_repos[] | select(.path == $path) | .version' "$REPOS_FILE" 2>/dev/null)

	if [[ -z "$repo_version" || "$repo_version" == "null" ]]; then
		return 1
	fi

	# Compare versions (simple string comparison works for semver)
	if [[ "$repo_version" != "$current_version" ]]; then
		return 0 # needs upgrade
	fi
	return 1 # up to date
}

# Check if a planning file needs upgrading (version mismatch or missing TOON markers)
# Usage: check_planning_file_version <file> <template>
# Returns 0 if upgrade needed, 1 if up to date
check_planning_file_version() {
	local file="$1" template="$2"
	if [[ -f "$file" ]]; then
		if ! grep -q "TOON:meta" "$file" 2>/dev/null; then
			return 0
		fi
		local current_ver template_ver
		current_ver=$(grep -A1 "TOON:meta" "$file" 2>/dev/null | tail -1 | cut -d',' -f1)
		template_ver=$(grep -A1 "TOON:meta" "$template" 2>/dev/null | tail -1 | cut -d',' -f1)
		if [[ -n "$template_ver" ]] && [[ "$current_ver" != "$template_ver" ]]; then
			return 0
		fi
		return 1
	else
		# No file = no upgrade needed (init would create it)
		return 1
	fi
}

# Check if a repo's planning templates need upgrading
# Returns 0 if any planning file needs upgrade
check_planning_needs_upgrade() {
	local repo_path="$1"
	local todo_file="$repo_path/TODO.md"
	local plans_file="$repo_path/todo/PLANS.md"
	local todo_template="$AGENTS_DIR/templates/todo-template.md"
	local plans_template="$AGENTS_DIR/templates/plans-template.md"

	[[ ! -f "$todo_template" ]] && return 1

	if check_planning_file_version "$todo_file" "$todo_template"; then
		return 0
	fi
	if [[ -f "$plans_template" ]] && check_planning_file_version "$plans_file" "$plans_template"; then
		return 0
	fi
	return 1
}

# Detect if current directory has aidevops but isn't registered
detect_unregistered_repo() {
	local project_root

	# Check if in a git repo
	if ! git rev-parse --is-inside-work-tree &>/dev/null; then
		return 1
	fi

	project_root=$(git rev-parse --show-toplevel 2>/dev/null)

	# Check for .aidevops.json
	if [[ ! -f "$project_root/.aidevops.json" ]]; then
		return 1
	fi

	init_repos_file

	if ! command -v jq &>/dev/null; then
		return 1
	fi

	# Check if already registered
	if jq -e --arg path "$project_root" '.initialized_repos[] | select(.path == $path)' "$REPOS_FILE" &>/dev/null; then
		return 1 # already registered
	fi

	# Not registered - return the path
	echo "$project_root"
	return 0
}

# Refresh the configured upstream for a protected branch and record its state.
# A branch without a configured remote upstream remains valid for local-only use.
_protected_branch_refresh_upstream() {
	local current_branch="$1"
	_PROTECTED_BRANCH_UPSTREAM=""
	_PROTECTED_BRANCH_AHEAD=0
	_PROTECTED_BRANCH_BEHIND=0

	local remote="" merge_ref="" remote_branch="" remote_tracking_ref=""
	remote=$(git config --get "branch.${current_branch}.remote" 2>/dev/null || true)
	merge_ref=$(git config --get "branch.${current_branch}.merge" 2>/dev/null || true)
	[[ -n "$remote" && "$remote" != "." && "$merge_ref" == refs/heads/* ]] || return 0

	remote_branch="${merge_ref#refs/heads/}"
	remote_tracking_ref="refs/remotes/${remote}/${remote_branch}"
	if ! git fetch --quiet "$remote" "+${merge_ref}:${remote_tracking_ref}"; then
		print_error "Could not refresh ${remote}/${remote_branch}; refusing protected-branch initialization"
		return 1
	fi

	_PROTECTED_BRANCH_UPSTREAM="${remote}/${remote_branch}"
	local counts=""
	counts=$(git rev-list --left-right --count "HEAD...${_PROTECTED_BRANCH_UPSTREAM}" 2>/dev/null) || {
		print_error "Could not compare ${current_branch} with ${_PROTECTED_BRANCH_UPSTREAM}"
		return 1
	}
	read -r _PROTECTED_BRANCH_AHEAD _PROTECTED_BRANCH_BEHIND <<<"$counts"
	return 0
}

_protected_branch_worktree_path() {
	local branch_name="$1"
	git worktree list --porcelain | awk -v branch_ref="refs/heads/${branch_name}" '
		/^worktree / { path = substr($0, 10) }
		$0 == "branch " branch_ref { print path; exit }
	'
	return 0
}

_protected_branch_create_worktree() {
	local suggested_branch="$1"
	local upstream="$2"
	local fallback_dir="$3"
	local worktree_dir="$fallback_dir"

	if [[ -f "$AGENTS_DIR/scripts/worktree-helper.sh" ]]; then
		local -a worktree_args=(add "$suggested_branch")
		[[ -n "$upstream" ]] && worktree_args+=(--base "$upstream")
		bash "$AGENTS_DIR/scripts/worktree-helper.sh" "${worktree_args[@]}" || {
			print_error "Failed to create worktree via worktree-helper.sh"
			return 1
		}
		worktree_dir=$(_protected_branch_worktree_path "$suggested_branch")
		if [[ -z "$worktree_dir" || ! -d "$worktree_dir" ]]; then
			print_error "Could not resolve the worktree created for $suggested_branch"
			return 1
		fi
	else
		local worktree_base="${upstream:-HEAD}"
		(
			# Isolate shared registry globals from the interactive CLI.
			# shellcheck source=../shared-worktree-create.sh
			source "${BASH_SOURCE[0]%/*}/../shared-worktree-create.sh" || exit 1
			worktree_create_registered . "$worktree_dir" "$worktree_base" -b "$suggested_branch"
		) || {
			print_error "Failed to create worktree"
			return 1
		}
	fi

	export WORKTREE_PATH="$worktree_dir"
	echo ""
	print_success "Worktree created at: $worktree_dir"
	print_info "Switching to: $worktree_dir"
	echo ""
	cd "$worktree_dir" || return 1
	return 0
}

# Check if on protected branch and offer worktree creation
# Returns 0 if safe to proceed, 1 if user cancelled
# Sets WORKTREE_PATH if worktree was created
check_protected_branch() {
	local branch_type="${1:-chore}"
	local branch_suffix="${2:-aidevops-setup}"

	# Not in a git repo - skip check
	if ! git rev-parse --is-inside-work-tree &>/dev/null; then
		return 0
	fi

	local current_branch
	current_branch=$(git branch --show-current 2>/dev/null || echo "")

	# Not on a protected branch - safe to proceed
	if [[ ! "$current_branch" =~ ^(main|master)$ ]]; then
		return 0
	fi

	local project_root
	project_root=$(git rev-parse --show-toplevel)
	local repo_name
	repo_name=$(basename "$project_root")
	local suggested_branch="$branch_type/$branch_suffix"
	local _PROTECTED_BRANCH_UPSTREAM=""
	local _PROTECTED_BRANCH_AHEAD=0
	local _PROTECTED_BRANCH_BEHIND=0
	_protected_branch_refresh_upstream "$current_branch" || return 1

	local choice
	# In non-interactive (non-TTY) contexts, auto-select option 1 (create worktree)
	# without prompting. This prevents read from blocking or getting EOF in CI/AI
	# assistant environments, which could cause silent script termination with set -e.
	if [[ -n "${AIDEVOPS_PROTECTED_BRANCH_CHOICE:-}" ]]; then
		choice="$AIDEVOPS_PROTECTED_BRANCH_CHOICE"
	elif [[ -t 0 ]]; then
		echo ""
		print_warning "On protected branch '$current_branch'"
		echo ""
		echo "Options:"
		echo "  1. Create worktree: $suggested_branch (recommended)"
		if [[ "$_PROTECTED_BRANCH_BEHIND" -gt 0 ]]; then
			echo "  2. Continue on $current_branch (unavailable: behind ${_PROTECTED_BRANCH_UPSTREAM} by ${_PROTECTED_BRANCH_BEHIND})"
		else
			echo "  2. Continue on $current_branch (commits directly to main)"
		fi
		echo "  3. Cancel"
		echo ""
		read -r -p "Choice [1]: " choice
		choice="${choice:-1}"
	else
		# Non-interactive: auto-create worktree (safest default)
		choice="1"
		print_info "Non-interactive mode: auto-selecting worktree creation for '$suggested_branch'"
	fi

	case "$choice" in
	1)
		local worktree_dir
		worktree_dir="$(dirname "$project_root")/${repo_name}-${branch_type}-${branch_suffix}"
		print_info "Creating worktree for $suggested_branch..."
		_protected_branch_create_worktree "$suggested_branch" "$_PROTECTED_BRANCH_UPSTREAM" "$worktree_dir" || return 1
		return 0
		;;
	2)
		if [[ "$_PROTECTED_BRANCH_BEHIND" -gt 0 ]]; then
			if [[ "$_PROTECTED_BRANCH_AHEAD" -gt 0 ]]; then
				print_error "Cannot initialize directly on diverged $current_branch (${_PROTECTED_BRANCH_AHEAD} ahead, ${_PROTECTED_BRANCH_BEHIND} behind ${_PROTECTED_BRANCH_UPSTREAM})"
			else
				print_error "Cannot initialize directly on stale $current_branch (${_PROTECTED_BRANCH_BEHIND} behind ${_PROTECTED_BRANCH_UPSTREAM})"
			fi
			print_info "Choose the recommended worktree option; it starts from the refreshed remote tip"
			return 1
		fi
		print_warning "Continuing on $current_branch - changes will commit directly"
		return 0
		;;
	3 | *)
		print_info "Cancelled"
		return 1
		;;
	esac
}
