#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Memory Maintenance -- Orchestrator
# =============================================================================
# Thin orchestrator that sources focused sub-libraries and provides lightweight
# commands (stats, validate, export, log).
#
# Sourced by memory-helper.sh; do not execute directly.
#
# Provides: cmd_stats, cmd_validate, cmd_dedup, cmd_prune, cmd_consolidate,
#           cmd_prune_patterns, cmd_backfill_tags, cmd_export, cmd_namespaces,
#           cmd_namespaces_prune, cmd_namespaces_migrate, cmd_log
#
# Sub-libraries:
#   maintenance-dedup.sh        -- cmd_dedup, _dedup_*
#   maintenance-prune.sh        -- cmd_prune, cmd_prune_patterns, _prune_*
#   maintenance-consolidate.sh  -- cmd_consolidate, _consolidate_*
#   maintenance-namespaces.sh   -- cmd_namespaces, cmd_namespaces_prune,
#                                  cmd_namespaces_migrate, _migrate_*

# Include guard
[[ -n "${_MEMORY_MAINTENANCE_LOADED:-}" ]] && return 0
_MEMORY_MAINTENANCE_LOADED=1

# Defensive SCRIPT_DIR fallback (for direct sourcing / test harnesses)
if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# Resolve directory containing this file (sub-libraries are siblings)
_MAINT_DIR="${BASH_SOURCE[0]%/*}"
[[ "$_MAINT_DIR" == "${BASH_SOURCE[0]}" ]] && _MAINT_DIR="."
_MAINT_DIR="$(cd "$_MAINT_DIR" && pwd)"

# --- Source sub-libraries ---

# shellcheck source=./maintenance-dedup.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $_MAINT_DIR
source "${_MAINT_DIR}/maintenance-dedup.sh"

# shellcheck source=./maintenance-prune.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $_MAINT_DIR
source "${_MAINT_DIR}/maintenance-prune.sh"

# shellcheck source=./maintenance-consolidate.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $_MAINT_DIR
source "${_MAINT_DIR}/maintenance-consolidate.sh"

# shellcheck source=./maintenance-namespaces.sh
# shellcheck disable=SC1091  # sub-library resolved at runtime via $_MAINT_DIR
source "${_MAINT_DIR}/maintenance-namespaces.sh"

unset _MAINT_DIR

# --- Lightweight commands (kept in orchestrator) ---

#######################################
# Show memory statistics
#######################################
cmd_stats() {
	init_db

	local header_suffix=""
	if [[ -n "$MEMORY_NAMESPACE" ]]; then
		header_suffix=" [namespace: $MEMORY_NAMESPACE]"
	fi

	echo ""
	echo "=== Memory Statistics${header_suffix} ==="
	echo ""

	db "$MEMORY_DB" <<'EOF'
SELECT 'Total learnings' as metric, COUNT(*) as value FROM learnings
UNION ALL
SELECT 'By type: ' || type, COUNT(*) FROM learnings GROUP BY type
UNION ALL
SELECT 'Auto-captured', COUNT(*) FROM learning_access WHERE auto_captured = 1
UNION ALL
SELECT 'Manual', COUNT(*) FROM learnings l 
    LEFT JOIN learning_access a ON l.id = a.id WHERE COALESCE(a.auto_captured, 0) = 0
UNION ALL
SELECT 'Never accessed', COUNT(*) FROM learnings l 
    LEFT JOIN learning_access a ON l.id = a.id WHERE a.id IS NULL
UNION ALL
SELECT 'High confidence', COUNT(*) FROM learnings WHERE confidence = 'high';
EOF

	echo ""
	echo "Learning outcome metrics:"
	db "$MEMORY_DB" <<'EOF'
SELECT '  Capture precision (%)', printf('%.1f', 100.0 * SUM(CASE WHEN outcome_kind NOT IN ('rejected', 'correction', 'reverted', 'pr_closed') THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0)) FROM observation_outcomes
UNION ALL SELECT '  Helpful recall', COUNT(*) FROM observation_outcomes WHERE outcome_kind = 'helpful_recall'
UNION ALL SELECT '  Corrections', COUNT(*) FROM observation_outcomes WHERE outcome_kind = 'correction'
UNION ALL SELECT '  Verified reuse', COUNT(*) FROM observation_outcomes WHERE outcome_kind = 'verified_reuse'
UNION ALL SELECT '  Rejections', COUNT(*) FROM observation_outcomes WHERE outcome_kind IN ('rejected', 'pr_closed')
UNION ALL SELECT '  Stale/privacy escapes', COUNT(*) FROM observation_outcomes WHERE outcome_kind IN ('stale_escape', 'privacy_escape')
UNION ALL SELECT '  Interruptions', COUNT(*) FROM observation_outcomes WHERE outcome_kind = 'interruption'
UNION ALL SELECT '  Human time saved (minutes)', printf('%.1f', COALESCE(SUM(outcome_value), 0)) FROM observation_outcomes WHERE outcome_kind = 'human_time_saved';
EOF

	echo ""

	# Show relation statistics
	echo "Relational versioning:"
	db "$MEMORY_DB" <<'EOF'
SELECT '  Total relations', COUNT(*) FROM learning_relations
UNION ALL
SELECT '  Updates (supersedes)', COUNT(*) FROM learning_relations WHERE relation_type = 'updates'
UNION ALL
SELECT '  Extends (adds detail)', COUNT(*) FROM learning_relations WHERE relation_type = 'extends'
UNION ALL
SELECT '  Derives (inferred)', COUNT(*) FROM learning_relations WHERE relation_type = 'derives';
EOF

	echo ""

	# Show age distribution
	echo "Age distribution:"
	db "$MEMORY_DB" <<'EOF'
SELECT 
    CASE 
        WHEN created_at >= datetime('now', '-7 days') THEN '  Last 7 days'
        WHEN created_at >= datetime('now', '-30 days') THEN '  Last 30 days'
        WHEN created_at >= datetime('now', '-90 days') THEN '  Last 90 days'
        ELSE '  Older than 90 days'
    END as age_bucket,
    COUNT(*) as count
FROM learnings
GROUP BY 1
ORDER BY 1;
EOF
	return 0
}

