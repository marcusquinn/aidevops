#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Plugin functions: deploy_plugins, sanitize_plugin_namespace, generate_agent_skills, create_skill_symlinks, check_skill_updates, scan_imported_skills, multi-tenant
# Part of aidevops setup.sh modularization (t316.3)

# Shell safety baseline
set -Eeuo pipefail
IFS=$'\n\t'
# shellcheck disable=SC2154  # rc is assigned by $? in the trap string
trap 'rc=$?; echo "[ERROR] ${BASH_SOURCE[0]}:${LINENO} exit $rc" >&2' ERR
shopt -s inherit_errexit 2>/dev/null || true

PLUGIN_SOURCE_TRUST_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/plugin-source-trust-lib.sh"
# shellcheck source=../../plugin-source-trust-lib.sh
source "$PLUGIN_SOURCE_TRUST_LIB"

# Check if Python >= 3.10 is available (required by cisco-ai-skill-scanner).
# Returns 0 if a compatible Python is found (or installed via uv), 1 otherwise.
# On failure, prints a clear diagnostic with the version found and fix instructions.
check_python_for_skill_scanner() {
	local required_major=3
	local required_minor=10

	# Helper: test whether a python binary meets the minimum version
	_python_version_ok() {
		local py_bin="$1"
		local ver_output
		ver_output=$("$py_bin" --version 2>/dev/null) || return 1
		# "Python 3.11.5" -> extract major.minor
		if [[ "$ver_output" != Python\ * ]]; then
			return 1
		fi
		local version major remainder minor
		version="${ver_output#Python }"
		major="${version%%.*}"
		remainder="${version#*.}"
		minor="${remainder%%.*}"
		if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]]; then
			return 1
		fi
		if [[ "$major" -gt "$required_major" ]] ||
			{ [[ "$major" -eq "$required_major" ]] && [[ "$minor" -ge "$required_minor" ]]; }; then
			return 0
		fi
		return 1
	}

	# 1. Check default python3
	if command -v python3 &>/dev/null && _python_version_ok python3; then
		return 0
	fi

	# 2. Check common versioned binaries (Homebrew, system)
	local py_bin
	for py_bin in python3.13 python3.12 python3.11 python3.10; do
		if command -v "$py_bin" &>/dev/null && _python_version_ok "$py_bin"; then
			return 0
		fi
	done

	# 3. If uv is available, install Python 3.11 and retry
	if command -v uv &>/dev/null; then
		print_info "No Python >= 3.10 found. Installing Python 3.11 via uv..."
		if uv python install 3.11; then
			# uv installs to its managed path; check if python3.11 is now available
			if command -v python3.11 &>/dev/null && _python_version_ok python3.11; then
				print_success "Python 3.11 installed via uv"
				return 0
			fi
			# uv may have installed it but not on PATH — check uv's python path
			local uv_py
			uv_py=$(uv python find 3.11 2>/dev/null) || true
			if [[ -n "$uv_py" ]] && _python_version_ok "$uv_py"; then
				print_success "Python 3.11 installed via uv (at $uv_py)"
				return 0
			fi
			print_warning "uv reported Python 3.11 installed, but verification failed"
			if [[ -n "$uv_py" ]]; then
				print_warning "Found interpreter at $uv_py, but version verification still failed"
			else
				print_warning "python3.11 is not on PATH and 'uv python find 3.11' did not return a usable path"
			fi
			print_info "Run 'uv python list' to confirm the install and update PATH if needed"
		else
			print_warning "uv python install 3.11 failed — see errors above"
		fi
	fi

	# 4. No compatible Python found — emit clear error
	local found_version="not installed"
	if command -v python3 &>/dev/null; then
		found_version=$(python3 --version 2>/dev/null || echo "unknown")
	fi

	print_warning "cisco-ai-skill-scanner requires Python >= 3.10, but found: $found_version"
	print_info "Fix options:"
	print_info "  1. brew install python@3.11          (macOS)"
	print_info "  2. uv python install 3.11            (cross-platform, recommended)"
	print_info "  3. sudo apt install python3.11       (Debian/Ubuntu)"
	print_info "After installing, re-run: aidevops update"
	return 1
}

sanitize_plugin_namespace() {
	local ns="$1"
	local base=""
	local reserved="custom draft scripts tools services workflows templates memory plugins seo wordpress aidevops"
	base=$(basename "$ns")
	if [[ "$base" != "$ns" || ! "$ns" =~ ^[a-z][a-z0-9-]*$ ]]; then
		return 1
	fi
	case " $reserved " in
	*" $ns "*) return 1 ;;
	esac
	echo "$ns"
	return 0
}

