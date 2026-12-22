#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# security-helper.sh - AI-powered security vulnerability analysis
# Supports: code analysis, dependency scanning, git history, AI CLI configs
set -euo pipefail

# Script directory (exported for subprocesses)
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
export SCRIPT_DIR
readonly SCRIPT_DIR

# GH#40479: parse credentials.sh instead of sourcing it, so a malformed
# unquoted value cannot run as a redirection in the caller's directory.
# shellcheck source=credentials-lint-lib.sh
source "$SCRIPT_DIR/credentials-lint-lib.sh"
credentials_load_safe "${HOME}/.config/aidevops/credentials.sh" || true
source "$SCRIPT_DIR/shared-constants.sh" || true
readonly OUTPUT_DIR=".security-analysis"
readonly VERSION="1.0.0"
readonly SCAN_RESULTS_FILE=".agents/configs/configs/SKILL-SCAN-RESULTS.md"

# Colors (fallback if shared-constants.sh not loaded)
[[ -z "${RED+x}" ]] && RED='\033[0;31m'
[[ -z "${GREEN+x}" ]] && GREEN='\033[0;32m'
[[ -z "${YELLOW+x}" ]] && YELLOW='\033[1;33m'
[[ -z "${BLUE+x}" ]] && BLUE='\033[0;34m'
[[ -z "${CYAN+x}" ]] && CYAN='\033[0;36m'
[[ -z "${NC+x}" ]] && NC='\033[0m'

print_header() {
	echo -e "${CYAN}"
	echo "╔═══════════════════════════════════════════════════════════╗"
	echo "║           Security Analysis Helper v${VERSION}               ║"
	echo "║   AI-powered vulnerability detection for code & configs   ║"
	echo "╚═══════════════════════════════════════════════════════════╝"
	echo -e "${NC}"
}

print_usage() {
	cat <<EOF
Usage: $(basename "$0") <command> [options]

Commands:
  status                    Check installation status of security tools
  credentials-lint          Flag malformed credentials.sh lines (names and line numbers only)
  analyze [scope]           Analyze code for vulnerabilities
                            Scopes: diff (default), staged, branch, full
  history [commits|range]   Scan git history for vulnerabilities
  scan-deps [path]          Scan dependencies for known vulnerabilities (OSV)
  skill-scan [name|all]     Scan imported skills for threats (Cisco Skill Scanner)
  vt-scan <target>          Scan file/URL/domain/skill via VirusTotal API
  ferret [path]             Scan AI CLI configurations (Ferret)
  report [format]           Generate comprehensive security report
                            Formats: text (default), json, sarif
  install [tool]            Install security tools
  preinstall <target>       Static pre-install vetting for untrusted repos/packages
  scanners <sub> [args]     Pinned gitleaks/trivy/zizmor/osv-scanner: install|status|run
  help                      Show this help message

Examples:
  $(basename "$0") analyze                    # Analyze git diff
  $(basename "$0") analyze full               # Full codebase scan
  $(basename "$0") history 50                 # Scan last 50 commits
  $(basename "$0") scan-deps                  # Scan dependencies
  $(basename "$0") skill-scan                 # Scan all imported skills
  $(basename "$0") skill-scan cloudflare      # Scan specific skill
  $(basename "$0") vt-scan skill .agents/     # VirusTotal scan on skills
  $(basename "$0") ferret                     # Scan AI CLI configs
  $(basename "$0") report --format=sarif      # Generate SARIF report
EOF
}

check_command() {
	local cmd="$1"
	command -v "$cmd" &>/dev/null
}

# Check if Python >= 3.10 is available (required by cisco-ai-skill-scanner).
# Returns 0 if compatible Python found (or installed via uv), 1 otherwise.
check_python_for_skill_scanner() {
	local required_major=3
	local required_minor=10

	_py_ver_ok() {
		local py_bin="$1"
		local ver_output
		ver_output=$("$py_bin" --version 2>/dev/null) || return 1
		local major minor
		major=$(echo "$ver_output" | sed -E 's/Python ([0-9]+)\..*/\1/')
		minor=$(echo "$ver_output" | sed -E 's/Python [0-9]+\.([0-9]+).*/\1/')
		[[ "$major" -gt "$required_major" ]] && return 0
		[[ "$major" -eq "$required_major" && "$minor" -ge "$required_minor" ]] && return 0
		return 1
	}

	# Check default python3 and versioned binaries
	local py_bin
	for py_bin in python3 python3.13 python3.12 python3.11 python3.10; do
		if check_command "$py_bin" && _py_ver_ok "$py_bin"; then
			return 0
		fi
	done

	# If uv is available, install Python 3.11 and retry
	if check_command uv; then
		echo -e "${CYAN}No Python >= 3.10 found. Installing Python 3.11 via uv...${NC}"
		if uv python install 3.11 2>/dev/null; then
			local uv_py
			uv_py=$(uv python find 3.11 2>/dev/null) || true
			if [[ -n "$uv_py" ]] && _py_ver_ok "$uv_py"; then
				echo -e "${GREEN}Python 3.11 installed via uv${NC}"
				return 0
			fi
		fi
	fi

	# No compatible Python found
	local found_version="not installed"
	if check_command python3; then
		found_version=$(python3 --version 2>/dev/null || echo "unknown")
	fi
	echo -e "${YELLOW}cisco-ai-skill-scanner requires Python >= 3.10, but found: $found_version${NC}"
	echo "Fix options:"
	echo "  1. brew install python@3.11          (macOS)"
	echo "  2. uv python install 3.11            (cross-platform, recommended)"
	echo "  3. sudo apt install python3.11       (Debian/Ubuntu)"
	echo "After installing, re-run the command."
	return 1
}

print_status() {
	local name="$1"
	local installed="$2"
	local version="${3:-}"

	if [[ "$installed" == "true" ]]; then
		echo -e "  ${GREEN}✓${NC} ${name} ${version:+($version)}"
	else
		echo -e "  ${RED}✗${NC} ${name} (not installed)"
	fi
}

