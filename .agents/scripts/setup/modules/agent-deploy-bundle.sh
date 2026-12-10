#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runtime bundle staging, validation, pruning and activation functions.
# Sourced by agent-deploy.sh (GH#37253); moved verbatim, no behaviour change.
#
# Part of aidevops setup.sh modularization

# Include guard
[[ -n "${_AGENT_DEPLOY_BUNDLE_LOADED:-}" ]] && return 0
_AGENT_DEPLOY_BUNDLE_LOADED=1

# Runtime bundles keep every executable part of one framework revision under an
# immutable directory. ~/.aidevops/agents is only the atomic activation link.
_AIDEVOPS_STAGED_BUNDLE_DIR=""
_AIDEVOPS_PREVIOUS_BUNDLE_ROOT=""
# Commit the current stage copied from; post-copy checks compare against it.
_AIDEVOPS_STAGED_SOURCE_SHA=""
[[ -z "${_AIDEVOPS_BUNDLE_UNKNOWN+x}" ]] && _AIDEVOPS_BUNDLE_UNKNOWN="unknown"

_runtime_bundle_sha256_file() {
	local file="$1"
	if command -v sha256sum >/dev/null 2>&1; then
		sha256sum "$file" | cut -d' ' -f1
	elif command -v shasum >/dev/null 2>&1; then
		shasum -a 256 "$file" | cut -d' ' -f1
	else
		openssl dgst -sha256 "$file" | sed 's/^.*= //'
	fi
	return 0
}

_runtime_bundle_resolve_root() {
	local agents_path="$1"
	[[ -d "$agents_path" ]] || return 1
	(cd "$agents_path" && pwd -P) || return 1
	return 0
}

# Plugin namespaces are copied per bundle. User-owned custom/ and draft/ are
# not: they live in the stable user-state root (GH#34088).
_runtime_bundle_copy_preserved_dirs() {
	local current_root="$1"
	local candidate_root="$2"
	shift 2
	local preserved_dir=""
	local -a preserved_dirs=("$@")

	[[ "${#preserved_dirs[@]}" -gt 0 ]] || return 0
	for preserved_dir in "${preserved_dirs[@]}"; do
		[[ -n "$preserved_dir" && -d "$current_root/$preserved_dir" ]] || continue
		rm -rf "${candidate_root:?}/$preserved_dir"
		cp -a "$current_root/$preserved_dir" "$candidate_root/$preserved_dir" || return 1
	done
	return 0
}

# ----- stable user-owned agent state (GH#34088) ---------------------------
# custom/ and draft/ used to be copied into every immutable bundle, so absolute
# links (package current/previous pointers, entry points) kept targeting the
# older bundle and dangled once it was pruned. They now live once, outside
# runtime-bundles/, and each bundle exposes them through agents/{custom,draft}
# links, so ~/.aidevops/agents/custom/... remains the documented path.
_RUNTIME_BUNDLE_USER_STATE_DIRS=("custom" "draft")

_runtime_bundle_user_state_root() {
	local target_dir="$1"
	printf '%s/user-agents\n' "${target_dir%/*}"
	return 0
}

# _runtime_bundle_rebase_user_link link name stable_dir current_root bundles_dir
# Rewrite one absolute link whose target lies inside a bundle-scoped copy of
# custom/ or draft/ to the equivalent stable path. Other links are untouched.
_runtime_bundle_rebase_user_link() {
	local link_path="$1"
	local name="$2"
	local stable_dir="$3"
	local current_root="$4"
	local bundles_dir="$5"
	local link_target="" suffix="" rest="" bundle_id=""

	link_target=$(readlink "$link_path") || return 1
	[[ "$link_target" == /* ]] || return 0
	if [[ "$link_target" == "$current_root/$name" || "$link_target" == "$current_root/$name/"* ]]; then
		suffix="${link_target#"$current_root/$name"}"
	elif [[ -n "$bundles_dir" && "$link_target" == "$bundles_dir/"* ]]; then
		rest="${link_target#"$bundles_dir/"}"
		bundle_id="${rest%%/*}"
		rest="${rest#*/}"
		[[ -n "$bundle_id" && "$bundle_id" != "$rest" ]] || return 0
		if [[ "$rest" == "agents/$name" ]]; then
			suffix=""
		elif [[ "$rest" == "agents/$name/"* ]]; then
			suffix="${rest#"agents/$name"}"
		else
			return 0
		fi
	else
		return 0
	fi
	rm -f "$link_path" || return 1
	ln -s "${stable_dir}${suffix}" "$link_path" || return 1
	return 0
}

# Report (never edit) Python environments that still embed a runtime-bundle
# path; rewriting shebangs or pyvenv.cfg in place produces broken interpreters.
_runtime_bundle_report_bundle_bound_venvs() {
	local stable_dir="$1"
	local cfg_file="" venv_dir="" count=0

	while IFS= read -r cfg_file; do
		[[ -n "$cfg_file" ]] || continue
		venv_dir="${cfg_file%/pyvenv.cfg}"
		if grep -q '/runtime-bundles/' "$cfg_file" 2>/dev/null ||
			grep -lq '^#!.*/runtime-bundles/' "$venv_dir"/bin/* 2>/dev/null; then
			count=$((count + 1))
			print_warning "  Python environment still bound to a runtime bundle: ${venv_dir#"$stable_dir"/} — re-create it under ~/.aidevops/agents/${stable_dir##*/}/"
		fi
	done < <(find "$stable_dir" -name pyvenv.cfg -type f 2>/dev/null)
	[[ "$count" -eq 0 ]] || print_info "  Re-create the reported environments before the old bundle is pruned; they were not modified"
	return 0
}

# _runtime_bundle_migrate_user_state current_root user_root bundles_dir
# Idempotent, no-clobber migration of the active bundle's real custom/ and
# draft/ into the stable root. The legacy in-bundle copy is left in place until
# that bundle is pruned, so rollback to a pre-migration bundle still works.
_runtime_bundle_migrate_user_state() {
	local current_root="$1"
	local user_root="$2"
	local bundles_dir="$3"
	local name="" legacy_dir="" stable_dir="" stage_dir="" link_path=""

	mkdir -p "$user_root" || return 1
	for name in "${_RUNTIME_BUNDLE_USER_STATE_DIRS[@]}"; do
		legacy_dir="$current_root/$name"
		stable_dir="$user_root/$name"
		if [[ -e "$stable_dir" || -L "$stable_dir" ]]; then
			[[ -d "$stable_dir" && ! -L "$stable_dir" ]] || {
				print_error "Stable user agent state is not a real directory: $stable_dir"
				return 1
			}
			continue
		fi
		if [[ -n "$current_root" && -d "$legacy_dir" && ! -L "$legacy_dir" ]]; then
			stage_dir=$(mktemp -d "$user_root/.${name}.migrate.XXXXXX") || return 1
			rmdir "$stage_dir" || return 1
			if ! cp -a "$legacy_dir" "$stage_dir"; then
				rm -rf "$stage_dir"
				return 1
			fi
			while IFS= read -r link_path; do
				[[ -n "$link_path" ]] || continue
				_runtime_bundle_rebase_user_link "$link_path" "$name" "$stable_dir" \
					"$current_root" "$bundles_dir" || {
					rm -rf "$stage_dir"
					return 1
				}
			done < <(find "$stage_dir" -type l 2>/dev/null)
			# No clobber: a setup that migrated first wins. If one appears between
			# the check and the rename, mv nests this copy inside it; remove that.
			if [[ -e "$stable_dir" || -L "$stable_dir" ]]; then
				rm -rf "$stage_dir"
				continue
			fi
			mv "$stage_dir" "$stable_dir" || {
				rm -rf "$stage_dir"
				return 1
			}
			if [[ -e "$stable_dir/${stage_dir##*/}" ]]; then
				rm -rf "${stable_dir:?}/${stage_dir##*/}"
				continue
			fi
			print_info "  Migrated agents/$name to stable user state (~/.aidevops/${user_root##*/}/$name)"
			_runtime_bundle_report_bundle_bound_venvs "$stable_dir"
		else
			mkdir -p "$stable_dir" || return 1
		fi
	done
	return 0
}

