#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Init and Scaffold Library
# =============================================================================
# Project initialisation and scaffolding functions extracted from aidevops.sh
# to keep the orchestrator under the 2000-line file-size threshold.
#
# Covers:
#   1. Scaffold helpers: _scaffold_contributing, _scaffold_security, _scaffold_coc,
#      scaffold_repo_courtesy_files, _generate_security_section, scaffold_agents_md,
#      _update_agents_md_security
#   2. Init helpers: _init_parse_features, _seed_mission_control_template,
#      _init_scaffold_commands_symlinks, _init_scaffold_scope_gated_files
#   3. cmd_init: main init command dispatcher
#
# Usage: source "${SCRIPT_DIR}/aidevops-init-lib.sh"
#
# Dependencies:
#   - INSTALL_DIR, AGENTS_DIR, CONFIG_DIR (set by aidevops.sh)
#   - print_* helpers and utility functions (defined in aidevops.sh before sourcing)
#   - register_repo(), get_repo_slug() from aidevops-repos-lib.sh (sourced first)
#
# Part of aidevops framework: https://aidevops.sh

# shellcheck disable=SC2154 # cmd_init locals are set by the sourced steps module (dynamic scope).

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_INIT_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_INIT_LIB_LOADED=1

_init_lib_dir="${BASH_SOURCE[0]%/*}"
[[ "$_init_lib_dir" == "${BASH_SOURCE[0]}" ]] && _init_lib_dir="."
# shellcheck source=aidevops-project-config-lib.sh
source "${_init_lib_dir}/aidevops-project-config-lib.sh"
# shellcheck source=aidevops-project-context-lib.sh
source "${_init_lib_dir}/aidevops-project-context-lib.sh"
# shellcheck source=aidevops-init-lib-scaffold.sh
source "${_init_lib_dir}/aidevops-init-lib-scaffold.sh" || {
	unset _AIDEVOPS_INIT_LIB_LOADED
	return 1
}
# shellcheck source=aidevops-init-lib-steps.sh
source "${_init_lib_dir}/aidevops-init-lib-steps.sh" || {
	unset _AIDEVOPS_INIT_LIB_LOADED
	return 1
}
unset _init_lib_dir

_AGENT_SOURCE_TEMPLATE_VERSION="1"

_init_load_repo_verify_lib() {
	if declare -F repo_verify_detect >/dev/null 2>&1; then
		return 0
	fi
	local candidate="${INSTALL_DIR}/.agents/scripts/repo-verify-config-lib.sh"
	[[ -f "$candidate" ]] || candidate="${AGENTS_DIR}/scripts/repo-verify-config-lib.sh"
	[[ -f "$candidate" ]] || return 1
	# shellcheck source=/dev/null
	source "$candidate"
	return 0
}

_init_write_project_config() {
	local config_file="$1"
	local version="$2"
	local init_scope="$3"
	local has_interface="$4"
	local is_agent_source="$5"
	local enable_planning="$6"
	local enable_git_workflow="$7"
	local enable_code_quality="$8"
	local enable_time_tracking="$9"
	shift 9
	local enable_database="$1"
	local enable_beads="$2"
	local enable_sops="$3"
	local enable_security="$4"
	local enable_deployment_context="$5"
	local enable_wordpress_context="$6"
	local desired_file merged_file
	_init_load_repo_verify_lib || return 1
	_repo_verify_lock_acquire "$config_file" || return 1
	if [[ -f "$config_file" ]] && ! jq -e 'type == "object"' "$config_file" >/dev/null 2>&1; then
		_repo_verify_lock_release
		return 1
	fi
	desired_file=$(mktemp "${config_file}.desired.XXXXXX") || {
		_repo_verify_lock_release
		return 1
	}
	merged_file=$(mktemp "${config_file}.merged.XXXXXX") || {
		rm -f "$desired_file"
		_repo_verify_lock_release
		return 1
	}
	if ! jq -n \
		--arg version "$version" --arg initialized "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		--arg init_scope "$init_scope" --argjson has_interface "$has_interface" \
		--argjson agent_source "$is_agent_source" --argjson planning "$enable_planning" \
		--argjson git_workflow "$enable_git_workflow" --argjson code_quality "$enable_code_quality" \
		--argjson time_tracking "$enable_time_tracking" --argjson database "$enable_database" \
		--argjson sops "$enable_sops" --argjson security "$enable_security" \
		--argjson deployment_context "$enable_deployment_context" --argjson wordpress_context "$enable_wordpress_context" \
		'{version:$version,initialized:$initialized,init_scope:$init_scope,has_interface:$has_interface,agent_source:$agent_source,
		features:{planning:$planning,git_workflow:$git_workflow,code_quality:$code_quality,time_tracking:$time_tracking,database:$database,sops:$sops,security:$security,deployment_context:$deployment_context,wordpress_context:$wordpress_context},
		time_tracking:{enabled:$time_tracking,prompt_on_commit:true,auto_record_branch_start:true},
		database:{enabled:$database,schema_path:"schemas",migrations_path:"migrations",seeds_path:"seeds",auto_generate_migration:true},
		sops:{enabled:$sops,backend:"age",patterns:["*.secret.yaml","*.secret.json","configs/*.enc.json","configs/*.enc.yaml"]},plugins:[]}' >"$desired_file"; then
		rm -f "$desired_file" "$merged_file"
		_repo_verify_lock_release
		return 1
	fi
	if [[ -f "$config_file" ]] && jq -e 'type == "object"' "$config_file" >/dev/null 2>&1; then
		jq -s --arg version "$version" '.[0] * .[1] | .version = $version' "$desired_file" "$config_file" >"$merged_file" || {
			rm -f "$desired_file" "$merged_file"
			_repo_verify_lock_release
			return 1
		}
	else
		cp "$desired_file" "$merged_file"
	fi
	_repo_verify_preserve_mode "$config_file" "$merged_file"
	mv "$merged_file" "$config_file"
	rm -f "$desired_file"
	_repo_verify_lock_release
	return 0
}