# Lint credentials files without executing them. Reports variable names and
# line numbers only; repair route is `aidevops secret set NAME`.
cmd_credentials_lint() {
	local config_dir="${HOME}/.config/aidevops"
	local file="" report="" rc=0 line=""
	local -a files=("$config_dir/credentials.sh")
	local tenant_file=""
	for tenant_file in "$config_dir"/tenants/*/credentials.sh; do
		[[ -f "$tenant_file" ]] && files+=("$tenant_file")
	done
	for file in "${files[@]}"; do
		[[ -f "$file" ]] || continue
		report=$(credentials_lint_file "$file") || true
		if [[ -n "$report" ]]; then
			rc=1
			echo -e "${YELLOW}[WARN]${NC} malformed lines in ${file}:"
			while IFS= read -r line; do
				printf '  %s\n' "$line"
			done <<<"$report"
		fi
	done
	if [[ "$rc" -ne 0 ]]; then
		echo "Repair: aidevops secret set NAME (rewrites the line safely quoted)"
		return 1
	fi
	echo -e "${GREEN}[OK]${NC} credentials files: no malformed export lines"
	return 0
}

cmd_status() {
	print_header
	echo -e "${BLUE}Security Tools Status:${NC}"
	echo ""

	cmd_credentials_lint || true
	echo ""

	# OSV-Scanner
	if check_command osv-scanner; then
		local osv_version
		osv_version=$(osv-scanner --version 2>/dev/null | head -1 || echo "unknown")
		print_status "OSV-Scanner" "true" "$osv_version"
	else
		print_status "OSV-Scanner" "false"
	fi

	# Ferret
	if check_command ferret; then
		local ferret_version
		ferret_version=$(ferret --version 2>/dev/null | head -1 || echo "unknown")
		print_status "Ferret" "true" "$ferret_version"
	elif check_command npx && npx ferret-scan --version &>/dev/null 2>&1; then
		print_status "Ferret (via npx)" "true"
	else
		print_status "Ferret" "false"
	fi

	# Cisco Skill Scanner
	if check_command skill-scanner; then
		local skillscanner_version
		skillscanner_version=$(skill-scanner --version 2>/dev/null | head -1 || echo "unknown")
		print_status "Skill Scanner" "true" "$skillscanner_version"
	elif check_command uvx; then
		print_status "Skill Scanner (via uvx)" "true"
	else
		print_status "Skill Scanner" "false"
	fi

	# Secretlint
	if check_command secretlint; then
		local secretlint_version
		secretlint_version=$(secretlint --version 2>/dev/null || echo "unknown")
		print_status "Secretlint" "true" "$secretlint_version"
	elif check_command npx && npx secretlint --version &>/dev/null 2>&1; then
		print_status "Secretlint (via npx)" "true"
	else
		print_status "Secretlint" "false"
	fi

	# VirusTotal
	local vt_helper="${SCRIPT_DIR}/virustotal-helper.sh"
	if [[ -x "$vt_helper" ]]; then
		local vt_output=""
		vt_output=$("$vt_helper" status 2>/dev/null || true)
		if grep -q "API key configured" <<<"$vt_output"; then
			print_status "VirusTotal" "true" "API key configured"
		else
			print_status "VirusTotal" "false" "(helper installed, API key missing)"
		fi
	else
		print_status "VirusTotal" "false"
	fi

	# Snyk (optional)
	if check_command snyk; then
		local snyk_version
		snyk_version=$(snyk --version 2>/dev/null || echo "unknown")
		print_status "Snyk (optional)" "true" "$snyk_version"
	else
		print_status "Snyk (optional)" "false"
	fi

	# Git
	if check_command git; then
		local git_version
		git_version=$(git --version 2>/dev/null | awk '{print $3}')
		print_status "Git" "true" "$git_version"
	else
		print_status "Git" "false"
	fi

	echo ""
	echo -e "${BLUE}Output Directory:${NC} ${OUTPUT_DIR}"

	if [[ -d "$OUTPUT_DIR" ]]; then
		echo -e "  ${GREEN}✓${NC} Directory exists"
		local report_count
		report_count=$(find "$OUTPUT_DIR" -name "*.md" -o -name "*.json" -o -name "*.sarif" 2>/dev/null | wc -l | tr -d ' ')
		echo -e "  Reports: ${report_count}"
	else
		echo -e "  ${YELLOW}○${NC} Directory will be created on first scan"
	fi

	return 0
}

ensure_output_dir() {
	if [[ ! -d "$OUTPUT_DIR" ]]; then
		mkdir -p "$OUTPUT_DIR"
		echo -e "${GREEN}Created output directory: ${OUTPUT_DIR}${NC}"
	fi
}

cmd_analyze() {
	local scope="${1:-diff}"
	shift || true

	print_header
	ensure_output_dir

	# Guard: ensure we're in a git repository
	if ! git rev-parse --is-inside-work-tree &>/dev/null; then
		echo -e "${RED}Not inside a git repository.${NC}"
		echo "Run this command from within a git repository."
		return 1
	fi

	echo -e "${BLUE}Security Analysis - Scope: ${scope}${NC}"
	echo ""

	local files_to_scan=""
	local scan_description=""

	case "$scope" in
	diff)
		scan_description="Uncommitted changes (git diff)"
		if git rev-parse --verify origin/HEAD &>/dev/null; then
			files_to_scan=$(git diff --merge-base origin/HEAD --name-only 2>/dev/null || git diff --name-only)
		else
			files_to_scan=$(git diff --name-only)
		fi
		;;
	staged)
		scan_description="Staged changes"
		files_to_scan=$(git diff --cached --name-only)
		;;
	branch)
		scan_description="All changes on current branch"
		local base_branch
		base_branch=$(git symbolic-ref refs/remotes/origin/HEAD 2>/dev/null | sed 's@^refs/remotes/origin/@@' || echo "main")
		files_to_scan=$(git diff --name-only "${base_branch}"...HEAD 2>/dev/null || git diff --name-only main...HEAD 2>/dev/null || git diff --name-only)
		;;
	full)
		scan_description="Full codebase"
		files_to_scan=$(git ls-files 2>/dev/null || find . -type f -not -path '*/\.*' -not -path '*/node_modules/*')
		;;
	*)
		echo -e "${RED}Unknown scope: ${scope}${NC}"
		echo "Valid scopes: diff, staged, branch, full"
		return 1
		;;
	esac

	local file_count
	file_count=$(echo "$files_to_scan" | safe_grep_count .)

	echo -e "Scan: ${scan_description}"
	echo -e "Files: ${file_count}"
	echo ""

	if [[ "$file_count" -eq 0 ]]; then
		echo -e "${YELLOW}No files to scan.${NC}"
		return 0
	fi

	# Run secretlint if available
	echo -e "${CYAN}Running secret detection...${NC}"
	local secret_stage="Secretlint unavailable (not run)"
	if check_command secretlint || (check_command npx && npx secretlint --version &>/dev/null 2>&1); then
		secret_stage="Secretlint ran"
		local secretlint_cmd="secretlint"
		if ! check_command secretlint; then
			secretlint_cmd="npx secretlint"
		fi

		# Use xargs -I {} to handle filenames with spaces correctly
		# shellcheck disable=SC2086
		echo "$files_to_scan" | grep . | xargs -I {} $secretlint_cmd "{}" 2>/dev/null || true
	else
		echo -e "${YELLOW}Secretlint not available. Install with: npm install -g secretlint${NC}"
	fi

	echo ""
	# GH#35120: report the scanner stage only; this is not a completed audit.
	echo -e "${GREEN}Scanner stage finished:${NC} ${secret_stage}."
	echo -e "${YELLOW}Not a security audit:${NC} no source-to-sink investigation or independent verification ran."
	echo -e "For deep analysis, use the security-analysis subagent (tools/code-review/security-analysis.md)."

	return 0
}

cmd_history() {
	local commits="${1:-50}"
	shift || true

	print_header
	ensure_output_dir

	echo -e "${BLUE}Git History Security Scan${NC}"
	echo ""

	# Parse commits argument
	local git_log_args=""
	if [[ "$commits" =~ ^[0-9]+$ ]]; then
		git_log_args="-n $commits"
		echo -e "Scanning last ${commits} commits..."
	elif [[ "$commits" =~ \.\. ]]; then
		git_log_args="$commits"
		echo -e "Scanning commit range: ${commits}..."
	elif [[ "$commits" == --* ]]; then
		git_log_args="$commits $*"
		echo -e "Scanning with options: ${git_log_args}..."
	else
		git_log_args="-n 50"
		echo -e "Scanning last 50 commits (default)..."
	fi

	echo ""

	# Get commits
	local commit_list
	# shellcheck disable=SC2086
	commit_list=$(git log $git_log_args --format="%H" 2>/dev/null || echo "")

	if [[ -z "$commit_list" ]]; then
		echo -e "${YELLOW}No commits found.${NC}"
		return 0
	fi

	local commit_count
	commit_count=$(echo "$commit_list" | wc -l | tr -d ' ')
	echo -e "Found ${commit_count} commits to analyze."
	echo ""

	# Analyze each commit for potential security issues
	local issues_found=0
	local current=0

	while IFS= read -r commit; do
		current=$((current + 1))
		local short_hash="${commit:0:8}"
		local commit_msg
		commit_msg=$(git log -1 --format="%s" "$commit" 2>/dev/null | head -c 50)

		printf "\r[%d/%d] Analyzing %s..." "$current" "$commit_count" "$short_hash"

		# Get diff for this commit
		local diff_content
		diff_content=$(git show "$commit" --format="" 2>/dev/null || echo "")

		# Quick pattern matching for common security issues (word boundaries to reduce false positives)
		if grep -qiE '\b(password|secret|api[_-]?key|token|credential)s?\b' <<<"$diff_content" 2>/dev/null; then
			issues_found=$((issues_found + 1))
			echo ""
			echo -e "${YELLOW}[POTENTIAL] ${short_hash}: ${commit_msg}${NC}"
			echo -e "  May contain sensitive data patterns"
		fi

	done <<<"$commit_list"

	echo ""
	echo ""
	echo -e "${GREEN}History scan complete.${NC}"
	echo -e "Commits analyzed: ${commit_count}"
	echo -e "Potential issues: ${issues_found}"
	echo ""
	echo -e "For deep analysis of specific commits, use:"
	echo -e "  security-helper.sh history <commit>^..<commit>"

	return 0
}

cmd_scan_deps() {
	local path="${1:-.}"
	shift || true

	print_header
	ensure_output_dir

	echo -e "${BLUE}Dependency Vulnerability Scan${NC}"
	echo -e "Path: ${path}"
	echo ""

	if ! check_command osv-scanner; then
		echo -e "${YELLOW}OSV-Scanner not installed.${NC}"
		echo ""
		echo "Install with:"
		echo "  go install github.com/google/osv-scanner/cmd/osv-scanner@latest"
		echo "  # or"
		echo "  brew install osv-scanner"
		echo ""
		return 1
	fi

	echo -e "${CYAN}Running OSV-Scanner...${NC}"
	echo ""

	# Run OSV-Scanner
	# Exit codes: 0=clean, 1=vulnerabilities found, 127=general error, 128=no packages, 129+=other errors
	osv-scanner --recursive "$path" "$@" || {
		local exit_code=$?
		if [[ $exit_code -eq 1 ]]; then
			echo ""
			echo -e "${RED}Vulnerabilities found!${NC}"
			return 1
		fi
		# Propagate actual errors (not just vulnerability findings)
		echo ""
		echo -e "${RED}OSV-Scanner failed with exit code ${exit_code}.${NC}"
		return "$exit_code"
	}

	echo ""
	echo -e "${GREEN}No vulnerabilities found.${NC}"
	return 0
}

update_scan_results_log() {
	local skills_scanned="$1"
	local safe_count="$2"
	local critical_count="$3"
	local high_count="$4"
	local medium_count="$5"
	local notes="$6"

	# Write to the DEPLOYED copy, not the git repo working tree.
	# Writing to the repo via git rev-parse --show-toplevel dirties the working tree
	# and blocks subsequent `aidevops update` (git pull --ff-only refuses).
	# See: https://github.com/marcusquinn/aidevops/issues/2286
	local deployed_dir="$HOME/.aidevops/agents"
	# SCAN_RESULTS_FILE is ".agents/configs/configs/SKILL-SCAN-RESULTS.md" (repo-relative);
	# strip the ".agents/" prefix to get the deployed path
	local results_filename="${SCAN_RESULTS_FILE#.agents/}"
	local results_file="${deployed_dir}/${results_filename}"

	if [[ ! -f "$results_file" ]]; then
		return 0
	fi

	local scan_date
	scan_date=$(date -u +"%Y-%m-%d")
	local scan_timestamp
	scan_timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

	# Update the "Latest Full Scan" date
	sed_inplace "s/^\*\*Date\*\*: .*/**Date**: ${scan_timestamp}/" "$results_file" 2>/dev/null || true
	sed_inplace "s/^\*\*Skills scanned\*\*: .*/**Skills scanned**: ${skills_scanned}/" "$results_file" 2>/dev/null || true
	sed_inplace "s/^\*\*Safe\*\*: .*/**Safe**: ${safe_count}/" "$results_file" 2>/dev/null || true

	# Append to scan history table
	local history_row="| ${scan_date} | ${skills_scanned} | ${safe_count} | ${critical_count} | ${high_count} | ${medium_count} | ${notes} |"
	echo "$history_row" >>"$results_file"

	echo -e "${GREEN}Scan results logged to ${SCAN_RESULTS_FILE}${NC}"
	return 0
}

