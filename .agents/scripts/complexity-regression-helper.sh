#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# complexity-regression-helper.sh — CI regression gate for complexity metrics (t2159, t2171)
#
# Scans complexity violations at PR base and head, computes the set difference
# (new violations only), and emits a markdown report. Exits 1 only when the PR
# introduces NEW violations — not for total drift already present in the base.
#
# Supported metrics (--metric flag, default: function-complexity):
#
#   function-complexity  — shell functions >100 body lines.
#                          Key: (file, function_name); value: line count.
#                          (Originally t2159; back-compat default.)
#
#   nesting-depth        — shell files with max nesting depth >8.
#                          Key: (file, 'NEST'); value: max depth.
#                          (t2171; replaces pulse-simplification.sh proximity scanner.)
#
#   file-size            — non-README Markdown over 1000 lines at root, 500 elsewhere.
#                          Key: (file, 'SIZE'); value: line count.
#                          Per-repo exemptions for synced/record Markdown:
#                          .aidevops.json {"complexity":{"file_size_exclude":
#                          ["clients/*"]}} (root-relative shell-case globs).
#                          (t2171, GH#39490)
#
#   bash32-compat        — bash 4+ constructs in .sh files that break on macOS 3.2.
#                          Patterns: \t/\n escapes, associative arrays, namerefs,
#                          heredoc-inside-$().
#                          Key: (file, '<pattern>'); value: count per (file, pattern).
#                          (t2171; keying fixed in t2248 — was line-keyed, caused
#                          spurious regressions on line-shift edits.)
#
# Subcommands:
#   scan  <dir> [--output <file>] [--metric <name>]
#         Scan <dir> for violations of <metric>.
#         Output: one line per violation, tab-separated:
#           <relative-file>\t<identifier>\t<value>
#
#   diff  --base-file <scan-file> --head-file <scan-file>
#         [--output-md <file>] [--base-sha <sha>] [--head-sha <sha>]
#         [--metric <name>]
#         Compute the set difference and produce a markdown report.
#
#   check --base <sha> [--head <sha> | --working-tree] [--output-md <file>]
#         [--allow-increase] [--dry-run] [--metric <name>]
#         Full regression check. Main entry point. Changed files are read
#         from the object store into unregistered temp snapshots; no Git
#         worktree is created (GH#34905).
#
# Exit codes:
#   0 — no new violations (or --allow-increase / --dry-run)
#   1 — new violations detected
#   2 — invocation or environment error

set -uo pipefail

SCRIPT_NAME=$(basename "$0")
# shellcheck source=git-ref-snapshot-lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/git-ref-snapshot-lib.sh" || {
	printf '[%s] ERROR: cannot load git-ref-snapshot-lib.sh\n' "$SCRIPT_NAME" >&2
	exit 2
}
TMP_DIR=""
BASE_WORKTREE=""
HEAD_WORKTREE=""
COMPLEXITY_APPLICABLE_EXTENSIONS="sh py rb md"
COMPLEXITY_APPLICABLE_EXTENSION_REGEX="\\.(${COMPLEXITY_APPLICABLE_EXTENSIONS// /|})$"
# Newline-separated shell-case globs from .aidevops.json
# complexity.file_size_exclude (GH#39490); file-size metric only.
FILE_SIZE_EXCLUDES=""
FILE_SIZE_METRIC="file-size"

# Base/head snapshots are plain directories inside TMP_DIR with no Git
# worktree registration (GH#34905), so removing TMP_DIR is the whole cleanup.
cleanup() {
	if [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ]; then
		rm -rf "$TMP_DIR"
	fi
	return 0
}
trap cleanup EXIT
# Bash skips the EXIT trap when a fatal signal terminates it; exit explicitly
# so timeouts and interrupts still remove TMP_DIR.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# Create TMP_DIR or die: a failed mktemp must never yield root-relative paths.
_init_tmp_dir() {
	TMP_DIR=$(mktemp -d) && [ -n "$TMP_DIR" ] && [ -d "$TMP_DIR" ] ||
		die "cannot create temporary directory"
	return 0
}

log() {
	local _msg="$1"
	printf '[%s] %s\n' "$SCRIPT_NAME" "$_msg" >&2
	return 0
}

die() {
	local _msg="$1"
	printf '[%s] ERROR: %s\n' "$SCRIPT_NAME" "$_msg" >&2
	exit 2
}

usage() {
	sed -n '4,55p' "$0" | sed 's/^# \{0,1\}//'
	return 0
}

# ---------------------------------------------------------------------------
# _collect_files <dir> <extensions>
#
# Emit newline-separated ABSOLUTE paths of all tracked files under <dir> whose
# extension matches one of <extensions> (space-separated, e.g. "sh" or "sh py").
#
# Uses `git ls-files` against <dir> (must be a git worktree), mirroring the CI
# discovery in .agents/scripts/lint-file-discovery.sh — single source of truth
# for the _archive/ exclusion. Keeps this helper's counts in parity with the
# CI warning steps (nesting/file-size/bash32) so PR comments don't diverge
# from the non-blocking warnings that the pulse also consumes.
#
# Why not find: find includes untracked files (drafts, build artifacts) which
# the CI does not scan. Parity with CI requires git-based discovery.
# ---------------------------------------------------------------------------
_collect_files() {
	local _dir="$1"
	local _exts="$2"
	local _ext _pattern
	local _output=""

	# Primary path: git ls-files for CI parity with lint-file-discovery.sh.
	if git -C "$_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
		for _ext in $_exts; do
			_pattern="*.${_ext}"
			local _chunk
			_chunk=$(git -C "$_dir" ls-files "$_pattern" 2>/dev/null |
				grep -Ev '_archive/' || true)
			if [ -n "$_chunk" ]; then
				if [ -z "$_output" ]; then
					_output="$_chunk"
				else
					_output=$(printf '%s\n%s' "$_output" "$_chunk")
				fi
			fi
		done
		if [ -n "$_output" ]; then
			printf '%s\n' "$_output" | awk -v d="$_dir" 'NF{print d "/" $0}' | sort -u
			return 0
		fi
	fi

	# Fallback: find-based discovery for non-git dirs (test fixtures, ad-hoc
	# scans). Matches the same _archive/ exclusion.
	local _find_args=()
	for _ext in $_exts; do
		if [ "${#_find_args[@]}" -eq 0 ]; then
			_find_args+=(-name "*.${_ext}")
		else
			_find_args+=(-o -name "*.${_ext}")
		fi
	done

	find "$_dir" \( "${_find_args[@]}" \) \
		-not -path '*/_archive/*' \
		-not -path '*/.git/*' 2>/dev/null | sort -u
	return 0
}

