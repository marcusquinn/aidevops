#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
#
# fixture-dependency-derive.sh — derive a fixture's copy set from the real
# `source` graph (t19516, GH#41328).
#
# Hand-maintained `cp "$REPO_ROOT/.agents/scripts/x.sh"` lists break silently
# when a script gains a sourced dependency (GH#41281, GH#41284: a new
# `launchd-domain-lib.sh` dependency broke two fixtures, each blocking a
# release import-check). This helper walks `source` / `.` statements and
# `# shellcheck source=` directives transitively from declared entry scripts
# and either prints or copies the closure.
#
# Usage:
#   fixture-dependency-derive.sh list --root <scripts-dir> <entry>...
#   fixture-dependency-derive.sh copy --root <scripts-dir> --dest <dir> <entry>...
#
# <entry> is a path relative to --root (for example `pulse-lifecycle-helper.sh`
# or `setup/modules/agent-runtime.sh`). `list` prints the closure (entries
# included), one root-relative path per line, sorted. `copy` copies each file
# to <dest>/<relative-path>, creating directories and preserving file modes.
#
# Recognised statements: `source`, `.`, and the retrying wrapper
# `_source_shared_module_with_retry` (shared-constants.sh).
#
# Resolution rules (deterministic, no shared state, no network):
#   - A literal path is resolved against the sourcing file's directory, then
#     against --root.
#   - A path with variable prefixes (`$SCRIPT_DIR/x.sh`, `${BASH_SOURCE[0]%/*}/
#     ../x.sh`) is resolved by its literal tail, same two bases.
#   - `# shellcheck source=<path>` directives are honoured the same way
#     (`/dev/null` is ignored).
#   - A statement whose literal tail names a script that exists nowhere under
#     --root is a hard failure naming the sourcing file:line and the missing
#     path, unless the statement is guarded by a -f/-r/-e test within the
#     two preceding lines (optional dependency: reported as a note only).
#   - A statement with no literal tail (`source "$module"`) cannot be resolved
#     statically: it is reported as a note. Declare such dependencies as extra
#     entries on the command line.
#
# --leaf <entry> copies an entry without following its sources, for a fixture
# that deliberately provides only part of a script's graph (state the reason at
# the call site). --quiet suppresses the dynamic/optional-dependency notes (errors still print).
#
# Exit codes: 0 ok | 1 missing dependency or copy failure | 2 usage error

set -uo pipefail

_FDD_ROOT=""
_FDD_VISITED=""
_FDD_CLOSURE=""
_FDD_LEAVES=$'\n'
_FDD_STATUS=0
_FDD_QUIET=0

_fdd_usage() {
	printf 'Usage: %s list|copy --root <scripts-dir> [--dest <dir>] [--quiet] [--leaf <entry>] <entry>...\n' "${0##*/}" >&2
	return 0
}

