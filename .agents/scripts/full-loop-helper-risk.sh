#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Runtime-risk and testing-evidence classification for full-loop PR bodies.

[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail
[[ -n "${_FULL_LOOP_RISK_LIB_LOADED:-}" ]] && return 0
_FULL_LOOP_RISK_LIB_LOADED=1
_full_loop_runtime_verified_marker="runtime-verified"
# GH#39558: declared when this runner cannot exercise a Critical/High change.
# The PR is published under hold-for-review and stays unmergeable until a
# verifier records runtime-verified evidence. Low/Medium risk refuses it
# (GH#39831): it is not a way to defer remaining task steps.
_full_loop_runtime_pending_marker="runtime-pending"
_full_loop_pending_diff_target="WORKTREE"
# Runtime-owned paths never enter product staging or prospective PR metadata.
_full_loop_runtime_paths=(".agents/loop-state" ".agents/.full-loop-cleanup-deferred")

# Normalize a caller-supplied risk level to the spelling used in PR bodies.
_normalize_runtime_risk() {
	local requested_risk="${1:-}"
	local normalized=""
	normalized=$(printf '%s' "$requested_risk" | tr '[:upper:]' '[:lower:]')
	case "$normalized" in
	critical) printf 'Critical\n' ;;
	high) printf 'High\n' ;;
	medium) printf 'Medium\n' ;;
	low) printf 'Low\n' ;;
	*)
		print_error "Invalid --risk-level '${requested_risk}'. Expected Critical, High, Medium, or Low."
		return 1
		;;
	esac
	return 0
}

# Normalize an explicit testing-evidence level to the spelling used in PR bodies.
_normalize_runtime_testing_level() {
	local requested_testing_level="${1:-}"
	local normalized=""
	normalized=$(printf '%s' "$requested_testing_level" | tr '[:upper:]' '[:lower:]')
	case "$normalized" in
	"$_full_loop_runtime_verified_marker" | "$_full_loop_runtime_pending_marker" | self-assessed)
		printf '%s\n' "$normalized"
		;;
	*)
		print_error "Invalid --testing-level '${requested_testing_level}'. Expected ${_full_loop_runtime_verified_marker}, ${_full_loop_runtime_pending_marker} or self-assessed."
		return 1
		;;
	esac
	return 0
}

# GH#40607: who may verify a runtime-pending PR. `worker-eligible` is an
# explicit author declaration that the verification plan needs only the
# repository, the local toolchain and read-only GitHub access; it is never
# inferred from --testing prose. Anything else stays `interactive`.
_full_loop_verifier_worker_eligible="worker-eligible"
_full_loop_verifier_interactive="interactive"

_normalize_runtime_verifier() {
	local requested_verifier="${1:-}"
	local normalized=""
	normalized=$(printf '%s' "$requested_verifier" | tr '[:upper:]' '[:lower:]')
	case "$normalized" in
	"$_full_loop_verifier_worker_eligible" | "$_full_loop_verifier_interactive")
		printf '%s\n' "$normalized"
		;;
	*)
		print_error "Invalid --runtime-verifier '${requested_verifier}'. Expected ${_full_loop_verifier_worker_eligible} or ${_full_loop_verifier_interactive}."
		return 1
		;;
	esac
	return 0
}

# Print the generated Verifier bullet for a runtime-pending body, or nothing
# for any other level. Critical risk is never worker-verifiable (GH#40607).
# Arguments: runtime_risk, testing_level, requested_verifier (optional)
_runtime_verifier_line() {
	local runtime_risk="$1"
	local testing_level="$2"
	local requested_verifier="${3:-}"
	local verifier="$_full_loop_verifier_interactive"
	[[ "$testing_level" == "$_full_loop_runtime_pending_marker" ]] || return 0
	if [[ -n "$requested_verifier" ]]; then
		verifier=$(_normalize_runtime_verifier "$requested_verifier") || return 1
	fi
	if [[ "$verifier" == "$_full_loop_verifier_worker_eligible" && "$runtime_risk" != "High" ]]; then
		print_error "--runtime-verifier ${_full_loop_verifier_worker_eligible} is only for High runtime risk; ${runtime_risk:-unclassified}-risk runtime verification stays ${_full_loop_verifier_interactive}. PR body generation blocked."
		return 1
	fi
	if [[ "$verifier" == "$_full_loop_verifier_worker_eligible" ]]; then
		printf -- '- **Verifier:** %s — the verification plan needs only the repository, the local toolchain and read-only GitHub access\n' "$verifier"
	else
		printf -- '- **Verifier:** %s — a person or interactive session verifies this head\n' "$verifier"
	fi
	return 0
}

# Reject invalid caller-supplied metadata before commit-and-pr mutates Git state.
# Empty values remain deferred because their defaults require the final diff.
_validate_explicit_pr_metadata() {
	local requested_risk="${1:-}"
	local requested_testing_level="${2:-}"
	local requested_verifier="${3:-}"

	if [[ -n "$requested_risk" ]]; then
		_normalize_runtime_risk "$requested_risk" >/dev/null || return 1
	fi
	if [[ -n "$requested_testing_level" ]]; then
		_normalize_runtime_testing_level "$requested_testing_level" >/dev/null || return 1
	fi
	if [[ -n "$requested_verifier" ]]; then
		_normalize_runtime_verifier "$requested_verifier" >/dev/null || return 1
	fi
	return 0
}

_runtime_risk_rank() {
	local runtime_risk="$1"
	case "$runtime_risk" in
	Critical) printf '4\n' ;;
	High) printf '3\n' ;;
	Medium) printf '2\n' ;;
	Low) printf '1\n' ;;
	*) return 1 ;;
	esac
	return 0
}