# ---------------------------------------------------------------------------
# _filter_to_abs_paths <dir> <filter> <exts>
#
# Given a newline-separated list of relative paths in <filter> (as produced by
# `git diff --name-only`), emit the subset whose extension matches one of
# <exts> (space-separated, e.g. "sh" or "sh py") as absolute paths under
# <dir>. Paths that do not exist (e.g. new files absent in base worktree) are
# silently skipped — this is the correct behaviour for regression detection.
# Mirrors the _archive/ exclusion in _collect_files for CI parity.
#
# Used by diff-scoped scanning in _check_regression (t2827).
# ---------------------------------------------------------------------------
_filter_to_abs_paths() {
	local _dir="$1"
	local _filter="$2"
	local _exts="$3"

	local _output=""
	local _rel _abs _ext _match
	while IFS= read -r _rel; do
		[ -n "$_rel" ] || continue
		# Exclude _archive/ paths (parity with _collect_files)
		case "$_rel" in
		*/_archive/* | _archive/*) continue ;;
		esac
		# Extension check
		_match=0
		for _ext in $_exts; do
			case "$_rel" in
			*."$_ext") _match=1 ;;
			esac
		done
		[ "$_match" -eq 1 ] || continue
		# Resolve to absolute path and verify existence
		_abs="${_dir}/${_rel}"
		[ -f "$_abs" ] || continue
		if [ -z "$_output" ]; then
			_output="$_abs"
		else
			_output=$(printf '%s\n%s' "$_output" "$_abs")
		fi
	done <<<"$_filter"

	[ -n "$_output" ] && printf '%s\n' "$_output"
	return 0
}

applicable_extensions_markdown() {
	local _extension
	local _output=""
	for _extension in $COMPLEXITY_APPLICABLE_EXTENSIONS; do
		if [ -n "$_output" ]; then
			_output="${_output}/"
		fi
		_output="${_output}\`.${_extension}\`"
	done
	printf '%s' "$_output"
	return 0
}

# ---------------------------------------------------------------------------
# _open_result_file <out-file>  — truncate or point to stdout
# Writes the chosen path to stdout so callers can capture it.
# ---------------------------------------------------------------------------
_open_result_file() {
	local _out="$1"
	if [ -n "$_out" ]; then
		: >"$_out"
		printf '%s' "$_out"
	else
		printf '/dev/stdout'
	fi
	return 0
}

# ---------------------------------------------------------------------------
# scan_dir_function_complexity <dir> [<out-file>] [<files-filter>]
#
# Shell functions >100 body lines. Output: <file>\t<fname>\t<lines>.
# Identity key: (file, fname). Originally t2159.
#
# Optional <files-filter>: newline-separated relative paths from
# `git diff --name-only`; when non-empty, only those files are scanned
# (diff-scoped mode for pre-push speed, t2827). Full scan when omitted.
# ---------------------------------------------------------------------------
scan_dir_function_complexity() {
	local _dir="$1"
	local _out="${2:-}"
	local _files_filter="${3:-}"

	local _sh_files
	if [ -n "$_files_filter" ]; then
		_sh_files=$(_filter_to_abs_paths "$_dir" "$_files_filter" "sh")
	else
		_sh_files=$(_collect_files "$_dir" "sh")
	fi
	if [ -z "$_sh_files" ]; then
		[ -z "$_files_filter" ] && log "WARN: no .sh files found in $_dir"
		[ -n "$_out" ] && : >"$_out"
		return 0
	fi

	local _result_file
	_result_file=$(_open_result_file "$_out")

	local _file _rel_file _awk_result
	while IFS= read -r _file; do
		[ -n "$_file" ] || continue
		[ -f "$_file" ] || continue
		_rel_file="${_file#"${_dir}/"}"
		# Matches code-quality.yml:391-404 AWK.
		# Detects top-level functions of the form:  name() {
		# and closes on a bare } line.
		_awk_result=$(awk -v relfile="$_rel_file" '
			/^[a-zA-Z_][a-zA-Z0-9_]*\(\)[[:space:]]*\{/ {
				fname = $1
				sub(/\(\)/, "", fname)
				start = NR
				next
			}
			fname && /^\}$/ {
				lines = NR - start
				if (lines > 100) {
					printf "%s\t%s\t%d\n", relfile, fname, lines
				}
				fname = ""
			}
		' "$_file" 2>/dev/null || true)

		if [ -n "$_awk_result" ]; then
			printf '%s\n' "$_awk_result" >>"$_result_file"
		fi
	done <<<"$_sh_files"

	return 0
}

# ---------------------------------------------------------------------------
# scan_dir_nesting_depth <dir> [<out-file>] [<files-filter>]
#
# Shell files with per-function max nesting depth >8. Output: <file>\tNEST\t<depth>.
# Identity key: (file, 'NEST'). (t2171, rewritten GH#20105)
#
# Uses `scanners/nesting-depth.sh` (shfmt AST walker) for correct depth
# measurement with per-function reset and no false positives from elif chains,
# prose keywords, `done <<<`, or heredoc bodies. Falls back to AWK when shfmt
# is unavailable.
#
# Optional <files-filter>: newline-separated relative paths from
# `git diff --name-only`; when non-empty, only those files are scanned
# (diff-scoped mode for pre-push speed, t2827). Full scan when omitted.
# ---------------------------------------------------------------------------
scan_dir_nesting_depth() {
	local _dir="$1"
	local _out="${2:-}"
	local _files_filter="${3:-}"

	local _sh_files
	if [ -n "$_files_filter" ]; then
		_sh_files=$(_filter_to_abs_paths "$_dir" "$_files_filter" "sh")
	else
		_sh_files=$(_collect_files "$_dir" "sh")
	fi
	if [ -z "$_sh_files" ]; then
		[ -n "$_out" ] && : >"$_out"
		return 0
	fi

	local _result_file
	_result_file=$(_open_result_file "$_out")

	# Locate the scanner: same directory as this script, then PATH
	local _scanner=""
	local _script_dir
	_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
	if [ -x "${_script_dir}/scanners/nesting-depth.sh" ]; then
		_scanner="${_script_dir}/scanners/nesting-depth.sh"
	elif command -v nesting-depth.sh >/dev/null 2>&1; then
		_scanner="nesting-depth.sh"
	fi

	# Probe batch-stdin support: empty stdin returns exit 0 on a capable scanner
	local _has_batch=0
	if [ -n "$_scanner" ] && "$_scanner" --batch-stdin </dev/null >/dev/null 2>&1; then
		_has_batch=1
	fi

	if [ "$_has_batch" = "1" ]; then
		# Batch mode (GH#20128): pipe all paths at once; scanner uses parallel
		# background jobs internally, reducing whole-repo scan time ~75s → ~15s.
		# Output format: <abs-path>\t<depth>
		local _file _depth _rel_file
		while IFS=$'\t' read -r _file _depth; do
			[ -n "$_file" ] || continue
			[ -f "$_file" ] || continue
			_rel_file="${_file#"${_dir}/"}"
			if [ "${_depth:-0}" -gt 8 ] 2>/dev/null; then
				printf '%s\tNEST\t%s\n' "$_rel_file" "$_depth" >>"$_result_file"
			fi
		done < <(printf '%s\n' "$_sh_files" | "$_scanner" --batch-stdin 2>/dev/null)
	else
		# Serial fallback: per-file invocation (used when scanner is old or missing)
		local _file _rel_file _max_depth
		while IFS= read -r _file; do
			[ -n "$_file" ] || continue
			[ -f "$_file" ] || continue
			_rel_file="${_file#"${_dir}/"}"

			if [ -n "$_scanner" ]; then
				_max_depth=$("$_scanner" "$_file" 2>/dev/null) || _max_depth=0
			else
				# Inline AWK fallback when scanner script is missing
				_max_depth=$(awk '
					BEGIN { depth=0; max_depth=0 }
					/^[[:space:]]*#/ { next }
					/[[:space:]]*(if|for|while|until|case)[[:space:]]/ { depth++; if(depth>max_depth) max_depth=depth }
					/[[:space:]]*(fi|done|esac)[[:space:]]*$/ || /^[[:space:]]*(fi|done|esac)$/ { if(depth>0) depth-- }
					END { print max_depth }
				' "$_file" 2>/dev/null || echo 0)
			fi

			if [ "${_max_depth:-0}" -gt 8 ] 2>/dev/null; then
				printf '%s\tNEST\t%s\n' "$_rel_file" "$_max_depth" >>"$_result_file"
			fi
		done <<<"$_sh_files"
	fi

	return 0
}

# ---------------------------------------------------------------------------
# _load_file_size_excludes <root> [<base_sha>] [<head_sha>]
#
# Load .aidevops.json complexity.file_size_exclude into FILE_SIZE_EXCLUDES
# (GH#39490) so repos of synced records (email archives, transcripts, data
# snapshots) can exempt those paths from the Markdown file-size ratchet
# without bypassing the whole guard. Missing jq, file, key or valid JSON
# leaves the list empty, so the gate stays fail-closed.
#
# #aidevops:trust-boundary — with a base, a config tracked at that base is
# read from the base commit, and a config newly tracked by the change is
# ignored, so a push or PR cannot exempt its own new files; exclusions take
# effect only after they merge. An untracked config (the `aidevops init`
# default: gitignored) is operator-local and read from the working tree or,
# when a linked worktree has none, from the canonical checkout (GH#41420).
# ---------------------------------------------------------------------------
_load_file_size_excludes() {
	local _root="$1"
	local _base_sha="${2:-}"
	local _head_sha="${3:-}"
	local _json="" _source=".aidevops.json" _canonical_config=""
	FILE_SIZE_EXCLUDES=""
	[ -n "$_root" ] && [ -d "$_root" ] || return 0
	command -v jq >/dev/null 2>&1 || return 0

	if [ -n "$_base_sha" ] && git -C "$_root" cat-file -e "${_base_sha}:.aidevops.json" 2>/dev/null; then
		_json=$(git -C "$_root" show "${_base_sha}:.aidevops.json" 2>/dev/null) || _json=""
	elif [ -n "$_base_sha" ] && {
		git -C "$_root" ls-files --error-unmatch -- .aidevops.json >/dev/null 2>&1 ||
			{ [ -n "$_head_sha" ] && [ "$_head_sha" != "WORKTREE" ] &&
				git -C "$_root" cat-file -e "${_head_sha}:.aidevops.json" 2>/dev/null; }
	}; then
		log "file-size: .aidevops.json is newly tracked in this change; complexity.file_size_exclude applies after it merges"
		return 0
	elif [ -f "$_root/.aidevops.json" ]; then
		_json=$(<"$_root/.aidevops.json")
	elif _canonical_config=$(_canonical_untracked_project_config "$_root"); then
		_json=$(<"$_canonical_config") || _json=""
		_source="canonical .aidevops.json"
	fi
	[ -n "$_json" ] || return 0

	FILE_SIZE_EXCLUDES=$(printf '%s\n' "$_json" | jq -r '
		.complexity? | objects | .file_size_exclude? | arrays | .[] |
		strings | ltrimstr("./") | select(length > 0)' 2>/dev/null) || FILE_SIZE_EXCLUDES=""
	if [ -n "$FILE_SIZE_EXCLUDES" ]; then
		log "file-size: $(printf '%s\n' "$FILE_SIZE_EXCLUDES" | wc -l | tr -d ' ') exclude pattern(s) from ${_source} complexity.file_size_exclude"
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _canonical_untracked_project_config <root>
#
# Print the canonical checkout's .aidevops.json path when <root> is a linked
# worktree (GH#41420). `aidevops init` gitignores the file, so it lives only in
# the canonical checkout, the first `git worktree list` entry; the same lookup
# serves validator_timeout_seconds (GH#34502). Returns 1 unless that file is a
# regular, non-symlink file the canonical index does not track, so a tracked
# config keeps its base-commit handling above.
# ---------------------------------------------------------------------------
_canonical_untracked_project_config() {
	local _root="$1"
	local _record="" _canonical="" _root_real="" _config=""
	while IFS= read -r _record; do
		case "$_record" in
		"worktree "*)
			_canonical="${_record#worktree }"
			break
			;;
		esac
	done < <(git -c core.quotePath=false -C "$_root" worktree list --porcelain 2>/dev/null)
	[ -n "$_canonical" ] && [ -d "$_canonical" ] || return 1
	_root_real=$(cd "$_root" 2>/dev/null && pwd -P) || return 1
	_canonical=$(cd "$_canonical" 2>/dev/null && pwd -P) || return 1
	[ "$_root_real" != "$_canonical" ] || return 1
	_config="$_canonical/.aidevops.json"
	[ -f "$_config" ] && [ ! -L "$_config" ] || return 1
	if git -C "$_canonical" ls-files --error-unmatch -- .aidevops.json >/dev/null 2>&1; then
		return 1
	fi
	printf '%s\n' "$_config"
	return 0
}

# ---------------------------------------------------------------------------
# _file_size_excluded <rel-path>
#
# Return 0 when <rel-path> (root-relative) matches a FILE_SIZE_EXCLUDES glob.
# Patterns use shell `case` semantics, where `*` also crosses `/`, so
# `clients/*` and `clients/**` both cover every nested path under clients/.
# ---------------------------------------------------------------------------
_file_size_excluded() {
	local _rel="$1"
	local _pattern
	[ -n "$FILE_SIZE_EXCLUDES" ] || return 1
	while IFS= read -r _pattern; do
		[ -n "$_pattern" ] || continue
		# shellcheck disable=SC2254 # unquoted on purpose: the value is a glob
		case "$_rel" in
		$_pattern) return 0 ;;
		esac
	done <<<"$FILE_SIZE_EXCLUDES"
	return 1
}

# ---------------------------------------------------------------------------
# scan_dir_file_size <dir> [<out-file>] [<files-filter>]
#
# Markdown over 1000 lines at repository root, 500 elsewhere; README.md exempt;
# todo/done/ monthly task archives exempt (append-only records that are never
# edited or split, GH#41532/GH#41673); paths matching .aidevops.json
# complexity.file_size_exclude exempt. Code file
# length is intentionally not gated here; code scalability is covered by
# function-complexity and nesting-depth gates, which produce more actionable
# work than whole-file line counts for cohesive helper modules. Output:
# <file>\tSIZE\t<lines>. Identity key: (file, 'SIZE'). (t2171, GH#25993)
#
# Optional <files-filter>: newline-separated relative paths from
# `git diff --name-only`; when non-empty, only those files are scanned
# (diff-scoped mode for pre-push speed, t2827). Full scan when omitted.
# ---------------------------------------------------------------------------
scan_dir_file_size() {
	local _dir="$1"
	local _out="${2:-}"
	local _files_filter="${3:-}"

	local _files
	if [ -n "$_files_filter" ]; then
		_files=$(_filter_to_abs_paths "$_dir" "$_files_filter" "md")
	else
		_files=$(_collect_files "$_dir" "md")
	fi
	if [ -z "$_files" ]; then
		[ -n "$_out" ] && : >"$_out"
		return 0
	fi

	local _result_file
	_result_file=$(_open_result_file "$_out")

	local _file _rel_file _lc _limit
	while IFS= read -r _file; do
		[ -n "$_file" ] || continue
		[ -f "$_file" ] || continue
		_rel_file="${_file#"${_dir}/"}"
		case "$_rel_file" in
		README.md | */README.md) continue ;;
		todo/done/*.md | */todo/done/*.md) continue ;;
		esac
		_file_size_excluded "$_rel_file" && continue
		case "$_rel_file" in
		*/*) _limit=500 ;;
		*) _limit=1000 ;;
		esac
		_lc=$(wc -l <"$_file" 2>/dev/null | tr -d ' ')
		if [ "${_lc:-0}" -gt "$_limit" ] 2>/dev/null; then
			printf '%s\tSIZE\t%s\n' "$_rel_file" "$_lc" >>"$_result_file"
		fi
	done <<<"$_files"

	return 0
}

