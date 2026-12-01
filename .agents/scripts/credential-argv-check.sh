#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# credential-argv-check.sh — diff-scoped gate for credentials placed in curl argv
#
# Detects added shell lines that expand a secret into a curl header or user
# argument, where it is readable from the process list while the request runs:
#   -H "Authorization: Bearer $token"      -H "Authorization: Bearer ${token}"
#   curl_args+=(-H "Authorization: Bearer $token")
#   curl -u "$user:$secret" ...
#
# Safe forms are not flagged: header on stdin (printf ... | curl -H @-),
# curl config on stdin (curl -K -), and files under tests/.
#
# Opt-out for a justified line (a reason is required):
#   # aidevops:allow-argv-credential <reason>
#
# Usage:
#   credential-argv-check.sh --scan-files [--staged] [--diff-base <ref>] <file1> <file2> ...
#   credential-argv-check.sh --all          # inventory of current sites, exit 0
#   credential-argv-check.sh --fix-hint
#   credential-argv-check.sh --help
#   credential-argv-check.sh                # added lines of changed .sh files vs HEAD
#
# Exit codes:
#   0 — clean (or --all inventory)
#   1 — violations found
#   2 — usage error
#
# Design: only lines added relative to --diff-base are judged, so existing sites
# never block unrelated commits. The checker reads files and diffs only, never
# credential values.

set -uo pipefail

SCRIPT_NAME=$(basename "$0")

# Awk ERE fragments; bracket expressions avoid backslash handling in awk -v.
# Header/data patterns run against the lower-cased line.
readonly HEADER_RE='(-h|--header)[[:space:]]*["'"'"'][^"'"'"']*(authorization|api[-_]?key|auth[-_]?token|private-token|access[-_]?token)[^"'"'"']*:[^"'"'"']*[$]'
readonly DATA_RE='(-d|--data|--data-raw|--data-binary|--data-urlencode|-f|--form)[[:space:]]+["'"'"']?[^[:space:]"'"'"']*(api[-_]?key|token|secret|password|passwd)[^[:space:]"'"'"']*=[^[:space:]"'"'"']*[$]'
readonly USER_RE='(^|[[:space:]])(-u|--user)[[:space:]]+["'"'"']?[^[:space:]"'"'"']*:[$]'
readonly USER_RE2='(^|[[:space:]])(-u|--user)[[:space:]]+["'"'"']?[$][^[:space:]"'"'"']*:'
# Opt-out is honoured only inside a shell comment.
readonly OPTOUT_RE='(^|[[:space:]])#[[:space:]]*aidevops:allow-argv-credential'

STAGED=0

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
	sed -n '5,32p' "$0" | sed 's/^# \{0,1\}//'
	return 0
}

# _added_lines <base> <file> — print space-delimited added line numbers.
# Returns 1 when the diff cannot be obtained.
_added_lines() {
	local _base="$1"
	local _file="$2"
	local _diff
	local -a _flags=(-U0 --no-color)
	[[ "$STAGED" -eq 1 ]] && _flags+=(--cached)
	_diff=$(git diff "${_flags[@]}" "$_base" -- "$_file") || return 1
	printf '%s\n' "$_diff" | awk '
		/^@@ / {
			plus = $(2 + 1); sub(/^\+/, "", plus)
			n = split(plus, a, ",")
			start = a[1] + 0
			cnt = (n > 1) ? a[2] + 0 : 1
			for (i = 0; i < cnt; i++) printf "%d ", start + i
		}'
	return 0
}

_is_test_path() {
	local _file="$1"
	case "$_file" in
	tests/* | */tests/* | */test-*.sh | test-*.sh) return 0 ;;
	esac
	return 1
}

# _file_content <file> — print the judged content (index copy in staged mode).
_file_content() {
	local _file="$1"
	if [[ "$STAGED" -eq 1 ]]; then
		git show ":${_file}"
		return $?
	fi
	cat -- "$_file"
	return $?
}