# App-test definitions in catalog repos (GH#38640): only the root-anchored
# blueprints/<app>/test.yml form. A global test.yml basename would also match
# test-environment config, and repo-declared globs would let a change downgrade
# its own risk, so neither is accepted here.
_runtime_path_is_app_test_definition() {
	local path="$1"
	local rest="${path#blueprints/}"
	[[ "$rest" != "$path" ]] || return 1
	case "$rest" in
	*/*/*) return 1 ;;
	?*/test.yml | ?*/test.yaml) return 0 ;;
	esac
	return 1
}

# Low-risk paths are the non-runtime categories listed in full-loop.md.
_runtime_path_is_low() {
	local path="$1"
	_runtime_path_is_app_test_definition "$path" && return 0
	case "$path" in
	*.md | *.mdx | *.rst | *.adoc | docs/*.txt | */docs/*.txt | README | README.* | */README | */README.* | CHANGELOG* | */CHANGELOG* | LICENSE | LICENSE.* | */LICENSE | */LICENSE.* | \
		*.d.ts | *.d.mts | *.d.cts | *.pyi | */tests/* | */test/* | */__tests__/* | \
		.github/* | .qlty/* | .shellcheckrc | */.shellcheckrc | .markdownlint* | */.markdownlint* | .yamllint* | */.yamllint* | \
		.eslintrc* | */.eslintrc* | eslint.config.* | */eslint.config.* | .prettierrc* | */.prettierrc* | prettier.config.* | */prettier.config.* | \
		.stylelintrc* | */.stylelintrc* | stylelint.config.* | */stylelint.config.* | biome.json | */biome.json | *linters*.conf | \
		.agents/prompts/* | .agents/configs/prompt-hook-candidates.conf | todo/*.json | todo/*.jsonl | */todo/*.json | */todo/*.jsonl | \
		context/keywords/*.toon | */context/keywords/*.toon | \
		*.tsv | *.csv)
		# Tabular data tables carry free prose (e.g. "2025 session"); not runtime.
		return 0
		;;
	esac
	# Generated report artifacts (report-render / design guidelines) are review
	# output, not runtime; checklist prose such as "no credentials" must not make
	# them Critical. Extension-limited so scripts placed under _reports/ stay runtime.
	case "$path" in
	_reports/*.html | _reports/*.pdf | _reports/*.png | _reports/*.svg | _reports/*.csv | \
		*/_reports/*.html | */_reports/*.pdf | */_reports/*.png | */_reports/*.svg | */_reports/*.csv)
		return 0
		;;
	esac
	# Basename-only forms: a directory or substring must not make runtime source Low.
	local base="${path##*/}"
	case "$base" in
	test-* | test_* | *_test.* | *.test.* | *.spec.* | *lint.config.* | *lint-staged.config.*)
		return 0
		;;
	esac
	return 1
}

_runtime_paths_are_low() {
	local files_changed="${1:-}"
	local path=""
	local saw_path=0
	while IFS= read -r path; do
		path="${path#"${path%%[![:space:]]*}"}"
		[[ -z "$path" ]] && continue
		saw_path=1
		if ! _runtime_path_is_low "$path"; then
			return 1
		fi
	done < <(printf '%s\n' "$files_changed" | tr ',' '\n')
	[[ "$saw_path" -eq 1 ]] && return 0
	return 1
}

# Print only runtime-relevant path names from the comma-separated PR file list.
# Low-only path names must not contribute policy keywords to a mixed diff.
_runtime_paths_keyword_context() {
	local files_changed="${1:-}"
	local path=""
	while IFS= read -r path; do
		path="${path#"${path%%[![:space:]]*}"}"
		[[ -z "$path" ]] && continue
		if ! _runtime_path_is_low "$path"; then
			printf '%s\n' "$path"
		fi
	done < <(printf '%s\n' "$files_changed" | tr ',' '\n')
	return 0
}

# Print diff hunks for the requested files without mutating the real index.
# WORKTREE includes tracked branch/index/worktree changes plus untracked files.
# Callers must pass a resolved merge base, not a moving upstream tree.
_runtime_diff_output() {
	local base_ref="$1"
	local diff_target="${2:-HEAD}"
	local files_changed="${3:-}"
	local path="" untracked="" diff_rc=0

	git rev-parse --verify "${base_ref}^{commit}" >/dev/null 2>&1 || return 1
	while IFS= read -r path; do
		path="${path#"${path%%[![:space:]]*}"}"
		[[ -z "$path" ]] && continue
		if [[ "$diff_target" == "$_full_loop_pending_diff_target" ]]; then
			git diff --unified=0 --no-color --no-ext-diff "$base_ref" -- "$path" 2>/dev/null || return 1
			untracked=$(git ls-files --others --exclude-standard -- "$path") || return 1
			if [[ "$untracked" == "$path" ]]; then
				diff_rc=0
				git diff --unified=0 --no-color --no-ext-diff --no-index \
					/dev/null "$path" 2>/dev/null || diff_rc=$?
				if [[ "$diff_rc" -ne 0 && "$diff_rc" -ne 1 ]]; then
					return "$diff_rc"
				fi
			fi
		else
			git diff --unified=0 --no-color --no-ext-diff \
				"$base_ref" "$diff_target" -- "$path" 2>/dev/null || return 1
		fi
	done < <(printf '%s\n' "$files_changed" | tr ',' '\n')
	return 0
}

