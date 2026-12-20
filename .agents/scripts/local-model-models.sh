#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# Local Model Models Library — Listing, Download & Search
# =============================================================================
# List downloaded GGUF models with metadata, download models from HuggingFace
# via the Hugging Face CLI, and search the HuggingFace API for GGUF repos.
#
# Usage: source "${SCRIPT_DIR}/local-model-models.sh"
#
# Dependencies:
#   - shared-constants.sh (print_error, print_info, print_success, etc.)
#   - local-model-db.sh (sql_escape, register_model_inventory)
#   - curl, jq (for HuggingFace API calls)
#   - hf or huggingface-cli (for downloads)
#
# Part of aidevops framework: https://aidevops.sh

# Apply strict mode only when executed directly (not when sourced)
[[ "${BASH_SOURCE[0]}" == "${0}" ]] && set -euo pipefail

# Include guard
[[ -n "${_LOCAL_MODEL_MODELS_LIB_LOADED:-}" ]] && return 0
_LOCAL_MODEL_MODELS_LIB_LOADED=1

if [[ -z "${SCRIPT_DIR:-}" ]]; then
	_lib_path="${BASH_SOURCE[0]%/*}"
	[[ "$_lib_path" == "${BASH_SOURCE[0]}" ]] && _lib_path="."
	SCRIPT_DIR="$(cd "$_lib_path" && pwd)"
	unset _lib_path
fi

# =============================================================================
# Model Listing Helpers
# =============================================================================

# Get model size in human-readable format
_models_get_size_human() {
	local model_path="$1"
	local size_human=""

	local size_bytes
	size_bytes="$(_file_size_bytes "$model_path")"
	size_human="$(echo "$size_bytes" | awk '{
		if ($1 >= 1073741824) printf "%.1f GB", $1/1073741824;
		else if ($1 >= 1048576) printf "%.0f MB", $1/1048576;
		else printf "%.0f KB", $1/1024;
	}')"

	echo "$size_human"
	return 0
}

# Extract quantization from model filename
_models_get_quant() {
	local name="$1"
	local quant

	quant="$(echo "$name" | grep -oiE '(q[0-9]_[a-z0-9_]+|iq[0-9]_[a-z0-9]+|f16|f32|bf16)' | head -1 | tr '[:lower:]' '[:upper:]')"
	[[ -z "$quant" ]] && quant="-"

	echo "$quant"
	return 0
}

# Get last used time for model from database
_models_get_last_used() {
	local name="$1"
	local last_used_str="-"

	if suppress_stderr command -v sqlite3 && [[ -f "$LOCAL_USAGE_DB" ]]; then
		local db_last escaped_name
		escaped_name="$(sql_escape "$name")"
		db_last="$(sqlite3 "$LOCAL_USAGE_DB" "SELECT last_used FROM model_inventory WHERE model='${escaped_name}' LIMIT 1;" 2>/dev/null || echo "")"
		if [[ -n "$db_last" ]]; then
			local now_epoch last_epoch diff_days
			now_epoch="$(date +%s)"
			last_epoch="$(date -j -f "%Y-%m-%d %H:%M:%S" "$db_last" +%s 2>/dev/null || date -d "$db_last" +%s 2>/dev/null || echo "0")"
			if [[ "$last_epoch" -gt 0 ]]; then
				diff_days="$(((now_epoch - last_epoch) / 86400))"
				if [[ "$diff_days" -eq 0 ]]; then
					last_used_str="today"
				elif [[ "$diff_days" -eq 1 ]]; then
					last_used_str="1d ago"
				else
					last_used_str="${diff_days}d ago"
				fi
			fi
		fi
	fi

	echo "$last_used_str"
	return 0
}

# =============================================================================
# Command: models
# =============================================================================

