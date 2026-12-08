#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# aidevops Upgrade Planning Library — planning template upgrade command
# =============================================================================
# Helper functions for `aidevops upgrade-planning`, extracted from aidevops.sh
# to keep the CLI orchestrator below the large-file gate while preserving behaviour.
#
# Usage: source "${INSTALL_DIR}/aidevops-upgrade-planning-lib.sh"
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_AIDEVOPS_UPGRADE_PLANNING_LIB_LOADED:-}" ]] && return 0
_AIDEVOPS_UPGRADE_PLANNING_LIB_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

_AIDEVOPS_UPGRADE_TRUE=true
_AIDEVOPS_UPGRADE_TOON_META="TOON:meta"

# Upgrade planning helpers (extracted for complexity reduction)

_upgrade_resolve_config_file() {
	local project_root="$1"
	if [[ -f "$project_root/.aidevops.json" ]]; then
		printf '%s\n' "$project_root/.aidevops.json"
		return 0
	fi
	local canonical_root=""
	if declare -F resolve_canonical_repo_path >/dev/null 2>&1; then
		canonical_root=$(resolve_canonical_repo_path "$project_root")
	fi
	if [[ -n "$canonical_root" && "$canonical_root" != "$project_root" && -f "$canonical_root/.aidevops.json" ]]; then
		printf '%s\n' "$canonical_root/.aidevops.json"
		return 0
	fi
	return 1
}

_upgrade_validate() {
	local project_root="$1"
	local config_file=""
	config_file=$(_upgrade_resolve_config_file "$project_root" || true)
	[[ -z "$config_file" || ! -f "$config_file" ]] && {
		print_error "aidevops not initialized in this project"
		print_info "Run 'aidevops init' first"
		return 1
	}
	if command -v jq &>/dev/null; then
		jq -e '.features.planning == true' "$config_file" &>/dev/null || {
			print_error "Planning feature not enabled"
			print_info "Run 'aidevops init planning' to enable"
			return 1
		}
	else
		local pe
		pe=$(grep -o '"planning": *true' "$config_file" 2>/dev/null || echo "")
		[[ -z "$pe" ]] && {
			print_error "Planning feature not enabled"
			print_info "Run 'aidevops init planning' to enable"
			return 1
		}
	fi
	[[ ! -f "$AGENTS_DIR/templates/todo-template.md" ]] && {
		print_error "TODO template not found: $AGENTS_DIR/templates/todo-template.md"
		return 1
	}
	[[ ! -f "$AGENTS_DIR/templates/plans-template.md" ]] && {
		print_error "PLANS template not found: $AGENTS_DIR/templates/plans-template.md"
		return 1
	}
	return 0
}

_upgrade_check_version() {
	local file="$1" template="$2" label="$3"
	if check_planning_file_version "$file" "$template"; then
		if [[ -f "$file" ]]; then
			if ! grep -q "$_AIDEVOPS_UPGRADE_TOON_META" "$file" 2>/dev/null; then
				print_warning "$label uses minimal template (missing TOON markers)"
			else
				local cv tv
				cv=$(grep -A1 "$_AIDEVOPS_UPGRADE_TOON_META" "$file" 2>/dev/null | tail -1 | cut -d',' -f1)
				tv=$(grep -A1 "$_AIDEVOPS_UPGRADE_TOON_META" "$template" 2>/dev/null | tail -1 | cut -d',' -f1)
				print_warning "$label format version $cv -> $tv"
			fi
		else print_info "$label not found - will create from template"; fi
		return 0
	else
		local cv
		cv=$(grep -A1 "$_AIDEVOPS_UPGRADE_TOON_META" "$file" 2>/dev/null | tail -1 | cut -d',' -f1)
		print_success "$label already up to date (v${cv})"
		return 1
	fi
}