# Print diff hunks only for runtime-relevant files. Documentation, tests,
# fixtures, and linter configuration remain evidence that the branch changed,
# but their prose must not raise the risk of unrelated runtime code.
_runtime_diff_keyword_context() {
	local base_ref="$1"
	local diff_target="${2:-HEAD}"
	local files_changed="${3:-}"
	local path=""
	while IFS= read -r path; do
		path="${path#"${path%%[![:space:]]*}"}"
		[[ -z "$path" ]] && continue
		if ! _runtime_path_is_low "$path"; then
			_runtime_diff_output "$base_ref" "$diff_target" "$path" || return 1
		fi
	done < <(printf '%s\n' "$files_changed" | tr ',' '\n')
	return 0
}

# Return success only when every changed content line is visibly a comment or
# whitespace. Ambiguous block-comment edits fail upward to Medium.
_runtime_diff_is_comments_only() {
	local base_ref="$1"
	local diff_target="${2:-HEAD}"
	local files_changed="${3:-}"
	local line="" content="" trimmed="" trailing="" current_path=""
	local block_kind="" c_block_end="*/" html_block_end="-->"
	local saw_change=0

	while IFS= read -r line; do
		case "$line" in
		"+++ b/"*)
			[[ -n "$block_kind" ]] && return 1
			current_path="${line#+++ b/}"
			continue
			;;
		"@@"*)
			[[ -n "$block_kind" ]] && return 1
			continue
			;;
		"+++ /dev/null" | "--- /dev/null" | "--- a/"* | "diff --git "* | "index "* | "new file mode "* | "deleted file mode "*) continue ;;
		+* | -*) ;;
		*) continue ;;
		esac

		saw_change=1
		content="${line:1}"
		trimmed="${content#"${content%%[![:space:]]*}"}"
		[[ -z "$trimmed" ]] && continue

		if [[ -n "$block_kind" ]]; then
			if [[ "$block_kind" == "c" && "$trimmed" == *"$c_block_end"* ]]; then
				trailing="${trimmed#*"$c_block_end"}"
				block_kind=""
			elif [[ "$block_kind" == "html" && "$trimmed" == *"$html_block_end"* ]]; then
				trailing="${trimmed#*"$html_block_end"}"
				block_kind=""
			else
				continue
			fi
			trailing="${trailing#"${trailing%%[![:space:]]*}"}"
			[[ -z "$trailing" ]] && continue
			return 1
		fi

		case "$trimmed" in
		\#!* | \#include* | \#define* | \#if* | \#elif* | \#else* | \#endif* | \#pragma* | \#error* | \#undef*) return 1 ;;
		\#* | //* | -- | --[[:space:]]*) continue ;;
		\;*)
			case "$current_path" in
			*.ini | *.cfg | *.conf) continue ;;
			esac
			return 1
			;;
		"/*"*)
			if [[ "$trimmed" == *"$c_block_end"* ]]; then
				trailing="${trimmed#*"$c_block_end"}"
				trailing="${trailing#"${trailing%%[![:space:]]*}"}"
				[[ -z "$trailing" ]] && continue
				return 1
			fi
			block_kind="c"
			;;
		"<!--"*)
			if [[ "$trimmed" == *"$html_block_end"* ]]; then
				trailing="${trimmed#*"$html_block_end"}"
				trailing="${trailing#"${trailing%%[![:space:]]*}"}"
				[[ -z "$trailing" ]] && continue
				return 1
			fi
			block_kind="html"
			;;
		*) return 1 ;;
		esac
	done < <(_runtime_diff_output "$base_ref" "$diff_target" "$files_changed")

	[[ "$saw_change" -eq 1 && -z "$block_kind" ]] && return 0
	return 1
}

_runtime_context_has_session_pattern() {
	local context="$1"
	if [[ "$context" =~ (^|[^[:alnum:]_])sessions?([^[:alnum:]_]|$) ]]; then
		return 0
	fi
	return 1
}

_runtime_context_has_non_session_critical_pattern() {
	local context="$1"
	if [[ "$context" =~ (^|[^[:alnum:]_])(payments?|billing|auth|authentication|authorization|credentials?|crypto|cryptograph(y|ic|ical)?)([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])data[[:space:]_/-]*delet(e|es|ed|ing|ion)([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])delet(e|es|ed|ing|ion)[[:space:]_/-]*data([^[:alnum:]_]|$) ]]; then
		return 0
	fi
	return 1
}

_runtime_context_has_critical_pattern() {
	local context="$1"
	_runtime_context_has_non_session_critical_pattern "$context" && return 0
	_runtime_context_has_session_pattern "$context" && return 0
	return 1
}

# Free-text PR prose (summary/title): the bare noun "session" is not a risk
# signal (GH#40564); count it only beside an executable session operation.
_runtime_prose_has_critical_pattern() {
	local prose="$1"
	_runtime_context_has_non_session_critical_pattern "$prose" && return 0
	# Operand must be "session" itself; cookie/token/store prose stays neutral.
	if [[ "$prose" =~ (^|[^[:alnum:]_])(create|destroy|delete|revoke|rotate|validate|refresh|expire|invalidate|set|clear)[[:space:]_/-]*sessions?([^[:alnum:]_]|$) ]] ||
		[[ "$prose" =~ (^|[^[:alnum:]_])sessions?[[:space:]_/-]*(create|destroy|delete|revoke|rotate|validate|refresh|expire|invalidate|set|clear|store|manager|handler|service)([^[:alnum:]_]|$) ]]; then
		return 0
	fi
	return 1
}