# Expose the stable user-state directories inside a staged bundle.
_runtime_bundle_link_user_state() {
	local candidate_root="$1"
	local user_root="$2"
	local name=""

	for name in "${_RUNTIME_BUNDLE_USER_STATE_DIRS[@]}"; do
		[[ -d "$user_root/$name" ]] || return 1
		rm -rf "${candidate_root:?}/$name"
		ln -s "$user_root/$name" "$candidate_root/$name" || return 1
	done
	return 0
}

# Move the user-owned plist override out of the replaceable runtime bundle.
# The no-clobber hard link makes concurrent setup runs converge without
# overwriting an existing stable config. No file contents are logged.
_runtime_bundle_migrate_plist_env_overrides() {
	local current_root="$1"
	local legacy_file="$current_root/configs/plist-env-overrides.json"
	local config_dir="$HOME/.config/aidevops"
	local stable_file="$config_dir/plist-env-overrides.json"
	local migration_tmp=""

	[[ -f "$stable_file" || ! -f "$legacy_file" ]] && return 0
	mkdir -p "$config_dir" || return 1
	migration_tmp=$(mktemp "$config_dir/.plist-env-overrides.json.XXXXXX") || return 1
	if ! cp "$legacy_file" "$migration_tmp" || ! chmod 600 "$migration_tmp"; then
		rm -f "$migration_tmp"
		return 1
	fi
	if ! ln "$migration_tmp" "$stable_file" 2>/dev/null && [[ ! -f "$stable_file" ]]; then
		rm -f "$migration_tmp"
		return 1
	fi
	rm -f "$migration_tmp"
	print_info "  Migrated plist environment overrides to ~/.config/aidevops/plist-env-overrides.json"
	return 0
}

# t19058: resolve the source commit once per stage. The bundle ID, the copied
# tree and the manifest git_sha must describe one commit even when the
# canonical checkout fast-forwards during the multi-minute post-copy steps.
_runtime_bundle_source_sha() {
	local repo_dir="$1"
	local source_sha=""
	source_sha=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null) || source_sha=""
	[[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || source_sha="$_AIDEVOPS_BUNDLE_UNKNOWN"
	printf '%s' "$source_sha"
	return 0
}

# A checkout that moved while its tree was being copied may have produced a
# mixed-commit bundle; refuse it rather than label it with either commit.
_runtime_bundle_assert_source_unchanged() {
	local repo_dir="$1"
	local staged_sha="$2"
	local current_sha=""
	current_sha=$(_runtime_bundle_source_sha "$repo_dir")
	if [[ "$current_sha" != "$staged_sha" ]]; then
		print_error "Source checkout moved from ${staged_sha:0:12} to ${current_sha:0:12} during the runtime bundle copy; refusing a mixed-commit bundle"
		return 1
	fi
	return 0
}

_runtime_bundle_write_manifest() {
	local bundle_dir="$1"
	local repo_dir="$2"
	local plugins_file="$3"
	local staged_sha="${4:-}"
	local agents_root="$bundle_dir/agents"
	local manifest_tmp="$bundle_dir/manifest.tmp"
	local framework_version="$_AIDEVOPS_BUNDLE_UNKNOWN"
	local git_sha="$_AIDEVOPS_BUNDLE_UNKNOWN"
	local file_count="0"
	local bundle_size_bytes=""
	local missing_sha="missing"
	local cli_sha="$missing_sha"
	local plugin_entry_sha="$missing_sha"
	local plugin_v2_entry_sha="$missing_sha"
	local plugin_v2_loader_sha="$missing_sha"
	local plugin_v2_loader_package_sha="$missing_sha"
	local manifest_bundle_id="${bundle_dir##*/}"
	manifest_bundle_id="${manifest_bundle_id#.staging.}"

	[[ -r "$agents_root/VERSION" ]] && IFS= read -r framework_version <"$agents_root/VERSION"
	if [[ -n "$staged_sha" ]]; then
		git_sha="$staged_sha"
	else
		git_sha=$(git -C "$repo_dir" rev-parse HEAD 2>/dev/null || printf '%s' "$_AIDEVOPS_BUNDLE_UNKNOWN")
	fi
	file_count=$(_count_deployed_agent_files "$agents_root")
	bundle_size_bytes=$(_runtime_bundle_measure_size_bytes "$bundle_dir" 2>/dev/null || printf '')
	[[ -f "$agents_root/aidevops.sh" ]] && cli_sha=$(_runtime_bundle_sha256_file "$agents_root/aidevops.sh")
	if [[ -f "$agents_root/plugins/opencode-aidevops/index.mjs" ]]; then
		plugin_entry_sha=$(_runtime_bundle_sha256_file "$agents_root/plugins/opencode-aidevops/index.mjs")
	fi
	if [[ -f "$agents_root/plugins/opencode-aidevops/v2.mjs" ]]; then
		plugin_v2_entry_sha=$(_runtime_bundle_sha256_file "$agents_root/plugins/opencode-aidevops/v2.mjs")
	fi
	if [[ -f "$agents_root/plugins/opencode-aidevops/v2-plugin/index.mjs" ]]; then
		plugin_v2_loader_sha=$(_runtime_bundle_sha256_file "$agents_root/plugins/opencode-aidevops/v2-plugin/index.mjs")
	fi
	if [[ -f "$agents_root/plugins/opencode-aidevops/v2-plugin/package.json" ]]; then
		plugin_v2_loader_package_sha=$(_runtime_bundle_sha256_file "$agents_root/plugins/opencode-aidevops/v2-plugin/package.json")
	fi

	{
		printf 'schema=1\n'
		printf 'status=validated\n'
		printf 'bundle_id=%s\n' "$manifest_bundle_id"
		printf 'framework_version=%s\n' "$framework_version"
		printf 'cli_compatibility=%s\n' "$framework_version"
		printf 'git_sha=%s\n' "$git_sha"
		printf 'agents_file_count=%s\n' "$file_count"
		if [[ -n "$bundle_size_bytes" ]]; then
			printf 'bundle_size_bytes=%s\n' "$bundle_size_bytes"
		fi
		printf 'cli_sha256=%s\n' "$cli_sha"
		printf 'plugin_entry_sha256=%s\n' "$plugin_entry_sha"
		printf 'plugin_v2_entry_sha256=%s\n' "$plugin_v2_entry_sha"
		printf 'plugin_v2_loader_sha256=%s\n' "$plugin_v2_loader_sha"
		printf 'plugin_v2_loader_package_sha256=%s\n' "$plugin_v2_loader_package_sha"
		if declare -F runtime_bundle_plugin_manifest_fields >/dev/null 2>&1; then
			runtime_bundle_plugin_manifest_fields "$agents_root" "$plugins_file"
		else
			printf 'plugin_registry_sha256=unavailable\n'
		fi
	} >"$manifest_tmp" || return 1
	mv "$manifest_tmp" "$bundle_dir/manifest" || return 1
	cp "$bundle_dir/manifest" "$agents_root/.bundle-manifest" || return 1
	return 0
}

_runtime_bundle_manifest_value() {
	local manifest_file="$1"
	local key="$2"
	local line=""

	[[ -r "$manifest_file" ]] || return 1
	while IFS= read -r line || [[ -n "$line" ]]; do
		case "$line" in
		"${key}="*)
			printf '%s' "${line#*=}"
			return 0
			;;
		esac
	done <"$manifest_file"
	return 1
}