# Normalise a slash path: collapse "." and ".." segments, no filesystem access.
_fdd_normalize() {
	local path="$1"
	local -a out=()
	local seg=""
	local IFS='/'
	local -a parts=()
	read -r -a parts <<<"$path"
	for seg in ${parts[@]+"${parts[@]}"}; do
		case "$seg" in
		"" | ".") ;;
		"..")
			if [[ ${#out[@]} -gt 0 ]]; then
				unset "out[$((${#out[@]} - 1))]"
			fi
			;;
		*) out+=("$seg") ;;
		esac
	done
	local joined=""
	for seg in ${out[@]+"${out[@]}"}; do
		joined="${joined:+$joined/}$seg"
	done
	printf '%s' "$joined"
	return 0
}

# Resolve a literal tail to a root-relative file that exists. Prints it, or
# nothing when no candidate exists. Arguments: tail sourcing_dir_rel
_fdd_resolve_tail() {
	local tail="$1"
	local base_rel="$2"
	local candidate=""
	tail="${tail#/}"
	for candidate in "$(_fdd_normalize "${base_rel:+$base_rel/}$tail")" "$(_fdd_normalize "$tail")"; do
		[[ -n "$candidate" && -f "$_FDD_ROOT/$candidate" ]] || continue
		printf '%s' "$candidate"
		return 0
	done
	return 0
}

# Extract the literal tail of a source operand. Prints the tail (leading "/"
# when a variable prefix was stripped) or nothing when the operand is fully
# dynamic. Arguments: operand
_fdd_operand_tail() {
	local operand="$1"
	operand="${operand#\"}"
	operand="${operand%\"}"
	operand="${operand#\'}"
	operand="${operand%\'}"
	operand="${operand%;}"
	if [[ "$operand" != *'$'* ]]; then
		printf '%s' "$operand"
		return 0
	fi
	local tail=""
	# shellcheck disable=SC2016  # regex literal: `$` is matched, not expanded
	tail=$(printf '%s' "$operand" | sed -nE 's#^.*\$(\{[^}]*\}|[A-Za-z_][A-Za-z0-9_]*)(/[^$]*)$#\2#p')
	[[ "$tail" == *'*'* || "$tail" == *'"'* ]] && tail=""
	printf '%s' "$tail"
	return 0
}

# True when one of the two lines before $2 in file $1 tests for existence.
_fdd_is_guarded() {
	local file="$1"
	local line_no="$2"
	local start=$((line_no > 2 ? line_no - 2 : 1))
	local window=""
	window=$(sed -n "${start},${line_no}p" "$file")
	grep -qE '(-[frexs]|\[\[|\|\|)[[:space:]]' <<<"$window" && return 0
	return 1
}

# Emit "line<TAB>kind<TAB>operand" for every dependency statement in a file.
_fdd_statements() {
	local file="$1"
	awk '
		/^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+source=/ {
			op = $0
			sub(/^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+source=/, "", op)
			sub(/[[:space:]].*$/, "", op)
			printf "%d\tdirective\t%s\n", NR, op
			next
		}
		/^[[:space:]]*#/ { next }
		{
			if (match($0, /(^|[;&|(]|then|do|else)[[:space:]]*(source|\.|_source_shared_module_with_retry)[[:space:]]+[^[:space:]]+/)) {
				stmt = substr($0, RSTART, RLENGTH)
				sub(/^([;&|(]|then|do|else)?[[:space:]]*(source|\.|_source_shared_module_with_retry)[[:space:]]+/, "", stmt)
				printf "%d\tsource\t%s\n", NR, stmt
			}
		}
	' "$file"
	return 0
}

# Emit relative ESM imports (`from "./x.mjs"`, `import "./x.mjs"`) of a JS file
# in the same "line<TAB>kind<TAB>operand" shape. Bare package imports are not
# part of the copy set.
_fdd_js_statements() {
	local file="$1"
	awk '
		/^[[:space:]]*\/\// { next }
		{
			if (match($0, /(from|import)[[:space:]]*["\047]\.\.?\/[^"\047]+["\047]/)) {
				stmt = substr($0, RSTART, RLENGTH)
				sub(/^(from|import)[[:space:]]*["\047]/, "", stmt)
				sub(/["\047]$/, "", stmt)
				printf "%d\tsource\t%s\n", NR, stmt
			}
		}
	' "$file"
	return 0
}

# Walk one file; recurse into resolved dependencies.
_fdd_walk() {
	local rel="$1"
	case "$_FDD_VISITED" in
	*$'\n'"$rel"$'\n'*) return 0 ;;
	esac
	_FDD_VISITED="${_FDD_VISITED}${rel}"$'\n'

	# A declared leaf is copied but its own sources are deliberately not followed.
	case "$_FDD_LEAVES" in
	*$'\n'"$rel"$'\n'*) return 0 ;;
	esac

	local statements_fn="_fdd_statements"
	case "$rel" in
	*.sh | *.bash) ;;
	*.mjs | *.js | *.cjs) statements_fn="_fdd_js_statements" ;;
	*) return 0 ;;
	esac

	local base_rel=""
	[[ "$rel" == */* ]] && base_rel="${rel%/*}"
	local line_no="" kind="" operand="" tail="" resolved=""
	while IFS=$'\t' read -r line_no kind operand; do
		[[ -n "$operand" ]] || continue
		[[ "$operand" == "/dev/null" ]] && continue
		tail=$(_fdd_operand_tail "$operand")
		if [[ -z "$tail" ]]; then
			[[ "$kind" == "source" && "$_FDD_QUIET" -eq 0 ]] && printf 'fixture-dependency-derive: note: %s:%s sources a dynamic path (%s); declare it as an entry if the fixture needs it\n' "$rel" "$line_no" "$operand" >&2
			continue
		fi
		resolved=$(_fdd_resolve_tail "$tail" "$base_rel")
		if [[ -n "$resolved" ]]; then
			_fdd_walk "$resolved"
			continue
		fi
		# Only script-looking tails are dependencies; others (e.g. an env file) are not.
		case "$tail" in
		*.sh | *.bash | *.mjs | *.js | *.cjs) ;;
		*) continue ;;
		esac
		[[ "$kind" == "directive" ]] && continue
		if _fdd_is_guarded "$_FDD_ROOT/$rel" "$line_no"; then
			[[ "$_FDD_QUIET" -eq 0 ]] && printf 'fixture-dependency-derive: note: optional dependency %s (sourced at %s:%s) not found under %s\n' "$tail" "$rel" "$line_no" "$_FDD_ROOT" >&2
			continue
		fi
		printf 'fixture-dependency-derive: ERROR: missing dependency %s sourced at %s:%s (looked under %s)\n' "$tail" "$rel" "$line_no" "$_FDD_ROOT" >&2
		_FDD_STATUS=1
	done < <("$statements_fn" "$_FDD_ROOT/$rel")
	return 0
}

# Print the sorted closure of the given entries.
_fdd_closure() {
	local entry=""
	_FDD_VISITED=$'\n'
	for entry in "$@"; do
		entry=$(_fdd_normalize "$entry")
		if [[ ! -f "$_FDD_ROOT/$entry" ]]; then
			printf 'fixture-dependency-derive: ERROR: entry %s does not exist under %s\n' "$entry" "$_FDD_ROOT" >&2
			_FDD_STATUS=1
			continue
		fi
		_fdd_walk "$entry"
	done
	_FDD_CLOSURE=$(printf '%s' "$_FDD_VISITED" | sed '/^$/d' | LC_ALL=C sort -u)
	return 0
}

main() {
	local mode="${1:-}"
	shift || true
	local dest="" arg=""
	local -a entries=()
	local -a args=("$@")
	local idx=0
	while [[ "$idx" -lt "${#args[@]}" ]]; do
		arg="${args[$idx]}"
		idx=$((idx + 1))
		case "$arg" in
		--root | --dest)
			if [[ "$idx" -ge "${#args[@]}" ]]; then
				_fdd_usage
				return 2
			fi
			if [[ "$arg" == "--root" ]]; then
				_FDD_ROOT="${args[$idx]}"
			else
				dest="${args[$idx]}"
			fi
			idx=$((idx + 1))
			;;
		--leaf)
			if [[ "$idx" -ge "${#args[@]}" ]]; then
				_fdd_usage
				return 2
			fi
			entries+=("${args[$idx]}")
			_FDD_LEAVES="${_FDD_LEAVES}$(_fdd_normalize "${args[$idx]}")"$'\n'
			idx=$((idx + 1))
			;;
		--quiet)
			_FDD_QUIET=1
			;;
		-h | --help)
			_fdd_usage
			return 0
			;;
		*)
			entries+=("$arg")
			;;
		esac
	done

	if [[ ("$mode" != "list" && "$mode" != "copy") || -z "$_FDD_ROOT" || ${#entries[@]} -eq 0 ]]; then
		_fdd_usage
		return 2
	fi
	if [[ ! -d "$_FDD_ROOT" ]]; then
		printf 'fixture-dependency-derive: ERROR: --root %s is not a directory\n' "$_FDD_ROOT" >&2
		return 2
	fi
	_FDD_ROOT="${_FDD_ROOT%/}"

	# Not a command substitution: the walk records failures in _FDD_STATUS.
	_fdd_closure "${entries[@]}"
	local closure="$_FDD_CLOSURE"
	if [[ "$_FDD_STATUS" -ne 0 ]]; then
		return 1
	fi

	if [[ "$mode" == "list" ]]; then
		printf '%s\n' "$closure"
		return 0
	fi

	if [[ -z "$dest" ]]; then
		_fdd_usage
		return 2
	fi
	local rel=""
	while IFS= read -r rel; do
		[[ -n "$rel" ]] || continue
		mkdir -p "$dest/$(dirname "$rel")" || return 1
		if ! cp -p "$_FDD_ROOT/$rel" "$dest/$rel"; then
			printf 'fixture-dependency-derive: ERROR: failed to copy %s to %s\n' "$rel" "$dest" >&2
			return 1
		fi
	done <<<"$closure"
	return 0
}

main "$@"
exit $?