# Emit plugin/config evidence into the runtime bundle manifest. The caller
# redirects stdout into the manifest, so this function must not print status
# messages. Generated plugin code is already inside agents_root; the registry
# digest binds that code to the exact configuration used while staging it.
runtime_bundle_plugin_manifest_fields() {
	local agents_root="$1"
	local plugins_file="$2"
	local registry_sha="none"
	local plugin_count="0"
	local plugin_tree_count="0"

	if [[ -f "$plugins_file" ]]; then
		if declare -F _runtime_bundle_sha256_file >/dev/null 2>&1; then
			registry_sha=$(_runtime_bundle_sha256_file "$plugins_file")
		elif command -v sha256sum >/dev/null 2>&1; then
			registry_sha=$(sha256sum "$plugins_file" | cut -d' ' -f1)
		elif command -v shasum >/dev/null 2>&1; then
			registry_sha=$(shasum -a 256 "$plugins_file" | cut -d' ' -f1)
		fi
		if command -v jq >/dev/null 2>&1; then
			plugin_count=$(jq '[.plugins[] | select(.enabled != false)] | length' "$plugins_file" 2>/dev/null || printf '0')
		fi
	fi
	if [[ -d "$agents_root/plugins" ]]; then
		plugin_tree_count=$(find "$agents_root/plugins" -type f 2>/dev/null | wc -l | tr -d '[:space:]')
	fi
	[[ "$plugin_count" =~ ^[0-9]+$ ]] || plugin_count=0
	[[ "$plugin_tree_count" =~ ^[0-9]+$ ]] || plugin_tree_count=0
	printf 'plugin_registry_sha256=%s\n' "$registry_sha"
	printf 'configured_plugin_count=%s\n' "$plugin_count"
	printf 'plugin_tree_file_count=%s\n' "$plugin_tree_count"
	return 0
}

setup_plugin_validate_candidate() {
	local target_dir="$1"
	local plugins_file="$2"
	local plugin_name="$3"
	local stage_dir="$4"
	local loader="$target_dir/scripts/plugin-loader-helper.sh"

	if [[ ! -f "$loader" ]]; then
		return 1
	fi
	AIDEVOPS_AGENTS_DIR="$target_dir" AIDEVOPS_CONFIG_DIR="$(dirname "$plugins_file")" \
		bash "$loader" validate-path "$stage_dir" "$plugin_name"
	return $?
}