# ---------------------------------------------------------------------------
# scan_dir_bash32_compat <dir> [<out-file>] [<files-filter>]
#
# Shell files containing bash 4+ constructs that break on macOS /bin/bash 3.2.
# Patterns (match code-quality.yml:141-188):
#   - backslash-tn:        "\t" or "\n" in += or = string assignments
#   - assoc-array:         declare/local/typeset -A
#   - nameref:             declare/local -n
#   - heredoc-in-subshell: $(cat <<...)
#
# Output: <file>\t<pattern>\t<count>  (one row per unique file+pattern).
# Identity key: (file, '<pattern>'). Count is the number of matches per
# (file, pattern) — robust to line shifts, unlike the original line-keyed
# format (t2171 → t2248).
#
# Self-skip: linters-local.sh grep patterns contain the forbidden strings
# as search targets, not as bash code. This helper's own regex literals are
# also defused by escaping (Pattern 1's \\[tn] does not self-match, Pattern 4's
# \$\([[:space:]] doesn't line up with the source's escape form) but we skip
# this file explicitly as belt-and-braces against future edits that reformat
# the regex strings. See CodeRabbit review on PR #19592.
#
# Optional <files-filter>: newline-separated relative paths from
# `git diff --name-only`; when non-empty, only those files are scanned
# (diff-scoped mode for pre-push speed, t2827). Full scan when omitted.
# ---------------------------------------------------------------------------
scan_dir_bash32_compat() {
	local _dir="$1"
	local _out="${2:-}"
	local _files_filter="${3:-}"

	local _sh_files
	if [ -n "$_files_filter" ]; then
		_sh_files=$(_filter_to_abs_paths "$_dir" "$_files_filter" "sh")
	else
		_sh_files=$(_collect_files "$_dir" "sh")
	fi
	if [ -z "$_sh_files" ]; then
		[ -n "$_out" ] && : >"$_out"
		return 0
	fi

	local _result_file
	_result_file=$(_open_result_file "$_out")

	local _file _rel_file _basename _matches _count
	# Files whose source contains the forbidden-construct strings as search
	# targets or regex literals, not as executable code.
	local _self_skip_patterns="linters-local.sh complexity-regression-helper.sh complexity-scan-helper.sh"
	while IFS= read -r _file; do
		[ -n "$_file" ] || continue
		_basename=$(basename "$_file")
		case " $_self_skip_patterns " in
		*" $_basename "*) continue ;;
		esac
		[ -f "$_file" ] || continue
		_rel_file="${_file#"${_dir}/"}"

		# Pattern 1: \t / \n in += or = assignments (excluding comments + contextual words)
		_matches=$(grep -cE '\+="\\[tn]|="\\[tn]' "$_file" 2>/dev/null || true)
		# Subtract comment lines and contextual false positives from the raw count.
		# Re-run with line filtering to get the accurate count.
		_count=$(grep -nE '\+="\\[tn]|="\\[tn]' "$_file" 2>/dev/null |
			grep -vE '^[0-9]+:[[:space:]]*#' |
			grep -cvE 'awk|sed|printf|echo.*-e|python|f\.write|gsub|join|split|print |replace|coords|excerpt|delimiter|regex|pattern' ||
			true)
		if [ "$_count" -gt 0 ]; then
			printf '%s\tbackslash-tn\t%s\n' "$_rel_file" "$_count" >>"$_result_file"
		fi

		# Pattern 2: Associative arrays (bash 4.0+)
		_count=$(grep -nE '^[[:space:]]*(declare|local|typeset)[[:space:]]+-[a-zA-Z]*A[a-zA-Z]*[[:space:]]' "$_file" 2>/dev/null |
			grep -cvE '^[0-9]+:[[:space:]]*#' || true)
		if [ "$_count" -gt 0 ]; then
			printf '%s\tassoc-array\t%s\n' "$_rel_file" "$_count" >>"$_result_file"
		fi

		# Pattern 3: Namerefs (bash 4.3+)
		_count=$(grep -nE '^[[:space:]]*(declare|local)[[:space:]]+-[a-zA-Z]*n[a-zA-Z]*[[:space:]]' "$_file" 2>/dev/null |
			grep -cvE '^[0-9]+:[[:space:]]*#' || true)
		if [ "$_count" -gt 0 ]; then
			printf '%s\tnameref\t%s\n' "$_rel_file" "$_count" >>"$_result_file"
		fi

		# Pattern 4: Heredoc inside $() — breaks macOS /bin/bash 3.2 parser.
		# (GH#19252, t2171 regression gate.)
		# POSIX [[:space:]] instead of \s — \s is GNU-only and fails silently
		# on BSD grep (macOS default). CI runs GNU grep, but pre-push and
		# local runs need to produce the same results.
		_count=$(grep -nE '\$\([[:space:]]*cat[[:space:]]*<<' "$_file" 2>/dev/null |
			grep -cvE '^[0-9]+:[[:space:]]*#' || true)
		if [ "$_count" -gt 0 ]; then
			printf '%s\theredoc-in-subshell\t%s\n' "$_rel_file" "$_count" >>"$_result_file"
		fi
	done <<<"$_sh_files"

	return 0
}