_init_configure_repo_verify() {
	local project_root="$1"
	local config_file="${project_root}/.aidevops.json"
	[[ -f "$config_file" ]] || return 0
	[[ "$(jq -r '.features.code_quality == true' "$config_file" 2>/dev/null)" == "true" ]] || return 0
	if ! _init_load_repo_verify_lib; then
		print_warning "Repo verify configuration helper unavailable"
		return 0
	fi
	local apply_status=0
	repo_verify_apply_config "$project_root" false >/dev/null 2>&1 || apply_status=$?
	case "$apply_status" in
	0) print_success "Seeded exact repository verify commands" ;;
	2) print_info "No exact native verify commands detected; leaving verify policy unset" ;;
	3) print_warning "Tracked verify config requires a linked-worktree change" ;;
	4)
		print_info "Explicit verify opt-out preserved"
		return 0
		;;
	*) print_warning "Repository verify configuration could not be updated" ;;
	esac
	if repo_verify_install_hook "$project_root" >/dev/null 2>&1; then
		print_success "Installed/refreshed repo-verify pre-push hook"
	else
		print_warning "Repo-verify hook not installed (inspect unmanaged pre-push hook conflict)"
	fi
	return 0
}

_init_finalize_repo_verify() {
	local project_root="$1"
	local config_file="${project_root}/.aidevops.json"
	[[ -f "$config_file" ]] || return 0
	[[ "$(jq -r '.features.code_quality == true and .verify.enabled != false' "$config_file" 2>/dev/null)" == "true" ]] || return 0
	if ! _init_load_repo_verify_lib; then
		print_error "Repo verify configuration helper unavailable during final hook verification"
		return 1
	fi

	local hook_status=""
	hook_status=$(repo_verify_hook_status "$project_root") || hook_status="unavailable"
	if [[ "$hook_status" != "installed" ]] || ! _init_repo_verify_hook_integrity "$project_root"; then
		repo_verify_install_hook "$project_root" >/dev/null 2>&1 || {
			print_error "Required repo-verify pre-push hook was replaced during initialization"
			return 1
		}
		hook_status=$(repo_verify_hook_status "$project_root") || hook_status="unavailable"
	fi
	if [[ "$hook_status" != "installed" ]] || ! _init_repo_verify_hook_integrity "$project_root"; then
		print_error "Required repo-verify pre-push hook failed its final integrity check (status: ${hook_status})"
		return 1
	fi
	print_success "Verified final repo-verify pre-push hook integrity"
	return 0
}

_init_repo_verify_hook_integrity() {
	local project_root="$1"
	local hook_file=""
	hook_file=$(repo_verify_hook_file "$project_root") || return 1
	[[ -x "$hook_file" ]] || return 1
	bash -n "$hook_file" >/dev/null 2>&1 || return 1
	# shellcheck disable=SC2016 # Match literal dispatcher expressions.
	grep -Fq '_stdin_data=$(cat)' "$hook_file" || return 1
	grep -Fq '_repo_verify_hook=""' "$hook_file" || return 1
	# shellcheck disable=SC2016 # Match literal dispatcher expressions.
	grep -Fq '"$_repo_verify_hook" "$@" || _exit_code=$?' "$hook_file" || return 1
	# shellcheck disable=SC2016 # Match literal dispatcher expressions.
	grep -Fq 'exit "$_exit_code"' "$hook_file" || return 1
	return 0
}