_runtime_bundle_compare_versions() {
	local left="$1"
	local right="$2"
	local left_major="" left_minor="" left_patch=""
	local right_major="" right_minor="" right_patch=""

	left="${left#v}"
	right="${right#v}"
	[[ "$left" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	[[ "$right" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	IFS='.' read -r left_major left_minor left_patch <<<"$left"
	IFS='.' read -r right_major right_minor right_patch <<<"$right"

	if ((10#$left_major < 10#$right_major)); then
		printf '%s' '-1'
		return 0
	fi
	if ((10#$left_major > 10#$right_major)); then
		printf '%s' '1'
		return 0
	fi
	if ((10#$left_minor < 10#$right_minor)); then
		printf '%s' '-1'
		return 0
	fi
	if ((10#$left_minor > 10#$right_minor)); then
		printf '%s' '1'
		return 0
	fi
	if ((10#$left_patch < 10#$right_patch)); then
		printf '%s' '-1'
		return 0
	fi
	if ((10#$left_patch > 10#$right_patch)); then
		printf '%s' '1'
		return 0
	fi
	printf '%s' '0'
	return 0
}

# Print a reason when setup is attempting to activate a candidate that is older
# than the active global runtime. Missing comparison evidence intentionally
# prints nothing. Explicit rollback tooling uses its own audited link transition
# and does not route through setup activation.
_runtime_bundle_stale_candidate_reason() {
	local bundle_dir="$1"
	local active_root="$2"
	local candidate_manifest="$bundle_dir/manifest"
	local active_manifest="$active_root/.bundle-manifest"
	local candidate_version="" active_version="" version_relation=""
	local candidate_sha="" active_sha=""
	local repo_dir="${INSTALL_DIR:-}"

	candidate_version=$(_runtime_bundle_manifest_value "$candidate_manifest" framework_version 2>/dev/null || :)
	active_version=$(_runtime_bundle_manifest_value "$active_manifest" framework_version 2>/dev/null || :)
	if [[ -n "$candidate_version" && -n "$active_version" ]]; then
		version_relation=$(_runtime_bundle_compare_versions "$candidate_version" "$active_version" 2>/dev/null || :)
		if [[ "$version_relation" == "-1" ]]; then
			printf 'candidate version %s is older than active version %s' "$candidate_version" "$active_version"
			return 0
		fi
	fi

	candidate_sha=$(_runtime_bundle_manifest_value "$candidate_manifest" git_sha 2>/dev/null || :)
	active_sha=$(_runtime_bundle_manifest_value "$active_manifest" git_sha 2>/dev/null || :)
	[[ -n "$repo_dir" && "$candidate_sha" != "$active_sha" ]] || return 0
	[[ "$candidate_sha" =~ ^[0-9a-fA-F]{7,64}$ ]] || return 0
	[[ "$active_sha" =~ ^[0-9a-fA-F]{7,64}$ ]] || return 0
	git -C "$repo_dir" cat-file -e "${candidate_sha}^{commit}" 2>/dev/null || return 0
	git -C "$repo_dir" cat-file -e "${active_sha}^{commit}" 2>/dev/null || return 0
	if git -C "$repo_dir" merge-base --is-ancestor "$candidate_sha" "$active_sha" 2>/dev/null; then
		printf 'candidate source %.12s is an ancestor of active source %.12s' "$candidate_sha" "$active_sha"
	fi
	return 0
}

# Compare a runtime root's source-access files with the installed broker.
# Symlinked or partially installed brokers never match.
# Args: runtime agents root, broker dir
# Returns: 0 when every present file matches; 1 after printing the first
#          mismatching file name.
_runtime_bundle_source_access_matches_broker() {
	local agents_root="$1"
	local broker_dir="$2"
	local name="" candidate="" installed=""

	for name in source-access-helper.py source_access_core.py source_access_documents.py; do
		candidate="$agents_root/scripts/$name"
		installed="$broker_dir/$name"
		# Older signed helpers do not import the extracted documents module.
		if [[ "$name" == "source_access_documents.py" && ! -e "$candidate" && ! -L "$candidate" ]]; then
			continue
		fi
		if [[ -L "$broker_dir" || ! -f "$candidate" || -L "$candidate" ||
			! -f "$installed" || -L "$installed" ]] || ! cmp -s "$candidate" "$installed"; then
			printf '%s' "$name"
			return 1
		fi
	done
	return 0
}

# Read-only diagnostic helper (GH#42567): distinguish a candidate whose
# source-access broker files match the repo's local v<VERSION> tag (rc 0) from
# one carrying unreleased main commits beyond v<VERSION> (rc 2), or untagged /
# synthetic fixtures (rc 1). Never grants trust; setup_source_access_broker
# remains the sole signed-tag cryptographic verifier.
_runtime_bundle_source_access_release_state() {
	local agents_root="$1"
	local repo_dir="${2:-${INSTALL_DIR:-}}"
	local version_file="" version="" tag="" name="" candidate=""
	local tmp_blob="" candidate_ver=""

	[[ -n "$repo_dir" && -d "$repo_dir/.git" ]] || return 1
	version_file="$repo_dir/VERSION"
	[[ -r "$version_file" ]] || return 1
	IFS= read -r version <"$version_file" || version=""
	version="${version#"${version%%[![:space:]]*}"}"
	version="${version%"${version##*[![:space:]]}"}"
	[[ -n "$version" ]] || return 1
	if [[ "$agents_root" != "$repo_dir/.agents" ]]; then
		[[ -r "$agents_root/VERSION" ]] || return 1
		IFS= read -r candidate_ver <"$agents_root/VERSION" || candidate_ver=""
		candidate_ver="${candidate_ver#"${candidate_ver%%[![:space:]]*}"}"
		candidate_ver="${candidate_ver%"${candidate_ver##*[![:space:]]}"}"
		[[ "$candidate_ver" == "$version" ]] || return 1
	fi
	tag="v${version}"
	git -C "$repo_dir" rev-parse --verify --quiet "${tag}^{commit}" >/dev/null 2>&1 || return 1

	tmp_blob=$(mktemp) || return 1
	for name in source-access-helper.py source_access_core.py source_access_documents.py; do
		candidate="$agents_root/scripts/$name"
		if ! git -C "$repo_dir" cat-file -e "${tag}:.agents/scripts/${name}" 2>/dev/null; then
			if [[ -e "$candidate" || -L "$candidate" ]]; then
				rm -f "$tmp_blob"
				printf '%s' "$tag"
				return 2
			fi
			continue
		fi
		if [[ ! -f "$candidate" || -L "$candidate" ]]; then
			rm -f "$tmp_blob"
			printf '%s' "$tag"
			return 2
		fi
		if ! git -C "$repo_dir" show "${tag}:.agents/scripts/${name}" >"$tmp_blob" 2>/dev/null; then
			rm -f "$tmp_blob"
			return 1
		fi
		if ! cmp -s "$candidate" "$tmp_blob"; then
			rm -f "$tmp_blob"
			printf '%s' "$tag"
			return 2
		fi
	done
	rm -f "$tmp_blob"
	printf '%s' "$tag"
	return 0
}

# This is a deployment compatibility check, not an approval or trust grant.
# Preserve an installed broker's working read flow instead of activating newer
# helpers that its byte-for-byte runtime check will reject. First installations
# without a broker retain the existing fail-closed approval provisioning path.
# GH#40147: when the active runtime already differs from the broker there is
# no working flow to preserve (the approval plugin's sha256 check fails closed
# either way), so deploy with a reconcile warning instead of freezing every
# unrelated runtime fix until a privileged ceremony runs.
# Args: candidate agents root, broker dir (empty = default), active target dir
_runtime_bundle_check_source_access_broker() {
	local agents_root="$1"
	local broker_dir="${2:-/etc/aidevops/source-access}"
	local active_root="${3:-}"
	local name="" active_name="" release_tag="" release_rc=0

	[[ -f "$agents_root/plugins/opencode-aidevops/source-access-approval.mjs" ]] || return 0
	[[ -e "$broker_dir" || -L "$broker_dir" ]] || return 0
	name=$(_runtime_bundle_source_access_matches_broker "$agents_root" "$broker_dir") && return 0
	if [[ -n "$active_root" && -d "$active_root" ]] &&
		! active_name=$(_runtime_bundle_source_access_matches_broker "$active_root" "$broker_dir"); then
		print_warning "Deploying runtime although source-access $name differs from the installed broker: the active runtime already differs ($active_name), so source-access approvals stay fail-closed either way. From a matching signed release, run 'aidevops setup --scope source-access' in an attached terminal to reconcile the broker (GH#40147)."
		return 0
	fi
	release_tag=$(_runtime_bundle_source_access_release_state "$agents_root" "${INSTALL_DIR:-}") || release_rc=$?
	if [[ "$release_rc" -eq 0 && -n "$release_tag" ]]; then
		print_error "Refusing incompatible source-access runtime deployment: $name in release ${release_tag} differs from the installed broker. The active runtime is unchanged. Run 'aidevops setup --scope source-access' in an attached terminal (or rerun 'aidevops update' interactively) to reconcile the broker from the matching signed release before retrying deployment."
	elif [[ "$release_rc" -eq 2 && -n "$release_tag" ]]; then
		print_error "Refusing incompatible source-access runtime deployment (unreleased main): $name has unreleased changes beyond ${release_tag} that differ from the installed broker. The active runtime is unchanged intentionally while awaiting the next matching signed release; setup from an unreleased installer cannot repair this mismatch."
	else
		print_error "Refusing incompatible source-access runtime deployment: $name differs from the installed broker. The active runtime is unchanged. Use a matching signed release and reconcile the broker with 'aidevops setup --scope source-access' before retrying deployment; setup from an unreleased installer cannot repair this mismatch."
	fi
	return 78 # EX_CONFIG: retrying full setup cannot repair this refusal
}

_runtime_bundle_validate() {
	local bundle_dir="$1"
	local source_dir="$2"
	# The version read when the stage pinned its commit; the live checkout may
	# carry a newer release bump by the time validation runs (t19058).
	local repo_version="${3:-$_AIDEVOPS_BUNDLE_UNKNOWN}"
	local agents_root="$bundle_dir/agents"
	local bundle_version=""

	_verify_deployed_agents_tree "$agents_root" || return 1
	_verify_deployed_core_plugin_freshness "$source_dir" "$agents_root" || return 1
	[[ -x "$agents_root/aidevops.sh" && -r "$bundle_dir/manifest" ]] || return 1
	grep -q '^status=validated$' "$bundle_dir/manifest" || return 1
	if [[ -r "${INSTALL_DIR:-}/VERSION" ]]; then
		if [[ "$repo_version" == "$_AIDEVOPS_BUNDLE_UNKNOWN" ]]; then
			IFS= read -r repo_version <"${INSTALL_DIR}/VERSION" || repo_version=""
		fi
		IFS= read -r bundle_version <"$agents_root/VERSION" || bundle_version=""
		[[ -n "$repo_version" && "$repo_version" == "$bundle_version" ]] || return 1
	fi
	return 0
}

_runtime_bundle_active_matches_clean_source() {
	local repo_dir="$1"
	local source_dir="$2"
	local target_dir="$3"
	local plugins_file="$4"
	local active_root="" bundle_dir="" manifest_file=""
	local source_sha="" manifest_sha="" dirty_output=""
	local repo_version="" manifest_version=""
	local cli_sha="" manifest_cli_sha=""
	local plugin_count="" expected_registry_sha="none" manifest_registry_sha=""
	local plan_reminder="$HOME/.aidevops/cache/opencode-prompts/plan-reminder.txt"

	[[ "${AIDEVOPS_FORCE_REDEPLOY_AGENTS:-0}" != "1" ]] || return 1
	[[ "${CLEAN_MODE:-false}" != "true" ]] || return 1
	[[ -z "${AIDEVOPS_BUNDLE_FAIL_AT:-}" && -z "${AIDEVOPS_UPDATE_ROLLBACK_RECEIPT:-}" ]] || return 1
	[[ -L "$target_dir" ]] || return 1
	active_root=$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null) || return 1
	bundle_dir="${active_root%/agents}"
	manifest_file="$bundle_dir/manifest"
	[[ "$bundle_dir" != "$active_root" && -r "$manifest_file" ]] || return 1
	[[ "$(_runtime_bundle_manifest_value "$manifest_file" status 2>/dev/null || printf '')" == "validated" ]] || return 1

	source_sha=$(_runtime_bundle_source_sha "$repo_dir")
	[[ "$source_sha" =~ ^[0-9a-f]{40}$ ]] || return 1
	manifest_sha=$(_runtime_bundle_manifest_value "$manifest_file" git_sha 2>/dev/null || printf '')
	[[ "$source_sha" == "$manifest_sha" ]] || return 1
	dirty_output=$(git -C "$repo_dir" status --porcelain --untracked-files=normal -- .agents aidevops.sh VERSION 2>/dev/null) || return 1
	[[ -z "$dirty_output" ]] || return 1

	[[ -r "$repo_dir/VERSION" ]] || return 1
	IFS= read -r repo_version <"$repo_dir/VERSION" || return 1
	manifest_version=$(_runtime_bundle_manifest_value "$manifest_file" framework_version 2>/dev/null || printf '')
	[[ -n "$repo_version" && "$repo_version" == "$manifest_version" ]] || return 1

	[[ -f "$repo_dir/aidevops.sh" ]] || return 1
	cli_sha=$(_runtime_bundle_sha256_file "$repo_dir/aidevops.sh" 2>/dev/null || printf '')
	manifest_cli_sha=$(_runtime_bundle_manifest_value "$manifest_file" cli_sha256 2>/dev/null || printf '')
	[[ -n "$cli_sha" && "$cli_sha" == "$manifest_cli_sha" ]] || return 1

	plugin_count=$(_runtime_bundle_manifest_value "$manifest_file" configured_plugin_count 2>/dev/null || printf '')
	[[ "$plugin_count" == "0" ]] || return 1
	if [[ -f "$plugins_file" ]]; then
		expected_registry_sha=$(_runtime_bundle_sha256_file "$plugins_file" 2>/dev/null) || return 1
	fi
	manifest_registry_sha=$(_runtime_bundle_manifest_value "$manifest_file" plugin_registry_sha256 2>/dev/null || printf '')
	[[ "$expected_registry_sha" == "$manifest_registry_sha" ]] || return 1

	if [[ -f "$plan_reminder" && -f "$active_root/plan-plus.md" && "$plan_reminder" -nt "$active_root/plan-plus.md" ]]; then
		return 1
	fi
	_runtime_bundle_check_source_access_broker "$active_root" "" "$target_dir" >/dev/null 2>&1 || return 1
	_runtime_bundle_validate "$bundle_dir" "$source_dir" "$repo_version" >/dev/null 2>&1 || return 1
	return 0
}

_runtime_bundle_stage() {
	local repo_dir="$1"
	local source_dir="$2"
	local target_dir="$3"
	local plugins_file="$4"
	shift 4
	local bundles_dir="${target_dir%/*}/runtime-bundles"
	local bundle_dir=""
	local current_root=""
	local version="$_AIDEVOPS_BUNDLE_UNKNOWN"
	local git_sha="$_AIDEVOPS_BUNDLE_UNKNOWN"
	local bundle_id=""

	_runtime_bundle_check_source_access_broker "$source_dir" "" "$target_dir" || return $?
	mkdir -p "$bundles_dir" || return 1
	_AIDEVOPS_STAGED_SOURCE_SHA=$(_runtime_bundle_source_sha "$repo_dir")
	[[ -r "$repo_dir/VERSION" ]] && IFS= read -r version <"$repo_dir/VERSION"
	git_sha="${_AIDEVOPS_STAGED_SOURCE_SHA:0:12}"
	bundle_id="${version//[^A-Za-z0-9._-]/_}-${git_sha}-$(date +%s)-$$"
	bundle_dir=$(mktemp -d "$bundles_dir/.staging.${bundle_id}.XXXXXX") || return 1
	mkdir -p "$bundle_dir/agents" || return 1
	if current_root=$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null); then
		_runtime_bundle_migrate_plist_env_overrides "$current_root" || {
			rm -rf "$bundle_dir"
			return 1
		}
	fi

	# t19058: read every live-checkout input in one short window, then prove
	# the checkout did not move, so the bundle is one commit end to end.
	if ! _deploy_agents_copy "$source_dir" "$bundle_dir/agents" "$@" ||
		! install -m 0755 "$repo_dir/aidevops.sh" "$bundle_dir/agents/aidevops.sh" ||
		! _deploy_version_file "$bundle_dir/agents" "$repo_dir" ||
		! _runtime_bundle_assert_source_unchanged "$repo_dir" "$_AIDEVOPS_STAGED_SOURCE_SHA"; then
		rm -rf "$bundle_dir"
		return 1
	fi
	if [[ -n "$current_root" ]]; then
		_runtime_bundle_copy_preserved_dirs "$current_root" "$bundle_dir/agents" "$@" || {
			rm -rf "$bundle_dir"
			return 1
		}
		_runtime_bundle_reuse_node_modules "$current_root" "$bundle_dir/agents"
	fi
	local user_root="" physical_bundles_dir=""
	user_root=$(_runtime_bundle_user_state_root "$target_dir")
	physical_bundles_dir=$(cd "$bundles_dir" && pwd -P) || physical_bundles_dir=""
	if ! _runtime_bundle_migrate_user_state "$current_root" "$user_root" "$physical_bundles_dir" ||
		! _runtime_bundle_link_user_state "$bundle_dir/agents" "$user_root"; then
		print_error "Failed to prepare stable custom/draft agent state at $user_root"
		rm -rf "$bundle_dir"
		return 1
	fi
	if [[ "${AIDEVOPS_BUNDLE_FAIL_AT:-}" == "after-stage-copy" ]]; then
		rm -rf "$bundle_dir"
		return 1
	fi

	_deploy_agents_post_copy "$bundle_dir/agents" "$repo_dir" "$source_dir" "$plugins_file" || {
		rm -rf "$bundle_dir"
		return 1
	}
	if [[ "${AIDEVOPS_BUNDLE_FAIL_AT:-}" == "after-plugin-generation" ]]; then
		rm -rf "$bundle_dir"
		return 1
	fi

	_runtime_bundle_write_manifest "$bundle_dir" "$repo_dir" "$plugins_file" "$_AIDEVOPS_STAGED_SOURCE_SHA" || {
		rm -rf "$bundle_dir"
		return 1
	}
	_runtime_bundle_validate "$bundle_dir" "$source_dir" "$version" || {
		rm -rf "$bundle_dir"
		return 1
	}
	if [[ "${AIDEVOPS_BUNDLE_FAIL_AT:-}" == "before-activation" ]]; then
		rm -rf "$bundle_dir"
		return 1
	fi

	bundle_id="${bundle_dir##*/}"
	bundle_id="${bundle_id#.staging.}"
	local final_dir="$bundles_dir/${bundle_id}"
	mv "$bundle_dir" "$final_dir" || {
		rm -rf "$bundle_dir"
		return 1
	}
	_AIDEVOPS_STAGED_BUNDLE_DIR="$final_dir"
	return 0
}

_runtime_bundle_replace_link() {
	local link_tmp="$1"
	local link_path="$2"
	aidevops_runtime_replace_link "$link_tmp" "$link_path"
	return $?
}

_runtime_bundle_switch_link() {
	local target_dir="$1"
	local agents_root="$2"
	aidevops_runtime_switch_link "$target_dir" "$agents_root" || return 1
	return 0
}

# GH#41862: clone unchanged root node_modules from the currently active bundle
# before _deploy_agents_post_copy so _install_agent_runtime_deps skips a fresh
# npm ci when package.json and package-lock.json are byte-identical.
_runtime_bundle_reuse_node_modules() {
	local current_root="$1"
	local candidate_root="$2"
	[[ -d "$current_root/node_modules" && ! -L "$current_root/node_modules" ]] || return 0
	[[ ! -e "$candidate_root/node_modules" && ! -L "$candidate_root/node_modules" ]] || return 0
	[[ -f "$current_root/package.json" && -f "$candidate_root/package.json" ]] || return 0
	[[ -f "$current_root/package-lock.json" && -f "$candidate_root/package-lock.json" ]] || return 0
	cmp -s "$current_root/package.json" "$candidate_root/package.json" || return 0
	cmp -s "$current_root/package-lock.json" "$candidate_root/package-lock.json" || return 0
	if cp -cR "$current_root/node_modules" "$candidate_root/node_modules" 2>/dev/null; then
		return 0
	fi
	rm -rf "$candidate_root/node_modules"
	if cp -a "$current_root/node_modules" "$candidate_root/node_modules" 2>/dev/null; then
		return 0
	fi
	rm -rf "$candidate_root/node_modules"
	return 0
}

_runtime_bundle_measure_size_bytes() {
	local bundle_dir="$1"
	local size_kib=""
	size_kib=$(LC_ALL=C du -sk "$bundle_dir" 2>/dev/null | cut -f1) || return 1
	case "$size_kib" in
	'' | *[!0-9]*) return 1 ;;
	esac
	printf '%s' "$((size_kib * 1024))"
	return 0
}

_runtime_bundle_size_bytes() {
	local bundle_dir="$1"
	local cached=""
	local size_bytes=""
	local cache_file="$bundle_dir/.size-bytes"
	local cache_tmp=""

	if [[ -r "$bundle_dir/manifest" ]]; then
		cached=$(_runtime_bundle_manifest_value "$bundle_dir/manifest" bundle_size_bytes 2>/dev/null || :)
		case "$cached" in
		'' | *[!0-9]*) ;;
		*)
			printf '%s' "$cached"
			return 0
			;;
		esac
	fi
	if [[ -r "$cache_file" ]]; then
		IFS= read -r cached <"$cache_file" || cached=""
		case "$cached" in
		'' | *[!0-9]*) ;;
		*)
			printf '%s' "$cached"
			return 0
			;;
		esac
	fi
	size_bytes=$(_runtime_bundle_measure_size_bytes "$bundle_dir") || return 1
	if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN:-0}" != "1" && -d "$bundle_dir" && -w "$bundle_dir" && "${bundle_dir##*/}" != .staging.* && "${bundle_dir##*/}" != .pruning.* ]]; then
		cache_tmp="${cache_file}.tmp.$$"
		if printf '%s\n' "$size_bytes" >"$cache_tmp" 2>/dev/null; then
			mv -f "$cache_tmp" "$cache_file" 2>/dev/null || rm -f "$cache_tmp"
		else
			rm -f "$cache_tmp"
		fi
	fi
	printf '%s' "$size_bytes"
	return 0
}

_runtime_bundle_has_live_lease() {
	local lease_dir="$1"
	local lease_file=""
	local lease_pid=""
	local has_live_lease=false
	[[ -d "$lease_dir" ]] || return 1
	for lease_file in "$lease_dir"/*; do
		[[ -f "$lease_file" ]] || continue
		lease_pid="${lease_file##*/}"
		case "$lease_pid" in
		'' | *[!0-9]*) rm -f "$lease_file" ;;
		*)
			# kill -0 can report EPERM for a live process owned by another user.
			if kill -0 "$lease_pid" 2>/dev/null || [[ -d "/proc/$lease_pid" ]] || ps -p "$lease_pid" >/dev/null 2>&1; then
				has_live_lease=true
			else
				rm -f "$lease_file"
			fi
			;;
		esac
	done
	rmdir "$lease_dir" 2>/dev/null || true
	[[ "$has_live_lease" == "true" ]]
}

_runtime_bundle_numeric_limit() {
	local value="$1"
	local fallback="$2"
	case "$value" in
	'' | *[!0-9]*) printf '%s' "$fallback" ;;
	*) printf '%s' "$value" ;;
	esac
	return 0
}

_runtime_bundle_lease_lock_available() {
	local lease_helper=""
	declare -F aidevops_runtime_bundle_lease_lock_acquire >/dev/null 2>&1 && return 0
	lease_helper="${BASH_SOURCE[0]%/*}/../../runtime-bundle-lease.sh"
	[[ -r "$lease_helper" ]] || return 1
	# shellcheck source=/dev/null
	source "$lease_helper" || return 1
	declare -F aidevops_runtime_bundle_lease_lock_acquire >/dev/null 2>&1
	return $?
}

# Remove abandoned `.staging.<bundle-id>.XXXXXX` directories left by an
# interrupted _runtime_bundle_stage. The creator PID is the last `-` field of
# the bundle id. A directory is removed only when it is older than
# AIDEVOPS_RUNTIME_BUNDLE_STAGING_MAX_AGE_SECONDS (default 24h) and that PID is
# not live. Honours AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN=1 and _VERBOSE=1.
_runtime_bundle_prune_staging() {
	local bundles_dir="$1"
	local max_age=""
	local now=""
	local staging_dir=""
	local staging_name=""
	local staging_id=""
	local creator_pid=""
	local modified=""
	local staging_bytes=""

	max_age=$(_runtime_bundle_numeric_limit "${AIDEVOPS_RUNTIME_BUNDLE_STAGING_MAX_AGE_SECONDS:-86400}" 86400)
	now=$(date +%s) || return 1
	for staging_dir in "$bundles_dir"/.staging.*; do
		[[ -d "$staging_dir" && ! -L "$staging_dir" ]] || continue
		staging_name="${staging_dir##*/}"
		staging_id="${staging_name#.staging.}"
		staging_id="${staging_id%.*}"
		creator_pid="${staging_id##*-}"
		case "$creator_pid" in
		'' | *[!0-9]*) continue ;;
		esac
		if kill -0 "$creator_pid" 2>/dev/null || [[ -d "/proc/$creator_pid" ]] || ps -p "$creator_pid" >/dev/null 2>&1; then
			continue
		fi
		modified=$(_file_mtime_epoch "$staging_dir")
		[[ "$modified" =~ ^[0-9]+$ ]] || continue
		[[ $((now - modified)) -ge "$max_age" ]] || continue
		staging_bytes=$(_runtime_bundle_size_bytes "$staging_dir" || printf '0')
		if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN:-0}" == "1" ]]; then
			printf 'would remove\t%s\t%s bytes\tabandoned staging\n' "$staging_name" "$staging_bytes"
			continue
		fi
		rm -rf "$staging_dir" || return 1
		if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_VERBOSE:-0}" == "1" ]]; then
			printf 'removed\t%s\t%s bytes\tabandoned staging\n' "$staging_name" "$staging_bytes"
		fi
	done
	# GH#41862: sweep abandoned `.pruning.<bundle-id>.<pid>` directories if a
	# previous pruner was killed after atomic rename and before rm -rf finished.
	local pruning_dir=""
	local pruning_name=""
	local pruning_pid=""
	for pruning_dir in "$bundles_dir"/.pruning.*; do
		[[ -d "$pruning_dir" && ! -L "$pruning_dir" ]] || continue
		pruning_name="${pruning_dir##*/}"
		pruning_pid="${pruning_name##*.}"
		case "$pruning_pid" in
		'' | *[!0-9]*) continue ;;
		esac
		if kill -0 "$pruning_pid" 2>/dev/null || [[ -d "/proc/$pruning_pid" ]] || ps -p "$pruning_pid" >/dev/null 2>&1; then
			continue
		fi
		if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN:-0}" == "1" ]]; then
			printf 'would remove\t%s\t0 bytes\tabandoned pruning\n' "$pruning_name"
			continue
		fi
		rm -rf "$pruning_dir" || return 1
		if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_VERBOSE:-0}" == "1" ]]; then
			printf 'removed\t%s\t0 bytes\tabandoned pruning\n' "$pruning_name"
		fi
	done
	return 0
}