# ---------------------------------------------------------------------------
# scan_dir <dir> [<output-file>] [<metric>] [<files-filter>]
#
# Dispatcher: routes to the metric-specific scanner. Default metric is
# function-complexity (back-compat with t2159).
#
# Optional <files-filter>: newline-separated relative paths from
# `git diff --name-only`; when non-empty, passed through to the scanner for
# diff-scoped scanning (t2827). Full scan when omitted (CI use case).
# ---------------------------------------------------------------------------
scan_dir() {
	local _dir="$1"
	local _out="${2:-}"
	local _metric="${3:-function-complexity}"
	local _files_filter="${4:-}"

	case "$_metric" in
	function-complexity) scan_dir_function_complexity "$_dir" "$_out" "$_files_filter" ;;
	nesting-depth) scan_dir_nesting_depth "$_dir" "$_out" "$_files_filter" ;;
	file-size) scan_dir_file_size "$_dir" "$_out" "$_files_filter" ;;
	bash32-compat) scan_dir_bash32_compat "$_dir" "$_out" "$_files_filter" ;;
	*) die "unknown metric: $_metric (valid: function-complexity, nesting-depth, file-size, bash32-compat)" ;;
	esac
	return 0
}

# ---------------------------------------------------------------------------
# metric_title <metric>  — human-readable label for reports/logs
# ---------------------------------------------------------------------------
metric_title() {
	local _metric="$1"
	case "$_metric" in
	function-complexity) printf 'Shell Function Complexity' ;;
	nesting-depth) printf 'Shell Nesting Depth' ;;
	file-size) printf 'File Size' ;;
	bash32-compat) printf 'Bash 3.2 Compatibility' ;;
	*) printf 'Complexity' ;;
	esac
	return 0
}