# Remove complete single-line string and regular-expression literals. If a
# literal is incomplete or ambiguous, return the original line so classification
# remains fail-closed. Regex literals are recognized only after an expression
# delimiter, which covers array/object/assignment forms without treating division
# or paths as literals.
_runtime_line_without_complete_literals() {
	local line="$1"
	local output="" mode="" character="" next_character=""
	local previous_significant="" escaped=0 index=0 length=${#line}
	while [[ "$index" -lt "$length" ]]; do
		character="${line:$index:1}"
		if [[ -n "$mode" ]]; then
			if [[ "$escaped" -eq 1 ]]; then
				escaped=0
				index=$((index + 1))
				continue
			fi
			if [[ "$character" == "\\" ]]; then
				escaped=1
				index=$((index + 1))
				continue
			fi
			case "$mode" in
			single) [[ "$character" == "'" ]] && mode="" ;;
			double) [[ "$character" == '"' ]] && mode="" ;;
			backtick) [[ "$character" == '`' ]] && mode="" ;;
			regex) [[ "$character" == "/" ]] && mode="" ;;
			esac
			index=$((index + 1))
			continue
		fi

		case "$character" in
		"'")
			# A quote between two letters is an apostrophe (it's, don't),
			# not a literal opener (GH#40896). Keeping it as plain text never
			# hides content, so classification stays fail-closed.
			if [[ "$index" -gt 0 && "${line:$((index - 1)):1}" == [[:alpha:]] &&
				"${line:$((index + 1)):1}" == [[:alpha:]] ]]; then
				output+="$character"
			else
				mode="single"
			fi
			;;
		'"') mode="double" ;;
		'`') mode="backtick" ;;
		"/")
			next_character="${line:$((index + 1)):1}"
			if [[ "$next_character" != "/" && "$next_character" != "*" ]]; then
				case "$previous_significant" in
				"" | "[" | "(" | "{" | "=" | "," | ":" | ";" | "!" | "?" | "&" | "|") mode="regex" ;;
				*) output+="$character" ;;
				esac
			else
				output+="$character"
			fi
			;;
		*) output+="$character" ;;
		esac
		if [[ -z "$mode" && ! "$character" =~ [[:space:]] ]]; then
			previous_significant="$character"
		fi
		index=$((index + 1))
	done

	if [[ -n "$mode" ]]; then
		printf '%s\n' "$line"
	else
		printf '%s\n' "$output"
	fi
	return 0
}

_runtime_context_has_session_operation_pattern() {
	local context="$1"
	if [[ "$context" =~ (^|[^[:alnum:]_])(create|destroy|delete|revoke|rotate|validate|refresh|expire|invalidate|set|clear)[[:space:]_/-]*(session|cookie|token|login|logout|store)([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])(session|cookie|token|login|logout)[[:space:]_/-]*(create|destroy|delete|revoke|rotate|validate|refresh|expire|invalidate|set|clear|store|manager|handler|service)([^[:alnum:]_]|$) ]]; then
		return 0
	fi
	return 1
}

# Raw diff hunks are untyped text. Preserve conservative matching for every
# critical category except the broad `session` noun; for that noun, ignore only
# complete literals that have no adjacent executable session operation.
_runtime_diff_has_critical_pattern() {
	local context="$1"
	local line="" content="" executable_context="" current_path=""
	while IFS= read -r line; do
		case "$line" in
		"diff --git "*)
			current_path=""
			continue
			;;
		"--- a/"*)
			# Deleted files end with "+++ /dev/null"; keep their source path.
			current_path="${line#--- a/}"
			continue
			;;
		"+++ b/"*)
			current_path="${line#+++ b/}"
			continue
			;;
		"+++ "* | "--- "* | "index "* | "@@"*) continue ;;
		+* | -*) content="${line:1}" ;;
		*) continue ;;
		esac
		if _runtime_path_is_message_catalog "$current_path" &&
			_runtime_json_line_is_catalog_prose "$content"; then
			continue
		fi
		_runtime_context_has_non_session_critical_pattern "$content" && return 0
		if _runtime_context_has_session_pattern "$content"; then
			executable_context=$(_runtime_line_without_complete_literals "$content") || return 0
			if _runtime_context_has_session_pattern "$executable_context" ||
				_runtime_context_has_session_operation_pattern "$executable_context"; then
				if _runtime_path_is_yaml "$current_path" &&
					_runtime_yaml_line_is_session_prose "$content"; then
					continue
				fi
				if _runtime_comment_line_is_session_prose "$current_path" "$content"; then
					continue
				fi
				return 0
			fi
		fi
	done <<<"$context"
	return 1
}

_runtime_path_is_yaml() {
	local path="$1"
	case "$path" in
	*.yml | *.yaml) return 0 ;;
	esac
	return 1
}

# YAML data files carry free prose in plain and block scalars (GH#40896). Apply
# the GH#40564 prose rule there: the bare noun "session" in a multi-word value is
# not a risk signal. Keys containing the noun, single-token values (ignoring a
# trailing comment), flow collections, member access or calls on it, and
# adjacent singular/plural operations stay Critical.
_runtime_yaml_line_is_session_prose() {
	local content="$1"
	local body="" key="" value=""
	local key_re='^(-[[:space:]]+)*([^:#[:space:]][^:#]*):([[:space:]]+(.*))?$'
	local item_re='^(-[[:space:]]+)*(.*)$'
	local member_re='(^|[^[:alnum:]_])sessions?[[:space:]]*(\.[[:alpha:]_]|\(|\[|->|::|=)'
	local accessor_re='(\.|\$|->|::)sessions?([^[:alnum:]_]|$)'
	body="${content#"${content%%[![:space:]]*}"}"
	if [[ "$body" =~ $key_re ]]; then
		key="${BASH_REMATCH[2]}"
		value="${BASH_REMATCH[4]}"
	elif [[ "$body" =~ $item_re ]]; then
		value="${BASH_REMATCH[2]}"
	fi
	_runtime_context_has_session_pattern "$key" && return 1
	_runtime_context_has_session_operation_pattern "$content" && return 1
	_runtime_prose_has_critical_pattern "$content" && return 1
	[[ "$content" =~ $member_re || "$content" =~ $accessor_re ]] && return 1
	case "$value" in
	"["* | "{"*) return 1 ;;
	\"* | \'*) ;;
	*) value="${value%%[[:space:]]#*}" ;;
	esac
	[[ "$value" =~ [^[:space:]][[:space:]]+[^[:space:]] ]] && return 0
	return 1
}