# GH#39023: the ignored config written in a linked worktree is lost when that
# worktree is removed. Save a copy, after the last init write to the config, so
# `aidevops update` can restore it once the bootstrap PR adds the ignore rule.
_init_save_config_backup() {
	[[ "${config_migration_deferred:-false}" != "true" ]] || return 0
	_project_config_is_linked_worktree "$project_root" || return 0
	local canonical="" slug=""
	canonical=$(resolve_canonical_repo_path "$project_root")
	canonical=$(cd "$canonical" 2>/dev/null && pwd -P) || canonical=""
	if [[ -n "$canonical" ]] && command -v jq >/dev/null 2>&1; then
		slug=$(jq -r --arg path "$canonical" '.initialized_repos[]? | select(.path == $path) | .slug // empty' "$REPOS_FILE" 2>/dev/null | head -n 1)
		# GH#41158: a local-only registration has no slug; key it by path.
		if [[ -z "$slug" ]] && jq -e --arg path "$canonical" \
			'any(.initialized_repos[]?; .path == $path and .local_only == true)' "$REPOS_FILE" >/dev/null 2>&1; then
			slug="$canonical"
		fi
	fi
	if [[ -z "$slug" ]]; then
		print_warning ".aidevops.json exists only in this worktree; copy it to the canonical checkout after the PR merges"
		return 0
	fi
	if _project_config_save_init_backup "$project_root" "$slug"; then
		print_info "Saved a copy of .aidevops.json; aidevops update restores it in the canonical checkout after this PR merges"
	else
		print_warning "Could not save a copy of .aidevops.json; after the PR merges, run: aidevops project-config restore $slug"
	fi
	return 0
}