# ---------------------------------------------------------------------------
# metric_unit <metric>  — "violations" plus short subject (for report text)
# ---------------------------------------------------------------------------
metric_unit() {
	local _metric="$1"
	case "$_metric" in
	function-complexity) printf 'function(s) >100 lines' ;;
	nesting-depth) printf 'file(s) with nesting depth >8' ;;
	file-size) printf 'non-README Markdown file(s) >1000 lines at root / >500 elsewhere' ;;
	bash32-compat) printf 'bash 3.2-incompatible construct(s)' ;;
	*) printf 'violation(s)' ;;
	esac
	return 0
}

# ---------------------------------------------------------------------------
# metric_column_headers <metric>  — Markdown table headers for "new violations"
# Echoes a pipe-delimited header row the report can inject verbatim.
# ---------------------------------------------------------------------------
metric_column_headers() {
	local _metric="$1"
	case "$_metric" in
	function-complexity) printf '| File | Function | Lines |\n|---|---|---:|\n' ;;
	nesting-depth) printf '| File | Metric | Max Depth |\n|---|---|---:|\n' ;;
	file-size) printf '| File | Metric | Lines |\n|---|---|---:|\n' ;;
	bash32-compat) printf '| File | Pattern | New (+) |\n|---|---|---:|\n' ;;
	*) printf '| File | Key | Value |\n|---|---|---:|\n' ;;
	esac
	return 0
}

# ---------------------------------------------------------------------------
# violation_count <scan-file>  — count lines in a scan file
# ---------------------------------------------------------------------------
violation_count() {
	local _f="$1"
	if [ ! -s "$_f" ]; then
		printf '0'
		return 0
	fi
	wc -l <"$_f" | tr -d ' '
	return 0
}

# ---------------------------------------------------------------------------
# violation_count_summed <scan-file>  — sum of 3rd column (count field)
# Used for count-aggregated metrics (bash32-compat) where each row
# represents multiple violations: <file>\t<pattern>\t<count>.
# ---------------------------------------------------------------------------
violation_count_summed() {
	local _f="$1"
	if [ ! -s "$_f" ]; then
		printf '0'
		return 0
	fi
	awk -F '\t' '{sum+=$3} END{print sum+0}' "$_f"
	return 0
}

# ---------------------------------------------------------------------------
# compute_new_violations_counted <base-file> <head-file> <out-file>
#
# Count-based diff for metrics where value = count of occurrences per key.
# For each (file, pattern) in head, computes:
#   new = max(0, head_count - base_count)
# Writes rows with new > 0 to <out-file>.
# Output: <file>\t<pattern>\t<new_count>
# (t2248: replaces set-diff for bash32-compat metric.)
# ---------------------------------------------------------------------------
compute_new_violations_counted() {
	local _base="$1"
	local _head="$2"
	local _out="$3"
	: >"$_out"

	while IFS=$'\t' read -r _file _pattern _head_count; do
		[ -n "$_file" ] || continue
		local _base_count=0
		local _base_val
		_base_val=$(awk -F '\t' -v f="$_file" -v p="$_pattern" \
			'$1==f && $2==p {print $3; exit}' "$_base" 2>/dev/null || true)
		if [ -n "$_base_val" ]; then
			_base_count="$_base_val"
		fi
		local _new_count=$((_head_count - _base_count))
		if [ "$_new_count" -gt 0 ]; then
			printf '%s\t%s\t%s\n' "$_file" "$_pattern" "$_new_count" >>"$_out"
		fi
	done <"$_head"

	return 0
}

# ---------------------------------------------------------------------------
# compute_new_violations <base-file> <head-file> <out-file>
#
# Writes to <out-file> the violations in head that are NOT in base.
# Identity key: <relative-file>\t<function-name>  (ignores line count).
# ---------------------------------------------------------------------------
compute_new_violations() {
	local _base="$1"
	local _head="$2"
	local _out="$3"
	: >"$_out"

	# Build a set of "file\tname" keys from base.
	local _base_keys
	_base_keys=$(awk -F '\t' '{print $1"\t"$2}' "$_base" 2>/dev/null | sort -u || true)

	# For each head violation, check if its key exists in base.
	while IFS= read -r _line; do
		[ -n "$_line" ] || continue
		local _key
		_key=$(printf '%s' "$_line" | awk -F '\t' '{print $1"\t"$2}')
		# Here-string, not a pipe: grep -q exits on first match and pipefail would
		# report the writer's SIGPIPE as "not in base" (SC2337).
		if ! grep -qxF -- "$_key" <<<"$_base_keys"; then
			printf '%s\n' "$_line" >>"$_out"
		fi
	done <"$_head"

	return 0
}

# ---------------------------------------------------------------------------
# _bash32_grep_expr <pattern-name>
# Returns the grep -E expression for a bash32-compat pattern name.
# Used by write_report to enumerate current line numbers at report time.
# ---------------------------------------------------------------------------
_bash32_grep_expr() {
	local _p="$1"
	case "$_p" in
	backslash-tn) printf '%s' '\+="\\[tn]|="\\[tn]' ;;
	assoc-array) printf '%s' '^[[:space:]]*(declare|local|typeset)[[:space:]]+-[a-zA-Z]*A[a-zA-Z]*[[:space:]]' ;;
	nameref) printf '%s' '^[[:space:]]*(declare|local)[[:space:]]+-[a-zA-Z]*n[a-zA-Z]*[[:space:]]' ;;
	heredoc-in-subshell) printf '%s' '\$\([[:space:]]*cat[[:space:]]*<<' ;;
	*) printf '' ;;
	esac
	return 0
}

# ---------------------------------------------------------------------------
# _bash32_current_lines <head-dir> <rel-file> <pattern-name>
# Enumerates current line numbers of a bash32 pattern in the head tree.
# Returns comma-separated line numbers (e.g. "45,67,89").
# ---------------------------------------------------------------------------
_bash32_current_lines() {
	local _dir="$1"
	local _rel="$2"
	local _pat="$3"
	local _expr
	_expr=$(_bash32_grep_expr "$_pat")
	if [ -z "$_expr" ] || [ ! -f "${_dir}/${_rel}" ]; then
		printf ''
		return 0
	fi
	local _lines
	_lines=$(grep -nE "$_expr" "${_dir}/${_rel}" 2>/dev/null |
		grep -vE '^[0-9]+:[[:space:]]*#' |
		awk -F: '{printf "%s%s", (NR>1?",":""), $1}' || true)
	printf '%s' "$_lines"
	return 0
}

