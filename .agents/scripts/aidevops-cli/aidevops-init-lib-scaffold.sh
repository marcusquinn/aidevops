#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Init Library - Scaffold
# =============================================================================
# Agent-source templates, courtesy files, AGENTS.md scaffolding and scope-gated file seeding.
# Pure move from aidevops-init-lib.sh (GH#41813); sourced by that file.
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_INIT_SCAFFOLD_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_INIT_SCAFFOLD_LIB_LOADED=1

_agent_source_template_dir() {
	printf '%s\n' "${AGENTS_DIR}/templates/agent-source-repo"
	return 0
}

_agent_source_apply_managed_template_file() {
	local project_root="$1"
	local relative_path="$2"
	local template_dir dest src dest_dir
	template_dir=$(_agent_source_template_dir)
	src="$template_dir/$relative_path"
	dest="$project_root/$relative_path"
	dest_dir="${dest%/*}"

	[[ -f "$src" ]] || return 1
	[[ "$dest_dir" != "$dest" ]] && mkdir -p "$dest_dir"

	if [[ ! -f "$dest" ]]; then
		cp "$src" "$dest"
		return 0
	fi

	if ! grep -q '<!-- aidevops:agent-source-template:start -->' "$dest" 2>/dev/null; then
		return 0
	fi
	if ! grep -q '<!-- aidevops:agent-source-template:end -->' "$dest" 2>/dev/null; then
		return 0
	fi

	python3 - "$dest" "$src" <<'PY'
from pathlib import Path
import sys

dest = Path(sys.argv[1])
src = Path(sys.argv[2])
start = "<!-- aidevops:agent-source-template:start -->"
end = "<!-- aidevops:agent-source-template:end -->"
old = dest.read_text()
new = src.read_text()
if start not in old or end not in old or start not in new or end not in new:
    sys.exit(0)
old_prefix = old.split(start, 1)[0]
old_suffix = old.split(end, 1)[1]
new_block = start + new.split(start, 1)[1].split(end, 1)[0] + end
dest.write_text(old_prefix + new_block + old_suffix)
PY
	return 0
}

seed_agent_source_repo_templates() {
	local project_root="$1"
	local template_dir
	template_dir=$(_agent_source_template_dir)

	if [[ ! -d "$template_dir" ]]; then
		print_warning "Agent source template directory missing: $template_dir"
		return 1
	fi

	local rel_dir
	for rel_dir in \
		".agents" \
		".agents/tools" \
		".agents/services" \
		".agents/workflows" \
		".agents/reference" \
		".agents/scripts" \
		".agents/scripts/commands" \
		".agents/configs" \
		".agents/bundles" \
		".agents/templates" \
		".agents/rules" \
		".agents/tests" \
		".agents/custom" \
		".agents/draft"; do
		mkdir -p "$project_root/$rel_dir"
	done

	_agent_source_apply_managed_template_file "$project_root" "AGENTS.md" || return 1
	_agent_source_apply_managed_template_file "$project_root" ".agents/AGENTS.md" || return 1
	print_success "Seeded agent-source repository templates (v${_AGENT_SOURCE_TEMPLATE_VERSION})"
	return 0
}