# Determine the skill scanner command to use.
# Prints the command string to stdout; returns 1 if no scanner is available.
_skill_scan_resolve_scanner() {
	if check_command skill-scanner; then
		echo "skill-scanner"
		return 0
	elif check_command uvx; then
		echo "uvx cisco-ai-skill-scanner"
		return 0
	elif check_command pipx; then
		echo "pipx run cisco-ai-skill-scanner"
		return 0
	fi

	echo -e "${YELLOW}Cisco Skill Scanner not installed.${NC}"
	echo ""
	echo "Install with:"
	echo "  uv tool install cisco-ai-skill-scanner"
	echo "  # or via pipx"
	echo "  pipx install cisco-ai-skill-scanner"
	echo "  # or run setup.sh to auto-install"
	echo "  aidevops update"
	echo ""
	return 1
}

# Phase 1: launch one background scan per skill; populate indexed temp files.
# Arguments: scanner_cmd agents_dir skill_sources scan_tmpdir
# Outputs (via stdout, newline-separated): "pid name local_path" per launched job.
_skill_scan_launch_parallel() {
	local scanner_cmd="$1"
	local agents_dir="$2"
	local skill_sources="$3"
	local scan_tmpdir="$4"

	local scan_index=0

	while IFS= read -r skill_json; do
		local name local_path full_path scan_target skill_dir
		name=$(echo "$skill_json" | jq -r '.name')
		local_path=$(echo "$skill_json" | jq -r '.local_path')
		full_path="${agents_dir}/${local_path#.agents/}"

		if [[ ! -f "$full_path" ]]; then
			# stderr: stdout carries only "pid name path" launch records.
			echo -e "${YELLOW}SKIP${NC}: $name (file not found: $local_path)" >&2
			continue
		fi

		# Skill scanner expects a directory with SKILL.md; scan parent dir for
		# standalone markdown files.
		skill_dir="${full_path%.md}"
		if [[ -d "$skill_dir" ]]; then
			scan_target="$skill_dir"
		else
			scan_target="$(dirname "$full_path")"
		fi

		# Launch scan in background; write output to indexed temp files.
		$scanner_cmd scan "$scan_target" --format json \
			>"$scan_tmpdir/$scan_index.json" \
			2>"$scan_tmpdir/$scan_index.err" &
		echo "$! $name $local_path"
		scan_index=$((scan_index + 1))
	done < <(jq -c '.skills[]' "$skill_sources" 2>/dev/null)

	return 0
}