# Re-check protected roots and leases under the lease-publication lock so
# a concurrent activation or lease published in the gap cannot be orphaned,
# then atomically rename to `.pruning.*` and release the lock BEFORE rm -rf
# so slow APFS deletion never holds locks (GH#41862).
# Returns: 0 evicted, 2 skipped (protected/leased/lock unavailable), 1 error.
_runtime_bundle_evict_candidate() {
	local bundles_dir="$1"
	local candidate_dir="$2"
	local pinned_root="$3"
	local bundle_bytes="$4"
	local parent_dir="${bundles_dir%/*}"
	local live_candidate_root=""
	local live_active_root=""
	local live_previous_root=""
	local pruning_target=""

	_runtime_bundle_lease_lock_available || return 2
	aidevops_runtime_bundle_lease_lock_acquire "$bundles_dir" || return 2
	live_candidate_root=$(cd "$candidate_dir/agents" 2>/dev/null && pwd -P) || live_candidate_root=""
	live_active_root=$(_runtime_bundle_resolve_root "$parent_dir/agents" 2>/dev/null || printf '')
	live_previous_root=$(_runtime_bundle_resolve_root "$parent_dir/previous-runtime-bundle" 2>/dev/null || printf '')
	if [[ -n "$live_candidate_root" ]] && [[ "$live_candidate_root" == "$live_active_root" || "$live_candidate_root" == "$live_previous_root" || "$live_candidate_root" == "$pinned_root" ]]; then
		aidevops_runtime_bundle_lease_lock_release
		return 2
	fi
	if _runtime_bundle_has_live_lease "$bundles_dir/.leases/${candidate_dir##*/}"; then
		aidevops_runtime_bundle_lease_lock_release
		return 2
	fi
	pruning_target="$bundles_dir/.pruning.${candidate_dir##*/}.$$"
	if ! mv "$candidate_dir" "$pruning_target"; then
		aidevops_runtime_bundle_lease_lock_release
		return 1
	fi
	aidevops_runtime_bundle_lease_lock_release
	if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_ASYNC:-0}" == "1" && "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_VERBOSE:-0}" != "1" ]]; then
		# Double-fork detaches the reaper from setup.sh's process tree so
		# _setup_cleanup_noninteractive_children neither kills it nor waits on it.
		# Renaming with the reaper's PID lets _runtime_bundle_prune_staging track it.
		(
			sh -c 'target="$1"; base="$2.$$"; if mv "$target" "$base" 2>/dev/null; then rm -rf "$base"; else rm -rf "$target"; fi' \
				_ "$pruning_target" "$bundles_dir/.pruning.${candidate_dir##*/}" </dev/null >/dev/null 2>&1 &
		) </dev/null >/dev/null 2>&1
	else
		if ! rm -rf "$pruning_target"; then
			return 1
		fi
	fi
	if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_VERBOSE:-0}" == "1" ]]; then
		printf 'removed\t%s\t%s bytes\n' "${candidate_dir##*/}" "$bundle_bytes"
	fi
	return 0
}