# Scaffold standard repo courtesy files if they don't exist
# Scaffold helpers (extracted for complexity reduction)
_scaffold_contributing() {
	local project_root="$1" repo_name="$2"
	[[ -f "$project_root/CONTRIBUTING.md" ]] && return 1
	local c="# Contributing to $repo_name"
	c="$c"$'\n\n'"Thanks for your interest in contributing!"
	c="$c"$'\n\n'"## Quick Start"$'\n\n'"1. Fork the repository"
	c="$c"$'\n'"2. Create a safe linked worktree for your change: \`git worktree add ../${repo_name}-feature-your-feature -b feature/your-feature main\`"
	c="$c"$'\n'"3. Create or find the GitHub issue for your change before coding"
	c="$c"$'\n'"4. Make your changes"
	c="$c"$'\n'"5. Commit with conventional commits: \`git commit -m \"feat: add new feature\"\`"
	c="$c"$'\n'"6. Push and open a PR with the issue reference in the PR body"
	c="$c"$'\n\n'"<!-- aidevops:issue-first-pr:start -->"
	c="$c"$'\n'"<!-- aidevops:issue-first-pr:scope=external -->"
	c="$c"$'\n'"## Issue-first pull requests"
	c="$c"$'\n\n'"If you are not a repository owner, member, or collaborator, create or find a GitHub issue before opening a pull request. Maintainers monitor issues more frequently than unsolicited pull requests."
	c="$c"$'\n\n'"Include \`Closes #NNN\`, \`Fixes #NNN\`, \`Resolves #NNN\`, \`For #NNN\`, or \`Ref #NNN\` in the PR body. External human-authored PRs without an issue reference are blocked. Bot PRs and trusted maintainer task workflows are exempt."
	c="$c"$'\n'"<!-- aidevops:issue-first-pr:end -->"
	c="$c"$'\n\n'"## Commit Messages"$'\n\n'"We use [Conventional Commits](https://www.conventionalcommits.org/):"
	c="$c"$'\n\n'"- \`feat:\` - New feature"$'\n'"- \`fix:\` - Bug fix"$'\n'"- \`docs:\` - Documentation only"
	c="$c"$'\n'"- \`refactor:\` - Code change that neither fixes a bug nor adds a feature"$'\n'"- \`chore:\` - Maintenance tasks"
	printf '%s\n' "$c" >"$project_root/CONTRIBUTING.md"
	return 0
}

_scaffold_security() {
	local project_root="$1"
	[[ -f "$project_root/SECURITY.md" ]] && return 1
	local se="" ge
	ge=$(git -C "$project_root" config user.email 2>/dev/null || echo "")
	[[ -n "$ge" ]] && se="$ge"
	cat >"$project_root/SECURITY.md" <<SECEOF
# Security Policy

## Reporting a Vulnerability

If you discover a security vulnerability, please report it privately.
SECEOF
	[[ -n "$se" ]] && cat >>"$project_root/SECURITY.md" <<SECEOF

**Email:** $se

Please do not open public issues for security vulnerabilities.
SECEOF
	return 0
}