_init_commit_files() {

	# Auto-commit initialized files so they don't linger as mystery unstaged
	# changes (#2570 bug 2). Collect all files that cmd_init creates/modifies.
	local init_files=()
	[[ -f "$project_root/.gitattributes" ]] && init_files+=(".gitattributes")
	[[ -f "$project_root/.gitignore" ]] && init_files+=(".gitignore")
	[[ -d "$project_root/.agents" ]] && init_files+=(".agents/")
	[[ -f "$project_root/.aidevops/.gitignore" ]] && init_files+=(".aidevops/.gitignore")
	[[ -f "$project_root/.aidevops/deployments.yaml" ]] && init_files+=(".aidevops/deployments.yaml")
	[[ -f "$project_root/.aidevops/wordpress.yaml" ]] && init_files+=(".aidevops/wordpress.yaml")
	[[ -f "$project_root/AGENTS.md" ]] && init_files+=("AGENTS.md")
	[[ -f "$project_root/DESIGN.md" ]] && init_files+=("DESIGN.md")
	# Public repos gitignore keywords data; only stage it when Git tracks it.
	if [[ -d "$project_root/context/keywords" ]] && ! git -C "$project_root" check-ignore -q context/keywords/ 2>/dev/null; then
		init_files+=("context/keywords.md" "context/keywords/")
	fi
	[[ -f "$project_root/TODO.md" ]] && init_files+=("TODO.md")
	[[ -d "$project_root/todo" ]] && init_files+=("todo/")
	[[ -f "$project_root/MODELS.md" ]] && init_files+=("MODELS.md")
	[[ -f "$project_root/LICENCE" ]] && init_files+=("LICENCE")
	[[ -f "$project_root/CHANGELOG.md" ]] && init_files+=("CHANGELOG.md")
	[[ -f "$project_root/README.md" ]] && init_files+=("README.md")
	[[ -f "$project_root/docs/assets/star-history.svg" ]] && init_files+=("docs/assets/star-history.svg")
	[[ -d "$project_root/docs/metrics" ]] && init_files+=("docs/metrics/")
	[[ -f "$project_root/.cursorrules" ]] && init_files+=(".cursorrules")
	[[ -f "$project_root/.windsurfrules" ]] && init_files+=(".windsurfrules")
	[[ -f "$project_root/.clinerules" ]] && init_files+=(".clinerules")
	[[ -f "$project_root/.coderabbit.yaml" ]] && init_files+=(".coderabbit.yaml")
	[[ -d "$project_root/.github" ]] && init_files+=(".github/")
	[[ -f "$project_root/.sops.yaml" ]] && init_files+=(".sops.yaml")
	[[ -d "$project_root/schemas" ]] && init_files+=("schemas/")
	[[ -d "$project_root/migrations" ]] && init_files+=("migrations/")
	[[ -d "$project_root/seeds" ]] && init_files+=("seeds/")

	local committed=false
	if [[ ${#init_files[@]} -gt 0 ]]; then
		# Stage all init files (--force not needed; .aidevops.json is gitignored above)
		if git -C "$project_root" add -- "${init_files[@]}" 2>/dev/null; then
			# Only commit if there are staged changes
			if ! git -C "$project_root" diff --cached --quiet 2>/dev/null; then
				if git -C "$project_root" commit -m "chore: initialize aidevops v${aidevops_version}" 2>/dev/null; then
					committed=true
					print_success "Committed initialized files"
				else
					print_warning "Auto-commit failed (pre-commit hook rejected?)"
				fi
			fi
		fi
	fi

	_init_print_summary || return 1
	return 0
}

_init_print_summary() {

	echo ""
	case "$init_security_posture" in
	critical)
		print_warning "AI DevOps local scaffolding initialized (scope: $init_scope); security and remote hardening remain CRITICAL"
		;;
	warning | partial | deferred | skipped | unknown)
		print_warning "AI DevOps local scaffolding initialized (scope: $init_scope); security or remote hardening remains incomplete"
		;;
	*)
		print_success "AI DevOps initialized! (scope: $init_scope)"
		;;
	esac
	echo ""
	echo "Enabled features:"
	[[ "$enable_planning" == "true" ]] && echo "  ✓ Planning (TODO.md, PLANS.md)"
	[[ "$enable_git_workflow" == "true" ]] && echo "  ✓ Git workflow (branch management)"
	[[ "$enable_code_quality" == "true" ]] && echo "  ✓ Code quality (linting, auditing)"
	[[ "$enable_time_tracking" == "true" ]] && echo "  ✓ Time tracking (estimates, actuals)"
	[[ "$enable_database" == "true" ]] && echo "  ✓ Database (schemas/, migrations/, seeds/)"
	[[ "$enable_sops" == "true" ]] && echo "  ✓ SOPS (encrypted config files with age backend)"
	[[ "$enable_security" == "true" ]] && echo "  ✓ Security (per-repo posture assessment)"
	[[ "$enable_deployment_context" == "true" ]] && echo "  ✓ Deployment context (.aidevops/deployments.yaml)"
	[[ "$enable_wordpress_context" == "true" ]] && echo "  ✓ WordPress context (.aidevops/wordpress.yaml)"
	[[ -f "$project_root/MODELS.md" ]] && echo "  ✓ MODELS.md (per-repo model performance leaderboard)"
	echo ""
	# When init ran inside a worktree (check_protected_branch created one),
	# print explicit instructions so the user knows where to find their work.
	# Without this, the user's shell is back in the main repo after aidevops exits
	# and the worktree appears to have "disappeared".
	if [[ -n "${WORKTREE_PATH:-}" ]]; then
		local worktree_branch
		worktree_branch=$(git branch --show-current 2>/dev/null || echo "chore/aidevops-init")
		echo "Worktree location:"
		echo "  $WORKTREE_PATH"
		echo ""
		echo "Your init commit is in the worktree above. To continue:"
		echo "  cd $WORKTREE_PATH"
		echo "  git push -u origin ${worktree_branch}"
		echo "  gh_create_pr --label origin:interactive"
		echo ""
	fi
	echo "Next steps:"
	local step=1
	if [[ "$committed" != "true" ]]; then
		echo "  ${step}. Commit the initialized files: git add -A && git commit -m 'chore: initialize aidevops'"
		((++step))
	fi
	if [[ "$enable_database" == "true" ]]; then
		echo "  ${step}. Add schema files to schemas/"
		((++step))
		echo "  ${step}. Run diff to generate migrations"
		((++step))
		echo "  ${step}. See .agents/workflows/sql-migrations.md"
	else
		echo "  ${step}. Add tasks to TODO.md"
		((++step))
		echo "  ${step}. Use /define to turn complex work into a decision-complete brief"
		((++step))
		echo "  ${step}. Use /full-loop to implement a task end-to-end"
	fi

	return 0
}

# Print init-specific usage before repository validation or project writes.
_init_print_help() {
	cat <<'INITHELPEOF'
Usage: aidevops init [FEATURES]

Initialize aidevops in the current Git repository.

FEATURES may be `all` (the default standard set), one feature, or a
comma-separated list of features:
  planning, git-workflow, code-quality, time-tracking, database,
  sops, security, deployment-context, hosting-context, wordpress-context

Examples:
  aidevops init
  aidevops init planning
  aidevops init planning,git-workflow,code-quality

Run `aidevops features` for feature descriptions.
INITHELPEOF
	return 0
}

# Init command - initialize aidevops in a project
cmd_init() {
	local features="${1:-all}"
	case "$features" in
	-h | --help | help)
		_init_print_help
		return 0
		;;
	esac

	print_header "Initialize AI DevOps in Project"
	echo ""

	_init_validate_context || return 1
	_init_run_workflow "$features" || return 1
	return 0
}