# scan_file <file> [base] — print "file:line: message: <content>" findings.
# Returns 1 if any finding, 2 if the diff or content cannot be read, else 0.
scan_file() {
	local _file="$1"
	local _base="${2:-}"
	local _added="ALL"

	if [[ "$STAGED" -eq 0 && ! -f "$_file" ]]; then
		log "File not found: $_file"
		return 0
	fi
	if _is_test_path "$_file"; then
		return 0
	fi
	if [[ -n "$_base" ]]; then
		_added=$(_added_lines "$_base" "$_file") || {
			log "Cannot diff $_file against $_base"
			return 2
		}
		[[ -n "$_added" ]] || return 0
	fi

	local _content _out
	_content=$(_file_content "$_file") || {
		log "Cannot read $_file"
		return 2
	}
	_out=$(printf '%s\n' "$_content" | awk -v file="$_file" -v added=" ${_added} " \
		-v hdr_re="$HEADER_RE" -v data_re="$DATA_RE" \
		-v u_re="$USER_RE" -v u_re2="$USER_RE2" -v opt_re="$OPTOUT_RE" '
		{ lines[NR] = $0 }
		END {
			# Logical command id per physical line (backslash continuation).
			cmd = 0; cont = 0
			for (i = 1; i <= NR; i++) {
				if (!cont) { cmd++; ctx[cmd] = 0 }
				id[i] = cmd
				if (tolower(lines[i]) ~ /curl/) ctx[cmd] = 1
				cont = (lines[i] ~ /[\\][[:space:]]*$/) ? 1 : 0
			}
			for (i = 1; i <= NR; i++) {
				l = lines[i]
				if (l ~ /^[[:space:]]*#/) continue
				if (added != " ALL " && index(added, " " i " ") == 0) continue
				low = tolower(l)
				hit = 0
				# Arguments are matched individually: a stdin header
				# (-H @-) or -K - on the same line exempts nothing.
				if (low ~ hdr_re) hit = 1
				if (ctx[id[i]] && (low ~ data_re || l ~ u_re || l ~ u_re2)) hit = 1
				if (!hit) continue
				if (match(l, opt_re)) {
					reason = substr(l, RSTART + RLENGTH)
					gsub(/[[:space:]]/, "", reason)
					if (reason != "") continue
					sub(/^[[:space:]]+/, "", l)
					printf "%s:%d: allow-argv-credential marker needs a reason: %s\n", file, i, l
					continue
				}
				sub(/^[[:space:]]+/, "", l)
				printf "%s:%d: credential in curl argv: %s\n", file, i, l
			}
		}')

	if [[ -n "$_out" ]]; then
		printf '%s\n' "$_out"
		return 1
	fi
	return 0
}

_print_summary() {
	local _total="$1"
	local _files="$2"
	printf '\n--- Credential Argv Check ---\n'
	if [[ "$_total" -eq 0 ]]; then
		printf 'No violations found.\n'
	else
		printf 'Found %d violation(s) across %d file(s).\n' "$_total" "$_files"
		printf 'Pass the header on stdin instead; run %s --fix-hint\n' "$SCRIPT_NAME"
	fi
	return 0
}

# _scan_list <base> <file...> — scan files, print findings and summary.
_scan_list() {
	local _base="$1"
	shift
	local _total=0
	local _files=0
	local _file _output _count _rc _err=0

	for _file in "$@"; do
		case "$_file" in
		*.sh) ;;
		*) continue ;;
		esac
		_output=$(scan_file "$_file" "$_base")
		_rc=$?
		[[ "$_rc" -eq 2 ]] && _err=1
		if [[ -n "$_output" ]]; then
			printf '%s\n' "$_output"
			_count=$(printf '%s\n' "$_output" | wc -l | tr -d ' ')
			_total=$((_total + _count))
			_files=$((_files + 1))
		fi
	done

	_print_summary "$_total" "$_files"
	if [[ "$_err" -eq 1 ]]; then
		return 2
	fi
	if [[ "$_total" -gt 0 ]]; then
		return 1
	fi
	return 0
}