# Phase 2: wait for each background scan and accumulate counters.
# Arguments: scan_tmpdir results_file
#   scan_tmpdir  — directory containing indexed .json/.err files from Phase 1
#   results_file — path to write "scanned issues findings critical high medium" summary line
# Reads: indexed arrays scan_pids scan_names scan_paths (must be in caller scope — NOT a subshell).
_skill_scan_collect_results() {
	local scan_tmpdir="$1"
	local results_file="$2"

	local skills_scanned=0
	local skills_with_issues=0
	local total_findings=0
	local total_critical=0
	local total_high=0
	local total_medium=0

	local i
	for i in "${!scan_pids[@]}"; do
		wait "${scan_pids[$i]}" 2>/dev/null || true

		echo -e "${CYAN}Scanning${NC}: ${scan_names[$i]} (${scan_paths[$i]})"

		if [[ -s "$scan_tmpdir/$i.err" ]]; then
			echo -e "${RED}Error scanning skill '${scan_names[$i]}':${NC}" >&2
			cat "$scan_tmpdir/$i.err" >&2
		fi

		local scan_output=""
		if [[ -s "$scan_tmpdir/$i.json" ]]; then
			scan_output=$(cat "$scan_tmpdir/$i.json")
		fi

		if [[ -n "$scan_output" ]]; then
			local findings max_severity
			# Scanner JSON reports .findings_count (1.x and 2.x); fall back to the array length (GH#34619).
			findings=$(echo "$scan_output" | jq -r '.findings_count // (.findings | length) // 0' 2>/dev/null || echo "0")
			max_severity=$(echo "$scan_output" | jq -r '.max_severity // "SAFE"' 2>/dev/null || echo "SAFE")

			if [[ "$findings" -gt 0 ]]; then
				total_findings=$((total_findings + findings))

				local skill_critical skill_high skill_medium is_safe
				skill_critical=$(echo "$scan_output" | jq '[.findings[]? | select(.severity == "CRITICAL")] | length' 2>/dev/null || echo "0")
				skill_high=$(echo "$scan_output" | jq '[.findings[]? | select(.severity == "HIGH")] | length' 2>/dev/null || echo "0")
				skill_medium=$(echo "$scan_output" | jq '[.findings[]? | select(.severity == "MEDIUM")] | length' 2>/dev/null || echo "0")
				is_safe=$(echo "$scan_output" | jq -r 'if .is_safe == false then "false" else "true" end' 2>/dev/null || echo "true")
				total_critical=$((total_critical + skill_critical))
				total_high=$((total_high + skill_high))
				total_medium=$((total_medium + skill_medium))

				# Fail only on the scanner's unsafe verdict or CRITICAL/HIGH findings
				# (the import blocking threshold); lower-severity policy notes such as
				# a missing license are reported without failing the batch.
				if [[ "$is_safe" == "false" || "$skill_critical" -gt 0 || "$skill_high" -gt 0 ]]; then
					skills_with_issues=$((skills_with_issues + 1))
					echo -e "  ${RED}ISSUES${NC}: $findings findings (max severity: $max_severity)"
				else
					echo -e "  ${YELLOW}NOTES${NC}: $findings findings (max severity: $max_severity)"
				fi

				echo "$scan_output" | jq -r \
					'.findings[]? | select(.severity == "CRITICAL" or .severity == "HIGH") | "  [\(.severity)] \(.rule_id): \(.description)"' \
					2>/dev/null || true
			else
				echo -e "  ${GREEN}SAFE${NC}"
			fi
		else
			echo -e "  ${GREEN}SAFE${NC} (no output from scanner)"
		fi

		skills_scanned=$((skills_scanned + 1))
	done

	# Write summary to file so the caller can read it without a subshell.
	printf '%s %s %s %s %s %s\n' \
		"$skills_scanned" "$skills_with_issues" "$total_findings" \
		"$total_critical" "$total_high" "$total_medium" \
		>"$results_file"
	return 0
}

