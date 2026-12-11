#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Init Library - Steps
# =============================================================================
# cmd_init phase helpers: config, planning, database, sops, gitignore, metadata, scaffolding, security and commit.
# Pure move from aidevops-init-lib.sh (GH#41813); sourced by that file.
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_INIT_STEPS_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_INIT_STEPS_LIB_LOADED=1

_init_configure_coderabbit_abort_on_close() {
	local project_root="$1"
	local enable_code_quality="$2"
	local config_file="$project_root/.coderabbit.yaml"
	local desired="${AIDEVOPS_CODERABBIT_ABORT_ON_CLOSE:-}"

	[[ "$enable_code_quality" == "true" ]] || return 0

	if [[ -z "$desired" && -t 0 && "${AIDEVOPS_NON_INTERACTIVE:-false}" != "true" ]]; then
		printf '%b' "${BLUE}[INFO]${NC} CodeRabbit option: keep reviews running after merge so aidevops can turn useful findings into follow-up issues? [y/N] "
		local reply=""
		read -r reply || reply=""
		case "$reply" in
		[yY] | [yY][eE][sS]) desired="false" ;;
		*) desired="" ;;
		esac
	fi

	if [[ -z "$desired" ]]; then
		print_info "CodeRabbit post-merge review completion not changed (set AIDEVOPS_CODERABBIT_ABORT_ON_CLOSE=false to enable during init)"
		return 0
	fi

	case "$desired" in
	true | false) ;;
	*)
		print_warning "Ignoring invalid AIDEVOPS_CODERABBIT_ABORT_ON_CLOSE='$desired' (expected true or false)"
		return 0
		;;
	esac

	if ! command -v python3 >/dev/null 2>&1; then
		print_warning "Python 3 unavailable; skipping CodeRabbit .coderabbit.yaml update"
		return 0
	fi

	python3 - "$config_file" "$desired" <<'PY'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
desired = sys.argv[2]

text = path.read_text() if path.exists() else ""

line = f"abort_on_close: {desired}"

if not text.strip():
    text = f"reviews:\n  {line}\n"
elif re.search(r"(?m)^[ \t]*abort_on_close:", text):
    text = re.sub(
        r"(?m)^([ \t]*abort_on_close:)[ \t]*[^\s#]*(?:[ \t]*(#.*))?[ \t]*$",
        lambda match: f"{match.group(1)} {desired}{f' {match.group(2)}' if match.group(2) else ''}",
        text,
        count=1,
    )
elif re.search(r"(?m)^[ \t]*reviews:", text):
    text = re.sub(r"(?m)^([ \t]*)(reviews:.*)$", rf"\g<1>\g<2>\n\g<1>  {line}", text, count=1)
else:
    if not text.endswith("\n"):
        text += "\n"
    text += f"\nreviews:\n  {line}\n"

path.write_text(text)
PY

	print_success "Set CodeRabbit reviews.abort_on_close: $desired in .coderabbit.yaml"
	return 0
}

# Validate the repository context before init performs any project writes.
_init_validate_context() {
	if ! git rev-parse --is-inside-work-tree &>/dev/null; then
		print_error "Not in a git repository"
		print_info "Run 'git init' first or navigate to a git repository"
		return 1
	fi

	check_protected_branch "chore" "aidevops-init" || return 1
	return 0
}

# Run the init workflow after the public command has validated its context.
# cmd_init locals remain visible here through Bash dynamic scoping.
_init_run_workflow() {
	local features="${1:-all}"

	local project_root
	project_root=$(git rev-parse --show-toplevel)
	print_info "Project root: $project_root"
	echo ""

	# Parse features using helper
	local parsed
	parsed=$(_init_parse_features "$features")
	local enable_planning=false enable_git_workflow=false enable_code_quality=false
	local enable_time_tracking=false enable_database=false enable_beads=false
	local enable_sops=false enable_security=false enable_deployment_context=false
	local enable_wordpress_context=false
	local init_security_posture="not-requested"
	local _f
	for _f in $parsed; do
		case "$_f" in
		planning) enable_planning=true ;; git_workflow) enable_git_workflow=true ;;
		code_quality) enable_code_quality=true ;; time_tracking) enable_time_tracking=true ;;
		database) enable_database=true ;; beads) enable_beads=true ;;
		sops) enable_sops=true ;; security) enable_security=true ;;
		deployment_context) enable_deployment_context=true ;;
		wordpress_context) enable_wordpress_context=true ;;
		esac
	done
	if [[ "$enable_beads" == "true" ]]; then
		print_warning "Beads integration is retired; planning remains available. Use the issue/PR archive for forge-loss recovery."
	fi
	# The default set includes database scaffolding only for projects with evidence
	# of a database. Explicit `database` remains available for empty repositories.
	if [[ "$features" == "all" ]] && _init_has_database_signals "$project_root"; then
		enable_database=true
	fi

	# Determine init_scope: minimal | standard | public
	# Infer from context when not set; user can override via repos.json or .aidevops.json
	local init_scope
	init_scope=$(_infer_init_scope "$project_root")
	print_info "Init scope: $init_scope (controls which scaffolding files are created)"

	local has_interface=false
	_init_repo_has_interface "$project_root" && has_interface=true

	local is_agent_source=false
	if is_agent_source_repo "$project_root"; then
		is_agent_source=true
		print_info "Agent source repo: true (seeding core-style agent organization)"
	fi

	_init_config_and_agents || return 1
	return 0
}