_scaffold_coc() {
	local project_root="$1"
	[[ -f "$project_root/CODE_OF_CONDUCT.md" ]] && return 1
	cat >"$project_root/CODE_OF_CONDUCT.md" <<'COCEOF'
# Contributor Covenant Code of Conduct

## Our Pledge

We as members, contributors, and leaders pledge to make participation in our
community a harassment-free experience for everyone.

## Our Standards

Examples of behavior that contributes to a positive environment:

- Using welcoming and inclusive language
- Being respectful of differing viewpoints and experiences
- Gracefully accepting constructive criticism
- Focusing on what is best for the community

## Attribution

This Code of Conduct is adapted from the [Contributor Covenant](https://www.contributor-covenant.org),
version 2.1.
COCEOF
	return 0
}

# Scaffold standard repo courtesy files if they don't exist
# Creates: README.md, LICENCE, CHANGELOG.md, CONTRIBUTING.md, SECURITY.md, CODE_OF_CONDUCT.md
scaffold_repo_courtesy_files() {
	local project_root="$1"
	local scope="${2:-standard}" # Default to standard for backward compatibility
	local created=0
	local repo_name
	local remote_url main_wt
	remote_url=$(git -C "$project_root" remote get-url origin 2>/dev/null || true)
	main_wt=$(git -C "$project_root" worktree list --porcelain 2>/dev/null | awk '/^worktree / && !seen {sub(/^worktree /, ""); print; seen=1}')
	repo_name=$(basename "${remote_url:-${main_wt:-$project_root}}" .git)
	local author_name
	author_name=$(git -C "$project_root" config user.name 2>/dev/null || echo "")
	local current_year
	current_year=$(date +%Y)
	print_info "Checking repo courtesy files (scope: $scope)..."

	# README.md: requires "standard" scope
	if _scope_includes "$scope" "standard"; then
		if [[ ! -f "$project_root/README.md" ]]; then
			local rc="# $repo_name"
			if [[ -f "$project_root/.aidevops.json" ]]; then
				local desc
				desc=$(jq -r '.description // empty' "$project_root/.aidevops.json" 2>/dev/null || echo "")
				[[ -n "$desc" ]] && rc="$rc"$'\n\n'"$desc"
			fi
			{ [[ -f "$project_root/LICENCE" ]] || [[ -f "$project_root/LICENSE" ]]; } && rc="$rc"$'\n\n'"## Licence"$'\n\n'"See [LICENCE](LICENCE) for details."
			printf '%s\n' "$rc" >"$project_root/README.md"
			((++created))
		fi
	fi

	# LICENCE: requires "public" scope
	if _scope_includes "$scope" "public"; then
		if [[ ! -f "$project_root/LICENCE" ]] && [[ ! -f "$project_root/LICENSE" ]]; then
			local lh="${author_name:-$(whoami)}"
			cat >"$project_root/LICENCE" <<LICEOF
MIT License

Copyright (c) $current_year $lh

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
LICEOF
			((++created))
		fi
	fi

	# CHANGELOG.md: requires "public" scope
	if _scope_includes "$scope" "public"; then
		if [[ ! -f "$project_root/CHANGELOG.md" ]]; then
			cat >"$project_root/CHANGELOG.md" <<'CHEOF'
# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]
CHEOF
			((++created))
		fi
	fi

	# CONTRIBUTING.md, SECURITY.md, CODE_OF_CONDUCT.md: require "public" scope
	if _scope_includes "$scope" "public"; then
		_scaffold_contributing "$project_root" "$repo_name" && ((++created))
		_scaffold_security "$project_root" && ((++created))
		_scaffold_coc "$project_root" && ((++created))
	fi

	[[ $created -gt 0 ]] && print_success "Created $created repo courtesy file(s) (README, LICENCE, CHANGELOG, etc.)" || print_info "Repo courtesy files already exist"
	return 0
}

# Generate the Security section content based on project type (t1412.11)
# Returns the content via stdout so callers can use it for create or update.
_generate_security_section() {
	local project_root="$1"

	# Detect project type for security recommendations
	local is_js_ts=false
	if [[ -f "$project_root/package.json" ]]; then
		is_js_ts=true
	fi

	cat <<'SECHEADER'
## Security

SECHEADER

	if [[ "$is_js_ts" == "true" ]]; then
		cat <<'SECEOF'
### Prompt Injection Defense

Any feature that processes untrusted content (tool outputs, user input, webhook
payloads) and passes it to an LLM must defend against prompt injection. This is
a JS/TS project — use `@stackone/defender` to sanitize untrusted tool results
before they enter the LLM context:

```bash
npm install @stackone/defender
```

```typescript
import { createPromptDefense } from '@stackone/defender';

const defense = createPromptDefense({ enableTier2: true, blockHighRisk: true });

// Sanitize untrusted tool output before adding to LLM context
const result = await defense.defendToolResult(toolResponse, 'tool_name');
if (!result.allowed) {
  throw new Error('Blocked untrusted content');
}
const safeContent = result.sanitized;
```

For features that don't use LLMs but process untrusted text (webhooks, form
submissions, API endpoints), validate and sanitize inputs at the boundary.

### General Security Rules

- Never log or expose API keys, tokens, or credentials in output
- Store secrets via `aidevops secret set <NAME>` (gopass-encrypted) or
  environment variables — never hardcode them in source
- Use `<PLACEHOLDER>` values in code examples; note the secure storage location
- Validate all external input (user input, webhook payloads, API responses)
- Pin third-party GitHub Actions to SHA hashes, not branch tags
- Run `aidevops security audit` periodically to check security posture
- See `~/.aidevops/agents/tools/security/prompt-injection-defender.md` for
  the framework's prompt injection defense patterns
SECEOF
	else
		cat <<'SECEOF'
### Prompt Injection Defense

Any feature that passes untrusted content to an LLM — user input, tool outputs,
retrieved documents, emails, tickets, or webhook payloads — must defend against
prompt injection. Sanitize and validate that content before including it in
prompts:

- Strip or escape control characters and instruction-like patterns
- Use structured prompt templates with clear system/user boundaries
- Never concatenate raw external content directly into system prompts
- Validate all externally sourced content (tool results, API responses, database
  records) before inclusion in prompts
- Consider allowlist-based input validation where possible

### General Security Rules

- Never log or expose API keys, tokens, or credentials in output
- Store secrets via `aidevops secret set <NAME>` (gopass-encrypted) or
  environment variables — never hardcode them in source
- Use `<PLACEHOLDER>` values in code examples; note the secure storage location
- Validate all external input (user input, webhook payloads, API responses)
- Pin third-party GitHub Actions to SHA hashes, not branch tags
- Run `aidevops security audit` periodically to check security posture
- See `~/.aidevops/agents/tools/security/prompt-injection-defender.md` for
  the framework's prompt injection defense patterns
SECEOF
	fi

	return 0
}