# Advisory VirusTotal scan over all imported skills (non-blocking).
# Arguments: vt_helper agents_dir skill_sources
_skill_scan_advisory_vt() {
	local vt_helper="$1"
	local agents_dir="$2"
	local skill_sources="$3"

	echo ""
	echo -e "${CYAN}Running advisory VirusTotal scan...${NC}"
	echo -e "${YELLOW}(VT scans are advisory only - Cisco scanner is the security gate)${NC}"
	echo ""

	local vt_issues=0
	while IFS= read -r skill_json; do
		local name local_path full_path scan_target
		name=$(echo "$skill_json" | jq -r '.name')
		local_path=$(echo "$skill_json" | jq -r '.local_path')
		full_path="${agents_dir}/${local_path#.agents/}"

		if [[ ! -f "$full_path" ]]; then
			continue
		fi

		echo -e "${CYAN}VT Scanning${NC}: $name"
		scan_target="$full_path"
		if [[ -d "${full_path%.*}" ]]; then
			scan_target="${full_path%.*}"
		fi
		"$vt_helper" scan-skill "$scan_target" --quiet 2>/dev/null || {
			vt_issues=$((vt_issues + 1))
			echo -e "  ${YELLOW}VT flagged issues${NC} for $name"
		}
	done < <(jq -c '.skills[]' "$skill_sources")

	if [[ $vt_issues -gt 0 ]]; then
		echo ""
		echo -e "${YELLOW}VirusTotal flagged ${vt_issues} skill(s) - review recommended${NC}"
	else
		echo ""
		echo -e "${GREEN}VirusTotal: No threats detected${NC}"
	fi

	return 0
}