_runtime_bundle_default_max_bytes() {
	local bundles_dir="$1"
	local cap_bytes=8589934592
	local cap_threshold_kb=83886080
	local probe_dir="$bundles_dir"
	[[ -d "$probe_dir" ]] || probe_dir="${bundles_dir%/*}"
	local total_kb=""
	total_kb=$(df -Pk "$probe_dir" 2>/dev/null | awk 'NR==2 {print $2}') || total_kb=""
	if [[ ! "$total_kb" =~ ^[1-9][0-9]*$ ]]; then
		printf '%s' "$cap_bytes"
		return 0
	fi
	if [[ "$total_kb" -ge "$cap_threshold_kb" ]]; then
		printf '%s' "$cap_bytes"
		return 0
	fi
	local proportional_bytes=$((total_kb * 1024 / 10))
	if [[ "$proportional_bytes" -gt 0 ]]; then
		printf '%s' "$proportional_bytes"
	else
		printf '%s' "$cap_bytes"
	fi
	return 0
}

_runtime_bundle_prune() {
	local bundles_dir="$1"
	local active_root="$2"
	local previous_root="$3"
	local candidate_dir=""
	local candidate_agents_root=""
	local bundle_id=""
	local retention_seconds=""
	local max_count=""
	local default_max_bytes=""
	local max_bytes=""
	local now=""
	local modified=""
	local bundle_bytes=""
	local candidate_rows=""
	local pinned_root=""
	local pin_rc=0
	local total_count=0
	local total_bytes=0
	local bytes_known=1
	local should_remove=0
	local evict_rc=0

	retention_seconds=$(_runtime_bundle_numeric_limit "${AIDEVOPS_RUNTIME_BUNDLE_RETENTION_SECONDS:-2592000}" 2592000)
	max_count=$(_runtime_bundle_numeric_limit "${AIDEVOPS_RUNTIME_BUNDLE_MAX_COUNT:-30}" 30)
	default_max_bytes=$(_runtime_bundle_default_max_bytes "$bundles_dir")
	max_bytes=$(_runtime_bundle_numeric_limit "${AIDEVOPS_RUNTIME_BUNDLE_MAX_BYTES:-$default_max_bytes}" "$default_max_bytes")
	now=$(date +%s) || return 1
	if declare -F pulse_runtime_pin_resolve >/dev/null 2>&1; then
		pinned_root=$(pulse_runtime_pin_resolve 2>/dev/null) || pin_rc=$?
		case "$pin_rc" in
		0 | 1 | 3) ;;
		*)
			print_warning "Skipping runtime bundle pruning because the Pulse runtime pin is invalid"
			return 0
			;;
		esac
	fi

	for candidate_dir in "$bundles_dir"/*; do
		[[ -d "$candidate_dir/agents" ]] || continue
		candidate_agents_root=$(cd "$candidate_dir/agents" 2>/dev/null && pwd -P) || continue
		total_count=$((total_count + 1))
		if bundle_bytes=$(_runtime_bundle_size_bytes "$candidate_dir"); then
			total_bytes=$((total_bytes + bundle_bytes))
		else
			bundle_bytes=0
			bytes_known=0
		fi
		[[ "$candidate_agents_root" == "$active_root" || "$candidate_agents_root" == "$previous_root" || "$candidate_agents_root" == "$pinned_root" ]] && continue
		bundle_id="${candidate_dir##*/}"
		if _runtime_bundle_has_live_lease "$bundles_dir/.leases/$bundle_id"; then
			continue
		fi
		modified=$(_file_mtime_epoch "$candidate_dir")
		candidate_rows+="${modified}"$'\t'"${bundle_bytes}"$'\t'"${candidate_dir}"$'\n'
	done

	while IFS=$'\t' read -r modified bundle_bytes candidate_dir; do
		[[ -n "$candidate_dir" ]] || continue
		should_remove=0
		if [[ $((now - modified)) -ge "$retention_seconds" ]] || [[ "$total_count" -gt "$max_count" ]]; then
			should_remove=1
		elif [[ "$bytes_known" -eq 1 && "$total_bytes" -gt "$max_bytes" ]]; then
			should_remove=1
		fi
		[[ "$should_remove" -eq 1 ]] || continue
		if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN:-0}" == "1" ]]; then
			printf 'would remove\t%s\t%s bytes\n' "${candidate_dir##*/}" "$bundle_bytes"
			total_count=$((total_count - 1))
			total_bytes=$((total_bytes - bundle_bytes))
			continue
		fi
		evict_rc=0
		_runtime_bundle_evict_candidate "$bundles_dir" "$candidate_dir" "$pinned_root" "$bundle_bytes" || evict_rc=$?
		if [[ "$evict_rc" -eq 2 ]]; then
			continue
		fi
		if [[ "$evict_rc" -ne 0 ]]; then
			return "$evict_rc"
		fi
		total_count=$((total_count - 1))
		total_bytes=$((total_bytes - bundle_bytes))
	done < <(printf '%s' "$candidate_rows" | LC_ALL=C sort -n -k1,1)
	if [[ "${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_DRY_RUN:-0}" != "1" ]]; then
		rmdir "$bundles_dir/.leases" 2>/dev/null || true
	fi
	_runtime_bundle_prune_staging "$bundles_dir" || return 1
	return 0
}