# Scaffold .agents/AGENTS.md with context-aware Security section (t1412.11)
# Idempotent: creates the file if missing, or updates the Security section
# in an existing file (preserving all other custom content).
scaffold_agents_md() {
	local project_root="$1"
	local agents_md="$project_root/.agents/AGENTS.md"

	mkdir -p "$(dirname "$agents_md")"

	if [[ -f "$agents_md" ]]; then
		# File exists — update managed sections idempotently
		_update_agents_md_security "$project_root" || return 1
		_update_agents_md_worktrees "$project_root"
		return $?
	fi

	# File missing — create from scratch with base template + security
	local security_content
	security_content=$(_generate_security_section "$project_root")

	cat >"$agents_md" <<'AGENTSEOF'
# Agent Instructions

This directory contains project-specific agent context. The [aidevops](https://aidevops.sh)
framework is loaded separately via the global config (`~/.aidevops/agents/`).

## Purpose

Files in `.agents/` provide project-specific instructions that AI assistants
read when working in this repository. Use this for:

- Domain-specific conventions not covered by the framework
- Project architecture decisions and patterns
- API design rules, data models, naming conventions
- Integration details (third-party services, deployment targets)

## Documentation layout

Keep human/operator guides in `docs/` and AI-only instructions in `.agents/`.
Keep conventional root entrypoints such as README.md, AGENTS.md, SECURITY.md and
CHANGELOG.md. Link to canonical guides instead of duplicating them. Respect an
existing documented layout; update links, checks and generators before moving
files. Generated artifacts require changing their writer, not just their path.

## Adding Agents

Create `.md` files in this directory for domain-specific context:

```text
.agents/
  AGENTS.md              # This file - overview and index
  api-patterns.md        # API design conventions
  deployment.md          # Deployment procedures
  data-model.md          # Database schema and relationships
```

Route common requests to the relevant section, not a list of files to read.
When feedback changes a rule, update its home and any conflicting defaults.
Check that a fresh session can find the rule, its exception and how to verify it.

## Git Worktrees

Keep the canonical repo on `main`/`master`. Create temporary linked worktrees
with `worktree-helper.sh`; aidevops stores them by default under
`${AIDEVOPS_WORKTREE_BASE_DIR:-~/Git/_worktrees}` as flat `<repo>-<slug>`
directories so that backup tools can exclude that directory.

AGENTSEOF

	# Append the generated security section
	printf '%s\n' "$security_content" >>"$agents_md"

	return 0
}

_generate_worktree_section() {
	cat <<'EOF'
## Git Worktrees

Keep the canonical repo on `main`/`master`. Create temporary linked worktrees
with `worktree-helper.sh`; aidevops stores them by default under
`${AIDEVOPS_WORKTREE_BASE_DIR:-~/Git/_worktrees}` as flat `<repo>-<slug>`
directories so that backup tools can exclude that directory.
EOF
	return 0
}

_update_agents_md_worktrees() {
	local project_root="$1"
	local agents_md="$project_root/.agents/AGENTS.md"
	local tmp_file="${agents_md}.tmp.$$"
	local worktree_content
	worktree_content=$(_generate_worktree_section)
	local in_section=false
	local has_section=false

	while IFS= read -r line || [[ -n "$line" ]]; do
		if [[ "$line" =~ ^'## Git Worktrees'[[:space:]]*$ ]]; then
			in_section=true
			has_section=true
			printf '%s\n' "$worktree_content" >>"$tmp_file"
			continue
		fi
		if [[ "$in_section" == "true" ]]; then
			if [[ "$line" == "## "* || "$line" == "<!-- aidevops:"*":start -->" ]]; then
				in_section=false
				printf '\n%s\n' "$line" >>"$tmp_file"
			fi
			continue
		fi
		printf '%s\n' "$line" >>"$tmp_file"
	done <"$agents_md"

	if [[ "$has_section" == "false" ]]; then
		printf '\n%s\n' "$worktree_content" >>"$tmp_file"
	fi
	mv "$tmp_file" "$agents_md"
	return 0
}

# Update the Security section in an existing .agents/AGENTS.md (t1412.11)
# Replaces everything from "## Security" to the next "## " heading (or EOF)
# with the latest security guidance. Preserves all other content.
_update_agents_md_security() {
	local project_root="$1"
	local agents_md="$project_root/.agents/AGENTS.md"
	local tmp_file="${agents_md}.tmp.$$"

	local security_content
	security_content=$(_generate_security_section "$project_root")

	local in_security=false
	local has_security_section=false

	# Process line by line: skip old Security section, insert new one
	while IFS= read -r line || [[ -n "$line" ]]; do
		# Match "## Security" exactly, with optional trailing whitespace
		if [[ "$line" =~ ^'## Security'[[:space:]]*$ ]]; then
			# Found the Security heading — replace it
			in_security=true
			has_security_section=true
			printf '%s\n' "$security_content" >>"$tmp_file"
			continue
		fi

		if [[ "$in_security" == "true" ]]; then
			# Check if we've hit the next ## heading (end of Security section)
			if [[ "$line" == "## "* || "$line" == "<!-- aidevops:"*":start -->" ]]; then
				in_security=false
				printf '\n%s\n' "$line" >>"$tmp_file"
			fi
			# Skip lines within the old Security section
			continue
		fi

		printf '%s\n' "$line" >>"$tmp_file"
	done <"$agents_md"

	if [[ "$has_security_section" == "false" ]]; then
		# No existing Security section — append it
		printf '\n%s\n' "$security_content" >>"$tmp_file"
	fi

	mv "$tmp_file" "$agents_md"

	return 0
}

# Init helpers (extracted for complexity reduction)
_init_has_database_signals() {
	local project_root="$1"
	local marker
	for marker in schema.prisma prisma/schema.prisma drizzle.config.ts drizzle.config.js knexfile.js knexfile.ts ormconfig.json alembic.ini manage.py db/schema.rb migrations schemas; do
		[[ -e "$project_root/$marker" ]] && return 0
	done
	# Limit traversal to tracked project files, excluding dependencies and generated output.
	local sql_files
	sql_files=$(git -C "$project_root" ls-files -- '*.sql' '**/*.sql')
	[[ -n "$sql_files" ]] && return 0
	return 1
}

_init_parse_features() {
	local features="$1"
	case "$features" in
	all) echo "planning git_workflow code_quality time_tracking security" ;;
	planning) echo "planning" ;; git-workflow) echo "git_workflow" ;; code-quality) echo "code_quality" ;;
	time-tracking) echo "time_tracking planning" ;; database) echo "database" ;;
	beads) echo "beads planning" ;; sops) echo "sops" ;; security) echo "security" ;;
	deployment-context | hosting-context) echo "deployment_context" ;;
	wordpress-context) echo "wordpress_context deployment_context" ;;
	*)
		local result=""
		IFS=',' read -ra FL <<<"$features"
		for f in "${FL[@]}"; do
			case "$f" in
			planning) result="$result planning" ;; git-workflow) result="$result git_workflow" ;;
			code-quality) result="$result code_quality" ;; time-tracking) result="$result time_tracking planning" ;;
			database) result="$result database" ;; beads) result="$result beads planning" ;;
			sops) result="$result sops" ;; security) result="$result security" ;;
			deployment-context | hosting-context) result="$result deployment_context" ;;
			wordpress-context) result="$result wordpress_context deployment_context" ;;
			esac
		done
		echo "$result"
		;;
	esac
	return 0
}