# Scan all imported skills in parallel and report results.
# Arguments: scanner_cmd agents_dir skill_sources
_skill_scan_all() {
	local scanner_cmd="$1"
	local agents_dir="$2"
	local skill_sources="$3"

	if [[ ! -f "$skill_sources" ]] || ! check_command jq; then
		echo -e "${YELLOW}No skill-sources.json found or jq not available.${NC}"
		return 1
	fi

	local skill_count
	skill_count=$(jq '.skills | length' "$skill_sources" 2>/dev/null || echo "0")

	if [[ "$skill_count" -eq 0 ]]; then
		echo -e "${GREEN}No imported skills to scan.${NC}"
		return 0
	fi

	echo -e "Scanning ${skill_count} imported skills (parallel)..."
	echo ""

	# Parallelise skill scanning to avoid serial Python cold-start overhead.
	# Each skill-scanner invocation cold-starts Python + litellm (~7.7s).
	# Running 8 skills serially = ~62s; parallel = ~8s (1 cold-start latency).
	local scan_tmpdir
	scan_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/skill-scan-XXXXXX")
	# shellcheck disable=SC2064
	trap "rm -rf '$scan_tmpdir'" RETURN

	# Phase 1: launch all scans in parallel; capture pid/name/path per job.
	# Launch in the current shell (redirect, not process substitution) so the
	# background scans are children of this shell and Phase 2 can wait for
	# them; a `< <(...)` launcher makes `wait` return 127 immediately and the
	# collector reads empty output files (GH#34619).
	local scan_pids=()
	local scan_names=()
	local scan_paths=()
	local launch_file="$scan_tmpdir/launch.txt"
	_skill_scan_launch_parallel "$scanner_cmd" "$agents_dir" "$skill_sources" "$scan_tmpdir" >"$launch_file"

	while IFS= read -r launch_line; do
		local pid name lpath
		pid=$(echo "$launch_line" | cut -d' ' -f1)
		name=$(echo "$launch_line" | cut -d' ' -f2)
		lpath=$(echo "$launch_line" | cut -d' ' -f3-)
		scan_pids+=("$pid")
		scan_names+=("$name")
		scan_paths+=("$lpath")
	done <"$launch_file"

	# Phase 2: collect results and accumulate counters.
	# Called as a regular function (not a subshell) so it can access scan_pids/
	# scan_names/scan_paths arrays and wait for the background PIDs.
	# Results are written to a temp file to avoid subshell variable loss.
	local results_file="$scan_tmpdir/results.txt"
	_skill_scan_collect_results "$scan_tmpdir" "$results_file"
	local skills_scanned skills_with_issues total_findings total_critical total_high total_medium
	read -r skills_scanned skills_with_issues total_findings total_critical total_high total_medium \
		<"$results_file"

	local safe_count=$((skills_scanned - skills_with_issues))

	echo ""
	echo "═══════════════════════════════════════"
	echo -e "Skills scanned: ${skills_scanned}"
	echo -e "Skills with issues: ${skills_with_issues}"
	echo -e "Total findings: ${total_findings}"
	echo "═══════════════════════════════════════"

	local notes="Routine scan"
	if [[ "$skills_with_issues" -gt 0 ]]; then
		notes="${skills_with_issues} skill(s) with findings"
	fi
	update_scan_results_log "$skills_scanned" "$safe_count" "$total_critical" "$total_high" "$total_medium" "$notes"

	if [[ "$skills_with_issues" -gt 0 ]]; then
		echo ""
		echo -e "${YELLOW}Review skills with findings and consider removing unsafe ones:${NC}"
		echo "  aidevops skill remove <name>"
		return 1
	fi

	# Advisory: run VirusTotal scan if available.
	local vt_helper="${SCRIPT_DIR}/virustotal-helper.sh"
	if [[ -x "$vt_helper" ]] && grep -q "API key configured" < <("$vt_helper" status 2>/dev/null); then
		_skill_scan_advisory_vt "$vt_helper" "$agents_dir" "$skill_sources"
	fi

	echo ""
	echo -e "${GREEN}All imported skills passed security scan.${NC}"
	return 0
}

