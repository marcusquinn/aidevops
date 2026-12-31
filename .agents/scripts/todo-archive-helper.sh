#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2026 Marcus Quinn
# =============================================================================
# todo-archive-helper.sh: monthly TODO.md done/declined archive (GH#41532)
# =============================================================================
# Moves completed ([x]) and declined ([-]) top-level task entries, with their
# indented children, out of TODO.md task sections (every "## " section except
# Routines and Format) into todo/done/YYYY-MM.md, bucketed by completion month.
# An entry with any open child row stays in place. Only months that have
# ended are archived, so a month file is written when its month closes; a late
# entry for a closed month is appended, never rewritten. Lines stay verbatim.
#
# TODO.md keeps one high-water comment so ID-allocation seeds that read only
# TODO.md (including from git refs) still see archived task IDs.
#
# Usage:
#   todo-archive-helper.sh status       [--repo PATH]
#   todo-archive-helper.sh archive      [--repo PATH] [--dry-run] [--before YYYY-MM]
#   todo-archive-helper.sh prune-briefs [--repo PATH] [--dry-run] [--days N]
#                                       [--open-issues FILE]
#   todo-archive-helper.sh corpus-paths [--repo PATH]
#   todo-archive-helper.sh verify-diff  --dir DIR
#
# Sourceable: readers call todo_task_corpus_paths, todo_task_corpus_from_tree
# and todo_archive_high_water without running main.
# =============================================================================

if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
	[[ -n "${_TODO_ARCHIVE_LIB_LOADED:-}" ]] && return 0
fi
_TODO_ARCHIVE_LIB_LOADED=1

TODO_ARCHIVE_DIR_REL="todo/done"
TODO_ARCHIVE_MARKER_TAG="todo-archive:"

# Print TODO.md, then each archive file, for grep-style readers. Archive files
# sort chronologically (YYYY-MM.md), then undated.md.
todo_task_corpus_paths() {
	local repo_path="${1:-.}"
	local archive_dir="${repo_path}/${TODO_ARCHIVE_DIR_REL}"
	local path=""

	[[ -f "${repo_path}/TODO.md" ]] && printf '%s\n' "${repo_path}/TODO.md"
	[[ -d "$archive_dir" ]] || return 0
	for path in "$archive_dir"/*.md; do
		[[ -f "$path" ]] && printf '%s\n' "$path"
	done
	return 0
}

# Print TODO.md plus archive content from a git tree: a ref such as HEAD or
# origin/main, or ":" for the index. Optional $2 is a repository path.
todo_task_corpus_from_tree() {
	local tree="$1"
	local repo_path="${2:-.}"
	local path=""
	local listing=""

	if [[ "$tree" == ":" ]]; then
		git -C "$repo_path" show ":TODO.md" 2>/dev/null || true
		listing=$(git -C "$repo_path" ls-files -- "$TODO_ARCHIVE_DIR_REL" 2>/dev/null || true)
	else
		git -C "$repo_path" show "${tree}:TODO.md" 2>/dev/null || true
		listing=$(git -C "$repo_path" ls-tree -r --name-only "$tree" -- "$TODO_ARCHIVE_DIR_REL" 2>/dev/null || true)
	fi
	while IFS= read -r path; do
		case "$path" in
		"$TODO_ARCHIVE_DIR_REL"/*.md)
			if [[ "$tree" == ":" ]]; then
				git -C "$repo_path" show ":${path}" 2>/dev/null || true
			else
				git -C "$repo_path" show "${tree}:${path}" 2>/dev/null || true
			fi
			;;
		esac
	done <<<"$listing"
	return 0
}

# Print the archived high-water task number recorded in TODO.md content, or 0.
todo_archive_high_water() {
	local content="$1"
	local value=""

	value=$(printf '%s\n' "$content" |
		sed -n 's/.*<!-- todo-archive: high-water=t\([0-9][0-9]*\).*/\1/p' |
		head -n 1)
	printf '%s\n' "${value:-0}"
	return 0
}