# Seed mission-control onboarding template when initializing a mission-control repo.
# Usage: _seed_mission_control_template <project_root> <personal|org>
_seed_mission_control_template() {
	local project_root="$1"
	local scope="$2"
	local seed_file="$project_root/todo/mission-control-seed.md"

	if [[ -z "$scope" ]]; then
		return 0
	fi

	if [[ -f "$seed_file" ]]; then
		return 0
	fi

	mkdir -p "$project_root/todo"

	if [[ "$scope" == "personal" ]]; then
		cat >"$seed_file" <<'EOF'
# Mission Control Seed (Personal)

Starter checklist for a personal mission-control repo initialized with aidevops.

## First-Day Setup

- [ ] Confirm `~/.config/aidevops/repos.json` has all active repos registered with correct `slug` and `path`
- [ ] Set `pulse: true` only for repos you want actively supervised
- [ ] Add `pulse_hours` windows to avoid dispatch during daytime manual development
- [ ] Verify profile and archive repos are `pulse: false` and `priority: "profile"` where applicable

## Operating Rhythm

- [ ] Define weekly review cadence for `aidevops pulse` health and backlog aging
- [ ] Add hygiene tasks for stale branches, stale worktrees, and stale queued issues
- [ ] Track cross-repo blockers in TODO with clear `blocked-by:` links
EOF
	else
		cat >"$seed_file" <<'EOF'
# Mission Control Seed (Organization)

Starter checklist for an organization mission-control repo initialized with aidevops.

## First-Day Setup

- [ ] Register all managed org repos in `~/.config/aidevops/repos.json` with `slug`, `path`, `priority`, and `maintainer`
- [ ] Set `pulse: true` only for repos approved for autonomous dispatch
- [ ] Configure `pulse_hours` and optional `pulse_expires` windows for sprint-based focus
- [ ] Keep sensitive/internal-only repos `pulse: false` until policy checks are complete

## Governance

- [ ] Define maintainer response SLA for `needs-maintainer-review` triage
- [ ] Document worker guardrails (release, merge, and security boundaries)
- [ ] Add a weekly audit task for repo registration drift and label hygiene
EOF
	fi

	print_success "Seeded mission-control template: todo/mission-control-seed.md (${scope})"
	return 0
}