#######################################
# Validate and warn about stale entries
#######################################
_validate_stale_entries() {
	local stale_warning_days="${STALE_WARNING_DAYS:-30}"
	local stale_count
	stale_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learnings l LEFT JOIN learning_access a ON l.id = a.id WHERE l.created_at < datetime('now', '-$stale_warning_days days') AND a.id IS NULL;")

	if [[ "$stale_count" -gt 0 ]]; then
		log_warn "Found $stale_count potentially stale entries (>$stale_warning_days days old, never accessed)"
		echo ""
		echo "Stale entries:"
		db "$MEMORY_DB" <<EOF
SELECT l.id, l.type, substr(l.content, 1, 60) || '...' as content_preview, l.created_at
FROM learnings l
LEFT JOIN learning_access a ON l.id = a.id
WHERE l.created_at < datetime('now', '-$stale_warning_days days') 
AND a.id IS NULL
LIMIT 10;
EOF
		echo ""
		echo "Run 'memory-helper.sh prune --older-than-days $stale_warning_days' to clean up"
	else
		log_success "No stale entries found"
	fi
	return 0
}

_validate_exact_duplicates() {
	local dup_count
	dup_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM (SELECT content, COUNT(*) as cnt FROM learnings GROUP BY content HAVING cnt > 1);" 2>/dev/null || echo "0")
	VALIDATE_DUP_COUNT="${dup_count:-0}"

	if [[ "$VALIDATE_DUP_COUNT" -gt 0 ]]; then
		log_warn "Found $VALIDATE_DUP_COUNT groups of exact duplicate entries"
		echo ""
		echo "Exact duplicates:"
		db "$MEMORY_DB" <<'EOF'
SELECT substr(l.content, 1, 60) || '...' as content_preview,
       l.type,
       COUNT(*) as copies,
       GROUP_CONCAT(l.id, ', ') as ids
FROM learnings l
GROUP BY l.content
HAVING COUNT(*) > 1
ORDER BY copies DESC
LIMIT 10;
EOF
		echo ""
		echo "Run 'memory-helper.sh dedup --dry-run' to preview cleanup"
		echo "Run 'memory-helper.sh dedup' to remove duplicates"
	else
		log_success "No exact duplicate entries found"
	fi
	return 0
}

_validate_near_duplicates() {
	local dup_count="${1:-0}"
	local near_dup_count
	near_dup_count=$(
		db "$MEMORY_DB" <<'EOF'
SELECT COUNT(*) FROM (
    SELECT replace(replace(replace(replace(replace(lower(content),
        '.',''),"'",''),',',''),'!',''),'?','') as norm,
        COUNT(*) as cnt
    FROM learnings
    GROUP BY norm
    HAVING cnt > 1
);
EOF
	)
	near_dup_count="${near_dup_count:-0}"

	if [[ "$near_dup_count" -gt "$dup_count" ]]; then
		local near_only=$((near_dup_count - dup_count))
		log_warn "Found $near_only additional near-duplicate groups (differ only in case/punctuation)"
		echo "  Run 'memory-helper.sh dedup' to consolidate"
	fi
	return 0
}