# Pure single-line code comments carry human prose, not executable logic
# (analogous to GH#40564 PR prose and GH#40896 YAML prose). When a comment line
# mentions the bare noun "session" in multi-word prose without non-session
# critical terms, session operations, or code member/accessor references, do not
# escalate the diff to Critical (GH#42606).
_runtime_comment_line_is_session_prose() {
	local current_path="$1"
	local content="$2"
	local trimmed="" comment_body=""
	local member_re='(^|[^[:alnum:]_])sessions?[[:space:]]*(\.[[:alpha:]_]|\(|\[|->|::|=)'
	local accessor_re='(\.|\$|->|::)sessions?([^[:alnum:]_]|$)'

	trimmed="${content#"${content%%[![:space:]]*}"}"
	case "$trimmed" in
	\#!* | \#include* | \#define* | \#if* | \#elif* | \#else* | \#endif* | \#pragma* | \#error* | \#undef*)
		return 1
		;;
	\#*)
		comment_body="${trimmed#\#}"
		;;
	//*)
		comment_body="${trimmed#//}"
		;;
	--[[:space:]]*)
		comment_body="${trimmed#--}"
		;;
	\;*)
		case "$current_path" in
		*.ini | *.cfg | *.conf) comment_body="${trimmed#\;}" ;;
		*) return 1 ;;
		esac
		;;
	*)
		return 1
		;;
	esac

	comment_body="${comment_body#"${comment_body%%[![:space:]]*}"}"
	_runtime_context_has_non_session_critical_pattern "$comment_body" && return 1
	_runtime_context_has_session_operation_pattern "$comment_body" && return 1
	_runtime_prose_has_critical_pattern "$comment_body" && return 1
	[[ "$comment_body" =~ $member_re || "$comment_body" =~ $accessor_re ]] && return 1
	[[ "$comment_body" =~ [^[:space:]][[:space:]]+[^[:space:]] ]] && return 0
	return 1
}