_init_prepare_project_config() {
	local config_file="$1"
	local aidevops_version="$2"
	if _project_config_is_tracked "$project_root"; then
		config_migration_deferred=true
		if ! _project_config_migrate_linked_worktree "$project_root"; then
			_project_config_write_migration_plan "$project_root" || print_warning "Could not write tracked config repair plan"
		fi
		print_info "Preserved tracked .aidevops.json byte-for-byte during migration"
		return 0
	fi
	_init_write_project_config "$config_file" "$aidevops_version" "$init_scope" "$has_interface" "$is_agent_source" \
		"$enable_planning" "$enable_git_workflow" "$enable_code_quality" "$enable_time_tracking" \
		"$enable_database" "$enable_beads" "$enable_sops" "$enable_security" \
		"$enable_deployment_context" "$enable_wordpress_context" || {
		print_error "Failed to write .aidevops.json"
		return 1
	}
	return 0
}

_init_config_and_agents() {

	# Create .aidevops.json config
	local config_file="$project_root/.aidevops.json"
	local aidevops_version
	aidevops_version=$(get_version)

	print_info "Creating or refreshing .aidevops.json..."
	local config_migration_deferred=false
	_init_prepare_project_config "$config_file" "$aidevops_version" || return 1
	# Note: plugins array is always present but empty by default.
	# Users add plugins via: aidevops plugin add <repo-url> [--namespace <name>]
	# Schema per plugin entry:
	# {
	#   "name": "pro",
	#   "repo": "https://github.com/user/aidevops-pro.git",
	#   "branch": "main",
	#   "namespace": "pro",
	#   "enabled": true
	# }
	# Plugins deploy to ~/.aidevops/agents/<namespace>/ (namespaced, no collisions)
	if [[ "$config_migration_deferred" == "true" ]]; then
		print_success "Preserved .aidevops.json pending index migration"
	else
		print_success "Created .aidevops.json"
	fi
	_init_configure_repo_verify "$project_root"

	# Derive repo name for scaffolding
	# In worktrees, basename gives the worktree dir name (e.g., "repo-chore-foo"),
	# not the actual repo name. Prefer: git remote URL > main worktree basename > cwd basename.
	local repo_name
	local remote_url
	remote_url=$(git -C "$project_root" remote get-url origin 2>/dev/null || true)
	local repo_slug=""
	if [[ "$remote_url" == *github.com[:/]* || "$remote_url" == git@github.com:* ]]; then
		repo_slug=$(echo "$remote_url" | sed 's|.*github\.com[:/]||;s|\.git$||')
	fi
	if [[ -n "$remote_url" ]]; then
		repo_name=$(basename "$remote_url" .git)
	else
		# No remote — try main worktree path (first line of `git worktree list`)
		local main_wt
		main_wt=$(git -C "$project_root" worktree list --porcelain 2>/dev/null | awk 'NR==1 {sub(/^worktree /, ""); print}')
		if [[ -n "$main_wt" ]]; then
			repo_name=$(basename "$main_wt")
		else
			repo_name=$(basename "$project_root")
		fi
	fi

	# Create .agents/ directory for project-specific agent context
	# (The aidevops framework is loaded globally via ~/.aidevops/agents/ — this
	# directory is for project-specific agents, conventions, and architecture docs)
	if [[ -L "$project_root/.agents" ]]; then
		# Migrate legacy symlink to real directory
		rm -f "$project_root/.agents"
		print_info "Removed legacy .agents symlink (framework is loaded globally now)"
	fi
	# Also clean up legacy .agent symlink/directory
	if [[ -L "$project_root/.agent" ]]; then
		rm -f "$project_root/.agent"
		print_info "Removed legacy .agent symlink"
	elif [[ -d "$project_root/.agent" && ! -d "$project_root/.agents" ]]; then
		mv "$project_root/.agent" "$project_root/.agents"
		print_success "Migrated .agent/ -> .agents/ directory"
	fi

	if [[ ! -d "$project_root/.agents" ]]; then
		mkdir -p "$project_root/.agents"
		print_success "Created .agents/ directory"
	fi

	# Link .agents/commands/ and .windsurf/workflows/ so Amp (native) and Windsurf
	# (symlinked) can see the aidevops main-agent slash commands.
	_init_scaffold_commands_symlinks "$project_root"

	if [[ "$is_agent_source" == "true" ]]; then
		seed_agent_source_repo_templates "$project_root"
	else
		# Scaffold or update .agents/AGENTS.md (idempotent — creates if missing,
		# updates Security section if file already exists)
		local _agents_md_existed=false
		[[ -f "$project_root/.agents/AGENTS.md" ]] && _agents_md_existed=true
		scaffold_agents_md "$project_root"
		if [[ "$_agents_md_existed" == "true" ]]; then
			print_success "Updated managed sections in .agents/AGENTS.md"
		else
			print_success "Created .agents/AGENTS.md"
		fi
	fi
	_init_scaffold_project_context "$project_root" "$enable_deployment_context" "$enable_wordpress_context" || return 1

	_init_root_agents_file || return 1
	return 0
}