cmd_models() {
	local json_output=false
	while [[ $# -gt 0 ]]; do
		case "$1" in
		--json)
			json_output=true
			shift
			;;
		*) shift ;;
		esac
	done

	if [[ ! -d "$LOCAL_MODELS_STORE" ]]; then
		print_info "No models directory. Run: local-model-helper.sh setup"
		return 0
	fi

	local models
	models="$(find "$LOCAL_MODELS_STORE" -name "*.gguf" -type f 2>/dev/null)"

	if [[ -z "$models" ]]; then
		print_info "No models downloaded yet"
		print_info "Search: local-model-helper.sh search \"qwen3 8b\""
		print_info "Download: local-model-helper.sh download <repo> --quant Q4_K_M"
		return 0
	fi

	if [[ "$json_output" == "true" ]]; then
		echo "["
		local first=true
		while IFS= read -r model_path; do
			local name size_bytes last_used
			name="$(basename "$model_path")"
			size_bytes="$(_file_size_bytes "$model_path")"
			last_used="$(_models_get_last_used "$name")"
			[[ "$first" == "true" ]] || echo ","
			first=false
			printf '  {"name": "%s", "size_bytes": %s, "last_used": "%s"}' "$name" "$size_bytes" "$last_used"
		done <<<"$models"
		echo ""
		echo "]"
		return 0
	fi

	# Table header
	printf "%-40s %10s %8s %12s\n" "NAME" "SIZE" "QUANT" "LAST USED"
	printf "%-40s %10s %8s %12s\n" "----" "----" "-----" "---------"

	while IFS= read -r model_path; do
		local name size_human quant last_used_str
		name="$(basename "$model_path")"

		size_human="$(_models_get_size_human "$model_path")"
		quant="$(_models_get_quant "$name")"
		last_used_str="$(_models_get_last_used "$name")"

		printf "%-40s %10s %8s %12s\n" "$name" "$size_human" "$quant" "$last_used_str"
	done <<<"$models"

	return 0
}

# =============================================================================
# Download Helpers
# =============================================================================

# Find GGUF file matching quantization in HuggingFace repo
_download_find_gguf() {
	local repo="$1"
	local quant="$2"
	local quant_lower
	quant_lower="$(echo "$quant" | tr '[:upper:]' '[:lower:]')"

	print_info "Searching for ${quant} quantization in ${repo}..."

	# List files in the repo via HuggingFace API
	local files_json
	files_json="$(curl -sL "${HF_API}/models/${repo}" 2>/dev/null || echo "")"

	if [[ -z "$files_json" ]]; then
		print_error "Could not fetch repo info for: ${repo}"
		return 1
	fi

	# Try to find a matching GGUF file from siblings
	local siblings_json filename
	siblings_json="$(echo "$files_json" | jq -r '.siblings[]?.rfilename // empty' 2>/dev/null || echo "")"

	if [[ -n "$siblings_json" ]]; then
		filename="$(echo "$siblings_json" | grep -i "\.gguf$" | grep -i "$quant_lower" | head -1)"
	fi

	# If not found in siblings, try the tree API
	if [[ -z "$filename" ]]; then
		local tree_json
		tree_json="$(curl -sL "${HF_API}/models/${repo}/tree/main" 2>/dev/null || echo "")"
		if [[ -n "$tree_json" ]]; then
			filename="$(echo "$tree_json" | jq -r '.[].path // empty' 2>/dev/null | grep -i "\.gguf$" | grep -i "$quant_lower" | head -1)"
		fi
	fi

	if [[ -z "$filename" ]]; then
		print_error "No GGUF file matching quantization '${quant}' found in ${repo}"
		print_info "Available GGUF files:"
		if [[ -n "$siblings_json" ]]; then
			echo "$siblings_json" | grep -i "\.gguf$" | head -10
		fi
		print_info "Specify exact file: --file <filename.gguf>"
		return 3
	fi

	echo "$filename"
	return 0
}