# Locale message catalogs (i18n/locales/translations JSON) hold user-facing copy.
# Not added to _runtime_path_is_low: keys can wire behaviour, so only complete
# `"key": "multi-word prose"` lines are relaxed (see the line helper below).
_runtime_path_is_message_catalog() {
	local path="$1"
	case "$path" in
	i18n/*.json | */i18n/*.json | locales/*.json | */locales/*.json | translations/*.json | */translations/*.json) return 0 ;;
	esac
	return 1
}

# A catalog line `"key": "multi-word string"[,]` is prose, not a risk signal, when
# the key itself carries no critical word. Keys are split on `_ . -` so
# `auth_token` and `payment.title` stay Critical. Non-string values, single-token
# values, objects and arrays stay fail-closed.
_runtime_json_line_is_catalog_prose() {
	local content="$1"
	local line_re='^[[:space:]]*"([^"\\]+)"[[:space:]]*:[[:space:]]*"(([^"\\]|\\.)*)"[[:space:]]*,?[[:space:]]*$'
	local key="" value=""
	[[ "$content" =~ $line_re ]] || return 1
	key="${BASH_REMATCH[1]}"
	value="${BASH_REMATCH[2]}"
	key="${key//[_.-]/ }"
	_runtime_context_has_critical_pattern "$key" && return 1
	[[ "$value" =~ [^[:space:]][[:space:]]+[^[:space:]] ]] && return 0
	return 1
}

_runtime_context_has_high_pattern() {
	local context="$1"
	if [[ "$context" =~ (^|[^[:alnum:]_])(websockets?|sse)([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])server[[:space:]_/-]*sent[[:space:]_/-]*events?([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])poll(ing)?[[:space:]_/-]*(loops?|intervals?)([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])state[[:space:]_/-]*machines?([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])form[[:space:]_/-]*handlers?([^[:alnum:]_]|$) ]] ||
		[[ "$context" =~ (^|[^[:alnum:]_])api[[:space:]_/-]*endpoints?([^[:alnum:]_]|$) ]]; then
		return 0
	fi
	return 1
}

_select_conservative_runtime_risk() {
	local detected_risk="$1"
	local requested_risk="${2:-}"
	local normalized="" detected_rank="" requested_rank=""
	if [[ -z "$requested_risk" ]]; then
		printf '%s\n' "$detected_risk"
		return 0
	fi

	normalized=$(_normalize_runtime_risk "$requested_risk") || return 1
	detected_rank=$(_runtime_risk_rank "$detected_risk") || return 1
	requested_rank=$(_runtime_risk_rank "$normalized") || return 1
	if [[ "$requested_rank" -gt "$detected_rank" ]]; then
		printf '%s\n' "$normalized"
	else
		printf '%s\n' "$detected_risk"
	fi
	return 0
}

# Derive the most conservative runtime-risk level supported by the supplied
# metadata and branch diff. Explicit levels can raise ambiguous classifications
# but cannot downgrade policy patterns. Unmatched runtime changes fail upward to
# Medium; policy-listed non-runtime and comment-only changes remain Low.
# Arguments: requested_risk, files_changed, summary_what, base_ref (optional),
#            diff_target (optional; HEAD or WORKTREE)
_derive_runtime_risk() {
	local requested_risk="${1:-}"
	local files_changed="${2:-}"
	local summary_what="${3:-}"
	local base_ref="${4:-}"
	local diff_target="${5:-HEAD}"
	local runtime_paths=""
	local context="${summary_what}"
	local diff_context=""
	local runtime_context=""
	local detected_risk="Medium"

	if _runtime_paths_are_low "$files_changed"; then
		detected_risk="Low"
	elif [[ -n "$base_ref" ]] &&
		_runtime_diff_is_comments_only "$base_ref" "$diff_target" "$files_changed"; then
		detected_risk="Low"
	else
		runtime_paths=$(_runtime_paths_keyword_context "$files_changed") || return 1
		runtime_context="${context} ${runtime_paths}"
		if [[ -n "$base_ref" ]]; then
			if ! diff_context=$(_runtime_diff_keyword_context "$base_ref" "$diff_target" "$files_changed"); then
				return 1
			fi
		fi
		runtime_context=$(printf '%s' "$runtime_context" | tr '[:upper:]' '[:lower:]')
		diff_context=$(printf '%s' "$diff_context" | tr '[:upper:]' '[:lower:]')
		local prose_lc="" paths_lc=""
		prose_lc=$(printf '%s' "$summary_what" | tr '[:upper:]' '[:lower:]')
		paths_lc=$(printf '%s' "$runtime_paths" | tr '[:upper:]' '[:lower:]')
		context="${runtime_context} ${diff_context}"
		if _runtime_prose_has_critical_pattern "$prose_lc" ||
			_runtime_context_has_critical_pattern "$paths_lc" ||
			_runtime_diff_has_critical_pattern "$diff_context"; then
			detected_risk="Critical"
		elif _runtime_context_has_high_pattern "$context"; then
			detected_risk="High"
		fi
	fi

	if ! _select_conservative_runtime_risk "$detected_risk" "$requested_risk"; then
		return 1
	fi
	return 0
}

_summary_declares_runtime_verified() {
	local summary_testing="${1:-}"
	local normalized=""
	normalized=$(printf '%s' "$summary_testing" | tr '[:upper:]' '[:lower:]')
	if [[ "$normalized" == *"not ${_full_loop_runtime_verified_marker}"* ]] ||
		[[ "$normalized" == *"not runtime verified"* ]] ||
		[[ "$normalized" == *"no ${_full_loop_runtime_verified_marker}"* ]] ||
		[[ "$normalized" == *"without ${_full_loop_runtime_verified_marker}"* ]]; then
		return 1
	fi
	[[ "$normalized" == *"$_full_loop_runtime_verified_marker"* ]] && return 0
	return 1
}

_runtime_evidence_is_substantive() {
	local summary_testing="${1:-}"
	local normalized="" detail=""
	normalized=$(printf '%s' "$summary_testing" | tr '[:upper:]' '[:lower:]')
	case "$normalized" in
	"" | none | n/a | na | self-assessed) return 1 ;;
	esac
	if [[ "$normalized" =~ ^no\ (runtime\ |additional\ )?evidence([[:space:][:punct:]]|$) ]] ||
		[[ "$normalized" == *"not ${_full_loop_runtime_verified_marker}"* ]] ||
		[[ "$normalized" == *"not runtime verified"* ]]; then
		return 1
	fi
	# Neither status marker is evidence on its own, in any spelling.
	detail=$(printf '%s' "$normalized" | tr -d '[:space:][:punct:]')
	detail="${detail//runtimeverified/}"
	detail="${detail//runtimepending/}"
	[[ -n "$detail" ]] && return 0
	return 1
}

# A runtime-pending reason naturally states what it is not ("not
# runtime-verified: no sandbox here; unit tests pass"). Drop that negated
# claim, then require the same substantive detail as verified evidence.
_runtime_pending_reason_is_substantive() {
	local summary_testing="${1:-}"
	local normalized=""
	normalized=$(printf '%s' "$summary_testing" | tr '[:upper:]' '[:lower:]')
	normalized="${normalized//not ${_full_loop_runtime_verified_marker}/}"
	normalized="${normalized//not runtime verified/}"
	_runtime_evidence_is_substantive "$normalized" && return 0
	return 1
}

# Resolve testing evidence and enforce the runtime gate. The literal evidence
# marker is machine-readable, while a non-empty detail prevents a bare marker
# from claiming runtime verification without any supporting evidence.
# Arguments: runtime_risk, requested_testing_level, summary_testing
_resolve_runtime_testing_level() {
	local runtime_risk="$1"
	local requested_testing_level="${2:-}"
	local summary_testing="${3:-}"
	local testing_level=""
	# Critical/High are the only levels whose merge requires runtime evidence.
	local requires_runtime=0
	case "$runtime_risk" in
	Critical | High) requires_runtime=1 ;;
	esac

	if [[ -n "$requested_testing_level" ]]; then
		testing_level=$(_normalize_runtime_testing_level "$requested_testing_level") || return 1
	elif _summary_declares_runtime_verified "$summary_testing"; then
		testing_level="$_full_loop_runtime_verified_marker"
	else
		testing_level="self-assessed"
	fi

	if [[ "$testing_level" == "$_full_loop_runtime_verified_marker" ]] && ! _runtime_evidence_is_substantive "$summary_testing"; then
		print_error "${_full_loop_runtime_verified_marker} requires non-empty testing evidence; PR body generation blocked."
		return 1
	fi
	if [[ "$testing_level" == "$_full_loop_runtime_pending_marker" ]] && ! _runtime_pending_reason_is_substantive "$summary_testing"; then
		print_error "${_full_loop_runtime_pending_marker} requires --testing \"<why this runner cannot exercise the change, and what was verified>\"; PR body generation blocked."
		return 1
	fi
	# GH#39831: the hold is a verifier route for Critical/High changes. At
	# Low/Medium risk it protects nothing and parked unfinished worker steps
	# behind a human.
	if [[ "$testing_level" == "$_full_loop_runtime_pending_marker" && "$requires_runtime" -eq 0 ]]; then
		print_error "${_full_loop_runtime_pending_marker} is only for Critical/High runtime risk; this ${runtime_risk:-unclassified}-risk PR merges on self-assessed evidence, so a hold would only park work for a human. PR body generation blocked."
		print_error "Task steps still to run (including steps that need this branch pushed): commit and run 'git push -u origin HEAD' without opening a PR, finish them on this branch, then run commit-and-pr with their evidence. Worker PRs always open non-draft, so a PR opened now could merge before those steps run."
		print_error "Steps this runner cannot run: end with the brief's terminal blocker instead of opening a held PR. Use --testing-level self-assessed only when the task's completion criteria are met; never close an issue over unfinished task work."
		return 1
	fi

	if [[ "$requires_runtime" -eq 1 ]] &&
		[[ "$testing_level" != "$_full_loop_runtime_verified_marker" && "$testing_level" != "$_full_loop_runtime_pending_marker" ]]; then
		print_error "${runtime_risk} runtime risk requires ${_full_loop_runtime_verified_marker} evidence; PR body generation blocked."
		print_error "Try an existing isolated runtime first: exercise the real command on success and rejection. Record what ran and what was isolated. Syntax, mocks of changed logic or a dry run alone are insufficient."
		print_error "No production access is granted. Keep the hold for any unverified requirement, including authentication, permissions or live integration."
		print_error "If this runner cannot exercise the change, rerun with --testing-level ${_full_loop_runtime_pending_marker} --testing \"<why, and what was verified>\": the PR opens under hold-for-review for a verifier. Never bypass commit-and-pr."
		return 1
	fi

	printf '%s\n' "$testing_level"
	return 0
}

# Parse the generated `## Runtime Testing` section of a PR body (stdin) into
# JSON {present, sections, risk, level, evidence, verifier}. One parser serves
# continued-PR inheritance and the merge-time recheck, so both read the format
# that _build_pr_body emits. `sections` > 1 means the metadata is ambiguous and
# consumers must fail closed. The body travels on stdin: it can exceed argv limits.
_runtime_testing_metadata_from_body() {
	python3 -c '
import json, re, sys
body = sys.stdin.read()
sections = len(re.findall(r"^## Runtime Testing[ \t]*$", body, re.M))
section = re.search(r"^## Runtime Testing\s*\n(.*?)(?=^## |\Z)", body, re.M | re.S)
text = section[1] if section else ""
text = re.split(r"^(?:Resolves|Fixes|Closes|For|Ref) #\d+\b|^<!-- aidevops:", text, maxsplit=1, flags=re.M)[0]
risk = re.search(r"^- \*\*Risk level:\*\*[ \t]+(.+)$", text, re.M)
# Any "- **" bullet ends the evidence: a hand-added "- **Notes:**" must not
# pass as evidence. _build_pr_body renders bold bullets inside evidence plainly.
# GH#40736: the level is one of the known names, then an em dash, colon, or a
# whitespace-preceded "-"/"--" (so "self-assessed-x" is not a level). Keep this
# separator rule identical to _verify_runtime_rewrite_body.
verification = re.search(r"^- \*\*Verification:\*\*[ \t]+((?i:runtime-verified|runtime-pending|self-assessed))(?:[ \t]*[—:]|\.(?=\s|\Z)|[ \t]+--?(?!-))[ \t]*(.*?)(?=^- \*\*|\Z)", text, re.M | re.S)
# GH#40607 #aidevops:trust-boundary: exactly one generated Verifier line
# classifies who may verify a runtime-pending body; a missing, repeated or
# unknown line reads as "" (interactive). Body text is only a claim: the
# headless verify-runtime gate re-derives risk from the verified head.
verifiers = re.findall(r"^- \*\*Verifier:\*\*[ \t]+([\w-]+)", text, re.M)
verifier = verifiers[0] if len(verifiers) == 1 and verifiers[0] in ("worker-eligible", "interactive") else ""
print(json.dumps({"present": bool(section), "sections": sections,
                  "risk": risk[1].strip() if risk else "",
                  "level": verification[1] if verification else "",
                  "evidence": verification[2].strip() if verification else "",
                  "verifier": verifier}))
'
	return $?
}

# GH#39558: merge-time recheck of the creation-time runtime gate, for bodies
# edited or written outside commit-and-pr. Prints the refusal reason and
# returns 1 when declared metadata is not merge-ready. A body without the
# generated section stays mergeable: other helpers create most such PRs, so a
# missing section is not evidence of risk.
# Arguments: metadata JSON from _runtime_testing_metadata_from_body
_runtime_testing_merge_refusal() {
	local metadata="$1"
	local runtime_waived="${2:-false}"
	local risk="" level="" evidence="" sections=""
	local remedy="a verifier with write access exercises the exact PR head, then runs full-loop-helper.sh verify-runtime <PR> --testing \"<evidence>\" from that checkout (GH#39639; it records ${_full_loop_runtime_verified_marker} evidence and lifts a runtime-only hold-for-review)"
	if ! risk=$(printf '%s' "$metadata" | jq -er '.risk | strings') ||
		! level=$(printf '%s' "$metadata" | jq -er '.level | strings') ||
		! evidence=$(printf '%s' "$metadata" | jq -er '.evidence | strings'); then
		printf 'runtime testing metadata is unreadable\n'
		return 1
	fi
	sections=$(printf '%s' "$metadata" | jq -r '.sections // 0')
	if [[ ! "$sections" =~ ^[0-9]+$ ]] || ((sections > 1)); then
		printf 'the body has %s Runtime Testing sections, so its metadata is ambiguous; keep only the generated section\n' "$sections"
		return 1
	fi
	risk=$(printf '%s' "$risk" | tr '[:upper:]' '[:lower:]')
	level=$(printf '%s' "$level" | tr '[:upper:]' '[:lower:]')
	# A present section must still parse: a malformed Risk or Verification
	# line would otherwise read as empty and skip the High/Critical refusal.
	if [[ "$(printf '%s' "$metadata" | jq -r '.present // false')" == "true" ]]; then
		case "${risk%%[^a-z]*}" in
		low | medium | high | critical) ;;
		*)
			printf 'the Runtime Testing section has no recognized risk level; restore "- **Risk level:** <Low|Medium|High|Critical>"\n'
			return 1
			;;
		esac
		case "$level" in
		"$_full_loop_runtime_verified_marker" | "$_full_loop_runtime_pending_marker" | self-assessed) ;;
		*)
			printf 'the Runtime Testing section has no recognized verification level; restore "- **Verification:** <level> — <evidence>"\n'
			return 1
			;;
		esac
	fi
	# GH#40444: only the interactive merge caller passes this after verifying
	# cryptographic approval. Malformed and ambiguous metadata still refuse.
	[[ "$runtime_waived" == true ]] && return 0
	if [[ "$level" == "$_full_loop_runtime_pending_marker" ]]; then
		printf 'runtime verification is pending (%s); %s\n' "$_full_loop_runtime_pending_marker" "$remedy"
		return 1
	fi
	case "$risk" in
	critical* | high*)
		if [[ "$level" != "$_full_loop_runtime_verified_marker" ]] || ! _runtime_evidence_is_substantive "$evidence"; then
			printf 'the body declares %s runtime risk without %s evidence; %s\n' \
				"${risk%% *}" "$_full_loop_runtime_verified_marker" "$remedy"
			return 1
		fi
		;;
	esac
	return 0
}

# GH#39558: true when a generated PR body declares runtime-pending evidence,
# so commit-and-pr applies the verified hold-for-review label. Ambiguous
# (multi-section) metadata also takes the hold: fail closed.
_pr_body_declares_runtime_pending() {
	local pr_body="$1"
	local metadata="" level="" sections=""
	metadata=$(printf '%s' "$pr_body" | _runtime_testing_metadata_from_body) || return 1
	level=$(printf '%s' "$metadata" | jq -r '.level // ""') || return 1
	sections=$(printf '%s' "$metadata" | jq -r '.sections // 0') || return 1
	[[ "$level" == "$_full_loop_runtime_pending_marker" ]] && return 0
	[[ "$sections" =~ ^[0-9]+$ ]] && ((sections > 1)) && return 0
	return 1
}

# GH#39558: free-text PR body inputs must not carry their own Runtime Testing
# heading, or the body would hold two sections and an example could stand in
# for the generated metadata. Arguments: any number of free-text fields.
_pr_body_inputs_reserve_runtime_section() {
	local field=""
	for field in "$@"; do
		# Here-string, not a pipe: grep -q exits on first match, and under
		# pipefail the writer's SIGPIPE would turn a match into a false miss.
		if grep -Eq '^##[[:space:]]+Runtime Testing[[:space:]]*$' <<<"$field"; then
			print_error "PR body inputs must not contain a '## Runtime Testing' heading: commit-and-pr generates that section from --risk-level/--testing-level/--testing. Remove the heading from --summary/--testing/--decisions."
			return 1
		fi
	done
	return 0
}

# Resolve branch ownership before comparing pending work. The remote tip may
# contain incoming changes that are not part of this PR. Reject missing or
# ambiguous ancestry rather than selecting an arbitrary merge base.
_pending_runtime_comparison_base() {
	local base_ref="$1"
	local comparison_base=""
	git rev-parse --verify "${base_ref}^{commit}" >/dev/null 2>&1 || return 1
	comparison_base=$(git merge-base --all "$base_ref" HEAD) || return 1
	[[ -n "$comparison_base" && "$comparison_base" != *$'\n'* ]] || return 1
	printf '%s\n' "$comparison_base"
	return 0
}

# Collect the complete prospective PR file list without staging pending files.
# Callers supply the resolved branch-owned comparison base, not the remote tip.
_pending_runtime_files_changed() {
	local base_ref="$1"
	local files_changed="" path=""
	local -a product_paths=(":/")
	for path in "${_full_loop_runtime_paths[@]}"; do
		product_paths+=(":(top,exclude,literal)${path}")
	done
	git rev-parse --verify "${base_ref}^{commit}" >/dev/null 2>&1 || return 1
	files_changed=$(
		{
			git diff --name-only "$base_ref" -- "${product_paths[@]}"
			git ls-files --others --exclude-standard -- "${product_paths[@]}"
		} | LC_ALL=C sort -u | tr '\n' ',' | sed 's/,$//; s/,/, /g'
	) || return 1
	printf '%s\n' "$files_changed"
	return 0
}

# Reject missing High/Critical runtime evidence before staging or committing.
# Final-diff validation still runs after validators/rebase to catch later drift.
_validate_pending_runtime_metadata() {
	local requested_risk="${1:-}"
	local requested_testing_level="${2:-}"
	local summary_testing="${3:-}"
	local summary_what="${4:-}"
	local base_ref="$5"
	local files_changed="" runtime_risk="" comparison_base=""

	comparison_base=$(_pending_runtime_comparison_base "$base_ref") || return 1
	files_changed=$(_pending_runtime_files_changed "$comparison_base") || return 1
	runtime_risk=$(_derive_runtime_risk "$requested_risk" "$files_changed" \
		"$summary_what" "$comparison_base" "$_full_loop_pending_diff_target") || return 1
	_resolve_runtime_testing_level "$runtime_risk" "$requested_testing_level" \
		"$summary_testing" >/dev/null || return 1
	return 0
}