_init_root_agents_file() {

	# Scaffold root AGENTS.md if missing
	if [[ "$is_agent_source" != "true" && ! -f "$project_root/AGENTS.md" ]]; then
		cat >"$project_root/AGENTS.md" <<ROOTAGENTSEOF
# $repo_name

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Build**: \`# TODO: add build command\`
- **Test**: \`# TODO: add test command\`
- **Deploy**: \`# TODO: add deploy command\`

## Project Overview

<!-- Brief description of what this project does and why it exists. -->

## Architecture

<!-- Key architectural decisions, tech stack, directory structure. -->

## Conventions

- Commits: [Conventional Commits](https://www.conventionalcommits.org/)
- Branches: \`feature/\`, \`bugfix/\`, \`hotfix/\`, \`refactor/\`, \`chore/\`
- Documentation: human/operator guides in \`docs/\`, AI-only context in \`.agents/\`;
  retain conventional root entrypoints and respect existing repository conventions.

## Key Files

| File | Purpose |
|------|---------|
| \`.agents/AGENTS.md\` | Project-specific agent instructions |
| \`docs/\` | Human/operator guides, linked from root entrypoints |
| \`TODO.md\` | Task tracking |
| \`CHANGELOG.md\` | Version history |

<!-- AI-CONTEXT-END -->
ROOTAGENTSEOF
		print_success "Created AGENTS.md"
	fi

	_init_planning_files || return 1
	return 0
}

_init_planning_files() {

	# Create planning files if enabled
	if [[ "$enable_planning" == "true" ]]; then
		print_info "Setting up planning files..."

		# Create TODO.md from template
		if [[ ! -f "$project_root/TODO.md" ]]; then
			if [[ -f "$AGENTS_DIR/templates/todo-template.md" ]]; then
				cp "$AGENTS_DIR/templates/todo-template.md" "$project_root/TODO.md"
				sed_inplace "s/{{DATE}}/$(date +%Y-%m-%d)/g" "$project_root/TODO.md" || return 1
				print_success "Created TODO.md"
			else
				# Fallback minimal template
				cat >"$project_root/TODO.md" <<'EOF'
# TODO

## In Progress

<!-- Tasks currently being worked on -->

## Backlog

<!-- Prioritized list of upcoming tasks -->

---

*Format: `- [ ] Task description @owner #tag ~estimate`*
*Time tracking: `started:`, `completed:`, `actual:`*
EOF
				print_success "Created TODO.md (minimal template)"
			fi
		else
			print_warning "TODO.md already exists, skipping"
			if [[ -f "$AGENTS_DIR/scripts/task-id-normalize-helper.sh" ]]; then
				bash "$AGENTS_DIR/scripts/task-id-normalize-helper.sh" --repo "$project_root" --advisory || true
			fi
		fi

		# Create todo/ directory and PLANS.md
		mkdir -p "$project_root/todo/tasks"

		if [[ ! -f "$project_root/todo/PLANS.md" ]]; then
			if [[ -f "$AGENTS_DIR/templates/plans-template.md" ]]; then
				cp "$AGENTS_DIR/templates/plans-template.md" "$project_root/todo/PLANS.md"
				sed_inplace "s/{{DATE}}/$(date +%Y-%m-%d)/g" "$project_root/todo/PLANS.md" || return 1
				print_success "Created todo/PLANS.md"
			else
				# Fallback minimal template
				cat >"$project_root/todo/PLANS.md" <<'EOF'
# Execution Plans

Complex, multi-session work that requires detailed planning.

## Active Plans

<!-- Plans currently in progress -->

## Completed Plans

<!-- Archived completed plans -->

---

*See `.agents/workflows/plans.md` for planning workflow*
EOF
				print_success "Created todo/PLANS.md (minimal template)"
			fi
		else
			print_warning "todo/PLANS.md already exists, skipping"
		fi

		# Create .gitkeep in tasks
		touch "$project_root/todo/tasks/.gitkeep"

		# Seed mission-control starter template for personal/org control repos
		local init_actor=""
		if command -v gh &>/dev/null; then
			init_actor=$(gh api user --jq '.login' 2>/dev/null || echo "")
		fi
		local mission_scope=""
		mission_scope=$(_resolve_mission_control_scope "$repo_slug" "$init_actor" 2>/dev/null || echo "")
		_seed_mission_control_template "$project_root" "$mission_scope"
	fi

	_init_database_support || return 1
	return 0
}