cmd_scan_files() {
	local -a _args=("$@")
	local _base=""
	if [[ "${_args[0]:-}" == "--staged" ]]; then
		STAGED=1
		_args=("${_args[@]:1}")
	fi
	if [[ "${_args[0]:-}" == "--diff-base" ]]; then
		[[ ${#_args[@]} -ge 2 ]] || die "--diff-base requires a ref"
		_base="${_args[1]}"
		_args=("${_args[@]:2}")
		git rev-parse --verify --quiet "${_base}^{commit}" >/dev/null || die "Unknown --diff-base ref: $_base"
	fi
	if [[ ${#_args[@]} -eq 0 ]]; then
		die "No files specified. Usage: $SCRIPT_NAME --scan-files [--staged] [--diff-base <ref>] <file1> ..."
	fi
	_scan_list "$_base" "${_args[@]}"
	return $?
}

# --all: inventory every current site under .agents/scripts/; always exit 0.
cmd_all() {
	local _root
	_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
	local _f _rel _out _total=0 _count
	while IFS= read -r _f; do
		[[ -n "$_f" ]] || continue
		_rel="${_f#"${_root}"/}"
		_out=$(scan_file "$_f" "" | sed "s#^${_f}:#${_rel}:#")
		if [[ -n "$_out" ]]; then
			printf '%s\n' "$_out"
			_count=$(printf '%s\n' "$_out" | wc -l | tr -d ' ')
			_total=$((_total + _count))
		fi
	done < <(find "${_root}/.agents/scripts" -name '*.sh' -type f 2>/dev/null | sort)
	printf '\n--- Credential Argv Inventory ---\n%d site(s) found.\n' "$_total"
	return 0
}

# Default: judge added lines of changed .sh files against HEAD.
cmd_default() {
	local -a _files=()
	local _f
	while IFS= read -r _f; do
		[[ -n "$_f" ]] && _files+=("$_f")
	done < <(git diff --name-only --diff-filter=AM HEAD -- '*.sh' 2>/dev/null)
	if [[ ${#_files[@]} -eq 0 ]]; then
		_print_summary 0 0
		return 0
	fi
	_scan_list "HEAD" "${_files[@]}"
	return $?
}

# shellcheck disable=SC2016 # single-quoted literals are intentional example patterns
cmd_fix_hint() {
	printf 'Credential in curl argv (visible in the process list while curl runs):\n\n'
	printf '  # BAD\n'
	printf '  curl -sS -H "Authorization: Bearer $token" "$url"\n\n' # aidevops:allow-argv-credential documentation of the anti-pattern
	printf '=== Fix — header on stdin ===\n\n'
	printf '  printf '"'"'Authorization: Bearer %%s\\n'"'"' "$token" | curl -sS -H @- "$url"\n\n'
	printf '=== Or curl config on stdin ===\n\n'
	printf '  printf '"'"'header = "Authorization: Bearer %%s"\\n'"'"' "$token" | curl -sS -K - "$url"\n\n'
	printf 'Reference: keyword-research-helper-webmaster.sh (stdin header pattern).\n'
	printf 'Justified exception: append  # aidevops:allow-argv-credential <reason>\n'
	return 0
}

main() {
	if [[ $# -eq 0 ]]; then
		cmd_default
		exit $?
	fi
	local _cmd="$1"
	shift
	case "$_cmd" in
	--scan-files) cmd_scan_files "$@" ;;
	--all | --scan-all) cmd_all ;;
	--fix-hint) cmd_fix_hint ;;
	-h | --help) usage ;;
	*) die "Unknown command: $_cmd. Use --help for usage." ;;
	esac
}

main "$@"