# Resolve immutable Hugging Face commit SHA and expected LFS SHA-256 for a file
# before downloading (GH#43390). Writes model metadata JSON to $4 if provided.
# Outputs "<commit_sha>\t<lfs_sha256>" on stdout.
_download_resolve_hf_integrity() {
	local repo="$1"
	local filename="$2"
	local requested_revision="${3:-}"
	local meta_out="${4:-}"
	local model_url="${HF_API}/models/${repo}?blobs=true"
	if [[ -n "$requested_revision" ]]; then
		model_url="${HF_API}/models/${repo}/revision/${requested_revision}?blobs=true"
	fi
	local model_json=""
	model_json="$(curl -fsSL --max-time 30 "$model_url" 2>/dev/null || printf '')"
	if [[ -z "$model_json" ]]; then
		printf '\t\n'
		return 1
	fi
	if [[ -n "$meta_out" ]]; then
		printf '%s\n' "$model_json" >"$meta_out" 2>/dev/null || true
	fi
	local commit_sha="" expected_sha256=""
	commit_sha="$(printf '%s' "$model_json" | jq -r '.sha // empty' 2>/dev/null || printf '')"
	if [[ ! "$commit_sha" =~ ^[0-9a-fA-F]{40}$ ]]; then
		commit_sha=""
	fi
	expected_sha256="$(printf '%s' "$model_json" | jq -r --arg f "$filename" \
		'[.siblings[]? | select(.rfilename == $f) | (.lfs.sha256 // .lfs.oid // empty)] | first // empty' 2>/dev/null || printf '')"
	if [[ -z "$expected_sha256" ]]; then
		local tree_ref="${commit_sha:-${requested_revision:-main}}"
		local tree_json=""
		tree_json="$(curl -fsSL --max-time 30 "${HF_API}/models/${repo}/tree/${tree_ref}?recursive=true" 2>/dev/null || printf '')"
		if [[ -n "$tree_json" ]]; then
			expected_sha256="$(printf '%s' "$tree_json" | jq -r --arg f "$filename" \
				'[.[]? | select(.path == $f) | (.lfs.oid // .lfs.sha256 // empty)] | first // empty' 2>/dev/null || printf '')"
		fi
	fi
	if [[ ! "$expected_sha256" =~ ^[0-9a-fA-F]{64}$ ]]; then
		expected_sha256=""
	fi
	printf '%s\t%s\n' "$commit_sha" "$expected_sha256"
	return 0
}

# Run read-only static artifact inspection + streaming SHA-256 verification
# before registering a downloaded model (GH#43390).
# Outputs verified SHA-256 on stdout; returns 0 if allowed to register, 1 if blocked.
_download_verify_artifact() {
	local downloaded_path="$1"
	local expected_sha256="$2"
	local meta_file="$3"
	local allow_unverified="$4"
	local allow_unsafe="$5"
	local checker="${SCRIPT_DIR}/model-artifact-check.py"

	if [[ ! -f "$checker" ]] || ! command -v python3 >/dev/null 2>&1; then
		if [[ "$allow_unverified" -eq 1 ]]; then
			print_warning "model-artifact-check.py or python3 unavailable; proceeding due to --allow-unverified" >&2
			return 0
		fi
		print_error "Static model verification unavailable (missing model-artifact-check.py or python3); pass --allow-unverified to override"
		return 1
	fi

	local check_args=("$checker" --json "$downloaded_path")
	if [[ -n "$expected_sha256" ]]; then
		check_args+=(--expected-sha256 "$expected_sha256")
	elif [[ "$allow_unverified" -ne 1 ]]; then
		check_args+=(--require-sha256)
	fi
	if [[ -n "$meta_file" && -s "$meta_file" ]]; then
		check_args+=(--repo-metadata "$meta_file")
	fi

	local report_json="" check_rc=0
	report_json="$(python3 "${check_args[@]}" 2>/dev/null)" || check_rc=$?
	if [[ -z "$report_json" ]]; then
		print_error "Model artifact check produced no report (exit ${check_rc})"
		return 1
	fi

	local decision="" actual_sha256="" hash_mismatch=""
	decision="$(printf '%s' "$report_json" | jq -r '.decision // "insufficient"' 2>/dev/null || printf 'insufficient')"
	actual_sha256="$(printf '%s' "$report_json" | jq -r '.sha256 // empty' 2>/dev/null || printf '')"
	hash_mismatch="$(printf '%s' "$report_json" | jq -r '[.findings[]? | select(.id == "sha256_mismatch" or .id == "sha256_invalid_expected")] | length' 2>/dev/null || printf '0')"

	if [[ "$hash_mismatch" -gt 0 ]]; then
		print_error "SHA-256 integrity mismatch for ${downloaded_path} (expected ${expected_sha256}, actual ${actual_sha256}); removing unverified file"
		rm -f "$downloaded_path" 2>/dev/null || true
		return 1
	fi

	local finding_lines=""
	finding_lines="$(printf '%s' "$report_json" | jq -r '.findings[]? | "  [\(.severity | ascii_upcase)] \(.id): \(.message)"' 2>/dev/null || true)"
	if [[ -n "$finding_lines" ]]; then
		print_warning "Model artifact check findings:" >&2
		printf '%s\n' "$finding_lines" >&2
	fi

	if [[ "$decision" == "block" ]]; then
		if [[ "$allow_unsafe" -eq 1 ]]; then
			print_warning "Proceeding despite high-severity static findings due to --allow-unsafe" >&2
			printf '%s\n' "$actual_sha256"
			return 0
		fi
		print_error "Blocked unsafe model artifact ${downloaded_path}; removing file (pass --allow-unsafe only after manual inspection)"
		rm -f "$downloaded_path" 2>/dev/null || true
		return 1
	fi

	if [[ "$decision" == "insufficient" ]]; then
		local skipped_lines=""
		skipped_lines="$(printf '%s' "$report_json" | jq -r '.skipped[]?' 2>/dev/null | tr '\n' ',' | sed 's/,$//')"
		if [[ "$allow_unverified" -eq 1 ]]; then
			print_warning "Model verification incomplete (${skipped_lines:-unknown}); proceeding due to --allow-unverified" >&2
			printf '%s\n' "$actual_sha256"
			return 0
		fi
		print_error "Model verification insufficient (${skipped_lines:-missing coverage}); refusing registration (pass --allow-unverified to override)"
		rm -f "$downloaded_path" 2>/dev/null || true
		return 1
	fi

	printf '%s\n' "$actual_sha256"
	return 0
}