# t2434: Extract lines under "## <section>" until the next "## " header.
# Skips ## Format block entirely (its content is documentation, not tasks).
# Skips fenced code blocks.
# Exact-match on the section header — no regex escaping concerns.
_extract_todo_section() {
	local file="$1" section="$2"
	awk -v target="## $section" '
		/^## Format/ { in_format=1; next }
		in_format && /^## / { in_format=0 }
		in_format { next }
		/^```/ { in_codeblock = !in_codeblock; next }
		in_codeblock { next }
		$0 == target { found=1; next }
		found && /^## / { exit }
		found
	' "$file" 2>/dev/null || echo ""
}

# t2434: Filter stdin, removing only the literal Format-block placeholder IDs
# (tXXX, tYYY, tZZZ). Real-world repos have historic IDs that don't follow the
# strict t<digits> shape (e.g. "t059b", "t043-merge" from webapp) — we must
# preserve those. A blocklist is safer than an allowlist here: extraction
# already skips the Format section, so the filter is a secondary guard rather
# than primary validation.
_filter_todo_placeholders() {
	awk '
		!/^- \[[ x-]\] t/ { print; next }
		{
			id = $0
			sub(/^- \[[ x-]\] /, "", id)
			sub(/ .*/, "", id)
			if (id == "tXXX" || id == "tYYY" || id == "tZZZ") next
			print
		}
	'
}

# t2434: Insert content_file into target_file immediately after the closing
# "-->" of the named TOON marker block (<!--TOON:<tag>...-->).
# Idempotent only in the sense that each call inserts once per marker; repeated
# calls would stack insertions. Intended to be called once per tag per upgrade.
_insert_after_toon_marker() {
	local target_file="$1" toon_tag="$2" content_file="$3"
	local temp_file="${target_file}.insert"
	local marker_open="<!--TOON:${toon_tag}"
	local in_marker=false
	while IFS= read -r line || [[ -n "$line" ]]; do
		[[ "$line" == *"$marker_open"* ]] && in_marker=true
		if [[ "$in_marker" == true && "$line" == "-->" ]]; then
			echo "$line"
			echo ""
			cat "$content_file"
			in_marker=false
			continue
		fi
		echo "$line"
	done <"$target_file" >"$temp_file"
	mv "$temp_file" "$target_file"
}

# t2434: Preserve each of the 6 task sections into $workdir/<tag>.txt for
# later re-insertion after the template is applied. Placeholder filter runs
# per section so Format-block tXXX-style examples never reach the new file.
_upgrade_todo_preserve_sections() {
	local todo_file="$1" workdir="$2"
	local sections=("Ready" "Backlog" "In Progress" "In Review" "Done" "Declined")
	local tags=("ready" "backlog" "in_progress" "in_review" "done" "declined")
	local i=0
	while [[ $i -lt ${#sections[@]} ]]; do
		local section="${sections[$i]}" tag="${tags[$i]}"
		local content
		content=$(_extract_todo_section "$todo_file" "$section")
		if [[ -n "$content" ]]; then
			content=$(printf '%s\n' "$content" | _filter_todo_placeholders)
			[[ -n "$content" ]] && printf '%s\n' "$content" >"$workdir/${tag}.txt"
		fi
		i=$((i + 1))
	done
	return 0
}

# GH#33375: Print every "## " section that is not one of the six canonical
# task sections and not "## Format", verbatim and in original order. Custom
# headings (Queued, phases, routine registries) have no canonical meaning, so
# they are carried over unchanged rather than mapped onto a template section.
# Headings inside fenced code blocks do not start sections.
_upgrade_todo_extract_extra_sections() {
	local todo_file="$1"
	awk '
		/^```/ { in_code = !in_code }
		!in_code && /^## / {
			in_extra = !($0 ~ /^## Format/ || $0 == "## Ready" || $0 == "## Backlog" ||
				$0 == "## In Progress" || $0 == "## In Review" || $0 == "## Done" ||
				$0 == "## Declined")
		}
		in_extra { print }
	' "$todo_file" 2>/dev/null || true
	return 0
}