_runtime_bundle_activate_locked() {
	local target_dir="$1"
	local bundle_dir="$2"
	local agents_root=""
	local parent_dir="${target_dir%/*}"
	local previous_link="$parent_dir/previous-runtime-bundle"
	local previous_root=""
	local legacy_dir=""
	local stale_reason=""
	agents_root=$(_runtime_bundle_resolve_root "$bundle_dir/agents") || return 1

	# Recheck the actual staged bytes under the activation lock before any link,
	# legacy-directory, previous-bundle or deployment-stamp mutation.
	_runtime_bundle_check_source_access_broker "$agents_root" "" "$target_dir" || return $?
	if previous_root=$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null); then
		stale_reason=$(_runtime_bundle_stale_candidate_reason "$bundle_dir" "$previous_root")
		if [[ -n "$stale_reason" ]]; then
			print_error "Refusing stale runtime bundle activation: ${stale_reason}. Use 'aidevops runtime-bundle rollback --help' for the dedicated audited rollback operation instead of setup."
			return 78
		fi
		_AIDEVOPS_PREVIOUS_BUNDLE_ROOT="$previous_root"
	fi
	if [[ -d "$target_dir" && ! -L "$target_dir" ]]; then
		legacy_dir="${bundle_dir%/*}/legacy-$(date +%s)-$$"
		mkdir -p "$legacy_dir" || return 1
		mv "$target_dir" "$legacy_dir/agents" || return 1
		previous_root=$(_runtime_bundle_resolve_root "$legacy_dir/agents") || return 1
		_AIDEVOPS_PREVIOUS_BUNDLE_ROOT="$previous_root"
	fi

	if ! _runtime_bundle_switch_link "$target_dir" "$agents_root"; then
		if [[ -n "$previous_root" ]]; then
			_runtime_bundle_switch_link "$target_dir" "$previous_root" || true
		fi
		return 1
	fi
	if [[ "${AIDEVOPS_BUNDLE_FAIL_AT:-}" == "after-activation" ]] ||
		[[ "$(_runtime_bundle_resolve_root "$target_dir" 2>/dev/null || true)" != "$agents_root" ]]; then
		if [[ -n "$previous_root" ]]; then
			_runtime_bundle_switch_link "$target_dir" "$previous_root" || return 1
		else
			rm -f "$target_dir"
		fi
		return 1
	fi

	# Commit the stamp while the activation lock is still held. Later setup
	# stages may fail or be interrupted; they must not leave a stale stamp.
	if ! _runtime_bundle_write_active_sha "$target_dir"; then
		if [[ -n "$previous_root" ]]; then
			_runtime_bundle_switch_link "$target_dir" "$previous_root" || return 1
		else
			rm -f "$target_dir"
		fi
		return 1
	fi
	# Do not destroy the previous rollback target on an aborted activation.
	if [[ -n "$previous_root" ]]; then
		local previous_tmp="${previous_link}.tmp.$$"
		rm -f "$previous_tmp"
		ln -s "$previous_root" "$previous_tmp" && _runtime_bundle_replace_link "$previous_tmp" "$previous_link" || rm -f "$previous_tmp"
	fi
	_AIDEVOPS_ACTIVE_BUNDLE_ROOT="$agents_root"
	return 0
}