# awk program that splits TODO.md. Kept rows go to stdout; archived blocks go
# to <outdir>/<month>.chunk; counts and the high-water go to <outdir>/summary.
_todo_archive_awk_program() {
	cat <<'AWK'
function entry_month(line,   k, key) {
	for (k = 1; k <= nkeys; k++) {
		key = keys[k]
		if (match(line, "(^|[[:space:]])" key "[0-9][0-9][0-9][0-9]-[0-9][0-9]")) {
			return substr(line, RSTART + RLENGTH - 7, 7)
		}
	}
	return ""
}
function note_ids(line,   id) {
	if (match(line, /^[[:space:]]*- \[.\] t[0-9]+/)) {
		id = substr(line, RSTART, RLENGTH)
		sub(/^.*t/, "", id)
		if (id + 0 > high) high = id + 0
	}
}
function pending_decline(line,   ref) {
	if (line !~ /^[[:space:]]*- \[-\] / || !match(line, /ref:GH#[0-9]+/)) return 0
	ref = substr(line, RSTART + 7, RLENGTH - 7)
	return !(ref in closed)
}
function flush(   month, i, file) {
	if (block_n == 0) return
	month = entry_month(block[1])
	if (month == "") month = "undated"
	# A closed parent with an open child stays: the child is still live work.
	if (!block_open && (month == "undated" || month < cutoff)) {
		file = outdir "/" month ".chunk"
		for (i = 1; i <= block_n; i++) {
			print block[i] >> file
			note_ids(block[i])
		}
		close(file)
		counts[month]++
		moved++
	} else {
		for (i = 1; i <= block_n; i++) print block[i]
	}
	block_n = 0
	block_open = 0
}
function flush_blanks(   i) {
	for (i = 1; i <= blank_n; i++) print ""
	blank_n = 0
}
function opens_comment(line,   open_pos, close_pos, rest, p) {
	open_pos = 0
	rest = line
	while ((p = index(rest, "<!--")) > 0) {
		open_pos += p
		rest = substr(rest, p + 4)
		open_pos += 3
	}
	if (open_pos == 0) return 0
	close_pos = 0
	rest = line
	while ((p = index(rest, "-->")) > 0) {
		close_pos += p
		rest = substr(rest, p + 3)
		close_pos += 2
	}
	return open_pos > close_pos
}
BEGIN {
	while ((getline number < (outdir "/closed")) > 0) closed[number] = 1
	close(outdir "/closed")
	nkeys = split("completed: verified: declined: cancelled: logged:", keys, " ")
	archive_section = 0
	in_comment = 0
	in_fence = 0
	block_n = 0
	block_open = 0
	blank_n = 0
	moved = 0
	high = 0
	prior_high = 0
}
{
	line = $0
	if (in_comment) {
		flush(); flush_blanks()
		print line
		if (index(line, "-->") > 0 && !opens_comment(line)) in_comment = 0
		next
	}
	if (line ~ /^[[:space:]]*(```|~~~)/) {
		flush(); flush_blanks()
		in_fence = !in_fence
		print line
		next
	}
	if (in_fence) { print line; next }
	if (index(line, "<!-- todo-archive: high-water=t") > 0) {
		marker = line
		sub(/^.*high-water=t/, "", marker)
		sub(/[^0-9].*$/, "", marker)
		if (marker + 0 > prior_high) prior_high = marker + 0
		next
	}
	if (line ~ /^## /) {
		flush(); flush_blanks()
		heading = substr(line, 4)
		# Routine rows use [x] for "enabled"; Format holds examples.
		archive_section = (heading !~ /^(Routines|Format)([[:space:]]|$)/)
		print line
		next
	}
	if (line ~ /^[[:space:]]*$/) {
		if (block_n > 0) { blank_n++; next }
		flush_blanks()
		print line
		next
	}
	if (block_n > 0 && line ~ /^[[:space:]]+[^[:space:]]/ && !opens_comment(line)) {
		for (i = 1; i <= blank_n; i++) block[++block_n] = ""
		blank_n = 0
		block[++block_n] = line
		if (line ~ /^[[:space:]]*- \[[^xX-]\] / || pending_decline(line)) block_open = 1
		next
	}
	flush(); flush_blanks()
	if (opens_comment(line)) {
		in_comment = 1
		print line
		next
	}
	if (archive_section && line ~ /^- \[[xX-]\] (t[0-9]|GH#[0-9])/) {
		block_open = pending_decline(line)
		block[++block_n] = line
		next
	}
	print line
}
END {
	flush(); flush_blanks()
	summary = outdir "/summary"
	printf "moved %d\n", moved > summary
	printf "high %d\n", (high > prior_high ? high : prior_high) >> summary
	printf "prior_high %d\n", prior_high >> summary
	for (m in counts) printf "month %s %d\n", m, counts[m] >> summary
	close(summary)
}
AWK
	return 0
}

# Default cutoff: the current UTC month, so only ended months are archived.
_todo_archive_current_month() {
	date -u +%Y-%m
	return 0
}

# Insert the high-water marker after the first Done-style heading, else after a
# Declined heading, else at the end of the file.
_todo_archive_write_marker() {
	local kept_file="$1"
	local high="$2"
	local out_file="$3"
	local marker="<!-- ${TODO_ARCHIVE_MARKER_TAG} high-water=t${high}; older done/declined entries are in ${TODO_ARCHIVE_DIR_REL}/YYYY-MM.md (GH#41532) -->"

	# First pass picks the anchor heading; second pass writes the file.
	awk -v marker="$marker" '
		NR == FNR {
			if (anchor == "" && $0 ~ /^## (Done|Completed|Complete|Finished)([[:space:]]|$)/) anchor = $0
			if (fallback == "" && $0 ~ /^## Declined([[:space:]]|$)/) fallback = $0
			next
		}
		FNR == 1 { if (anchor == "") anchor = fallback; placed = 0 }
		{
			print
			if (!placed && anchor != "" && $0 == anchor) { print marker; placed = 1 }
		}
		END { if (!placed) print marker }
	' "$kept_file" "$kept_file" >"$out_file" || return 1
	return 0
}

# Append one month chunk to its archive file, creating the header on first use.
_todo_archive_append_chunk() {
	local chunk_file="$1"
	local target_file="$2"
	local month="$3"

	if [[ ! -f "$target_file" ]]; then
		{
			printf '%s\n\n' '<!-- markdownlint-disable-file -->'
			printf '# Archived tasks: %s\n\n' "$month"
			printf 'Completed and declined TODO.md entries moved here by %s (GH#41532).\n' "\`todo-archive-helper.sh\`"
			printf '%s\n\n' 'Lines are verbatim. Append-only: never edit or reorder existing lines.'
		} >"$target_file" || return 1
	elif [[ -n "$(tail -c 1 "$target_file")" ]]; then
		printf '\n' >>"$target_file" || return 1
	fi
	cat "$chunk_file" >>"$target_file" || return 1
	return 0
}

# Archive ended months. Prints TODO_ARCHIVE_* lines; exit 0 also when nothing moved.
# Close reconciliation reads only TODO.md. Missing evidence must keep the row
# (and its containing block) available for another close attempt.
_todo_archive_closed_declines() {
	local repo_path="$1" slug="${TODO_ARCHIVE_REPO_SLUG:-}" number="" state=""
	command -v gh >/dev/null 2>&1 || return 0
	if [[ -z "$slug" ]]; then
		slug=$(_todo_archive_origin_slug "$repo_path") || return 0
	fi
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 0
	while read -r number; do
		state=$(gh issue view "$number" --repo "$slug" --json state --jq .state 2>/dev/null) || continue
		if [[ "$state" == CLOSED ]]; then
			printf '%s\n' "$number" || return 1
		fi
	done < <(awk '/^[[:space:]]*- \[-\] / && match($0, /ref:GH#[0-9]+/) {
		n = substr($0, RSTART + 7, RLENGTH - 7)
		if (!seen[n]++) print n
	}' "${repo_path}/TODO.md")
	return 0
}

todo_archive_run() {
	local repo_path="$1"
	local dry_run="$2"
	local cutoff="$3"
	local todo_file="${repo_path}/TODO.md"
	local archive_dir="${repo_path}/${TODO_ARCHIVE_DIR_REL}"
	local work_dir=""
	local moved="0"
	local high="0"
	local month="" count="" key="" value="" chunk=""

	[[ -f "$todo_file" ]] || {
		printf 'TODO_ARCHIVE=skipped reason=no-todo repo=%s\n' "$repo_path"
		return 0
	}
	[[ "$cutoff" =~ ^[0-9]{4}-[0-9]{2}$ ]] || {
		printf 'todo-archive: --before must be YYYY-MM, got %s\n' "$cutoff" >&2
		return 1
	}
	work_dir=$(mktemp -d "${TMPDIR:-/tmp}/todo-archive.XXXXXX") || return 1

	if ! _todo_archive_closed_declines "$repo_path" >"${work_dir}/closed" ||
		! awk -v cutoff="$cutoff" -v outdir="$work_dir" \
		"$(_todo_archive_awk_program)" "$todo_file" >"${work_dir}/kept.md"; then
		rm -rf "$work_dir"
		printf 'todo-archive: failed to split %s\n' "$todo_file" >&2
		return 1
	fi
	while read -r key value count; do
		case "$key" in
		moved) moved="$value" ;;
		high) high="$value" ;;
		month) printf 'TODO_ARCHIVE_MONTH month=%s entries=%s\n' "$value" "$count" ;;
		esac
	done <"${work_dir}/summary"

	if [[ "$moved" == "0" ]]; then
		rm -rf "$work_dir"
		printf 'TODO_ARCHIVE=unchanged moved=0 cutoff=%s\n' "$cutoff"
		return 0
	fi
	if [[ "$dry_run" == "1" ]]; then
		rm -rf "$work_dir"
		printf 'TODO_ARCHIVE=dry-run moved=%s cutoff=%s high_water=t%s\n' "$moved" "$cutoff" "$high"
		return 0
	fi

	if ! _todo_archive_write_marker "${work_dir}/kept.md" "$high" "${work_dir}/TODO.md"; then
		rm -rf "$work_dir"
		return 1
	fi
	mkdir -p "$archive_dir" || {
		rm -rf "$work_dir"
		return 1
	}
	for chunk in "$work_dir"/*.chunk; do
		[[ -f "$chunk" ]] || continue
		month=$(basename "$chunk" .chunk)
		if ! _todo_archive_append_chunk "$chunk" "${archive_dir}/${month}.md" "$month"; then
			rm -rf "$work_dir"
			printf 'todo-archive: failed to append %s; TODO.md unchanged\n' "$month" >&2
			return 1
		fi
	done
	# Archive files are complete before TODO.md drops the rows, so a crash
	# leaves duplicated rows rather than lost ones.
	cat "${work_dir}/TODO.md" >"$todo_file" || {
		rm -rf "$work_dir"
		return 1
	}
	rm -rf "$work_dir"
	printf 'TODO_ARCHIVE=archived moved=%s cutoff=%s high_water=t%s dir=%s\n' \
		"$moved" "$cutoff" "$high" "$TODO_ARCHIVE_DIR_REL"
	return 0
}

# Portable "N days ago" in UTC (BSD and GNU date).
_todo_archive_days_ago() {
	local days="$1"
	date -u -v-"${days}"d +%Y-%m-%d 2>/dev/null ||
		date -u -d "${days} days ago" +%Y-%m-%d 2>/dev/null ||
		return 1
	return 0
}

_todo_archive_origin_slug() {
	local repo_path="$1"
	local slug=""
	local remote_url=""

	remote_url=$(git -C "$repo_path" remote get-url origin 2>/dev/null) || return 1
	slug=$(printf '%s\n' "$remote_url" | sed -E 's#^(git@|ssh://git@|https://)github\.com[:/]##; s#\.git$##')
	[[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
	printf '%s\n' "$slug"
	return 0
}

# Print open issue numbers, one per line, or fail so pruning stays fail-closed.
_todo_archive_open_issues() {
	local repo_path="$1" slug=""
	command -v gh >/dev/null 2>&1 || return 1
	slug=$(_todo_archive_origin_slug "$repo_path") || return 1
	gh issue list --repo "$slug" --state open --limit 10000 --json number --jq '.[].number' || return 1
	return 0
}

# Delete todo/tasks/<id>-brief.md for archived tasks completed before the cutoff
# whose issue is not open and that no TODO.md line still references.
todo_archive_prune_briefs() {
	local repo_path="$1"
	local dry_run="$2"
	local days="$3"
	local open_issues_file="$4"
	local tasks_dir="${repo_path}/todo/tasks"
	local archive_dir="${repo_path}/${TODO_ARCHIVE_DIR_REL}"
	local cutoff_date=""
	local work_dir=""
	local task_id="" issue="" pruned="0" kept_open="0" kept_ref="0"

	[[ -d "$tasks_dir" && -d "$archive_dir" ]] || {
		printf 'TODO_ARCHIVE_PRUNE=skipped reason=no-archive-or-briefs\n'
		return 0
	}
	cutoff_date=$(_todo_archive_days_ago "$days") || {
		printf 'todo-archive: cannot compute the %s-day cutoff date\n' "$days" >&2
		return 1
	}
	work_dir=$(mktemp -d "${TMPDIR:-/tmp}/todo-archive-prune.XXXXXX") || return 1

	if [[ -n "$open_issues_file" ]]; then
		cp "$open_issues_file" "${work_dir}/open" || {
			rm -rf "$work_dir"
			return 1
		}
	elif ! _todo_archive_open_issues "$repo_path" >"${work_dir}/open"; then
		rm -rf "$work_dir"
		printf 'TODO_ARCHIVE_PRUNE=skipped reason=open-issue-list-unavailable\n'
		return 0
	fi

	# Candidates: archived rows "<id> <issue-or-dash>" completed before the cutoff.
	cat "$archive_dir"/*.md | awk -v cutoff="$cutoff_date" '
		match($0, /^[[:space:]]*- \[[xX-]\] t[0-9]+(\.[0-9]+)*/) {
			id = substr($0, RSTART, RLENGTH)
			sub(/^.*\] /, "", id)
			date = ""
			n = split("completed: verified: declined: cancelled: logged:", keys, " ")
			for (k = 1; k <= n; k++) {
				if (match($0, "(^|[[:space:]])" keys[k] "[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]")) {
					date = substr($0, RSTART + RLENGTH - 10, 10)
					break
				}
			}
			if (date == "" || date >= cutoff) next
			issue = "-"
			if (match($0, /ref:GH#[0-9]+/)) issue = substr($0, RSTART + 7, RLENGTH - 7)
			print id, issue
		}
	' >"${work_dir}/candidates"

	local todo_body=""
	todo_body=$(grep -vE '^[[:space:]]*<!-- todo-archive: high-water=t[0-9]+(;[^<>]*)? -->[[:space:]]*$' "${repo_path}/TODO.md" || true)

	while read -r task_id issue; do
		[[ -f "${tasks_dir}/${task_id}-brief.md" ]] || continue
		if [[ "$issue" != "-" ]] && grep -qx "$issue" "${work_dir}/open"; then
			kept_open=$((kept_open + 1))
			continue
		fi
		# Any remaining TODO.md mention (open row, blocked-by, brief link) keeps it.
		# The archive high-water marker is bookkeeping, not a reference.
		if grep -qE "(^|[^0-9.])${task_id}([^0-9.]|$)" <<<"$todo_body"; then
			kept_ref=$((kept_ref + 1))
			continue
		fi
		pruned=$((pruned + 1))
		if [[ "$dry_run" == "1" ]]; then
			printf 'TODO_ARCHIVE_PRUNE_CANDIDATE=%s\n' "todo/tasks/${task_id}-brief.md"
		else
			rm -f "${tasks_dir}/${task_id}-brief.md"
		fi
	done <"${work_dir}/candidates"
	rm -rf "$work_dir"
	printf 'TODO_ARCHIVE_PRUNE=%s pruned=%s kept_open_issue=%s kept_todo_reference=%s cutoff=%s\n' \
		"$([[ "$dry_run" == "1" ]] && printf 'dry-run' || printf 'applied')" \
		"$pruned" "$kept_open" "$kept_ref" "$cutoff_date"
	return 0
}

# Non-blank TODO.md-style lines, minus the high-water marker, sorted bytewise.
_todo_archive_verify_norm() {
	local file="$1"
	grep -vE '^[[:space:]]*$|^<!-- todo-archive:' "$file" | LC_ALL=C sort
	return 0
}

# True for the generated header of a newly created archive file.
_todo_archive_verify_is_header() {
	local line="$1"
	case "$line" in
	'<!-- markdownlint-disable-file -->' | 'Lines are verbatim. Append-only:'*) return 0 ;;
	'# Archived tasks: '[0-9][0-9][0-9][0-9]-[0-9][0-9]) return 0 ;;
	'Completed and declined TODO.md entries moved here by '*) return 0 ;;
	esac
	return 1
}

# Collect the rows a head adds to every archive file into $1/archived (sorted).
# Returns 1 with a reason on stdout when an archive file loses a line or vanishes.
_todo_archive_verify_collect() {
	local dir="$1"
	local head_file="" name="" base_file="" line="" added=""

	: >"${dir}/archived" || return 1
	for base_file in "$dir"/base/done/*.md; do
		[[ -f "$base_file" ]] || continue
		[[ -f "${dir}/head/done/$(basename "$base_file")" ]] || {
			printf 'archive-file-removed'
			return 1
		}
	done
	for head_file in "$dir"/head/done/*.md; do
		[[ -f "$head_file" ]] || continue
		name=$(basename "$head_file")
		base_file="${dir}/base/done/${name}"
		if [[ -f "$base_file" ]]; then
			[[ -z "$(LC_ALL=C comm -23 <(LC_ALL=C sort "$base_file") <(LC_ALL=C sort "$head_file"))" ]] || {
				printf 'archive-line-removed'
				return 1
			}
			added=$(LC_ALL=C comm -13 <(LC_ALL=C sort "$base_file") <(LC_ALL=C sort "$head_file"))
		else
			added=$(LC_ALL=C sort "$head_file")
		fi
		while IFS= read -r line; do
			[[ -n "${line//[[:space:]]/}" ]] || continue
			if [[ ! -f "$base_file" ]] && _todo_archive_verify_is_header "$line"; then
				continue
			fi
			printf '%s\n' "$line" >>"${dir}/archived" || return 1
		done <<<"$added"
	done
	LC_ALL=C sort -o "${dir}/archived" "${dir}/archived" || return 1
	return 0
}

# Verify that a change is a pure archive move (GH#41658). DIR holds:
#   base/TODO.md head/TODO.md       TODO.md before and after
#   base/done/*.md head/done/*.md   archive files before and after (may be absent)
#   deleted.txt                     repository paths the change deletes
# The multiset of TODO.md lines removed must equal the lines added to archive
# files (generated headers and the high-water marker aside), TODO.md must gain
# no other line, and every deleted file must be the brief of an archived task.
todo_archive_verify_diff() {
	local dir="$1"
	local reason="" path="" id="" rows="0"

	[[ -f "${dir}/base/TODO.md" && -f "${dir}/head/TODO.md" ]] || {
		printf 'TODO_ARCHIVE_VERIFY=rejected reason=missing-todo\n'
		return 1
	}
	[[ -f "${dir}/deleted.txt" ]] || : >"${dir}/deleted.txt" || return 1
	_todo_archive_verify_norm "${dir}/base/TODO.md" >"${dir}/base.norm" || return 1
	_todo_archive_verify_norm "${dir}/head/TODO.md" >"${dir}/head.norm" || return 1
	LC_ALL=C comm -23 "${dir}/base.norm" "${dir}/head.norm" >"${dir}/removed" || return 1
	LC_ALL=C comm -13 "${dir}/base.norm" "${dir}/head.norm" >"${dir}/added" || return 1
	if [[ -s "${dir}/added" ]]; then
		printf 'TODO_ARCHIVE_VERIFY=rejected reason=todo-line-added\n'
		return 1
	fi
	if ! reason=$(_todo_archive_verify_collect "$dir"); then
		printf 'TODO_ARCHIVE_VERIFY=rejected reason=%s\n' "${reason:-archive-unreadable}"
		return 1
	fi
	if [[ ! -s "${dir}/removed" ]]; then
		printf 'TODO_ARCHIVE_VERIFY=rejected reason=no-rows-moved\n'
		return 1
	fi
	if ! cmp -s "${dir}/removed" "${dir}/archived"; then
		printf 'TODO_ARCHIVE_VERIFY=rejected reason=rows-not-conserved\n'
		return 1
	fi
	while IFS= read -r path; do
		[[ -n "$path" ]] || continue
		if [[ ! "$path" =~ ^todo/tasks/(t[0-9]+(\.[0-9]+)*)-brief\.md$ ]]; then
			printf 'TODO_ARCHIVE_VERIFY=rejected reason=deleted-non-brief\n'
			return 1
		fi
		id="${BASH_REMATCH[1]}"
		if ! grep -Eq "^[[:space:]]*- \[[xX-]\] ${id//./\\.}([[:space:]]|\$)" "${dir}/archived"; then
			printf 'TODO_ARCHIVE_VERIFY=rejected reason=brief-not-archived\n'
			return 1
		fi
	done <"${dir}/deleted.txt"
	rows=$(wc -l <"${dir}/removed" | tr -d ' ')
	printf 'TODO_ARCHIVE_VERIFY=ok rows=%s\n' "$rows"
	return 0
}

todo_archive_status() {
	local repo_path="$1"
	local todo_file="${repo_path}/TODO.md"
	local files="0" archived_rows="0" path=""

	[[ -f "$todo_file" ]] || {
		printf 'TODO_ARCHIVE_STATUS=no-todo\n'
		return 0
	}
	while IFS= read -r path; do
		[[ "$path" == "$todo_file" ]] && continue
		files=$((files + 1))
		archived_rows=$((archived_rows + $(grep -cE '^[[:space:]]*- \[[xX-]\] ' "$path" || true)))
	done < <(todo_task_corpus_paths "$repo_path")
	printf 'TODO_ARCHIVE_STATUS=ok todo_lines=%s archive_files=%s archived_rows=%s high_water=t%s\n' \
		"$(wc -l <"$todo_file" | tr -d ' ')" "$files" "$archived_rows" \
		"$(todo_archive_high_water "$(cat "$todo_file")")"
	return 0
}

_todo_archive_usage() {
	sed -n '/^# Usage:/,/^#   todo-archive-helper.sh verify-diff/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
	return 0
}

main() {
	local command="${1:-}"
	local repo_path="."
	local dry_run="0"
	local cutoff=""
	local days="30"
	local open_issues_file=""
	local verify_dir=""

	[[ $# -gt 0 ]] && shift
	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local value="${2:-}"
		case "$arg" in
		--repo | --before | --days | --open-issues | --dir)
			[[ $# -ge 2 ]] || {
				printf 'todo-archive: %s needs a value\n' "$arg" >&2
				return 1
			}
			;;
		esac
		case "$arg" in
		--repo) repo_path="$value"; shift 2 ;;
		--dry-run) dry_run="1"; shift ;;
		--before) cutoff="$value"; shift 2 ;;
		--days) days="$value"; shift 2 ;;
		--open-issues) open_issues_file="$value"; shift 2 ;;
		--dir) verify_dir="$value"; shift 2 ;;
		-h | --help) _todo_archive_usage; return 0 ;;
		*)
			printf 'todo-archive: unknown argument %s\n' "$arg" >&2
			return 1
			;;
		esac
	done
	[[ -d "$repo_path" ]] || {
		printf 'todo-archive: repository path not found: %s\n' "$repo_path" >&2
		return 1
	}
	[[ "$days" =~ ^[0-9]+$ ]] || {
		printf 'todo-archive: --days must be a whole number\n' >&2
		return 1
	}

	case "$command" in
	status) todo_archive_status "$repo_path" ;;
	archive) todo_archive_run "$repo_path" "$dry_run" "${cutoff:-$(_todo_archive_current_month)}" ;;
	prune-briefs) todo_archive_prune_briefs "$repo_path" "$dry_run" "$days" "$open_issues_file" ;;
	corpus-paths) todo_task_corpus_paths "$repo_path" ;;
	verify-diff) todo_archive_verify_diff "$verify_dir" ;;
	"" | help) _todo_archive_usage ;;
	*)
		printf 'todo-archive: unknown command %s\n' "$command" >&2
		_todo_archive_usage >&2
		return 1
		;;
	esac
	return $?
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
	set -uo pipefail
	main "$@"
	exit $?
fi