_init_database_support() {

	# Create database directories if enabled
	if [[ "$enable_database" == "true" ]]; then
		print_info "Setting up database schema directories..."

		# Create schemas directory with AGENTS.md
		if [[ ! -d "$project_root/schemas" ]]; then
			mkdir -p "$project_root/schemas"
			cat >"$project_root/schemas/AGENTS.md" <<'EOF'
# Database Schemas

Declarative schema files - source of truth for database structure.

See: `@sql-migrations` or `.agents/workflows/sql-migrations.md`
EOF
			print_success "Created schemas/ directory"
		else
			print_warning "schemas/ already exists, skipping"
		fi

		# Create migrations directory with AGENTS.md
		if [[ ! -d "$project_root/migrations" ]]; then
			mkdir -p "$project_root/migrations"
			cat >"$project_root/migrations/AGENTS.md" <<'EOF'
# Database Migrations

Auto-generated versioned migration files. Do not edit manually.

See: `@sql-migrations` or `.agents/workflows/sql-migrations.md`
EOF
			print_success "Created migrations/ directory"
		else
			print_warning "migrations/ already exists, skipping"
		fi

		# Create seeds directory with AGENTS.md
		if [[ ! -d "$project_root/seeds" ]]; then
			mkdir -p "$project_root/seeds"
			cat >"$project_root/seeds/AGENTS.md" <<'EOF'
# Database Seeds

Initial and reference data (roles, statuses, test accounts).

See: `@sql-migrations` or `.agents/workflows/sql-migrations.md`
EOF
			print_success "Created seeds/ directory"
		else
			print_warning "seeds/ already exists, skipping"
		fi
	fi

	_init_sops_support || return 1
	return 0
}

_init_sops_support() {

	# Initialize SOPS if enabled
	if [[ "$enable_sops" == "true" ]]; then
		print_info "Setting up SOPS encrypted config support..."

		# Check for sops and age
		local sops_ready=true
		if ! command -v sops &>/dev/null; then
			print_warning "SOPS not installed"
			echo "  Install with: brew install sops"
			sops_ready=false
		fi
		if ! command -v age-keygen &>/dev/null; then
			print_warning "age not installed (default SOPS backend)"
			echo "  Install with: brew install age"
			sops_ready=false
		fi

		# Generate age key if none exists (prefer hybrid ML-KEM-768 + X25519 when age & sops interoperate)
		local age_key_file="$HOME/.config/sops/age/keys.txt"
		if [[ "$sops_ready" == "true" ]] && [[ ! -f "$age_key_file" ]]; then
			mkdir -p "$(dirname "$age_key_file")"
			chmod 700 "$(dirname "$age_key_file")"
			local sops_helper_path="${HOME}/.aidevops/agents/scripts/sops-helper.sh"
			local use_pq_age=false
			local age_help=""
			age_help=$(age-keygen --help 2>&1 || true)
			if grep -qw -- '-pq' <<<"$age_help" && [[ -f "$sops_helper_path" ]]; then
				if bash -c 'source "$1" >/dev/null 2>&1; sops_supports_age_pq' _ "$sops_helper_path" 2>/dev/null; then
					use_pq_age=true
				fi
			fi
			if [[ "$use_pq_age" == "true" ]]; then
				print_info "Generating post-quantum hybrid age key for SOPS (ML-KEM-768 + X25519)..."
				age-keygen -pq -o "$age_key_file" 2>/dev/null
			else
				print_info "Generating classical X25519 age key for SOPS..."
				age-keygen -o "$age_key_file" 2>/dev/null
			fi
			chmod 600 "$age_key_file"
			print_success "Age key generated at $age_key_file"
		fi

		# Create .sops.yaml if it doesn't exist
		if [[ ! -f "$project_root/.sops.yaml" ]]; then
			local age_pubkey=""
			if [[ -f "$age_key_file" ]]; then
				age_pubkey=$(awk 'match($0, /age1[a-z0-9]*/) && !seen {print substr($0, RSTART, RLENGTH); seen=1}' "$age_key_file")
			fi

			if [[ -n "$age_pubkey" ]]; then
				cat >"$project_root/.sops.yaml" <<SOPSEOF
# SOPS configuration - encrypts values in config files while keeping keys visible
# See: .agents/tools/credentials/sops.md
creation_rules:
  - path_regex: '\.secret\.(yaml|yml|json)$'
    age: >-
      $age_pubkey
  - path_regex: 'configs/.*\.enc\.(yaml|yml|json)$'
    age: >-
      $age_pubkey
SOPSEOF
				print_success "Created .sops.yaml with age key"
			else
				cat >"$project_root/.sops.yaml" <<'SOPSEOF'
# SOPS configuration - encrypts values in config files while keeping keys visible
# See: .agents/tools/credentials/sops.md
#
# Generate an age key first:
#   age-keygen -o ~/.config/sops/age/keys.txt
#
# Then replace AGE_PUBLIC_KEY below with your public key:
creation_rules:
  - path_regex: '\.secret\.(yaml|yml|json)$'
    age: >-
      AGE_PUBLIC_KEY
  - path_regex: 'configs/.*\.enc\.(yaml|yml|json)$'
    age: >-
      AGE_PUBLIC_KEY
SOPSEOF
				print_warning "Created .sops.yaml template (replace AGE_PUBLIC_KEY with your key)"
			fi
		else
			print_info ".sops.yaml already exists"
		fi
	fi

	_init_git_metadata || return 1
	return 0
}