# Scaffold .agents/commands/ and .windsurf/workflows/ symlinks so that clients
# which read repo-local command directories (Amp reads .agents/commands/ natively;
# Windsurf reads .windsurf/workflows/) see the aidevops main-agent slash commands.
#
# Behavior is idempotent:
#   - If .agents/commands/ already contains the expected aidevops-*.md symlinks
#     (this repo IS the aidevops source), do nothing.
#   - Otherwise link .agents/commands/ → ~/.aidevops/agents/commands/
#   - Always link .windsurf/workflows/ → ../.agents/commands/ (relative)
_init_scaffold_commands_symlinks() {
	local project_root="$1"
	local source_dir="$HOME/.aidevops/agents/commands"
	local commands_dir="$project_root/.agents/commands"
	local windsurf_dir="$project_root/.windsurf"
	local workflows_link="$windsurf_dir/workflows"

	# If .agents/commands/ already contains main-agent symlinks, this repo
	# manages them directly (e.g. the aidevops source repo itself) — leave
	# it alone so we never overwrite authoritative content.
	if [[ -e "$commands_dir/aidevops-build-plus.md" ]]; then
		print_info ".agents/commands/ already contains main-agent symlinks — preserving"
	elif [[ ! -d "$source_dir" ]]; then
		print_warning "Framework commands dir not found at $source_dir — run setup.sh first to deploy main-agent symlinks"
	elif [[ -L "$commands_dir" ]]; then
		# Existing symlink — point at the canonical source
		local current_target
		current_target=$(readlink "$commands_dir")
		if [[ "$current_target" != "$source_dir" ]]; then
			rm "$commands_dir"
			ln -s "$source_dir" "$commands_dir"
			print_success "Re-linked .agents/commands/ → $source_dir"
		else
			print_info ".agents/commands/ already linked correctly"
		fi
	elif [[ -d "$commands_dir" ]]; then
		print_warning ".agents/commands/ exists as a real directory — not overwriting"
	else
		ln -s "$source_dir" "$commands_dir"
		print_success "Linked .agents/commands/ → $source_dir (Amp reads this natively)"
	fi

	# .windsurf/workflows/ → ../.agents/commands/ (relative, so the link
	# resolves inside the repo regardless of checkout path).
	mkdir -p "$windsurf_dir"
	if [[ -L "$workflows_link" ]]; then
		print_info ".windsurf/workflows/ already linked"
	elif [[ -d "$workflows_link" ]]; then
		print_warning ".windsurf/workflows/ exists as a real directory — not overwriting"
	else
		(cd "$windsurf_dir" && ln -s "../.agents/commands" workflows)
		print_success "Linked .windsurf/workflows/ → ../.agents/commands (Windsurf slash commands)"
	fi
	return 0
}