# ---------------------------------------------------------------------------
# write_report <new-count> <base-total> <head-total>
#              <new-violations-file> <base-sha> <head-sha> <out-md>
#              [<metric>] [<head-dir>]
#
# Produces a metric-aware markdown report. The marker comment at the end is
# metric-specific so the CI workflow can upsert the correct PR comment per
# metric without the four gates stomping on each other's reports.
#
# For bash32-compat: if <head-dir> is provided, enumerates current line
# numbers as context (not part of the diff key). (t2248)
# ---------------------------------------------------------------------------
write_report() {
	local _new_count="$1"
	local _base_total="$2"
	local _head_total="$3"
	local _new_file="$4"
	local _base_sha="$5"
	local _head_sha="$6"
	local _out="$7"
	local _metric="${8:-function-complexity}"
	local _head_dir="${9:-}"

	local _title _unit _headers
	_title=$(metric_title "$_metric")
	_unit=$(metric_unit "$_metric")
	_headers=$(metric_column_headers "$_metric")

	local _verdict
	if [ "$_new_count" -gt 0 ]; then
		_verdict="❌ **Regression** — this PR introduces $_new_count NEW ${_unit}."
	else
		_verdict="✅ **No regression** — no new ${_unit}."
	fi

	{
		printf '## %s Regression Gate\n\n' "$_title"
		printf '%s\n\n' "$_verdict"
		# shellcheck disable=SC2016
		printf '| Metric | Base (`%s`) | Head (`%s`) |\n' \
			"${_base_sha:0:7}" "${_head_sha:0:7}"
		printf '|---|---:|---:|\n'
		printf '| Total %s | %s | %s |\n\n' \
			"$_unit" "$_base_total" "$_head_total"

		if [ "$_new_count" -gt 0 ]; then
			printf '### New violations\n\n'
			printf '%s\n' "$_headers"
			while IFS=$'\t' read -r _col1 _col2 _col3; do
				[ -n "$_col1" ] || continue
				# shellcheck disable=SC2016
				printf '| `%s` | `%s` | %s |\n' "$_col1" "$_col2" "$_col3"
			done <"$_new_file"
			printf '\n'

			# For bash32-compat: enumerate current line numbers as context
			if [ "$_metric" = "bash32-compat" ] && [ -n "$_head_dir" ] && [ -d "$_head_dir" ]; then
				printf '<details>\n<summary>Current locations (reference only — not used for regression detection)</summary>\n\n'
				while IFS=$'\t' read -r _col1 _col2 _col3; do
					[ -n "$_col1" ] || continue
					local _lines
					_lines=$(_bash32_current_lines "$_head_dir" "$_col1" "$_col2")
					if [ -n "$_lines" ]; then
						# shellcheck disable=SC2016
						printf -- '- `%s` %s: lines %s\n' "$_col1" "$_col2" "$_lines"
					fi
				done <"$_new_file"
				printf '\n</details>\n\n'
			fi

			if [ "$_metric" = "$FILE_SIZE_METRIC" ]; then
				printf '> First make the whole document more concise without losing detail; split or bypass only if that is not enough.\n'
				printf '> Synced records (email archives, transcripts, data snapshots): exempt their paths with %s %s; a tracked config applies after it merges.\n' \
					"\`.aidevops.json\`" "\`complexity.file_size_exclude\`"
			fi
			# shellcheck disable=SC2016
			printf '> To override (with justification), add the `complexity-bump-ok` label to this PR\n'
			# shellcheck disable=SC2016
			printf '> and include a `## Complexity Bump Justification` section in the PR description.\n'
		fi

		# Metric-specific marker so the workflow can upsert independently per metric.
		printf '\n<!-- complexity-regression-gate:%s -->\n' "$_metric"
	} >"$_out"

	return 0
}

# ===========================================================================
# Subcommand: scan
# ===========================================================================
cmd_scan() {
	local _dir=""
	local _out=""
	local _metric="function-complexity"

	while [ $# -gt 0 ]; do
		case "$1" in
		--output)
			[ $# -ge 2 ] || die "missing value for --output"
			_out="$2"
			shift 2
			;;
		--metric)
			[ $# -ge 2 ] || die "missing value for --metric"
			_metric="$2"
			shift 2
			;;
		-h | --help)
			usage
			exit 0
			;;
		*)
			if [ -z "$_dir" ]; then
				_dir="$1"
				shift
			else
				die "unexpected argument: $1"
			fi
			;;
		esac
	done

	[ -n "$_dir" ] || die "scan: <dir> argument required"
	[ -d "$_dir" ] || die "scan: directory not found: $_dir"

	if [ "$_metric" = "$FILE_SIZE_METRIC" ]; then
		_load_file_size_excludes "$_dir"
	fi
	scan_dir "$_dir" "$_out" "$_metric"
	return 0
}

# ===========================================================================
# Subcommand: diff
# ===========================================================================
cmd_diff() {
	local _base_file=""
	local _head_file=""
	local _output_md=""
	local _base_sha="unknown"
	local _head_sha="unknown"
	local _metric="function-complexity"

	while [ $# -gt 0 ]; do
		case "$1" in
		--base-file)
			[ $# -ge 2 ] || die "missing value for --base-file"
			_base_file="$2"
			shift 2
			;;
		--head-file)
			[ $# -ge 2 ] || die "missing value for --head-file"
			_head_file="$2"
			shift 2
			;;
		--output-md)
			[ $# -ge 2 ] || die "missing value for --output-md"
			_output_md="$2"
			shift 2
			;;
		--base-sha)
			[ $# -ge 2 ] || die "missing value for --base-sha"
			_base_sha="$2"
			shift 2
			;;
		--head-sha)
			[ $# -ge 2 ] || die "missing value for --head-sha"
			_head_sha="$2"
			shift 2
			;;
		--metric)
			[ $# -ge 2 ] || die "missing value for --metric"
			_metric="$2"
			shift 2
			;;
		-h | --help)
			usage
			exit 0
			;;
		*) die "diff: unknown argument: $1" ;;
		esac
	done

	[ -n "$_base_file" ] || die "diff: --base-file is required"
	[ -n "$_head_file" ] || die "diff: --head-file is required"
	[ -f "$_base_file" ] || die "diff: base-file not found: $_base_file"
	[ -f "$_head_file" ] || die "diff: head-file not found: $_head_file"

	_init_tmp_dir
	local _new_file="$TMP_DIR/new-violations.tsv"

	local _new_count _base_total _head_total
	if [ "$_metric" = "bash32-compat" ]; then
		compute_new_violations_counted "$_base_file" "$_head_file" "$_new_file"
		_new_count=$(violation_count_summed "$_new_file")
		_base_total=$(violation_count_summed "$_base_file")
		_head_total=$(violation_count_summed "$_head_file")
	else
		compute_new_violations "$_base_file" "$_head_file" "$_new_file"
		_new_count=$(violation_count "$_new_file")
		_base_total=$(violation_count "$_base_file")
		_head_total=$(violation_count "$_head_file")
	fi

	log "[$_metric] base: $_base_total  head: $_head_total  new: $_new_count"

	if [ -n "$_output_md" ]; then
		write_report "$_new_count" "$_base_total" "$_head_total" \
			"$_new_file" "$_base_sha" "$_head_sha" "$_output_md" "$_metric"
		log "report written to $_output_md"
	fi

	if [ "$_new_count" -gt 0 ]; then
		printf 'NEW violations: %s\n' "$_new_count"
		exit 1
	fi

	printf 'No new violations\n'
	exit 0
}