# Scan a single skill by name or path.
# Arguments: scanner_cmd agents_dir skill_sources target [extra args...]
_skill_scan_single() {
	local scanner_cmd="$1"
	local agents_dir="$2"
	local skill_sources="$3"
	local target="$4"
	shift 4

	local scan_path="$target"

	# If target looks like a skill name (no slashes), resolve from registry.
	if [[ "$target" != */* && -f "$skill_sources" ]] && check_command jq; then
		local resolved_path
		resolved_path=$(jq -r --arg name "$target" \
			'.skills[] | select(.name == $name) | .local_path' \
			"$skill_sources" 2>/dev/null || echo "")
		if [[ -n "$resolved_path" ]]; then
			scan_path="${agents_dir}/${resolved_path#.agents/}"
			scan_path="$(dirname "$scan_path")"
			echo -e "Resolved skill '$target' to: $scan_path"
		fi
	fi

	echo -e "Scanning: ${scan_path}"
	echo ""

	$scanner_cmd scan "$scan_path" --use-behavioral "$@"
	return $?
}

cmd_skill_scan() {
	local target="${1:-all}"
	shift || true

	print_header
	ensure_output_dir

	echo -e "${BLUE}Agent Skill Security Scan (Cisco Skill Scanner)${NC}"
	echo ""

	local scanner_cmd
	scanner_cmd=$(_skill_scan_resolve_scanner) || return 1

	local agents_dir="${AIDEVOPS_AGENTS_DIR:-$HOME/.aidevops/agents}"
	local skill_sources="${agents_dir}/configs/skill-sources.json"

	if [[ "$target" == "all" ]]; then
		_skill_scan_all "$scanner_cmd" "$agents_dir" "$skill_sources"
		return $?
	else
		_skill_scan_single "$scanner_cmd" "$agents_dir" "$skill_sources" "$target" "$@"
		return $?
	fi
}

cmd_vt_scan() {
	local target="${1:-}"
	shift || true

	print_header

	local vt_helper="${SCRIPT_DIR}/virustotal-helper.sh"
	if [[ ! -x "$vt_helper" ]]; then
		echo -e "${RED}VirusTotal helper not found: ${vt_helper}${NC}"
		echo "Expected at: .agents/scripts/virustotal-helper.sh"
		return 1
	fi

	if [[ -z "$target" ]]; then
		echo -e "${RED}Target required.${NC}"
		echo ""
		echo "Usage: $(basename "$0") vt-scan <type> [target]"
		echo ""
		echo "Types:"
		echo "  file <path>       Scan a file by SHA256 hash lookup"
		echo "  url <url>         Scan a URL for threats"
		echo "  domain <domain>   Check domain reputation"
		echo "  skill <path>      Scan all files in a skill directory"
		echo "  status            Check VT API key and quota"
		return 1
	fi

	# Delegate to virustotal-helper.sh
	case "$target" in
	file | scan-file)
		"$vt_helper" scan-file "$@"
		;;
	url | scan-url)
		"$vt_helper" scan-url "$@"
		;;
	domain | scan-domain)
		"$vt_helper" scan-domain "$@"
		;;
	skill | scan-skill)
		"$vt_helper" scan-skill "$@"
		;;
	status)
		"$vt_helper" status
		;;
	*)
		# Treat as a path -- auto-detect file vs directory
		if [[ -d "$target" ]]; then
			"$vt_helper" scan-skill "$target" "$@"
		elif [[ -f "$target" ]]; then
			"$vt_helper" scan-file "$target" "$@"
		elif [[ "$target" =~ ^https?:// ]]; then
			"$vt_helper" scan-url "$target" "$@"
		else
			# Assume domain
			"$vt_helper" scan-domain "$target" "$@"
		fi
		;;
	esac

	return $?
}

cmd_ferret() {
	local path="${1:-.}"
	shift || true

	print_header
	ensure_output_dir

	echo -e "${BLUE}AI CLI Configuration Security Scan (Ferret)${NC}"
	echo -e "Path: ${path}"
	echo ""

	local ferret_cmd=""

	if check_command ferret; then
		ferret_cmd="ferret"
	elif check_command npx; then
		ferret_cmd="npx ferret-scan"
	else
		echo -e "${YELLOW}Ferret not installed.${NC}"
		echo ""
		echo "Install with:"
		echo "  npm install -g ferret-scan"
		echo "  # or run directly"
		echo "  npx ferret-scan scan ."
		echo ""
		return 1
	fi

	echo -e "${CYAN}Running Ferret security scan...${NC}"
	echo ""

	# Run Ferret
	$ferret_cmd scan "$path" "$@" || {
		local exit_code=$?
		if [[ $exit_code -ne 0 ]]; then
			echo ""
			echo -e "${RED}Security issues found in AI CLI configurations!${NC}"
			return 1
		fi
	}

	return 0
}

cmd_report() {
	local format="text"

	# Parse --format flag or positional argument
	if [[ "${1:-}" == --format=* ]]; then
		format="${1#--format=}"
		shift || true
	elif [[ "${1:-}" == "--format" ]]; then
		format="${2:-text}"
		shift 2 || true
	elif [[ -n "${1:-}" && "${1:-}" != -* ]]; then
		format="$1"
		shift || true
	fi

	print_header
	ensure_output_dir

	echo -e "${BLUE}Generating Security Report${NC}"
	echo -e "Format: ${format}"
	echo ""

	local timestamp
	timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
	local report_file="${OUTPUT_DIR}/SECURITY_REPORT"

	case "$format" in
	text | md | markdown)
		report_file="${report_file}.md"
		{
			echo "# Security Analysis Report"
			echo ""
			echo "**Generated**: ${timestamp}"
			echo "**Directory**: $(pwd)"
			echo ""
			echo "## Summary"
			echo ""
			echo "Run individual scans to populate this report:"
			echo ""
			echo "- \`security-helper.sh analyze\` - Code analysis"
			echo "- \`security-helper.sh scan-deps\` - Dependency scan"
			echo "- \`security-helper.sh ferret\` - AI CLI config scan"
			echo "- \`security-helper.sh history\` - Git history scan"
			echo ""
		} >"$report_file"
		;;
	json)
		report_file="${report_file}.json"
		{
			echo "{"
			echo "  \"generated\": \"${timestamp}\","
			echo "  \"directory\": \"$(pwd)\","
			echo "  \"findings\": [],"
			echo "  \"summary\": {"
			echo "    \"critical\": 0,"
			echo "    \"high\": 0,"
			echo "    \"medium\": 0,"
			echo "    \"low\": 0"
			echo "  }"
			echo "}"
		} >"$report_file"
		;;
	sarif)
		report_file="${report_file}.sarif"
		{
			echo "{"
			echo "  \"\$schema\": \"https://raw.githubusercontent.com/oasis-tcs/sarif-spec/master/Schemata/sarif-schema-2.1.0.json\","
			echo "  \"version\": \"2.1.0\","
			echo "  \"runs\": [{"
			echo "    \"tool\": {"
			echo "      \"driver\": {"
			echo "        \"name\": \"security-helper\","
			echo "        \"version\": \"${VERSION}\""
			echo "      }"
			echo "    },"
			echo "    \"results\": []"
			echo "  }]"
			echo "}"
		} >"$report_file"
		;;
	*)
		echo -e "${RED}Unknown format: ${format}${NC}"
		echo "Valid formats: text, json, sarif"
		return 1
		;;
	esac

	echo -e "${GREEN}Report generated: ${report_file}${NC}"
	return 0
}

cmd_install() {
	local tool="${1:-all}"

	print_header
	echo -e "${BLUE}Installing Security Tools${NC}"
	echo ""

	case "$tool" in
	osv | osv-scanner)
		echo "Installing OSV-Scanner..."
		if check_command brew; then
			brew install osv-scanner
		elif check_command go; then
			go install github.com/google/osv-scanner/cmd/osv-scanner@latest
		else
			echo -e "${RED}Please install via Homebrew or Go${NC}"
			return 1
		fi
		;;
	skill-scanner | cisco-ai-skill-scanner)
		echo "Installing Cisco Skill Scanner..."
		if ! check_python_for_skill_scanner; then
			return 1
		fi
		if check_command uv; then
			uv tool install cisco-ai-skill-scanner
		elif check_command pipx; then
			pipx install cisco-ai-skill-scanner
		else
			echo -e "${RED}Please install uv (curl -LsSf https://astral.sh/uv/install.sh | sh) or pipx first${NC}"
			return 1
		fi
		;;
	ferret | ferret-scan)
		echo "Installing Ferret..."
		npm install -g ferret-scan
		;;
	secretlint)
		echo "Installing Secretlint..."
		npm install -g secretlint @secretlint/secretlint-rule-preset-recommend
		;;
	all)
		echo "Installing all security tools..."
		echo ""

		# OSV-Scanner
		if ! check_command osv-scanner; then
			echo -e "${CYAN}Installing OSV-Scanner...${NC}"
			if check_command brew; then
				brew install osv-scanner || true
			elif check_command go; then
				go install github.com/google/osv-scanner/cmd/osv-scanner@latest || true
			fi
		fi

		# Cisco Skill Scanner (requires Python >= 3.10)
		if ! check_command skill-scanner; then
			if check_python_for_skill_scanner; then
				echo -e "${CYAN}Installing Cisco Skill Scanner...${NC}"
				if check_command uv; then
					uv tool install cisco-ai-skill-scanner || true
				elif check_command pipx; then
					pipx install cisco-ai-skill-scanner || true
				else
					echo -e "${RED}Install uv or pipx first to install Cisco Skill Scanner in isolation.${NC}"
					return 1
				fi
			else
				echo -e "${YELLOW}Skipping Cisco Skill Scanner (Python >= 3.10 required)${NC}"
			fi
		fi

		# Ferret
		if ! check_command ferret; then
			echo -e "${CYAN}Installing Ferret...${NC}"
			npm install -g ferret-scan || true
		fi

		# Secretlint
		if ! check_command secretlint; then
			echo -e "${CYAN}Installing Secretlint...${NC}"
			npm install -g secretlint @secretlint/secretlint-rule-preset-recommend || true
		fi

		echo ""
		echo -e "${GREEN}Installation complete.${NC}"
		cmd_status
		;;
	*)
		echo -e "${RED}Unknown tool: ${tool}${NC}"
		echo "Valid tools: osv-scanner, skill-scanner, ferret, secretlint, all"
		return 1
		;;
	esac

	return 0
}

# Run Cisco skill-scanner against a target directory when installed.
# Prints: ok|warn|block|error|missing
_preinstall_run_skill_scanner() {
	local target="$1"
	if ! check_command skill-scanner; then
		printf 'missing\n'
		return 0
	fi
	if [[ ! -d "$target" ]]; then
		printf 'skipped\n'
		return 0
	fi
	local out="" blocking_count=0 total=0
	out=$(skill-scanner scan "$target" --format json 2>/dev/null) || {
		printf 'error\n'
		return 0
	}
	if [[ -z "$out" ]]; then
		printf 'ok\n'
		return 0
	fi
	total=$(printf '%s' "$out" | jq -r '.findings_count // (.findings | length) // 0' 2>/dev/null) || {
		printf 'error\n'
		return 0
	}
	blocking_count=$(printf '%s' "$out" | jq -r '[.findings[]? | select((.severity // "") | test("^(CRITICAL|HIGH)$"))] | length' 2>/dev/null) || blocking_count=0
	if [[ "$blocking_count" -gt 0 ]]; then
		printf 'block\n'
	elif [[ "$total" -gt 0 ]]; then
		printf 'warn\n'
	else
		printf 'ok\n'
	fi
	return 0
}

# Run read-only, byte-capped static pre-install vetting (GH#43404).
# Exit codes: 0=clean/warn, 2=block, 3=insufficient coverage.
cmd_preinstall() {
	local target="" json_output=false require_scanners=false suppressions=""
	local -a extra_args=()

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--json)
			json_output=true
			shift
			;;
		--require-scanners)
			require_scanners=true
			shift
			;;
		--suppressions)
			local next_arg="${2:-}"
			suppressions="$next_arg"
			shift 2
			;;
		--help | -h)
			cat <<'EOF'
Usage: security-helper.sh preinstall <target> [--json] [--require-scanners] [--suppressions FILE]

Run read-only, byte-capped static pre-install vetting on an untrusted local
repository, MCP server directory, skill, or package before installing it.
Exit codes: 0=clean/warn, 2=block, 3=insufficient (unknown is never clean).
EOF
			return 0
			;;
		-*)
			extra_args+=("$arg")
			shift
			;;
		*)
			if [[ -z "$target" ]]; then
				target="$arg"
			else
				extra_args+=("$arg")
			fi
			shift
			;;
		esac
	done

	if [[ -z "$target" ]]; then
		echo -e "${RED}Error: preinstall requires a <target> path${NC}" >&2
		return 1
	fi

	local checker="${SCRIPT_DIR}/preinstall-check.py"
	if [[ ! -f "$checker" ]]; then
		echo -e "${RED}Error: static checker not found at ${checker}${NC}" >&2
		return 3
	fi

	local -a py_args=("$checker")
	[[ "$json_output" == true ]] && py_args+=(--json)
	[[ -n "$suppressions" ]] && py_args+=(--suppressions "$suppressions")
	if [[ "$require_scanners" == true ]]; then
		local skill_status=""
		skill_status=$(_preinstall_run_skill_scanner "$target")
		py_args+=(--external-scanner "skill-scanner=${skill_status}")
	fi
	if [[ ${#extra_args[@]} -gt 0 ]]; then
		py_args+=("${extra_args[@]}")
	fi
	py_args+=("$target")

	local rc=0
	python3 "${py_args[@]}" || rc=$?
	return "$rc"
}

# Main entry point
main() {
	local command="${1:-help}"
	shift || true

	case "$command" in
	status)
		cmd_status "$@"
		;;
	credentials-lint)
		cmd_credentials_lint "$@"
		;;
	analyze)
		cmd_analyze "$@"
		;;
	history)
		cmd_history "$@"
		;;
	scan-deps | deps)
		cmd_scan_deps "$@"
		;;
	skill-scan | skills)
		cmd_skill_scan "$@"
		;;
	vt-scan | virustotal)
		cmd_vt_scan "$@"
		;;
	ferret | ai-config)
		cmd_ferret "$@"
		;;
	report)
		cmd_report "$@"
		;;
	install)
		cmd_install "$@"
		;;
	preinstall)
		cmd_preinstall "$@"
		;;
	scanners)
		"$SCRIPT_DIR/security-scanners-helper.sh" "$@"
		;;
	help | --help | -h)
		print_usage
		;;
	*)
		echo -e "${RED}Unknown command: ${command}${NC}"
		echo ""
		print_usage
		return 1
		;;
	esac
}

main "$@"