_validate_truth_maintenance() {
	local superseded_count
	superseded_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_relations WHERE relation_type = 'updates';") || log_warn "Failed to query superseded count"
	if [[ "${superseded_count:-0}" -gt 0 ]]; then
		log_info "$superseded_count memories have been superseded by newer versions"
	fi

	# Check truth-maintenance state (debunked/retracted memories and relation health)
	local debunked_count retracted_count orphaned_truth_count orphaned_relation_count
	debunked_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_truth_events e WHERE e.status = 'debunked' AND e.created_at = (SELECT MAX(created_at) FROM learning_truth_events latest WHERE latest.memory_id = e.memory_id);" 2>/dev/null || echo "0")
	retracted_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_truth_events e WHERE e.status = 'retracted' AND e.created_at = (SELECT MAX(created_at) FROM learning_truth_events latest WHERE latest.memory_id = e.memory_id);" 2>/dev/null || echo "0")
	orphaned_truth_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_truth_events e LEFT JOIN learnings l ON e.memory_id = l.id WHERE l.id IS NULL;" 2>/dev/null || echo "0")
	orphaned_relation_count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_relations lr LEFT JOIN learnings child ON lr.id = child.id LEFT JOIN learnings parent ON lr.supersedes_id = parent.id WHERE child.id IS NULL OR (lr.supersedes_id IS NOT NULL AND parent.id IS NULL);" 2>/dev/null || echo "0")

	log_info "Truth maintenance: ${debunked_count:-0} debunked, ${retracted_count:-0} retracted, ${superseded_count:-0} superseded"
	if [[ "${orphaned_truth_count:-0}" -gt 0 ]]; then
		log_warn "Found $orphaned_truth_count orphaned truth event(s) pointing at missing memories"
	fi
	if [[ "${orphaned_relation_count:-0}" -gt 0 ]]; then
		log_warn "Found $orphaned_relation_count orphaned relation(s) pointing at missing memories"
	fi

	if [[ "${debunked_count:-0}" -gt 0 || "${superseded_count:-0}" -gt 0 ]]; then
		echo ""
		echo "Truth-maintenance chains:"
		db "$MEMORY_DB" <<'EOF'
SELECT '  ' || lr.supersedes_id || ' --' || lr.relation_type || '--> ' || lr.id
FROM learning_relations lr
WHERE lr.relation_type IN ('updates', 'debunks')
ORDER BY lr.created_at DESC
LIMIT 10;
EOF
	fi
	return 0
}

_validate_database_size() {
	local db_size
	db_size=$(du -h "$MEMORY_DB" | cut -f1)
	log_info "Database size: $db_size"
	return 0
}

cmd_validate() {
	init_db

	echo ""
	echo "=== Memory Validation ==="
	echo ""

	_validate_stale_entries
	local VALIDATE_DUP_COUNT="0"
	_validate_exact_duplicates
	_validate_near_duplicates "$VALIDATE_DUP_COUNT"
	_validate_truth_maintenance
	_validate_database_size
	return 0
}

