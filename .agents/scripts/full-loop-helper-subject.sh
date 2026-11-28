#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn

# Shared producer/consumer contract for reviewed squash subjects.
_full_loop_valid_squash_subject() {
	local subject="$1"
	local task_body=""
	local conventional_ere='^(feat|fix|docs|refactor|perf|test|chore|style|build|ci|security|plan)(\([^()[:cntrl:]]+\))?!?:[[:space:]]+[^[:space:]].*$'
	local task_ere='^(t[0-9]+|GH#[0-9]+):[[:space:]]+[^[:space:]].*$'
	if [[ "$subject" =~ $task_ere ]]; then
		task_body="${subject#*:}"
		# Strip the accepted whitespace separator before checking WIP bodies.
		task_body="${task_body#"${task_body%%[![:space:]]*}"}"
	fi
	if [[ "$subject" == *$'\n'* || "$subject" == *$'\r'* ||
		"$task_body" =~ ^[Ww][Ii][Pp][[:space:]:\(] ||
		! "$subject" =~ $conventional_ere && ! "$subject" =~ $task_ere ]]; then
		return 1
	fi
	return 0
}

# Invalid invented task IDs must never become squash subjects. Only replace the
# prefix: retain the description, and run the same validator on the result.
_full_loop_normalize_subject() {
	local subject="$1" issue="$2"
	if _full_loop_valid_squash_subject "$subject"; then
		printf '%s\n' "$subject"
		return 0
	fi
	if [[ "$subject" =~ ^t[0-9]+[[:alpha:]][[:alnum:]]*:[[:space:]]+ && "$issue" =~ ^[1-9][0-9]*$ ]]; then
		subject="GH#${issue}:${subject#*:}"
		if _full_loop_valid_squash_subject "$subject"; then
			printf '%s\n' "$subject"
			return 0
		fi
	fi
	return 1
}

# Shared wrapper and PATH-shim guard. A new issue has no issue number yet, so
# reject invented IDs there. PRs may use one explicit local issue reference;
# never borrow a worker's assigned issue (follow-up PRs can target another one).
_full_loop_prepare_create_title() {
	local kind="$1"
	shift
	_FULL_LOOP_CREATE_ARGS=("$@")
	local title="" body="" file="" line="" issue="" candidate="" normalized=""
	local title_index=-1 index=0 inline=0
	while [[ "$#" -gt 0 ]]; do
		local arg="$1"
		case "$arg" in
		--title | -t) title="${2:-}"; title_index=$((index + 1)); inline=0; shift; index=$((index + 1)) ;;
		--title=*) title="${arg#*=}"; title_index=$index; inline=1 ;;
		--body | -b) body="${2:-}"; shift; index=$((index + 1)) ;;
		--body=*) body="${arg#*=}" ;;
		--body-file | -F) file="${2:-}"; shift; index=$((index + 1)) ;;
		--body-file=*) file="${arg#*=}" ;;
		esac
		shift
		index=$((index + 1))
	done
	[[ "$title" =~ ^t[0-9]+[[:alpha:]][[:alnum:]]*: ]] || return 0
	if [[ "$kind" == "pr" ]]; then
		if [[ -n "$file" && "$file" != "-" && -f "$file" ]]; then
			body=$(<"$file")
		fi
		while IFS= read -r line; do
			# Deliberately exclude URLs, qualified refs and multi-ref lines.
			if [[ "$line" =~ ^([Rr]esolves|[Cc]loses|[Ff]ixes|[Ff]or|[Rr]ef)[[:space:]]+#([1-9][0-9]*)[[:space:].]*$ ]]; then
				candidate="${BASH_REMATCH[2]}"
				if [[ -n "$issue" && "$candidate" != "$issue" ]]; then
					issue="ambiguous"
					break
				fi
				issue="$candidate"
			elif [[ "$line" =~ ^[[:space:]]*([Rr]esolves|[Cc]loses|[Ff]ixes|[Ff]or|[Rr]ef)([[:space:]]|:) && "$line" == *"#"[1-9]* ]]; then
				# Unsupported reference-bearing line (e.g. multiple refs): ambiguous.
				issue="ambiguous"
				break
			fi
		done <<<"$body"
		if normalized=$(_full_loop_normalize_subject "$title" "$issue"); then
			printf 'Normalizing invented task prefix to GH#%s: for PR creation\n' "$issue" >&2
			[[ "$inline" -eq 0 ]] || normalized="--title=$normalized"
			_FULL_LOOP_CREATE_ARGS[title_index]="$normalized"
			return 0
		fi
	fi
	printf 'Rejecting letter-suffixed task ID; use GH#<n>: with the linked issue number (or omit the task prefix for a new issue)\n' >&2
	return 1
}