_init_update_gitignore() {
	local project_root="$1"
	local enable_beads="$2"
	# Add aidevops runtime artifacts to .gitignore
	# Note: .agents/ itself is NOT ignored — it contains committed project-specific agents.
	# Only runtime artifacts (loop state, tmp, memory) are ignored.
	local gitignore="$project_root/.gitignore"
	local ignore_label=".gitignore"
	# WP Plugin Starter syncs core files byte-for-byte (outside own blocks).
	# Keep its managed .gitignore unchanged, including legacy .agents lines.
	# Git resolves the common info/exclude for linked worktrees as well.
	if [[ -f "$project_root/scripts/core-files.txt" ]] &&
		grep -qE '^[[:space:]]*(\./)?\.gitignore[[:space:]]*(#.*)?$' "$project_root/scripts/core-files.txt"; then
		gitignore=$(git -C "$project_root" rev-parse --git-path info/exclude) || return 1
		[[ "$gitignore" == /* ]] || gitignore="$project_root/$gitignore"
		mkdir -p "$(dirname "$gitignore")" || return 1
		ignore_label="Git info/exclude (Starter-managed .gitignore preserved)"
	fi
	if [[ ! -f "$gitignore" ]]; then
		cat >"$gitignore" <<'GITIGNOREEOF' || return 1
# aidevops runtime artifacts
.agents/loop-state/
.agents/tmp/
.agents/memory/
.agents/commands
.windsurf/
.aidevops.json
.env
.env.*
*.pem
*.key
*.p12
*.pfx
credentials.json
GITIGNOREEOF
		if [[ "$enable_beads" == "true" ]]; then
			printf '.beads\n' >>"$gitignore" || return 1
		fi
		print_success "Created $ignore_label with aidevops runtime artifact ignores"
		return 0
	fi

	local gitignore_updated=false
	# Legacy cleanup belongs only to .gitignore; local exclude rules are user-owned.
	if [[ "$gitignore" == "$project_root/.gitignore" ]] && grep -qFx ".agents" "$gitignore" 2>/dev/null; then
		sed -i '' '/^\.agents$/d' "$gitignore" 2>/dev/null ||
			sed -i '/^\.agents$/d' "$gitignore" 2>/dev/null || true
		sed -i '' '/^# aidevops$/{ N; /^# aidevops\n$/d; }' "$gitignore" 2>/dev/null || true
		print_info "Removed legacy bare .agents from $ignore_label (now tracked)"
		gitignore_updated=true
	fi
	if [[ "$gitignore" == "$project_root/.gitignore" ]] && grep -qFx ".agent" "$gitignore" 2>/dev/null; then
		sed -i '' '/^\.agent$/d' "$gitignore" 2>/dev/null ||
			sed -i '/^\.agent$/d' "$gitignore" 2>/dev/null || true
		gitignore_updated=true
	fi

	local needs_runtime_entries=false
	local runtime_entry
	for runtime_entry in ".agents/loop-state/" ".agents/tmp/" ".agents/memory/" ".agents/commands" ".windsurf/" ".env" ".env.*" "*.pem" "*.key" "*.p12" "*.pfx" "credentials.json"; do
		grep -qFx "$runtime_entry" "$gitignore" 2>/dev/null || needs_runtime_entries=true
	done
	if [[ "$needs_runtime_entries" == "true" ]]; then
		ensure_trailing_newline "$gitignore"
		if ! grep -qFx "# aidevops runtime artifacts" "$gitignore" 2>/dev/null; then
			[[ ! -s "$gitignore" ]] || printf '\n' >>"$gitignore"
			printf '# aidevops runtime artifacts\n' >>"$gitignore" || return 1
		fi
		for runtime_entry in ".agents/loop-state/" ".agents/tmp/" ".agents/memory/" ".agents/commands" ".windsurf/" ".env" ".env.*" "*.pem" "*.key" "*.p12" "*.pfx" "credentials.json"; do
			grep -qFx "$runtime_entry" "$gitignore" 2>/dev/null || printf '%s\n' "$runtime_entry" >>"$gitignore" || return 1
		done
		print_success "Added .agents/ runtime artifact ignores to $ignore_label"
		gitignore_updated=true
	fi

	if ! grep -qFx ".aidevops.json" "$gitignore" 2>/dev/null; then
		ensure_trailing_newline "$gitignore"
		printf '.aidevops.json\n' >>"$gitignore" || return 1
		gitignore_updated=true
	fi
	if [[ "$enable_beads" == "true" ]] && ! grep -qFx ".beads" "$gitignore" 2>/dev/null; then
		ensure_trailing_newline "$gitignore"
		printf '.beads\n' >>"$gitignore" || return 1
		print_success "Added .beads to $ignore_label"
		gitignore_updated=true
	fi
	[[ "$gitignore_updated" != "true" ]] || print_info "Updated $ignore_label"
	return 0
}

_init_git_metadata() {

	# Ensure .gitattributes has ai-training=false (opt out of AI model training)
	# GitHub and other platforms respect this attribute to exclude repo content
	# from AI/ML training datasets. Idempotent — only adds if not already present.
	local gitattributes="$project_root/.gitattributes"
	if [[ -f "$gitattributes" ]]; then
		if ! grep -qE '^\*[[:space:]]+ai-training=false' "$gitattributes" 2>/dev/null; then
			ensure_trailing_newline "$gitattributes"
			{
				echo ""
				echo "# Opt out of AI model training"
				echo "* ai-training=false"
			} >>"$gitattributes"
			print_success "Added ai-training=false to .gitattributes"
		else
			print_info ".gitattributes already has ai-training=false"
		fi
	else
		cat >"$gitattributes" <<'GITATTRSEOF'
# Opt out of AI model training
* ai-training=false
GITATTRSEOF
		print_success "Created .gitattributes with ai-training=false"
	fi

	_init_update_gitignore "$project_root" "$enable_beads" || return 1

	_init_optional_scaffolding || return 1
	return 0
}

# Generate committed local repo metrics (fail-soft). Legacy .github/badges
# SVGs only for READMEs that still reference them (GH#33532): repos that sync
# .github/ to other repos must not copy one repo's badges into another.
_init_generate_repo_metrics() {
	local _metrics_helper="$1"
	local _project_root="$2"
	local _readme_path="$3"
	[[ -f "$_metrics_helper" ]] || return 0
	local _legacy_badge_args=()
	if [[ -f "$_readme_path" ]] && grep -qF '.github/badges/' "$_readme_path"; then
		_legacy_badge_args=(--legacy-badge-dir "$_project_root/.github/badges")
	fi
	if bash "$_metrics_helper" generate \
		--output-dir "$_project_root/docs/metrics" \
		--badge-dir "$_project_root/docs/metrics/badges" \
		${_legacy_badge_args[@]+"${_legacy_badge_args[@]}"} \
		"$_project_root" >/dev/null; then
		print_success "Generated local repo metrics in docs/metrics"
	else
		print_warning "Repo metrics generation failed — run manually: aidevops metrics generate"
	fi
	return 0
}

_init_optional_scaffolding() {

	# Scaffold optional files gated by init_scope (collaborator pointers,
	# DESIGN.md, courtesy files, MODELS.md). Extracted to reduce cmd_init
	# nesting depth and function length (t2265).
	_init_scaffold_scope_gated_files "$project_root" "$init_scope" "$repo_name" "$has_interface"

	_init_configure_coderabbit_abort_on_close "$project_root" "$enable_code_quality"
	_init_scaffold_cloudron_release_workflow "$project_root" || return 1

	# ─── Badge + local repo metrics initialization (t2975) ───────────────────
	# Seed the canonical README badge block, generate local metrics artifacts,
	# and install the weekly refresh workflow for repos with a remote. The README
	# references relative docs/metrics assets, so freshly initialised READMEs do
	# not depend on remote badge services or a delayed GitHub Actions commit.
	local _badges_helper="$AGENTS_DIR/scripts/readme-badges-helper.sh"
	local _managed_readme_helper="$AGENTS_DIR/scripts/managed-readme-helper.sh"
	local _metrics_helper="$AGENTS_DIR/scripts/repo-metrics-helper.sh"
	local _label_sync_helper="$AGENTS_DIR/scripts/label-sync-helper.sh"
	local _wf_template="$AGENTS_DIR/templates/workflows/loc-badge-caller.yml"
	local _wf_dest="$project_root/.github/workflows/loc-badge.yml"

	if [[ -n "$repo_slug" ]]; then
		local _is_local_only
		_is_local_only=$(jq -r --arg s "$repo_slug" \
			'.initialized_repos // [] | map(select(.slug == $s)) | if length > 0 then .[0].local_only // false else false end' \
			"$HOME/.config/aidevops/repos.json" 2>/dev/null || echo "false")

		# Skip when another workflow already calls the reusable metrics workflow (GH#34276).
		local _existing_caller=""
		if [[ ! -f "$_wf_dest" ]]; then
			_existing_caller=$(_init_find_metrics_caller "$project_root") || _existing_caller=""
		fi

		# Install repo metrics refresh workflow for repos that can run GitHub Actions.
		if [[ -n "$_existing_caller" ]]; then
			print_info "Skipping loc-badge.yml: metrics caller already present: $_existing_caller"
		elif [[ "$_is_local_only" != "true" && -f "$_wf_template" && ! -f "$_wf_dest" ]]; then
			mkdir -p "$project_root/.github/workflows"
			cp "$_wf_template" "$_wf_dest"
			print_success "Installed .github/workflows/loc-badge.yml (repo metrics refresh workflow)"
		elif [[ -f "$_wf_dest" ]]; then
			print_info ".github/workflows/loc-badge.yml already present"
		elif [[ "$_is_local_only" == "true" ]]; then
			print_info "Skipping GitHub repo metrics refresh workflow for local-only repo"
		fi

		# Seed the canonical badge block in README.md
		local _readme_path="$project_root/README.md"
		if [[ -f "$_badges_helper" && -f "$_readme_path" ]]; then
			if bash "$_badges_helper" inject "$_readme_path" "$repo_slug" 2>/dev/null; then
				print_success "Seeded canonical badge block in README.md"
			else
				print_warning "Badge block injection failed — run manually: aidevops badges sync --repo $repo_slug --apply"
			fi
		elif [[ ! -f "$_readme_path" ]]; then
			print_info "No README.md found — skipping badge block injection (create README.md first)"
		fi

		# Seed the managed Star History chart, weekly caller, and verified
		# Built with aidevops section. Authentication or metadata failures are
		# fail-soft so initialization never invents ownership or emits a broken embed.
		if [[ "$_is_local_only" != "true" && -f "$_managed_readme_helper" && -f "$_readme_path" ]]; then
			if bash "$_managed_readme_helper" sync --repo "$repo_slug" --root "$project_root"; then
				print_success "Seeded managed Star History and aidevops README sections"
			else
				print_warning "Managed README sections skipped — verify GitHub ownership, then run: managed-readme-helper.sh sync --repo $repo_slug --root $project_root"
			fi
		elif [[ "$_is_local_only" == "true" ]]; then
			print_info "Skipping managed Star History and aidevops attribution for local-only repo"
		fi

		# Generate committed local metrics after README injection so LOC/language
		# numbers include the final README badge block.
		_init_generate_repo_metrics "$_metrics_helper" "$project_root" "$_readme_path"

		# Sync the canonical GitHub label palette for this repo. This is a
		# best-effort external GitHub setup step: warn on auth/API/access issues, but
		# do not abort repo initialization.
		if [[ "$_is_local_only" != "true" && -f "$_label_sync_helper" ]]; then
			if bash "$_label_sync_helper" sync --repo "$repo_slug" >/dev/null; then
				print_success "Synced canonical GitHub labels for $repo_slug"
			else
				print_warning "GitHub label sync failed — run manually: label-sync-helper.sh sync --repo $repo_slug"
			fi
		elif [[ "$_is_local_only" == "true" ]]; then
			print_info "Skipping GitHub label sync for local-only repo"
		fi

		# Remind about SYNC_PAT if the repo has a remote and isn't local_only
		if [[ "$_is_local_only" != "true" ]]; then
			print_info "Reminder: set SYNC_PAT so GitHub Actions can refresh repo metrics and Star History — see: aidevops --help sync-pat"
		fi
	fi
	_init_security_and_registration || return 1
	_init_offer_release_verification "$repo_slug"
	return 0
}

# Print the basename of a workflow with a non-comment `uses:` of
# loc-badge-reusable.yml; return 1 when none exists (GH#34276).
_init_find_metrics_caller() {
	local project_root="$1"
	local wf_file
	for wf_file in "$project_root"/.github/workflows/*.yml "$project_root"/.github/workflows/*.yaml; do
		[[ -f "$wf_file" ]] || continue
		if grep -Eq '^[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[^#[:space:]]*loc-badge-reusable\.yml' "$wf_file" 2>/dev/null; then
			printf '%s\n' "${wf_file##*/}"
			return 0
		fi
	done
	return 1
}

_init_offer_release_verification() {
	local target_slug="$1"
	if [[ -n "$target_slug" ]]; then
		print_info "Manual GitHub releases: opt in with aidevops sync-workflows --repo $target_slug --workflow release-verify --install-missing --apply (read-only verification; Actions must be enabled)."
	fi
	print_info "Release verification callers currently support GitHub only; Gitea/Forgejo Actions are unsupported."
	return 0
}

_init_scaffold_cloudron_release_workflow() {
	local target_root="$1"
	[[ -f "${target_root}/CloudronManifest.json" ]] || return 0
	# Both callers are installed, but catalog publication is disabled by default.
	# Preserve the legacy tag caller for packages not adopting catalog automation.
	bash "${AGENTS_DIR}/scripts/cloudron-package-helper.sh" scaffold catalog "$target_root" || return 1
	local template_path="${AGENTS_DIR}/templates/workflows/cloudron-package-release-caller.yml"
	local workflow_path="${target_root}/.github/workflows/cloudron-package-release.yml"
	if [[ -f "$workflow_path" ]]; then
		print_info ".github/workflows/cloudron-package-release.yml already present"
		return 0
	fi
	if [[ ! -f "$template_path" ]]; then
		print_warning "Cloudron package release caller template is unavailable"
		return 1
	fi
	mkdir -p "${target_root}/.github/workflows"
	cp "$template_path" "$workflow_path"
	print_success "Installed .github/workflows/cloudron-package-release.yml"
	return 0
}

_init_assess_security_posture() {
	if [[ "$enable_security" == "true" && "${config_migration_deferred:-false}" != "true" ]]; then
		local security_posture_script="$AGENTS_DIR/scripts/security-posture-helper.sh"
		if [[ -f "$security_posture_script" ]]; then
			print_info "Running security posture assessment..."
			local security_status=0
			bash "$security_posture_script" store "$project_root" || security_status=$?
			init_security_posture=$(jq -r '.security_posture.status // "warning"' "$project_root/.aidevops.json" 2>/dev/null || printf 'warning')
			if [[ "$security_status" -eq 0 && "$init_security_posture" == "good" ]]; then
				print_success "Security posture assessed and stored in .aidevops.json"
			elif [[ "$security_status" -le 1 ]]; then
				print_warning "Security posture assessment found issues (review with: aidevops security audit)"
			else
				print_error "Security posture assessment failed before completion"
				return 1
			fi
		else
			init_security_posture="skipped"
			print_info "Security posture check skipped (security-posture-helper.sh not available)"
		fi
	elif [[ "$enable_security" == "true" ]]; then
		init_security_posture="deferred"
		print_info "Security posture storage deferred until .aidevops.json migration is committed"
	fi
	return 0
}

_init_security_and_registration() {
	_init_finalize_repo_verify "$project_root" || return 1
	_init_assess_security_posture || return 1

	# Build features string for registration
	local features_list=""
	[[ "$enable_planning" == "true" ]] && features_list="${features_list}planning,"
	[[ "$enable_git_workflow" == "true" ]] && features_list="${features_list}git-workflow,"
	[[ "$enable_code_quality" == "true" ]] && features_list="${features_list}code-quality,"
	[[ "$enable_time_tracking" == "true" ]] && features_list="${features_list}time-tracking,"
	[[ "$enable_database" == "true" ]] && features_list="${features_list}database,"
	[[ "$enable_sops" == "true" ]] && features_list="${features_list}sops,"
	[[ "$enable_security" == "true" ]] && features_list="${features_list}security,"
	[[ "$enable_deployment_context" == "true" ]] && features_list="${features_list}deployment-context,"
	[[ "$enable_wordpress_context" == "true" ]] && features_list="${features_list}wordpress-context,"
	features_list="${features_list%,}" # Remove trailing comma

	# Register the *main* repo path (not the worktree path) in repos.json.
	# When check_protected_branch creates a worktree and cd's into it,
	# $project_root (resolved via git rev-parse --show-toplevel) points to the
	# worktree directory. We must register the canonical main worktree path so
	# that pulse and cleanup processes don't treat the worktree as a standalone repo.
	local register_path="$project_root"
	if [[ -n "${WORKTREE_PATH:-}" ]]; then
		# We're inside a worktree — resolve the main worktree path from git metadata
		local main_wt_path
		main_wt_path=$(git -C "$project_root" worktree list --porcelain 2>/dev/null | awk '/^worktree / && !seen {print $2; seen=1}')
		if [[ -n "$main_wt_path" ]] && [[ "$main_wt_path" != "$project_root" ]]; then
			register_path="$main_wt_path"
		fi
	fi
	register_repo "$register_path" "$aidevops_version" "$features_list"
	_init_save_config_backup

	_init_commit_files || return 1
	return 0
}