setup_deploy_plugin_entry() {
	local target_dir="$1"
	local plugins_file="$2"
	local plugin_name="$3"
	local repo="$4"
	local namespace="$5"
	local branch="$6"
	local trusted_commit="$7"
	local safe_namespace=""
	local stage_result="" stage_dir="" resolved_commit=""
	local metadata_result="" tree_digest="" metadata_dir="" inventory_json=""
	local registry_tmp="" marker=""

	safe_namespace=$(sanitize_plugin_namespace "$namespace") || {
		print_warning "  Skipping plugin '$plugin_name' with invalid namespace: $namespace"
		return 1
	}
	if ! plugin_trust_valid_commit "$trusted_commit"; then
		print_warning "  Plugin '$plugin_name' is not commit-pinned; run: aidevops plugin trust $plugin_name"
		return 1
	fi
	branch="${branch:-main}"
	print_info "  Deploying plugin '$plugin_name' at ${trusted_commit:0:12}..."
	stage_result=$(plugin_trust_stage_repository "$target_dir" "$safe_namespace" "$repo" "$branch" "$trusted_commit") || {
		print_warning "  Failed to stage pinned plugin '$plugin_name'"
		return 1
	}
	IFS=$'\t' read -r stage_dir resolved_commit <<<"$stage_result"
	if ! setup_plugin_validate_candidate "$target_dir" "$plugins_file" "$plugin_name" "$stage_dir"; then
		print_warning "  Rejected invalid staged plugin '$plugin_name'; previous deployment preserved"
		rm -rf "$stage_dir"
		return 1
	fi
	metadata_result=$(plugin_trust_prepare_metadata "$stage_dir" "$target_dir" "$safe_namespace") || {
		rm -rf "$stage_dir"
		return 1
	}
	IFS=$'\t' read -r tree_digest metadata_dir inventory_json <<<"$metadata_result"
	registry_tmp=$(mktemp "${plugins_file}.tmp.XXXXXX") || {
		rm -rf "$stage_dir" "$metadata_dir"
		return 1
	}
	if ! jq --arg n "$plugin_name" --arg commit "$resolved_commit" --arg digest "$tree_digest" \
		--slurpfile inventory "$inventory_json" '
		(.plugins[] | select(.name == $n)) |= (
			.deployed_commit = $commit
			| .deployed_tree_digest = $digest
			| .deployed_tree_inventory = $inventory[0]
			| .hooks_enabled = (.hooks_enabled // false)
		)' "$plugins_file" >"$registry_tmp"; then
		rm -rf "$stage_dir" "$metadata_dir"
		rm -f "$registry_tmp"
		return 1
	fi
	marker=$(plugin_trust_marker_path "$target_dir" "$safe_namespace")
	if ! plugin_trust_activate_candidate "$stage_dir" "$target_dir/$safe_namespace" "$registry_tmp" "$plugins_file" "$marker"; then
		print_warning "  Failed to activate plugin '$plugin_name'; previous deployment preserved"
		rm -rf "$stage_dir" "$metadata_dir"
		rm -f "$registry_tmp"
		return 1
	fi
	rm -rf "$metadata_dir"
	return 0
}

setup_remove_disabled_plugin() {
	local target_dir="$1"
	local namespace="$2"
	local marker=""

	marker=$(plugin_trust_marker_path "$target_dir" "$namespace")
	plugin_trust_acquire_lock "$marker" || return 1
	if [[ -d "$target_dir/$namespace" ]] && ! rm -rf "${target_dir:?}/${namespace:?}"; then
		return 1
	fi
	plugin_trust_release_lock "$marker" || return 1
	return 0
}

deploy_plugins() {
	local target_dir="$1"
	local plugins_file="$2"

	# Skip if no plugins.json or no jq (GH#5240: clear skip messages)
	if [[ ! -f "$plugins_file" ]]; then
		return 0
	fi
	if ! command -v jq &>/dev/null; then
		print_skip "Plugin deployment" "jq not installed" "Install jq: brew install jq (macOS) or apt install jq"
		setup_track_deferred "Plugin deployment" "Install jq"
		return 0
	fi

	local plugin_count
	plugin_count=$(jq '.plugins | length' "$plugins_file" 2>/dev/null || echo "0")
	if [[ "$plugin_count" -eq 0 ]]; then
		return 0
	fi

	local enabled_count
	enabled_count=$(jq '[.plugins[] | select(.enabled != false)] | length' "$plugins_file" 2>/dev/null || echo "0")
	# Remove directories for disabled plugins (cleanup)
	local disabled_ns
	local safe_ns
	while IFS= read -r disabled_ns; do
		[[ -z "$disabled_ns" ]] && continue
		# Sanitize namespace to prevent path traversal
		if ! safe_ns=$(sanitize_plugin_namespace "$disabled_ns"); then
			print_warning "  Skipping invalid plugin namespace: $disabled_ns"
			continue
		fi
		if [[ -d "$target_dir/$safe_ns" ]]; then
			if ! setup_remove_disabled_plugin "$target_dir" "$safe_ns"; then
				print_warning "  Could not lock disabled plugin directory: $safe_ns"
				continue
			fi
			print_info "  Removed disabled plugin directory: $safe_ns"
		fi
	done < <(jq -r '.plugins[] | select(.enabled == false) | .namespace // empty' "$plugins_file" 2>/dev/null)
	if [[ "$enabled_count" -eq 0 ]]; then
		print_info "No enabled plugins to deploy ($plugin_count configured, all disabled)"
		return 0
	fi

	print_info "Deploying $enabled_count plugin(s)..."

	local deployed=0
	local failed=0

	# Process each enabled plugin. Mutable branch names remain discovery metadata;
	# setup deploys only the explicitly trusted commit.
	while IFS=$'\t' read -r pname prepo pns pbranch trusted_commit deployed_commit; do
		[[ -z "$pname" ]] && continue
		if setup_deploy_plugin_entry "$target_dir" "$plugins_file" "$pname" "$prepo" "$pns" "$pbranch" "$trusted_commit"; then
			deployed=$((deployed + 1))
		else
			failed=$((failed + 1))
		fi
	done < <(jq -r '.plugins[] | select(.enabled != false) | [.name, .repo, .namespace, (.branch // "main"), (.trusted_commit // ""), (.deployed_commit // "")] | @tsv' "$plugins_file" 2>/dev/null)

	# Summary
	if [[ "$deployed" -gt 0 ]]; then
		print_success "Deployed $deployed plugin(s)"
	fi
	if [[ "$failed" -gt 0 ]]; then
		print_warning "$failed plugin(s) failed to deploy (non-blocking)"
	fi

	return 0
}

generate_agent_skills() {
	print_info "Generating Agent Skills SKILL.md files..."

	local skills_script="$HOME/.aidevops/agents/scripts/generate-skills.sh"
	local timeout_seconds="${AIDEVOPS_SKILLS_GENERATE_TIMEOUT:-90}"
	local success_msg="Agent Skills SKILL.md files generated"
	local generate_rc=0

	if [[ ! -f "$skills_script" ]]; then
		print_warning "Agent Skills generator not found at $skills_script"
		return 1
	fi

	if command -v timeout >/dev/null 2>&1; then
		timeout "$timeout_seconds" bash "$skills_script" 2>/dev/null
		generate_rc=$?
	else
		# Portable fallback for macOS and other systems without GNU coreutils.
		# Run the generator in the background; poll every 5s; kill on overrun.
		bash "$skills_script" 2>/dev/null &
		local _gen_pid=$!
		local _elapsed=0
		while kill -0 "$_gen_pid" 2>/dev/null && [[ "$_elapsed" -lt "$timeout_seconds" ]]; do
			sleep 5
			_elapsed=$((_elapsed + 5))
		done
		if kill -0 "$_gen_pid" 2>/dev/null; then
			kill "$_gen_pid" 2>/dev/null
			wait "$_gen_pid" 2>/dev/null || true
			generate_rc=124
		else
			wait "$_gen_pid" 2>/dev/null || true
			generate_rc=$?
		fi
	fi

	if [[ "$generate_rc" -eq 0 ]]; then
		print_success "$success_msg"
		return 0
	elif [[ "$generate_rc" -eq 124 ]]; then
		print_warning "Agent Skills generation exceeded ${timeout_seconds}s — continuing without skill symlink refresh"
		return 1
	else
		print_warning "Agent Skills generation encountered issues (non-critical)"
		return 1
	fi
}

remove_duplicate_opencode_skill_symlink() {
	local name="$1"
	local full_path="$2"
	local home_dir="${HOME:-}"

	if [[ -z "$name" || -z "$full_path" || -z "$home_dir" ]]; then
		return 0
	fi

	local opencode_dir="$home_dir/.config/opencode/skills/$name"
	local opencode_target="$opencode_dir/SKILL.md"
	local existing_target=""

	if [[ -L "$opencode_target" ]]; then
		existing_target=$(readlink "$opencode_target" 2>/dev/null || true)
		if [[ "$existing_target" == "$full_path" ]]; then
			# OpenCode loads Claude-compatible global skills as well as its own skill
			# directory. Keeping the aidevops-managed copy only in ~/.claude/skills avoids
			# duplicate-name warnings while preserving one shared authoritative location.
			rm -f "$opencode_target" 2>/dev/null || true
		fi
	fi

	# Remove empty skill folders left after deduplication (either just emptied
	# above or left behind by an earlier update). rmdir refuses non-empty
	# directories, preserving any custom files placed there by the user.
	if [[ -d "$opencode_dir" && ! -L "$opencode_dir" ]]; then
		rmdir "$opencode_dir" 2>/dev/null || true
	fi
	return 0
}

create_skill_symlinks() {
	print_info "Creating symlinks for imported skills..."

	local home_dir="${HOME:-}"

	if [[ -z "$home_dir" ]]; then
		print_warning "HOME is not set - cannot create skill symlinks"
		return 0
	fi

	local skill_sources="$home_dir/.aidevops/agents/configs/skill-sources.json"
	local agents_dir="$home_dir/.aidevops/agents"

	# Skip if no skill-sources.json or jq not available
	if [[ ! -f "$skill_sources" ]]; then
		print_info "No imported skills found (skill-sources.json not present)"
		return 0
	fi

	if ! command -v jq &>/dev/null; then
		print_warning "jq not found - cannot create skill symlinks"
		return 0
	fi

	# Check if there are any skills
	local skill_count
	skill_count=$(jq '.skills | length' "$skill_sources" 2>/dev/null || echo "0")

	if [[ "$skill_count" -eq 0 ]]; then
		print_info "No imported skills to symlink"
		return 0
	fi

	# AI assistant skill directories. OpenCode also reads ~/.claude/skills, so
	# imported aidevops skills use that shared location instead of duplicating the
	# same name under ~/.config/opencode/skills.
	local skill_dirs=(
		"$home_dir/.codex/skills"
		"$home_dir/.claude/skills"
		"$home_dir/.config/amp/tools"
	)

	# Create skill directories if they don't exist
	for dir in "${skill_dirs[@]}"; do
		mkdir -p "$dir" 2>/dev/null || true
	done

	local created_count=0

	# Read each skill and create symlinks
	while IFS= read -r skill_json; do
		local name local_path
		name=$(echo "$skill_json" | jq -r '.name')
		local_path=$(echo "$skill_json" | jq -r '.local_path')

		# Skip if path doesn't exist
		local full_path="$agents_dir/${local_path#.agents/}"
		if [[ ! -f "$full_path" ]]; then
			print_warning "Skill file not found: $full_path"
			continue
		fi
		remove_duplicate_opencode_skill_symlink "$name" "$full_path"

		# Create symlinks in each AI assistant directory
		for skill_dir in "${skill_dirs[@]}"; do
			local target_file

			# Amp expects <name>.md directly, others expect <name>/SKILL.md
			if [[ "$skill_dir" == *"/amp/tools" ]]; then
				target_file="$skill_dir/${name}.md"
			else
				local target_dir="$skill_dir/$name"
				target_file="$target_dir/SKILL.md"
				# Create skill subdirectory
				mkdir -p "$target_dir" 2>/dev/null || continue
			fi

			# Create symlink (remove existing first)
			rm -f "$target_file" 2>/dev/null || true
			if ln -sf "$full_path" "$target_file" 2>/dev/null; then
				((++created_count))
			fi
		done
	done < <(jq -c '.skills[]' "$skill_sources" 2>/dev/null)

	if [[ $created_count -gt 0 ]]; then
		print_success "Created $created_count skill symlinks across AI assistants"
	else
		print_info "No skill symlinks created"
	fi

	return 0
}

check_skill_updates() {
	print_info "Checking for skill updates..."

	local skill_sources="$HOME/.aidevops/agents/configs/skill-sources.json"

	# Skip if no skill-sources.json or required tools not available
	if [[ ! -f "$skill_sources" ]]; then
		print_info "No imported skills to check"
		return 0
	fi

	if ! command -v jq &>/dev/null; then
		print_warning "jq not found - cannot check skill updates"
		return 0
	fi

	if ! command -v curl &>/dev/null; then
		print_warning "curl not found - cannot check skill updates"
		return 0
	fi

	local skill_count
	skill_count=$(jq '.skills | length' "$skill_sources" 2>/dev/null || echo "0")

	if [[ "$skill_count" -eq 0 ]]; then
		print_info "No imported skills to check"
		return 0
	fi

	local updates_available=0
	local update_list=""

	# Check each skill for updates
	while IFS= read -r skill_json; do
		local name upstream_url upstream_commit
		name=$(echo "$skill_json" | jq -r '.name')
		upstream_url=$(echo "$skill_json" | jq -r '.upstream_url')
		upstream_commit=$(echo "$skill_json" | jq -r '.upstream_commit // empty')

		# Skip skills without upstream URL or commit (e.g., context7 imports)
		if [[ -z "$upstream_url" || "$upstream_url" == "null" ]]; then
			continue
		fi
		if [[ -z "$upstream_commit" ]]; then
			continue
		fi

		# Extract owner/repo from GitHub URL
		local owner_repo
		owner_repo=$(echo "$upstream_url" | sed -E 's|https://github.com/||; s|\.git$||; s|/tree/.*||')

		if [[ -z "$owner_repo" || ! "$owner_repo" =~ / ]]; then
			continue
		fi

		# Get latest commit from GitHub API (silent, with timeout)
		local api_response latest_commit
		api_response=$(curl -s --max-time 5 "https://api.github.com/repos/$owner_repo/commits?per_page=1" 2>/dev/null)

		# Check if response is an array (success) or object (error like rate limit)
		if echo "$api_response" | jq -e 'type == "array"' >/dev/null 2>&1; then
			latest_commit=$(echo "$api_response" | jq -r '.[0].sha // empty')
		else
			# API returned error object, skip this skill
			continue
		fi

		if [[ -n "$latest_commit" && "$latest_commit" != "$upstream_commit" ]]; then
			((++updates_available))
			update_list="${update_list}\n  - $name (${upstream_commit:0:7} → ${latest_commit:0:7})"
		fi
	done < <(jq -c '.skills[]' "$skill_sources" 2>/dev/null)

	if [[ $updates_available -gt 0 ]]; then
		print_warning "Skill updates available:$update_list"
		print_info "Run: ~/.aidevops/agents/scripts/add-skill-helper.sh check-updates"
		print_info "To update a skill: ~/.aidevops/agents/scripts/add-skill-helper.sh add <url> --force"
	else
		print_success "All imported skills are up to date"
	fi

	return 0
}

# Find the skill-scanner binary on PATH or in known install locations.
# Prints the path to the binary if found, empty string otherwise.
# PATH note: uv/pipx install to ~/.local/bin which may not be on PATH in all shells.
_find_skill_scanner_bin() {
	local bin
	bin=$(command -v skill-scanner 2>/dev/null || echo "")
	# Fallback: check the known install path directly
	if [[ -z "$bin" && -x "$HOME/.local/bin/skill-scanner" ]]; then
		bin="$HOME/.local/bin/skill-scanner"
	fi
	echo "$bin"
	return 0
}

# Find the first Python >= 3.10 interpreter available on this system.
# Prints the interpreter path if found, empty string otherwise.
# Checks the same candidates as check_python_for_skill_scanner() so the
# venv method uses the same interpreter that passed validation.
_find_python_for_skill_scanner() {
	local py_bin
	for py_bin in python3 python3.13 python3.12 python3.11 python3.10; do
		if command -v "$py_bin" &>/dev/null; then
			local ver_output
			ver_output=$("$py_bin" --version 2>/dev/null) || continue
			if [[ "$ver_output" != Python\ * ]]; then continue; fi
			local version major remainder minor
			version="${ver_output#Python }"
			major="${version%%.*}"
			remainder="${version#*.}"
			minor="${remainder%%.*}"
			if [[ ! "$major" =~ ^[0-9]+$ || ! "$minor" =~ ^[0-9]+$ ]]; then continue; fi
			if [[ "$major" -gt 3 ]] || { [[ "$major" -eq 3 ]] && [[ "$minor" -ge 10 ]]; }; then
				echo "$py_bin"
				return 0
			fi
		fi
	done
	echo ""
	return 1
}

# Install cisco-ai-skill-scanner using a 4-method fallback chain.
# Fallback order: uv -> pipx -> venv+symlink -> pip3 --user (legacy)
# PEP 668 (Ubuntu 24.04+) blocks pip3 --user, so isolated methods are tried first.
# Prints the path to the installed binary on success, empty string on failure.
_install_skill_scanner() {
	# Verify Python >= 3.10 is available (or install it via uv)
	if ! check_python_for_skill_scanner; then
		print_warning "Skipping Cisco Skill Scanner install (Python >= 3.10 required)"
		return 1
	fi

	local installed=false
	local skill_scanner_bin=""

	# 1. uv tool install (preferred - fast, isolated, manages its own Python)
	# Uses --force to handle two known failure modes:
	#   a) Dangling/corrupted environment: uv detects "Invalid environment" and
	#      exits 2. Detect via warning in `uv tool list` and uninstall first.
	#   b) Executable conflict: skill-scanner already exists (e.g. from pipx).
	#      --force overwrites the existing executable.
	if [[ "$installed" == "false" ]] && command -v uv &>/dev/null && uv tool --help &>/dev/null; then
		print_info "Installing Cisco Skill Scanner via uv..."
		# Detect and remove dangling uv environment before attempting install
		if grep -q "Ignoring malformed tool.*cisco-ai-skill-scanner" < <(uv tool list 2>&1); then
			print_info "Removing dangling uv environment for cisco-ai-skill-scanner..."
			uv tool uninstall cisco-ai-skill-scanner 2>/dev/null || true
		fi
		if run_with_spinner "Installing cisco-ai-skill-scanner" uv tool install --force cisco-ai-skill-scanner; then
			print_success "Cisco Skill Scanner installed via uv"
			installed=true
			skill_scanner_bin=$(command -v skill-scanner 2>/dev/null || echo "$HOME/.local/bin/skill-scanner")
		fi
	fi

	# 2. pipx install (designed for isolated app installs)
	if [[ "$installed" == "false" ]] && command -v pipx &>/dev/null; then
		print_info "Installing Cisco Skill Scanner via pipx..."
		if run_with_spinner "Installing cisco-ai-skill-scanner" pipx install cisco-ai-skill-scanner; then
			print_success "Cisco Skill Scanner installed via pipx"
			installed=true
			skill_scanner_bin=$(command -v skill-scanner 2>/dev/null || echo "$HOME/.local/bin/skill-scanner")
		fi
	fi

	# 3. venv + symlink (works on PEP 668 systems without uv/pipx)
	# Use the validated interpreter (same candidates as check_python_for_skill_scanner)
	# so venv creation succeeds even when python3 itself is < 3.10.
	if [[ "$installed" == "false" ]]; then
		local py_interp
		py_interp=$(_find_python_for_skill_scanner) || true
		if [[ -n "$py_interp" ]]; then
			local venv_dir="$HOME/.aidevops/.agent-workspace/work/cisco-scanner-env"
			local bin_dir="$HOME/.local/bin"
			print_info "Installing Cisco Skill Scanner in isolated venv..."
			if "$py_interp" -m venv "$venv_dir" 2>/dev/null &&
				"$venv_dir/bin/pip" install cisco-ai-skill-scanner 2>/dev/null; then
				mkdir -p "$bin_dir"
				ln -sf "$venv_dir/bin/skill-scanner" "$bin_dir/skill-scanner"
				print_success "Cisco Skill Scanner installed via venv ($venv_dir)"
				installed=true
				skill_scanner_bin="$bin_dir/skill-scanner"
			else
				rm -rf "$venv_dir" 2>/dev/null || true
			fi
		fi
	fi

	# No user/system-scope pip fallback (PEP 668): uv, pipx and venv above are isolated.

	if [[ "$installed" == "false" ]]; then
		print_warning "Failed to install Cisco Skill Scanner - skipping security scan"
		print_info "Install manually with: uv tool install cisco-ai-skill-scanner"
		print_info "Or: pipx install cisco-ai-skill-scanner"
		return 1
	fi

	echo "$skill_scanner_bin"
	return 0
}

_skill_scan_cache_fingerprint() {
	local agents_dir="$1"
	local skill_scanner_bin="$2"
	local security_helper="$3"
	local skill_sources="${agents_dir}/configs/skill-sources.json"
	local vt_helper="${agents_dir}/scripts/virustotal-helper.sh"

	[[ -f "$skill_sources" ]] || return 1
	command -v python3 >/dev/null 2>&1 || return 1

	python3 - "$agents_dir" "$skill_sources" "$skill_scanner_bin" "$security_helper" "$vt_helper" <<'PY' 2>/dev/null
import hashlib
import json
import os
import sys

agents_dir, skill_sources, scanner_bin, security_helper, vt_helper = sys.argv[1:6]
h = hashlib.sha256()

def add_stat(label, path):
    try:
        st = os.stat(path)
        h.update(f'{label}\t{st.st_size}\t{st.st_mtime_ns}\n'.encode())
    except OSError:
        h.update(f'{label}\tMISSING\n'.encode())

def add_content(label, path):
    try:
        fh_hash = hashlib.sha256()
        with open(path, 'rb') as fh:
            for chunk in iter(lambda: fh.read(65536), b''):
                fh_hash.update(chunk)
        h.update(f'{label}\t{fh_hash.hexdigest()}\n'.encode())
    except OSError:
        h.update(f'{label}\tMISSING\n'.encode())

with open(skill_sources, 'rb') as fh:
    raw = fh.read()
h.update(b'sources\n')
h.update(raw)
add_stat('scanner', os.path.realpath(scanner_bin))
add_content('security_helper', security_helper)
add_content('vt_helper', vt_helper)

data = json.loads(raw.decode('utf-8'))
skills = sorted(data.get('skills', []), key=lambda item: (item.get('name', ''), item.get('local_path', '')))
for item in skills:
    local_path = item.get('local_path', '')
    rel = local_path[8:] if local_path.startswith('.agents/') else local_path
    full_path = os.path.join(agents_dir, rel)
    skill_dir = full_path[:-3] if full_path.endswith('.md') else full_path
    target = skill_dir if os.path.isdir(skill_dir) else full_path
    if os.path.isdir(target):
        for root, dirs, files in os.walk(target):
            dirs.sort()
            for fname in sorted(files):
                fpath = os.path.join(root, fname)
                add_content(os.path.relpath(fpath, agents_dir), fpath)
    else:
        add_content(rel, full_path)

print(h.hexdigest())
PY
	return $?
}

_skill_scan_cache_is_fresh() {
	local cache_file="$1"
	local fingerprint="$2"
	local ttl="${AIDEVOPS_SKILL_SCAN_CACHE_TTL:-86400}"

	[[ "${AIDEVOPS_FORCE_SKILL_SCAN:-0}" != "1" ]] || return 1
	[[ -n "$fingerprint" && -f "$cache_file" ]] || return 1
	[[ "$ttl" =~ ^[0-9]+$ ]] || ttl=86400

	local cached_ts="" cached_fp=""
	IFS=$'\t' read -r cached_ts cached_fp <"$cache_file" 2>/dev/null || return 1
	[[ "$cached_fp" == "$fingerprint" && "$cached_ts" =~ ^[0-9]+$ ]] || return 1

	local now_ts
	now_ts=$(date +%s)
	[[ $((now_ts - cached_ts)) -lt "$ttl" ]]
	return $?
}

scan_imported_skills() {
	# Check prerequisites before announcing setup (GH#5240)
	local agents_dir="${HOME}/.aidevops/agents"
	local security_helper="${agents_dir}/scripts/security-helper.sh"

	if [[ ! -f "$security_helper" ]]; then
		print_skip "Skill security scan" "security-helper.sh not found" "Deploy agents first (setup.sh), then re-run"
		setup_track_skipped "Skill security scan" "security-helper.sh not found"
		return 0
	fi

	# Locate or install skill-scanner binary
	local skill_scanner_bin
	skill_scanner_bin=$(_find_skill_scanner_bin)

	if [[ -z "$skill_scanner_bin" ]]; then
		# _install_skill_scanner prints the binary path on success
		skill_scanner_bin=$(_install_skill_scanner) || return 0
	fi

	if [[ ! -x "$skill_scanner_bin" ]]; then
		print_warning "skill-scanner not executable at: $skill_scanner_bin"
		return 0
	fi

	local cache_file="${AIDEVOPS_SKILL_SCAN_CACHE_FILE:-${HOME}/.aidevops/cache/skill-scan-setup.state}"
	local fingerprint=""
	fingerprint=$(_skill_scan_cache_fingerprint "$agents_dir" "$skill_scanner_bin" "$security_helper") || fingerprint=""
	if _skill_scan_cache_is_fresh "$cache_file" "$fingerprint"; then
		print_info "Imported skills security scan up to date (unchanged within 24h) — skipping"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Running security scan on imported skills..."

	# Prepend the scanner's directory to PATH so security-helper.sh can resolve
	# skill-scanner even when ~/.local/bin is not in the caller's PATH.
	local scanner_dir
	scanner_dir=$(dirname "$skill_scanner_bin")
	if PATH="$scanner_dir:$PATH" bash "$security_helper" skill-scan all 2>/dev/null; then
		if [[ -n "$fingerprint" ]]; then
			mkdir -p "$(dirname "$cache_file")" 2>/dev/null || true
			printf '%s\t%s\n' "$(date +%s)" "$fingerprint" >"$cache_file" 2>/dev/null || true
		fi
		print_success "All imported skills passed security scan"
	else
		rm -f "$cache_file" 2>/dev/null || true
		print_warning "Some imported skills have security findings - review with: aidevops skill scan"
	fi

	return 0
}

setup_multi_tenant_credentials() {
	# Check prerequisites before announcing setup (GH#5240)
	local credential_helper="$HOME/.aidevops/agents/scripts/credential-helper.sh"

	if [[ ! -f "$credential_helper" ]]; then
		# Try local script if deployed version not available yet
		credential_helper=".agents/scripts/credential-helper.sh"
	fi

	if [[ ! -f "$credential_helper" ]]; then
		print_skip "Multi-tenant credentials" "credential-helper.sh not found" "Deploy agents first (setup.sh), then re-run"
		setup_track_skipped "Multi-tenant credentials" "credential-helper.sh not found"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Multi-tenant credential storage..."

	# Check if already initialized
	if [[ -d "$HOME/.config/aidevops/tenants" ]]; then
		local tenant_count
		tenant_count=$(find "$HOME/.config/aidevops/tenants" -maxdepth 1 -type d | wc -l)
		# Subtract 1 for the tenants/ dir itself
		tenant_count=$((tenant_count - 1))
		print_success "Multi-tenant already initialized ($tenant_count tenant(s))"
		bash "$credential_helper" status
		return 0
	fi

	# Check if there are existing credentials to migrate
	if [[ -f "$HOME/.config/aidevops/credentials.sh" ]]; then
		local key_count
		key_count=$(grep -c "^export " "$HOME/.config/aidevops/credentials.sh" 2>/dev/null) || true
		print_info "Found $key_count existing API keys in credentials.sh"
		print_info "Multi-tenant enables managing separate credential sets for:"
		echo "  - Multiple clients (agency/freelance work)"
		echo "  - Multiple environments (production, staging)"
		echo "  - Multiple accounts (personal, work)"
		echo ""
		print_info "Your existing keys will be migrated to a 'default' tenant."
		print_info "Everything continues to work as before - this is non-breaking."
		echo ""

		setup_prompt enable_mt "Enable multi-tenant credential storage? [Y/n]: " "Y"
		enable_mt=$(echo "$enable_mt" | tr '[:upper:]' '[:lower:]')

		if [[ "$enable_mt" =~ ^[Yy]?$ || "$enable_mt" == "yes" ]]; then
			bash "$credential_helper" init
			print_success "Multi-tenant credential storage enabled"
			echo ""
			print_info "Quick start:"
			echo "  credential-helper.sh create client-name    # Create a tenant"
			echo "  credential-helper.sh switch client-name    # Switch active tenant"
			echo "  credential-helper.sh set KEY val --tenant X  # Add key to tenant"
			echo "  credential-helper.sh status                # Show current state"
		else
			print_info "Skipped. Enable later: credential-helper.sh init"
		fi
	else
		print_info "No existing credentials found. Multi-tenant available when needed."
		print_info "Enable later: credential-helper.sh init"
	fi

	return 0
}

check_tool_updates() {
	# Check prerequisites before announcing setup (GH#5240)
	local tool_check_script="$HOME/.aidevops/agents/scripts/tool-version-check.sh"

	if [[ ! -f "$tool_check_script" ]]; then
		# Try local script if deployed version not available yet
		tool_check_script=".agents/scripts/tool-version-check.sh"
	fi

	if [[ ! -f "$tool_check_script" ]]; then
		print_skip "Tool updates" "version check script not found" "Deploy agents first (setup.sh), then re-run"
		setup_track_skipped "Tool updates" "version check script not found"
		return 0
	fi

	# Prerequisites met — proceed with setup
	print_info "Checking for tool updates..."

	# Run the check in quiet mode first to see if there are updates
	# Capture both output and exit code
	local outdated_output
	local check_exit_code
	outdated_output=$(bash "$tool_check_script" --quiet 2>&1) || check_exit_code=$?
	check_exit_code=${check_exit_code:-0}

	# If the script failed, warn and continue
	if [[ $check_exit_code -ne 0 ]]; then
		print_warning "Tool version check encountered an error (exit code: $check_exit_code)"
		print_info "Automatic tool maintenance will retry during the next setup or update"
		return 0
	fi

	if [[ -z "$outdated_output" ]]; then
		print_success "All tools are up to date!"
		return 0
	fi

	# Show what's outdated
	echo ""
	print_warning "Some tools have updates available:"
	echo ""
	bash "$tool_check_script" --quiet
	echo ""

	local do_update=""
	setup_prompt do_update "Update all outdated tools now? [Y/n]: " "Y"

	if [[ "$do_update" =~ ^[Yy]?$ || "$do_update" == "Y" ]]; then
		print_info "Updating tools..."
		bash "$tool_check_script" --update
		print_success "Tool updates complete!"
	else
		print_info "Skipped tool updates"
		print_info "Run 'aidevops update-tools' anytime to update tools"
	fi

	return 0
}