# Standalone static inspection command for any local model file (GH#43390).
cmd_verify_artifact() {
	local checker="${SCRIPT_DIR}/model-artifact-check.py"
	if [[ ! -f "$checker" ]] || ! command -v python3 >/dev/null 2>&1; then
		print_error "model-artifact-check.py or python3 not available"
		return 2
	fi
	python3 "$checker" "$@"
	return $?
}

_download_parse_args() {
	_DL_REPO=""
	_DL_QUANT="Q4_K_M"
	_DL_FILENAME=""
	_DL_REVISION=""
	_DL_EXPECTED_SHA256=""
	_DL_ALLOW_UNVERIFIED=0
	_DL_ALLOW_UNSAFE=0

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--quant)
			[[ $# -ge 2 ]] || { print_error "Option --quant requires a value"; return 1; }
			_DL_QUANT="${2:-}"
			shift 2
			;;
		--file)
			[[ $# -ge 2 ]] || { print_error "Option --file requires a value"; return 1; }
			_DL_FILENAME="${2:-}"
			shift 2
			;;
		--revision)
			[[ $# -ge 2 ]] || { print_error "Option --revision requires a value"; return 1; }
			_DL_REVISION="${2:-}"
			shift 2
			;;
		--expected-sha256)
			[[ $# -ge 2 ]] || { print_error "Option --expected-sha256 requires a value"; return 1; }
			_DL_EXPECTED_SHA256="${2:-}"
			shift 2
			;;
		--allow-unverified)
			_DL_ALLOW_UNVERIFIED=1
			shift
			;;
		--allow-unsafe)
			_DL_ALLOW_UNSAFE=1
			shift
			;;
		-*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			[[ -z "$_DL_REPO" ]] && _DL_REPO="$1"
			shift
			;;
		esac
	done
	return 0
}

# =============================================================================
# Command: download / pull
# =============================================================================

cmd_download() {
	_download_parse_args "$@" || return 1
	local repo="$_DL_REPO" quant="$_DL_QUANT" filename="$_DL_FILENAME"
	local requested_revision="$_DL_REVISION" expected_sha256="$_DL_EXPECTED_SHA256"
	local allow_unverified="$_DL_ALLOW_UNVERIFIED" allow_unsafe="$_DL_ALLOW_UNSAFE"

	if [[ -z "$repo" ]]; then
		print_error "Repository is required"
		print_info "Usage: local-model-helper.sh download <owner/repo> [--quant Q4_K_M] [--file NAME] [--revision SHA]"
		return 1
	fi

	ensure_dirs
	local hf_cli=""
	if ! hf_cli="$(_local_model_hf_cli)"; then
		print_error "Hugging Face CLI not found. Run: local-model-helper.sh setup"
		return 2
	fi

	if [[ -z "$filename" ]]; then
		filename="$(_download_find_gguf "$repo" "$quant")" || return $?
		print_info "Found: ${filename}"
	fi

	local meta_file="" integrity_tsv="" resolved_revision="" hub_sha256=""
	meta_file="$(mktemp)"
	trap 'rm -f "${meta_file:-}"' RETURN
	integrity_tsv="$(_download_resolve_hf_integrity "$repo" "$filename" "$requested_revision" "$meta_file" || printf '\t\n')"
	IFS=$'\t' read -r resolved_revision hub_sha256 <<<"$integrity_tsv"
	[[ -z "$expected_sha256" ]] && expected_sha256="$hub_sha256"
	local pin_revision="${resolved_revision:-$requested_revision}"
	if [[ -z "$pin_revision" && "$allow_unverified" -ne 1 ]]; then
		print_error "Could not resolve an immutable commit revision for ${repo}; pass --revision <sha> or --allow-unverified"
		return 1
	fi

	print_info "Downloading ${filename} from ${repo}${pin_revision:+ (revision ${pin_revision:0:12})}..."
	print_info "Destination: ${LOCAL_MODELS_STORE}/"
	local download_args=(download "$repo" "$filename" --local-dir "$LOCAL_MODELS_STORE")
	[[ -n "$pin_revision" ]] && download_args+=(--revision "$pin_revision")
	if [[ "$hf_cli" == "huggingface-cli" ]] &&
		grep -q -- '--local-dir-use-symlinks' < <("$hf_cli" download --help 2>&1); then
		download_args+=(--local-dir-use-symlinks False)
	fi
	if ! "$hf_cli" "${download_args[@]}" 2>&1; then
		print_error "Download failed"
		return 1
	fi

	local downloaded_path="${LOCAL_MODELS_STORE}/${filename}"
	if [[ ! -f "$downloaded_path" ]]; then
		print_error "Expected downloaded file not found at ${downloaded_path}"
		return 1
	fi

	local verified_sha256=""
	verified_sha256="$(_download_verify_artifact "$downloaded_path" "$expected_sha256" "$meta_file" "$allow_unverified" "$allow_unsafe")" || return 1

	local size_human="" size_bytes_dl="" dl_quant=""
	size_bytes_dl="$(_file_size_bytes "$downloaded_path")"
	size_human="$(_models_get_size_human "$downloaded_path")"
	print_success "Downloaded and verified: ${filename} (${size_human}${verified_sha256:+, sha256=${verified_sha256:0:16}...})"
	dl_quant="$(_models_get_quant "$filename")"
	init_usage_db >/dev/null 2>&1 || true
	register_model_inventory "$filename" "$downloaded_path" "$repo" "$size_bytes_dl" "$dl_quant" "$pin_revision" "$verified_sha256"
	return 0
}

# =============================================================================
# Command: search
# =============================================================================

cmd_search() {
	local query=""
	local limit=10

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--limit)
			limit="$2"
			shift 2
			;;
		-*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "$query" ]]; then
				query="$1"
			else
				query="${query} $1"
			fi
			shift
			;;
		esac
	done

	if [[ -z "$query" ]]; then
		print_error "Search query is required"
		print_info "Usage: local-model-helper.sh search \"qwen3 8b\""
		return 1
	fi

	print_info "Searching HuggingFace for GGUF models: ${query}..."

	# URL-encode the query
	local encoded_query
	encoded_query="$(printf '%s' "$query" | sed 's/ /+/g')"

	local search_url="${HF_API}/models?search=${encoded_query}+gguf&filter=gguf&sort=downloads&direction=-1&limit=${limit}"
	local results
	results="$(curl -sL "$search_url" 2>/dev/null || echo "")"

	if [[ -z "$results" ]] || [[ "$results" == "[]" ]]; then
		print_info "No results found for: ${query}"
		print_info "Try broader terms or check HuggingFace directly"
		return 0
	fi

	if ! suppress_stderr command -v jq; then
		print_error "jq is required for search results parsing"
		echo "$results"
		return 0
	fi

	# Parse and display results
	printf "%-50s %12s %10s\n" "REPOSITORY" "DOWNLOADS" "UPDATED"
	printf "%-50s %12s %10s\n" "----------" "---------" "-------"

	echo "$results" | jq -r '.[] | [.modelId, (.downloads // 0 | tostring), (.lastModified // "-" | split("T")[0])] | @tsv' 2>/dev/null |
		while IFS=$'\t' read -r model_id downloads updated; do
			printf "%-50s %12s %10s\n" "$model_id" "$downloads" "$updated"
		done

	echo ""
	print_info "Download: local-model-helper.sh download <repo> --quant Q4_K_M"
	return 0
}