# ---------------------------------------------------------------------------
# _check_dry_run <metric> — scan current tree, report total count, exit 0 always
# ---------------------------------------------------------------------------
_check_dry_run() {
	local _metric="${1:-function-complexity}"
	_init_tmp_dir
	local _head_scan="$TMP_DIR/head.tsv"
	log "[$_metric] dry-run: scanning current tree"
	scan_dir "." "$_head_scan" "$_metric"
	local _count _unit
	if [ "$_metric" = "bash32-compat" ]; then
		_count=$(violation_count_summed "$_head_scan")
	else
		_count=$(violation_count "$_head_scan")
	fi
	_unit=$(metric_unit "$_metric")
	printf 'Total violations (%s): %s\n' "$_unit" "$_count"
	if [ "$_count" -gt 0 ]; then
		printf '\nViolations:\n'
		cat "$_head_scan"
	fi
	exit 0
}

# ---------------------------------------------------------------------------
_log_file_size_remediation() {
	local _metric="$1"
	if [ "$_metric" = "$FILE_SIZE_METRIC" ]; then
		log "Markdown limits: root 1000 / elsewhere 500; README.md and todo/done/ archives exempt. First make the whole document more concise without losing detail; split or bypass only if that is not enough."
		log "Synced records (email archives, transcripts, data snapshots): exempt their paths with .aidevops.json {\"complexity\":{\"file_size_exclude\":[\"clients/*\"]}} instead of bypassing every push; a tracked config takes effect after it merges."
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _changed_applicable_paths <base_sha> <head_sha> <working_tree>
#
# Print applicable changed paths (root-relative, newline-separated). With
# <working_tree>=1, compare base with the working tree plus untracked files.
# Discovery is NUL-delimited (GH#34943), so names with non-ASCII, tabs,
# quotes or backslashes stay raw and match the extension filter and the
# literal pathspecs used for snapshots; newline names are reported, skipped.
# ---------------------------------------------------------------------------
_changed_applicable_paths() {
	local _base_sha="$1"
	local _head_sha="$2"
	local _working_tree="$3"
	if [ "$_working_tree" -eq 1 ]; then
		{
			git diff --name-only -z "$_base_sha" -- 2>/dev/null || true
			git ls-files -z --others --exclude-standard 2>/dev/null || true
		} | _nul_paths_to_lines | grep -E "$COMPLEXITY_APPLICABLE_EXTENSION_REGEX" | sort -u || true
	else
		git diff --name-only -z "$_base_sha" "$_head_sha" 2>/dev/null | _nul_paths_to_lines |
			grep -E "$COMPLEXITY_APPLICABLE_EXTENSION_REGEX" || true
	fi
	return 0
}

# ---------------------------------------------------------------------------
# _renamed_applicable_pairs <base_sha> <head_sha> <working_tree>
#
# Print "old<TAB>new" for each rename between base and head (or base and the
# working tree when <working_tree>=1) whose destination is applicable. Git's
# default -M similarity (50%) applies, so renamed-and-edited files keep their
# identity exactly like in-place edits. `git diff --name-only` reports only the
# destination of a rename; without this map the base snapshot has no file at
# that path and every existing violation in a moved file looks new (GH#36897).
# Paths containing a tab or newline cannot be represented in the TSV scan
# output and are skipped. An unstaged plain `mv` appears as delete+untracked
# and is not detected; `git mv` and committed renames are.
# ---------------------------------------------------------------------------
_renamed_applicable_pairs() {
	local _base_sha="$1"
	local _head_sha="$2"
	local _working_tree="$3"
	local _status _old _new
	local _nl='
'
	local _tab
	_tab=$(printf '\t')
	local -a _range=("$_base_sha")
	[ "$_working_tree" -eq 1 ] || _range+=("$_head_sha")

	while IFS= read -r -d '' _status; do
		IFS= read -r -d '' _old || break
		IFS= read -r -d '' _new || break
		case "$_status" in
		R*) ;;
		*) continue ;;
		esac
		case "${_old}${_new}" in
		*"$_nl"* | *"$_tab"*) continue ;;
		esac
		[[ "$_new" =~ $COMPLEXITY_APPLICABLE_EXTENSION_REGEX ]] || continue
		printf '%s\t%s\n' "$_old" "$_new"
	done < <(git diff -z -M --name-status --diff-filter=R "${_range[@]}" -- 2>/dev/null || true)
	return 0
}

# ---------------------------------------------------------------------------
# _remap_scan_paths <scan-file> <rename-map-file>
#
# Rewrite column 1 of <scan-file> from rename sources to destinations using
# <rename-map-file> ("old<TAB>new" rows) so base violations keep their identity
# after a move. Rename sources are deleted at head, so no path collides.
# ---------------------------------------------------------------------------
_remap_scan_paths() {
	local _scan="$1"
	local _map="$2"
	[ -s "$_scan" ] && [ -s "$_map" ] || return 0
	local _tmp="${_scan}.remap"
	awk -F '\t' -v OFS='\t' 'NR==FNR { m[$1]=$2; next } ($1 in m) { $1=m[$1] } { print }' \
		"$_map" "$_scan" >"$_tmp" || return 1
	mv "$_tmp" "$_scan" || return 1
	return 0
}

# ---------------------------------------------------------------------------
# _scan_base_with_renames <base_sha> <head_sha> <working_tree> <metric>
#                         <changed_source> <base_scan>
#
# Materialize and scan the base snapshot into <base_scan>, sets BASE_WORKTREE.
# Renamed files are scanned at their base path and remapped to the head path,
# so a move carries existing violations over instead of making them look new
# (GH#36897). Requires _init_tmp_dir.
# ---------------------------------------------------------------------------
_scan_base_with_renames() {
	local _base_sha="$1"
	local _head_sha="$2"
	local _working_tree="$3"
	local _metric="$4"
	local _changed_source="$5"
	local _base_scan="$6"
	local _rename_map="$TMP_DIR/renames.tsv"
	local _base_paths="$_changed_source"

	_renamed_applicable_pairs "$_base_sha" "$_head_sha" "$_working_tree" >"$_rename_map"
	if [ -s "$_rename_map" ]; then
		_base_paths=$({
			printf '%s\n' "$_changed_source"
			cut -f1 "$_rename_map"
		} | sort -u)
		log "[$_metric] $(wc -l <"$_rename_map" | tr -d ' ') renamed file(s) compared against their base path"
	fi

	BASE_WORKTREE="$TMP_DIR/base-snapshot"
	log "[$_metric] materializing changed files at base ${_base_sha:0:7}"
	if ! _materialize_ref_paths "$_base_sha" "$BASE_WORKTREE" "$_base_paths" 2>/dev/null; then
		die "failed to materialize base snapshot for $_base_sha"
	fi
	log "[$_metric] scanning base (${_base_sha:0:7})"
	scan_dir "$BASE_WORKTREE" "$_base_scan" "$_metric" "$_base_paths"
	_remap_scan_paths "$_base_scan" "$_rename_map" || die "failed to remap renamed base paths"
	return 0
}