# GH#33375: Print the lines that an upgrade must not lose: every task line
# ("- [ ] ", "- [x] ", "- [-] ", any indentation) plus the indented
# continuation lines that follow it. The Format block, fenced code, and the
# literal Format placeholders (tXXX/tYYY/tZZZ) are documentation, not tasks.
_upgrade_todo_task_lines() {
	local todo_file="$1"
	awk '
		/^## Format/ { in_format = 1; prev = 0; next }
		in_format && /^## / { in_format = 0 }
		in_format { next }
		/^```/ { in_code = !in_code; prev = 0; next }
		in_code { next }
		/^[[:space:]]*- \[[ xX-]\] / {
			id = $0
			sub(/^[[:space:]]*- \[[ xX-]\] /, "", id)
			sub(/ .*/, "", id)
			if (id == "tXXX" || id == "tYYY" || id == "tZZZ") { prev = 0; next }
			print
			prev = 1
			next
		}
		prev && /^[[:space:]]+[^[:space:]]/ { print; next }
		{ prev = 0 }
	' "$todo_file" 2>/dev/null || true
	return 0
}

# GH#33375: Verify every expected line survives in the upgraded file, counting
# duplicates. Writes missing lines to $3 and prints the missing count.
_upgrade_todo_count_missing() {
	local expected_file="$1" upgraded_file="$2" missing_file="$3"
	awk -v missing_out="$missing_file" '
		NR == FNR { need[$0]++; next }
		{ have[$0]++ }
		END {
			missing = 0
			for (line in need) {
				gap = need[line] - have[line]
				if (gap > 0) { missing += gap; print line > missing_out }
			}
			print missing
		}
	' "$expected_file" "$upgraded_file"
	return 0
}

# t2434: Re-insert preserved section content after its matching TOON marker
# in the freshly-applied new template. Caller is responsible for counting
# merged tasks from the final file — keeping count out of the hot loop avoids
# subshell/arithmetic edge cases under `set -u` when content contains `GH#`-
# style IDs that don't match a naive `t[0-9]` count pattern.
_upgrade_todo_reinsert_sections() {
	local todo_file="$1" workdir="$2"
	local tags=("ready" "backlog" "in_progress" "in_review" "done" "declined")
	local tag content_file
	for tag in "${tags[@]}"; do
		content_file="$workdir/${tag}.txt"
		[[ -f "$content_file" && -s "$content_file" ]] || continue
		grep -q "<!--TOON:${tag}" "$todo_file" || continue
		_insert_after_toon_marker "$todo_file" "$tag" "$content_file"
	done
	return 0
}

# t2434: Upgrade TODO.md to the latest TOON-enhanced template, preserving
# tasks from all 6 sections (Ready, Backlog, In Progress, In Review, Done,
# Declined). Prior behaviour (GH#20077) only preserved Backlog and silently
# dropped the other 5 sections into TODO.md.bak, losing audit-trail data.
# GH#33375: custom "## " sections are carried over verbatim, and the upgrade
# fails closed — restoring the original file and returning 1 — when any task
# line or continuation line from the original would be lost. This holds even
# with --no-backup, because the original is always kept in the work dir.
# Render a planning template without YAML frontmatter, framework SPDX headers,
# or leading blank lines, preserving an existing custom H1 heading if present.
_upgrade_render_template() {
	local template="$1" target="$2" existing_h1="${3:-}"
	local has_fm=0
	[[ "$(head -n 1 "$template" 2>/dev/null || true)" == "---" ]] && has_fm=1
	awk -v has_fm="$has_fm" '
		has_fm && !body {
			if ($0 == "---") {
				sep++
				if (sep == 2) body = 1
			}
			next
		}
		!started && /^[[:space:]]*$/ { next }
		!started && /^<!-- SPDX-/ { next }
		{ started = 1; print }
	' "$template" >"$target" 2>/dev/null || true
	if [[ ! -s "$target" ]]; then
		cp "$template" "$target" || return 1
	fi
	if [[ -n "$existing_h1" ]]; then
		local h1_tmp="${target}.h1"
		EXISTING_H1="$existing_h1" awk '
			!replaced && /^# / { print ENVIRON["EXISTING_H1"]; replaced = 1; next }
			{ print }
		' "$target" >"$h1_tmp" && mv "$h1_tmp" "$target"
	fi
	return 0
}

_upgrade_todo() {
	local todo_file="$1" todo_template="$2" backup="$3"
	print_info "Upgrading TODO.md..."
	local workdir=""
	workdir=$(mktemp -d)
	# shellcheck disable=SC2064  # intentional $workdir expansion at trap-set time
	trap "rm -rf \"${workdir}\"" RETURN
	local had_original=false
	local existing_h1=""
	if [[ -f "$todo_file" ]]; then
		had_original=true
		existing_h1=$(grep -m1 '^# ' "$todo_file" 2>/dev/null || true)
		cp "$todo_file" "$workdir/original.md" || {
			print_error "Could not snapshot TODO.md before upgrade; leaving it unchanged"
			return 1
		}
		_upgrade_todo_task_lines "$todo_file" >"$workdir/expected.txt"
		_upgrade_todo_preserve_sections "$todo_file" "$workdir"
		_upgrade_todo_extract_extra_sections "$todo_file" >"$workdir/extra.txt"
		[[ "$backup" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && {
			cp "$todo_file" "${todo_file}.bak"
			print_success "Backup created: TODO.md.bak"
		}
	fi
	local temp_todo="${todo_file}.new"
	if _upgrade_render_template "$todo_template" "$temp_todo" "$existing_h1" && [[ -s "$temp_todo" ]]; then
		mv "$temp_todo" "$todo_file"
	else
		rm -f "$temp_todo"
		cp "$todo_template" "$todo_file"
	fi
	sed_inplace "s/{{DATE}}/$(date +%Y-%m-%d)/" "$todo_file" 2>/dev/null || true
	_upgrade_todo_reinsert_sections "$todo_file" "$workdir"
	local extra_count=0
	if [[ -s "$workdir/extra.txt" ]]; then
		{
			printf '\n'
			cat "$workdir/extra.txt"
		} >>"$todo_file"
		extra_count=$(grep -c '^## ' "$workdir/extra.txt" 2>/dev/null || true)
		extra_count="${extra_count:-0}"
	fi
	[[ "$had_original" == "$_AIDEVOPS_UPGRADE_TRUE" ]] || {
		print_success "TODO.md created from TOON-enhanced template"
		return 0
	}
	local missing=0
	if [[ -s "$workdir/expected.txt" ]]; then
		missing=$(_upgrade_todo_count_missing "$workdir/expected.txt" "$todo_file" "$workdir/missing.txt")
		missing="${missing:-0}"
	fi
	if [[ "$missing" -gt 0 ]]; then
		cp "$workdir/original.md" "$todo_file"
		print_error "TODO.md upgrade would lose ${missing} task line(s); original restored unchanged"
		local sample=""
		while IFS= read -r sample; do
			print_error "  missing: ${sample}"
		done < <(head -5 "$workdir/missing.txt" 2>/dev/null || true)
		print_info "Move those lines under a '## ' section heading, then rerun upgrade-planning"
		return 1
	fi
	local merged=0
	merged=$(grep -cE '^[[:space:]]*- \[[ xX-]\] ' "$workdir/expected.txt" 2>/dev/null || true)
	merged="${merged:-0}"
	[[ "$merged" -gt 0 ]] && print_success "Preserved $merged existing task(s)"
	[[ "$extra_count" -gt 0 ]] && print_success "Carried over $extra_count custom section(s) unchanged"
	print_success "TODO.md upgraded to TOON-enhanced template"
	return 0
}

_upgrade_plans() {
	local plans_file="$1" plans_template="$2" backup="$3" project_root="$4"
	print_info "Upgrading todo/PLANS.md..."
	mkdir -p "$project_root/todo/tasks"
	local existing_plans=""
	local existing_h1=""
	if [[ -f "$plans_file" ]]; then
		existing_h1=$(grep -m1 '^# ' "$plans_file" 2>/dev/null || true)
		existing_plans=$(awk '/^### /{found=1} found{print}' "$plans_file" 2>/dev/null || echo "")
		[[ "$backup" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && {
			cp "$plans_file" "${plans_file}.bak"
			print_success "Backup created: todo/PLANS.md.bak"
		}
	fi
	local temp_plans="${plans_file}.new"
	if _upgrade_render_template "$plans_template" "$temp_plans" "$existing_h1" && [[ -s "$temp_plans" ]]; then
		mv "$temp_plans" "$plans_file"
	else
		rm -f "$temp_plans"
		cp "$plans_template" "$plans_file"
	fi
	sed_inplace "s/{{DATE}}/$(date +%Y-%m-%d)/" "$plans_file" 2>/dev/null || true
	if [[ -n "$existing_plans" ]] && grep -q "<!--TOON:active_plans" "$plans_file"; then
		local temp_file="${plans_file}.merge" pcf
		pcf=$(mktemp)
		trap 'rm -f "${pcf:-}"' RETURN
		printf '%s\n' "$existing_plans" >"$pcf"
		local in_active=false
		while IFS= read -r line || [[ -n "$line" ]]; do
			[[ "$line" == *"<!--TOON:active_plans"* ]] && in_active=true
			if [[ "$in_active" == true && "$line" == "-->" ]]; then
				echo "$line"
				echo ""
				cat "$pcf"
				in_active=false
				continue
			fi
			echo "$line"
		done <"$plans_file" >"$temp_file"
		rm -f "$pcf"
		mv "$temp_file" "$plans_file"
		print_success "Merged existing plans into Active Plans"
	fi
	print_success "todo/PLANS.md upgraded to TOON-enhanced template"
	return 0
}

_upgrade_config_version() {
	local config_file="$1"
	local av
	av=$(get_version)
	if command -v jq &>/dev/null; then
		local tj="${config_file}.tmp"
		jq --arg version "$av" '.templates_version = $version' "$config_file" >"$tj" && mv "$tj" "$config_file"
	else
		if ! grep -q '"templates_version"' "$config_file" 2>/dev/null; then
			local tj="${config_file}.tmp"
			awk -v ver="$av" '/"version":/ { sub(/"version": "[^"]*"/, "\"version\": \"" ver "\",\n  \"templates_version\": \"" ver "\"") } { print }' "$config_file" >"$tj" && mv "$tj" "$config_file"
		else sed_inplace "s/\"templates_version\": \"[^\"]*\"/\"templates_version\": \"$av\"/" "$config_file" 2>/dev/null || true; fi
	fi
	return 0
}

_upgrade_print_next_steps() {
	local project_root="$1" backup="$2" todo_needs="$3" plans_needs="$4"
	local canonical_root="$project_root"
	if declare -F resolve_canonical_repo_path >/dev/null 2>&1; then
		canonical_root=$(resolve_canonical_repo_path "$project_root")
	fi
	if [[ -n "$canonical_root" && "$canonical_root" != "$project_root" ]]; then
		echo ""
		print_info "Upgraded inside linked worktree: $project_root"
	fi
	echo ""
	echo "Next steps:"
	if [[ -n "$canonical_root" && "$canonical_root" != "$project_root" ]]; then
		echo "  1. cd \"$project_root\""
		echo "  2. Review the upgraded files and verify your tasks were preserved"
		if [[ "$backup" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
			echo "  3. Remove .bak files, then commit and open a PR"
		else
			echo "  3. Commit the upgraded planning files and open a PR"
		fi
	else
		echo "  1. Review the upgraded files"
		echo "  2. Verify your tasks were preserved"
		if [[ "$backup" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
			echo "  3. Remove .bak files when satisfied"
		fi
	fi
	if [[ "$backup" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
		echo ""
		echo "If issues occurred, restore from backups:"
		[[ "$todo_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  mv TODO.md.bak TODO.md"
		[[ "$plans_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  mv todo/PLANS.md.bak todo/PLANS.md"
	fi
	return 0
}

# Upgrade planning files to latest templates
cmd_upgrade_planning() {
	local force=false backup=true dry_run=false
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in --force | -f)
			force=true
			shift
			;;
		--no-backup)
			backup=false
			shift
			;;
		--dry-run | -n)
			dry_run=true
			shift
			;;
		*) shift ;; esac
	done
	print_header "Upgrade Planning Files"
	echo ""
	git rev-parse --is-inside-work-tree &>/dev/null || {
		print_error "Not in a git repository"
		return 1
	}
	[[ "$dry_run" != "$_AIDEVOPS_UPGRADE_TRUE" ]] && { check_protected_branch "chore" "upgrade-planning" || return 1; }
	local project_root
	project_root=$(git rev-parse --show-toplevel)
	_upgrade_validate "$project_root" || return 1
	local todo_file="$project_root/TODO.md" plans_file="$project_root/todo/PLANS.md"
	local todo_template="$AGENTS_DIR/templates/todo-template.md" plans_template="$AGENTS_DIR/templates/plans-template.md"
	local needs_upgrade=false todo_needs=false plans_needs=false
	_upgrade_check_version "$todo_file" "$todo_template" "TODO.md" && {
		todo_needs=true
		needs_upgrade=true
	}
	_upgrade_check_version "$plans_file" "$plans_template" "todo/PLANS.md" && {
		plans_needs=true
		needs_upgrade=true
	}
	[[ "$needs_upgrade" == "false" ]] && {
		echo ""
		print_success "Planning files are up to date!"
		return 0
	}
	echo ""
	if [[ "$dry_run" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
		print_info "Dry run - no changes will be made"
		echo ""
		[[ "$todo_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  Would upgrade: TODO.md"
		[[ "$plans_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  Would upgrade: todo/PLANS.md"
		return 0
	fi
	if [[ "$force" == "false" ]]; then
		echo "Files to upgrade:"
		[[ "$todo_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  - TODO.md"
		[[ "$plans_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]] && echo "  - todo/PLANS.md"
		echo ""
		echo "This will:"
		echo "  1. Extract existing tasks from current files"
		echo "  2. Create backups (.bak files)"
		echo "  3. Apply new TOON-enhanced templates"
		echo "  4. Merge existing tasks into new structure"
		echo ""
		read -r -p "Continue? [y/N] " response
		[[ ! "$response" =~ ^[Yy]$ ]] && {
			print_info "Upgrade cancelled"
			return 0
		}
	fi
	echo ""
	if [[ "$todo_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
		# GH#33375: stop before touching PLANS.md or templates_version when the
		# TODO.md upgrade could not preserve every task.
		_upgrade_todo "$todo_file" "$todo_template" "$backup" || {
			print_error "Planning upgrade aborted; TODO.md restored, todo/PLANS.md and templates_version unchanged"
			return 1
		}
	fi
	if [[ "$plans_needs" == "$_AIDEVOPS_UPGRADE_TRUE" ]]; then
		_upgrade_plans "$plans_file" "$plans_template" "$backup" "$project_root"
	fi
	if [[ -f "$project_root/.aidevops.json" ]]; then
		_upgrade_config_version "$project_root/.aidevops.json"
	else
		print_info "Skipped updating .aidevops.json (resolved read-only from canonical checkout)"
	fi
	echo ""
	print_success "Planning files upgraded!"
	_upgrade_print_next_steps "$project_root" "$backup" "$todo_needs" "$plans_needs"
	return 0
}