_runtime_bundle_activate() {
	local target_dir="$1"
	local bundle_dir="$2"
	local activate_rc=0
	local bundles_dir=""
	_AIDEVOPS_ACTIVE_BUNDLE_ROOT=""
	_AIDEVOPS_PREVIOUS_BUNDLE_ROOT=""
	_AIDEVOPS_PREVIOUS_DEPLOYED_SHA=""

	if ! aidevops_runtime_transition_lock_acquire; then
		print_error "Unable to acquire the runtime activation lock"
		return 1
	fi
	if [[ -f "${target_dir%/*}/.deployed-sha" ]]; then
		IFS= read -r _AIDEVOPS_PREVIOUS_DEPLOYED_SHA <"${target_dir%/*}/.deployed-sha" || true
	fi
	_runtime_bundle_activate_locked "$target_dir" "$bundle_dir" || activate_rc=$?
	# Carry exact activation ownership across the CLI's setup subprocess. Never
	# infer the candidate from the active link after setup returns: it may have
	# been replaced by a concurrent deployment by then.
	if [[ "$activate_rc" -eq 0 && -n "${AIDEVOPS_UPDATE_ROLLBACK_RECEIPT:-}" ]]; then
		if ! printf '%s\n' "$_AIDEVOPS_ACTIVE_BUNDLE_ROOT" "${_AIDEVOPS_PREVIOUS_BUNDLE_ROOT:-}" \
			"${_AIDEVOPS_PREVIOUS_DEPLOYED_SHA:-}" >"$AIDEVOPS_UPDATE_ROLLBACK_RECEIPT"; then
			_runtime_bundle_rollback_locked "$target_dir" || true
			activate_rc=1
		fi
	fi
	aidevops_runtime_transition_lock_release
	if [[ "$activate_rc" -ne 0 ]]; then
		return "$activate_rc"
	fi
	# GH#41862: prune expired/excess bundles AFTER releasing the global runtime
	# transition lock so slow APFS metadata walks and deletions never block
	# concurrent activations or session startups. Default to async reaping of
	# already-evicted .pruning.* dirs during activation unless overridden.
	if bundles_dir=$(cd "${bundle_dir%/*}" 2>/dev/null && pwd -P); then
		AIDEVOPS_RUNTIME_BUNDLE_PRUNE_ASYNC="${AIDEVOPS_RUNTIME_BUNDLE_PRUNE_ASYNC:-1}" \
			_runtime_bundle_prune "$bundles_dir" "$_AIDEVOPS_ACTIVE_BUNDLE_ROOT" "$_AIDEVOPS_PREVIOUS_BUNDLE_ROOT" || true
	fi
	return 0
}