#######################################
# Backfill tags for memories stored before default tagging (GH#41872)
# Derives the same project-basename tag that store now applies by default.
# Usage: memory-helper.sh backfill-tags [--dry-run]
# Output contract (parsed by memory-audit-pulse.sh):
#   "Would backfill N memories" | "Backfilled N memories" | "No untagged..."
#######################################
cmd_backfill_tags() {
	local dry_run="false"

	while [[ $# -gt 0 ]]; do
		local arg="${1-}"
		case "$arg" in
		--dry-run)
			dry_run="true"
			shift
			;;
		*) shift ;;
		esac
	done

	init_db

	local untagged
	untagged=$(db "$MEMORY_DB" \
		"SELECT COUNT(*) FROM learnings WHERE TRIM(COALESCE(tags, '')) = '';" \
		2>/dev/null || echo "0")
	untagged="${untagged:-0}"

	if [[ "$untagged" -eq 0 ]]; then
		printf 'No untagged memories to backfill\n'
		return 0
	fi

	if [[ "$dry_run" == "true" ]]; then
		printf 'Would backfill %s memories\n' "$untagged"
		return 0
	fi

	local updated=0
	local project_path tag escaped_path rows
	# Stream distinct project paths; process substitution preserves the empty
	# path value that command substitution would strip with its trailing newline.
	while IFS= read -r project_path; do
		tag=$(memory_default_tag "$project_path")
		escaped_path="${project_path//"'"/"''"}"
		rows=$(db "$MEMORY_DB" \
			"SELECT COUNT(*) FROM learnings WHERE TRIM(COALESCE(tags, '')) = '' AND COALESCE(project_path, '') = '$escaped_path';" \
			2>/dev/null || echo "0")
		rows="${rows:-0}"
		[[ "$rows" -gt 0 ]] || continue

		db "$MEMORY_DB" \
			"UPDATE learnings SET tags = '$tag' WHERE TRIM(COALESCE(tags, '')) = '' AND COALESCE(project_path, '') = '$escaped_path';" ||
			continue

		updated=$((updated + rows))
		if [[ -n "$project_path" ]]; then
			printf '  %s: %s memories (project: %s)\n' "$tag" "$rows" "$project_path"
		else
			printf '  %s: %s memories (no project path)\n' "$tag" "$rows"
		fi
	done < <(db "$MEMORY_DB" \
		"SELECT DISTINCT COALESCE(project_path, '') FROM learnings WHERE TRIM(COALESCE(tags, '')) = '';" \
		2>/dev/null || true)

	printf 'Backfilled %s memories\n' "$updated"
	return 0
}

#######################################
# Export memories
#######################################
cmd_export() {
	local format="json"

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--format)
			format="$2"
			shift 2
			;;
		*) shift ;;
		esac
	done

	init_db

	case "$format" in
	json)
		db -json "$MEMORY_DB" "SELECT l.*, COALESCE(a.last_accessed_at, '') as last_accessed_at, COALESCE(a.access_count, 0) as access_count FROM learnings l LEFT JOIN learning_access a ON l.id = a.id ORDER BY l.created_at DESC;"
		;;
	toon)
		# TOON format for token efficiency
		local count
		count=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learnings;")
		echo "learnings[$count]{id,type,confidence,content,tags,created_at}:"
		db -separator ',' "$MEMORY_DB" "SELECT id, type, confidence, content, tags, created_at FROM learnings ORDER BY created_at DESC;" | while read -r line; do
			echo "  $line"
		done
		;;
	*)
		log_error "Unknown format: $format (use json or toon)"
		return 1
		;;
	esac
}

#######################################
# Show auto-capture log
# Convenience command: recall --recent --auto-only
#######################################
cmd_log() {
	local limit=20
	local format="text"

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--limit | -l)
			limit="$2"
			shift 2
			;;
		--json)
			format="json"
			shift
			;;
		--format)
			format="$2"
			shift 2
			;;
		*) shift ;;
		esac
	done

	init_db

	local results
	results=$(db -json "$MEMORY_DB" "SELECT l.id, l.content, l.type, l.tags, l.confidence, l.created_at, l.source, COALESCE(a.last_accessed_at, '') as last_accessed_at, COALESCE(a.access_count, 0) as access_count, COALESCE(a.auto_captured, 0) as auto_captured FROM learnings l LEFT JOIN learning_access a ON l.id = a.id WHERE COALESCE(a.auto_captured, 0) = 1 ORDER BY l.created_at DESC LIMIT $limit;")

	if [[ "$format" == "json" ]]; then
		echo "$results"
	else
		local header_suffix=""
		if [[ -n "$MEMORY_NAMESPACE" ]]; then
			header_suffix=" [namespace: $MEMORY_NAMESPACE]"
		fi

		echo ""
		echo "=== Auto-Capture Log (last $limit)${header_suffix} ==="
		echo ""

		if [[ -z "$results" || "$results" == "[]" ]]; then
			log_info "No auto-captured memories yet."
			echo ""
			echo "Auto-capture stores memories when AI agents detect:"
			echo "  - Working solutions after debugging"
			echo "  - Failed approaches to avoid"
			echo "  - Architecture decisions"
			echo "  - Tool configurations"
			echo ""
			echo "Use --auto flag when storing: memory-helper.sh store --auto --content \"...\""
		else
			echo "$results" | format_results_text

			# Show summary
			local total_auto
			total_auto=$(db "$MEMORY_DB" "SELECT COUNT(*) FROM learning_access WHERE auto_captured = 1;")
			echo "---"
			echo "Total auto-captured: $total_auto"
		fi
	fi
	return 0
}