# _check_regression <base_sha> <head_sha> <output_md> <allow_increase> [<metric>]
# Scan base+head via snapshots, compute diff, optionally write report.
# Exits 0 (no regression), 1 (regression), or 2 (error).
#
# Diff-scoped optimisation (t2827): computes applicable source and Markdown
# files changed between base and head and passes them to scan_dir so each worktree
# scan covers only those files instead of the full repo. This reduces
# wall-clock time from ~98s to <10s for a 2-file diff (949 .sh files → 2).
# If no applicable files changed, exits 0 immediately without creating worktrees.
# The `scan` subcommand (CI full-repo path) is unaffected.
# ---------------------------------------------------------------------------
_check_regression() {
	local _base_sha="$1"
	local _head_sha="$2"
	local _output_md="$3"
	local _allow_increase="$4"
	local _metric="${5:-function-complexity}"
	local _working_tree="${6:-0}"

	local _changed_source
	_changed_source=$(_changed_applicable_paths "$_base_sha" "$_head_sha" "$_working_tree")
	if [ -z "$_changed_source" ]; then
		log "[$_metric] no applicable changes between ${_base_sha:0:7}..${_head_sha:0:7} — skipping"
		# Write a clean "no applicable changes" report so any previously-posted
		# stale report (from a prior run with applicable changes that were later
		# reverted back to doc-only) is replaced via the CI upsert path.
		if [ -n "$_output_md" ]; then
			local _title_str _extensions_markdown
			_title_str=$(metric_title "$_metric")
			_extensions_markdown=$(applicable_extensions_markdown)
			{
				printf '## %s Regression Gate\n\n' "$_title_str"
				printf '✅ **No applicable changes** — no %s files changed in this PR.\n\n' "$_extensions_markdown"
				printf '<!-- complexity-regression-gate:%s -->\n' "$_metric"
			} >"$_output_md"
			log "[$_metric] wrote no-changes report to $_output_md"
		fi
		exit 0
	fi
	local _changed_count
	_changed_count=$(printf '%s\n' "$_changed_source" | wc -l | tr -d ' ')
	log "[$_metric] diff-scoped: ${_changed_count} applicable file(s) changed — scanning only those"

	_init_tmp_dir
	local _base_scan="$TMP_DIR/base.tsv"
	local _head_scan="$TMP_DIR/head.tsv"
	local _new_file="$TMP_DIR/new-violations.tsv"

	_scan_base_with_renames "$_base_sha" "$_head_sha" "$_working_tree" \
		"$_metric" "$_changed_source" "$_base_scan"

	if [ "$_working_tree" -eq 1 ]; then
		log "[$_metric] scanning current working tree"
		scan_dir "." "$_head_scan" "$_metric" "$_changed_source"
	else
		HEAD_WORKTREE="$TMP_DIR/head-snapshot"
		log "[$_metric] materializing changed files at head ${_head_sha:0:7}"
		if ! _materialize_ref_paths "$_head_sha" "$HEAD_WORKTREE" "$_changed_source" 2>/dev/null; then
			die "failed to materialize head snapshot for $_head_sha"
		fi
		log "[$_metric] scanning head (${_head_sha:0:7})"
		scan_dir "$HEAD_WORKTREE" "$_head_scan" "$_metric" "$_changed_source"
	fi

	local _new_count _base_total _head_total
	if [ "$_metric" = "bash32-compat" ]; then
		compute_new_violations_counted "$_base_scan" "$_head_scan" "$_new_file"
		_new_count=$(violation_count_summed "$_new_file")
		_base_total=$(violation_count_summed "$_base_scan")
		_head_total=$(violation_count_summed "$_head_scan")
	else
		compute_new_violations "$_base_scan" "$_head_scan" "$_new_file"
		_new_count=$(violation_count "$_new_file")
		_base_total=$(violation_count "$_base_scan")
		_head_total=$(violation_count "$_head_scan")
	fi

	log "[$_metric] base: $_base_total  head: $_head_total  new: $_new_count"

	if [ -n "$_output_md" ]; then
		write_report "$_new_count" "$_base_total" "$_head_total" \
			"$_new_file" "$_base_sha" "$_head_sha" "$_output_md" "$_metric" "$HEAD_WORKTREE"
		log "report written to $_output_md"
	fi

	if [ "$_new_count" -gt 0 ] && [ "$_allow_increase" -eq 0 ]; then
		log "[$_metric] REGRESSION: $_new_count new violation(s)"
		_log_file_size_remediation "$_metric"
		exit 1
	fi

	if [ "$_new_count" -gt 0 ]; then
		log "[$_metric] new violations detected but --allow-increase is set"
	else
		log "[$_metric] no new violations"
	fi
	exit 0
}

# ===========================================================================
# Subcommand: check
# ===========================================================================
cmd_check() {
	local _base=""
	local _head="HEAD"
	local _output_md=""
	local _allow_increase=0
	local _dry_run=0
	local _metric="function-complexity"
	local _working_tree=0

	while [ $# -gt 0 ]; do
		case "$1" in
		--base)
			[ $# -ge 2 ] || die "missing value for --base"
			_base="$2"
			shift 2
			;;
		--head)
			[ $# -ge 2 ] || die "missing value for --head"
			_head="$2"
			shift 2
			;;
		--output-md)
			[ $# -ge 2 ] || die "missing value for --output-md"
			_output_md="$2"
			shift 2
			;;
		--allow-increase)
			_allow_increase=1
			shift
			;;
		--dry-run)
			_dry_run=1
			shift
			;;
		--metric)
			[ $# -ge 2 ] || die "missing value for --metric"
			_metric="$2"
			shift 2
			;;
		--working-tree)
			_working_tree=1
			shift
			;;
		-h | --help)
			usage
			exit 0
			;;
		*) die "check: unknown argument: $1" ;;
		esac
	done

	local _root=""
	if [ "$_metric" = "$FILE_SIZE_METRIC" ]; then
		_root=$(git rev-parse --show-toplevel 2>/dev/null) || _root=""
	fi
	if [ "$_dry_run" -eq 1 ]; then
		[ -n "$_root" ] && _load_file_size_excludes "$_root"
		_check_dry_run "$_metric"
	fi

	[ -n "$_base" ] || die "check: --base <sha> is required (use --dry-run to scan current tree)"

	if ! git rev-parse --verify --quiet "${_base}^{commit}" >/dev/null; then
		die "check: base ref not found in repo: $_base"
	fi
	if [ "$_working_tree" -eq 0 ] && ! git rev-parse --verify --quiet "${_head}^{commit}" >/dev/null; then
		die "check: head ref not found in repo: $_head"
	fi

	local _base_sha _head_sha
	_base_sha=$(git rev-parse "$_base")
	if [ "$_working_tree" -eq 1 ]; then
		_head_sha="WORKTREE"
	else
		_head_sha=$(git rev-parse "$_head")
	fi

	if [ -n "$_root" ]; then
		_load_file_size_excludes "$_root" "$_base_sha" "$_head_sha"
	fi
	_check_regression "$_base_sha" "$_head_sha" "$_output_md" "$_allow_increase" "$_metric" "$_working_tree"
}

# ===========================================================================
# Dispatch
# ===========================================================================

[ $# -ge 1 ] || {
	usage
	exit 2
}

_SUBCOMMAND="$1"
shift

case "$_SUBCOMMAND" in
scan) cmd_scan "$@" ;;
diff) cmd_diff "$@" ;;
check) cmd_check "$@" ;;
-h | --help)
	usage
	exit 0
	;;
*) die "unknown subcommand: $_SUBCOMMAND (valid: scan, diff, check)" ;;
esac