# Scaffold optional files gated by init_scope (t2265) and interface detection.
# Extracted from cmd_init to reduce nesting depth and function length.
# Usage: _init_scaffold_scope_gated_files <project_root> <init_scope> <repo_name> [has_interface]
_init_scaffold_scope_gated_files() {
	local project_root="$1"
	local init_scope="$2"
	local repo_name="$3"
	local has_interface="${4:-false}"

	# Collaborator pointer files — require standard scope
	if _scope_includes "$init_scope" "standard"; then
		local pointer_content="Read AGENTS.md for all project context and instructions."
		local pointer_files=(".cursorrules" ".windsurfrules" ".clinerules")
		local pointer_created=0
		local pf
		for pf in "${pointer_files[@]}"; do
			local pf_path="$project_root/$pf"
			if [[ ! -f "$pf_path" ]]; then
				mkdir -p "$(dirname "$pf_path")"
				echo "$pointer_content" >"$pf_path"
				((++pointer_created))
			fi
		done

		local copilot_path="$project_root/.github/copilot-instructions.md"
		if [[ ! -f "$copilot_path" ]]; then
			mkdir -p "$(dirname "$copilot_path")"
			cat >"$copilot_path" <<'EOF'
# GitHub Copilot instructions

Read [AGENTS.md](../AGENTS.md) for all project context and instructions.
EOF
			((++pointer_created))
		fi
		if [[ $pointer_created -gt 0 ]]; then
			print_success "Created $pointer_created collaborator pointer file(s) (.cursorrules, etc.)"
		else
			print_info "Collaborator pointer files already exist"
		fi
	else
		print_info "Collaborator pointer files skipped (init_scope: $init_scope)"
	fi

	# DESIGN.md — standard scope, plus minimal-scope repos when a GUI/interface is detected.
	if _scope_includes "$init_scope" "standard" || [[ "$has_interface" == "true" ]]; then
		_init_scaffold_design_md "$project_root" "$repo_name"
	else
		print_info "DESIGN.md skipped (init_scope: $init_scope, interface: $has_interface)"
	fi

	# context/keywords.md — search targets; every standard/public repo is a search
	# property (GitHub, registries, AI answers). Minimal scope only via explicit opt-in.
	if _scope_includes "$init_scope" "standard" || [[ "$(jq -r '.keywords.enabled // false' "$project_root/.aidevops.json" 2>/dev/null)" == "true" ]]; then
		_init_scaffold_keywords "$project_root" "$init_scope"
	fi

	# Courtesy files (README, LICENCE, CHANGELOG, etc.) — scope handled internally
	scaffold_repo_courtesy_files "$project_root" "$init_scope"

	# MODELS.md — requires standard scope
	if _scope_includes "$init_scope" "standard"; then
		local generate_models_script="$AGENTS_DIR/scripts/generate-models-md.sh"
		if [[ -x "$generate_models_script" ]] && command -v sqlite3 &>/dev/null; then
			print_info "Generating MODELS.md (model catalog)..."
			if "$generate_models_script" --output "$project_root/MODELS.md" --quiet 2>/dev/null; then
				print_success "Created MODELS.md (model catalog)"
			else
				print_warning "MODELS.md generation failed (will be populated as tasks run)"
			fi
		else
			print_info "MODELS.md skipped (sqlite3 or generate script not available)"
		fi
	else
		print_info "MODELS.md skipped (init_scope: $init_scope)"
	fi

	return 0
}
