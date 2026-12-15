#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

# MuAPI Helper - REST API client for MuAPI (muapi.ai)
# Part of AI DevOps Framework
# Multimodal AI API for image, video, audio, VFX, workflows, and agents

set -euo pipefail

# Source shared constants
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)" || exit
if [[ -f "${SCRIPT_DIR}/shared-constants.sh" ]]; then
	source "${SCRIPT_DIR}/shared-constants.sh"
fi

# Constants
readonly MUAPI_BASE="https://api.muapi.ai/api/v1"
readonly MUAPI_AGENTS_BASE="https://api.muapi.ai/agents"
readonly MUAPI_DEFAULT_POLL_INTERVAL=2
readonly MUAPI_DEFAULT_TIMEOUT=300

# Print helpers (fallback if shared-constants not loaded)
if ! command -v print_info &>/dev/null; then
	print_info() { echo "[INFO] $*"; }
	print_success() { echo "[OK] $*"; }
	print_error() { echo "[ERROR] $*" >&2; }
	print_warning() { echo "[WARN] $*"; }
fi

# Load API key from credentials
load_api_key() {
	if [[ -n "${MUAPI_API_KEY:-}" ]]; then
		return 0
	fi

	local cred_file="${HOME}/.config/aidevops/credentials.sh"
	if [[ -f "${cred_file}" ]]; then
		# shellcheck disable=SC1090  # credentials path resolved at runtime
		source "${cred_file}"
	fi

	# Try gopass
	if [[ -z "${MUAPI_API_KEY:-}" ]] && command -v gopass &>/dev/null; then
		MUAPI_API_KEY="$(gopass show -o "aidevops/MUAPI_API_KEY" 2>/dev/null)" || true
	fi

	if [[ -z "${MUAPI_API_KEY:-}" ]]; then
		print_error "MUAPI_API_KEY not set"
		print_info "Run: aidevops secret set MUAPI_API_KEY"
		print_info "Or add to ~/.config/aidevops/credentials.sh"
		return 1
	fi

	export MUAPI_API_KEY
	return 0
}

# Make authenticated API request to main API
api_request() {
	local method="$1"
	local url="$2"
	shift 2

	curl -s -X "${method}" \
		"${url}" \
		-H "x-api-key: ${MUAPI_API_KEY}" \
		-H "Content-Type: application/json" \
		"$@"
}

# Poll task until completion
poll_task() {
	local request_id="$1"
	local interval="${2:-${MUAPI_DEFAULT_POLL_INTERVAL}}"
	local timeout="${3:-${MUAPI_DEFAULT_TIMEOUT}}"
	local output_file="${4:-}"
	local elapsed=0

	while [[ "${elapsed}" -lt "${timeout}" ]]; do
		local response
		response=$(api_request GET "${MUAPI_BASE}/predictions/${request_id}/result")

		local status
		status=$(echo "${response}" | jq -r '.data.status // .status // "unknown"' 2>/dev/null)

		case "${status}" in
		completed)
			print_success "Task complete (${elapsed}s)"
			# Extract output URLs
			local outputs
			outputs=$(echo "${response}" | jq -r '.data.outputs[]? // .outputs[]? // empty' 2>/dev/null)
			if [[ -n "${outputs}" ]]; then
				echo "${outputs}"
			else
				echo "${response}" | jq . 2>/dev/null || echo "${response}"
			fi
			save_output "${response}" "${output_file}"
			return 0
			;;
		failed)
			print_error "Task failed"
			local error_msg
			error_msg=$(echo "${response}" | jq -r '.data.error // .error // "unknown error"' 2>/dev/null)
			print_error "${error_msg}"
			return 1
			;;
		processing | created | pending)
			printf "\r[INFO] Status: %s (%ds/%ds)" "${status}" "${elapsed}" "${timeout}"
			sleep "${interval}"
			elapsed=$((elapsed + interval))
			;;
		*)
			print_warning "Unknown status: ${status}"
			sleep "${interval}"
			elapsed=$((elapsed + interval))
			;;
		esac
	done

	echo ""
	print_error "Timeout after ${timeout}s. Task ${request_id} still ${status:-unknown}"
	print_info "Check later: muapi-helper.sh status ${request_id}"
	return 1
}

# Save output to file
save_output() {
	local response="$1"
	local output_file="$2"

	if [[ -z "${output_file}" ]]; then
		return 0
	fi

	mkdir -p "$(dirname "${output_file}")"
	echo "${response}" | jq . >"${output_file}"
	print_info "Response saved to: ${output_file}"
	return 0
}

# Submit and optionally poll a generation task
submit_and_poll() {
	local endpoint="$1"
	local payload="$2"
	local poll_interval="${3:-${MUAPI_DEFAULT_POLL_INTERVAL}}"
	local timeout="${4:-${MUAPI_DEFAULT_TIMEOUT}}"
	local output_file="${5:-}"
	local webhook="${6:-}"

	load_api_key || return 1

	local url="${MUAPI_BASE}/${endpoint}"
	if [[ -n "${webhook}" ]]; then
		url="${url}?webhook=${webhook}"
	fi

	print_info "Submitting to ${endpoint}..."

	local response
	response=$(api_request POST "${url}" -d "${payload}")

	# Check for errors
	local error
	error=$(echo "${response}" | jq -r '.error // empty' 2>/dev/null)
	if [[ -n "${error}" ]]; then
		print_error "API error: ${error}"
		echo "${response}" | jq . 2>/dev/null || echo "${response}"
		return 1
	fi

	# Extract request_id
	local request_id
	request_id=$(echo "${response}" | jq -r '.data.request_id // .request_id // .data.id // .id // empty' 2>/dev/null)

	if [[ -z "${request_id}" ]]; then
		# Might be a sync response or immediate result
		local status
		status=$(echo "${response}" | jq -r '.data.status // .status // empty' 2>/dev/null)
		if [[ "${status}" == "completed" ]]; then
			print_success "Task complete"
			echo "${response}" | jq -r '.data.outputs[]? // .outputs[]? // empty' 2>/dev/null
			save_output "${response}" "${output_file}"
			return 0
		fi
		print_error "No request_id in response"
		echo "${response}" | jq . 2>/dev/null || echo "${response}"
		return 1
	fi

	print_info "Request ID: ${request_id}"

	if [[ -n "${webhook}" ]]; then
		print_info "Webhook configured — results will be sent to: ${webhook}"
		echo "${request_id}"
		return 0
	fi

	poll_task "${request_id}" "${poll_interval}" "${timeout}" "${output_file}"
}

# --- Commands ---

# Parse arguments for cmd_flux — sets _flux_* globals
# Returns 1 on unknown option or duplicate positional arg
_parse_flux_args() {
	_flux_prompt=""
	_flux_image=""
	_flux_mask_image=""
	_flux_size="1024*1024"
	_flux_steps=28
	_flux_seed=-1
	_flux_guidance=3.5
	_flux_num_images=1
	_flux_strength=0.8
	_flux_poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	_flux_timeout="${MUAPI_DEFAULT_TIMEOUT}"
	_flux_output_file=""
	_flux_webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			_flux_image="$2"
			shift 2
			;;
		--mask)
			_flux_mask_image="$2"
			shift 2
			;;
		--size)
			_flux_size="$2"
			shift 2
			;;
		--steps)
			_flux_steps="$2"
			shift 2
			;;
		--seed)
			_flux_seed="$2"
			shift 2
			;;
		--guidance)
			_flux_guidance="$2"
			shift 2
			;;
		--num)
			_flux_num_images="$2"
			shift 2
			;;
		--strength)
			_flux_strength="$2"
			shift 2
			;;
		--poll)
			_flux_poll_interval="$2"
			shift 2
			;;
		--timeout)
			_flux_timeout="$2"
			shift 2
			;;
		--output | -o)
			_flux_output_file="$2"
			shift 2
			;;
		--webhook)
			_flux_webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${_flux_prompt}" ]]; then
				_flux_prompt="$1"
			else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done
	return 0
}

# Flux Dev image generation
cmd_flux() {
	_parse_flux_args "$@" || return 1

	if [[ -z "${_flux_prompt}" ]]; then
		print_error "Prompt is required"
		print_info "Usage: muapi-helper.sh flux \"your prompt\" [--size 1024*1024] [--steps 28]"
		return 1
	fi

	local payload
	payload=$(jq -n \
		--arg prompt "${_flux_prompt}" \
		--arg image "${_flux_image}" \
		--arg mask "${_flux_mask_image}" \
		--arg size "${_flux_size}" \
		--argjson steps "${_flux_steps}" \
		--argjson seed "${_flux_seed}" \
		--argjson guidance "${_flux_guidance}" \
		--argjson num "${_flux_num_images}" \
		--argjson strength "${_flux_strength}" \
		'{
            prompt: $prompt,
            size: $size,
            num_inference_steps: $steps,
            seed: $seed,
            guidance_scale: $guidance,
            num_images: $num
        }
        + (if $image != "" then {image: $image, strength: $strength} else {} end)
        + (if $mask != "" then {mask_image: $mask} else {} end)')

	submit_and_poll "flux-dev-image" "${payload}" \
		"${_flux_poll_interval}" "${_flux_timeout}" \
		"${_flux_output_file}" "${_flux_webhook}"
	return $?
}

# Parse arguments for cmd_effects — sets _effects_* globals
# Returns 1 on unknown option or duplicate positional arg
_parse_effects_args() {
	_effects_prompt=""
	_effects_image_url=""
	_effects_effect_name=""
	_effects_aspect_ratio="16:9"
	_effects_resolution="480p"
	_effects_quality="medium"
	_effects_duration=5
	_effects_poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	_effects_timeout="${MUAPI_DEFAULT_TIMEOUT}"
	_effects_output_file=""
	_effects_webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			_effects_image_url="$2"
			shift 2
			;;
		--effect)
			_effects_effect_name="$2"
			shift 2
			;;
		--ratio)
			_effects_aspect_ratio="$2"
			shift 2
			;;
		--resolution)
			_effects_resolution="$2"
			shift 2
			;;
		--quality)
			_effects_quality="$2"
			shift 2
			;;
		--duration)
			_effects_duration="$2"
			shift 2
			;;
		--poll)
			_effects_poll_interval="$2"
			shift 2
			;;
		--timeout)
			_effects_timeout="$2"
			shift 2
			;;
		--output | -o)
			_effects_output_file="$2"
			shift 2
			;;
		--webhook)
			_effects_webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${_effects_prompt}" ]]; then
				_effects_prompt="$1"
			else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done
	return 0
}

# AI Video Effects / VFX / Motion Controls (shared endpoint)
cmd_effects() {
	_parse_effects_args "$@" || return 1

	if [[ -z "${_effects_prompt}" ]]; then
		print_error "Prompt is required"
		print_info "Usage: muapi-helper.sh video-effects \"prompt\" --image URL --effect \"Effect Name\""
		return 1
	fi

	if [[ -z "${_effects_image_url}" ]]; then
		print_error "Image URL is required (--image)"
		return 1
	fi

	if [[ -z "${_effects_effect_name}" ]]; then
		print_error "Effect name is required (--effect)"
		return 1
	fi

	local payload
	payload=$(jq -n \
		--arg prompt "${_effects_prompt}" \
		--arg image_url "${_effects_image_url}" \
		--arg name "${_effects_effect_name}" \
		--arg aspect_ratio "${_effects_aspect_ratio}" \
		--arg resolution "${_effects_resolution}" \
		--arg quality "${_effects_quality}" \
		--argjson duration "${_effects_duration}" \
		'{
            prompt: $prompt,
            image_url: $image_url,
            name: $name,
            aspect_ratio: $aspect_ratio,
            resolution: $resolution,
            quality: $quality,
            duration: $duration
        }')

	submit_and_poll "generate_wan_ai_effects" "${payload}" \
		"${_effects_poll_interval}" "${_effects_timeout}" \
		"${_effects_output_file}" "${_effects_webhook}"
	return $?
}

# Music generation (Suno)
cmd_music() {
	local prompt=""
	local action="create"
	local audio_url=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--remix)
			action="remix"
			shift
			;;
		--extend)
			action="extend"
			shift
			;;
		--audio)
			audio_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${prompt}" ]]; then
				prompt="$1"
			else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done

	if [[ -z "${prompt}" ]]; then
		print_error "Prompt is required"
		print_info "Usage: muapi-helper.sh music \"upbeat electronic track\" [--remix|--extend] [--audio URL]"
		return 1
	fi

	local endpoint
	case "${action}" in
	create) endpoint="suno-create-music" ;;
	remix) endpoint="suno-remix-music" ;;
	extend) endpoint="suno-extend-music" ;;
	*)
		print_error "Unknown action: ${action}"
		return 1
		;;
	esac

	local payload
	if [[ -n "${audio_url}" ]]; then
		payload=$(jq -n --arg prompt "${prompt}" --arg audio "${audio_url}" \
			'{prompt: $prompt, audio_url: $audio}')
	else
		payload=$(jq -n --arg prompt "${prompt}" '{prompt: $prompt}')
	fi

	submit_and_poll "${endpoint}" "${payload}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Lip-sync
cmd_lipsync() {
	local video_url=""
	local audio_url=""
	local model="sync-lipsync"
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--video)
			video_url="$2"
			shift 2
			;;
		--audio)
			audio_url="$2"
			shift 2
			;;
		--model)
			model="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	if [[ -z "${video_url}" ]] || [[ -z "${audio_url}" ]]; then
		print_error "Both --video and --audio are required"
		print_info "Usage: muapi-helper.sh lipsync --video URL --audio URL [--model sync-lipsync]"
		return 1
	fi

	local endpoint
	case "${model}" in
	sync-lipsync | sync) endpoint="sync-lipsync" ;;
	latentsync | latent) endpoint="latentsync-video" ;;
	creatify) endpoint="creatify-lipsync" ;;
	veed) endpoint="veed-lipsync" ;;
	*)
		print_error "Unknown lipsync model: ${model}"
		return 1
		;;
	esac

	local payload
	payload=$(jq -n --arg video "${video_url}" --arg audio "${audio_url}" \
		'{video_url: $video, audio_url: $audio}')

	submit_and_poll "${endpoint}" "${payload}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Agent operations
cmd_agent_create() {
	local prompt="${1:-}"

	if [[ -z "${prompt}" ]]; then
		print_error "Prompt is required"
		print_info "Usage: muapi-helper.sh agent-create \"I want an agent that...\""
		return 1
	fi

	load_api_key || return 1

	local payload
	payload=$(jq -n --arg prompt "${prompt}" '{prompt: $prompt}')

	local response
	response=$(api_request POST "${MUAPI_AGENTS_BASE}/quick-create" -d "${payload}")

	echo "${response}" | jq . 2>/dev/null || echo "${response}"
	return 0
}

cmd_agent_chat() {
	local agent_id="${1:-}"
	local message="${2:-}"
	local conversation_id="${3:-}"

	if [[ -z "${agent_id}" ]] || [[ -z "${message}" ]]; then
		print_error "Agent ID and message are required"
		print_info "Usage: muapi-helper.sh agent-chat <agent-id> \"message\" [conversation-id]"
		return 1
	fi

	load_api_key || return 1

	local payload
	if [[ -n "${conversation_id}" ]]; then
		payload=$(jq -n --arg msg "${message}" --arg cid "${conversation_id}" \
			'{message: $msg, conversation_id: $cid}')
	else
		payload=$(jq -n --arg msg "${message}" '{message: $msg}')
	fi

	local response
	response=$(api_request POST "${MUAPI_AGENTS_BASE}/${agent_id}/chat" -d "${payload}")

	echo "${response}" | jq . 2>/dev/null || echo "${response}"
	return 0
}

cmd_agent_list() {
	load_api_key || return 1

	local response
	response=$(api_request GET "${MUAPI_AGENTS_BASE}/user/agents")

	echo "${response}" | jq . 2>/dev/null || echo "${response}"
	return 0
}

cmd_agent_skills() {
	load_api_key || return 1

	local response
	response=$(api_request GET "${MUAPI_AGENTS_BASE}/skills")

	echo "${response}" | jq . 2>/dev/null || echo "${response}"
	return 0
}

# --- Specialized Apps ---

# Generic specialized app submission (shared logic)
submit_specialized() {
	local endpoint="$1"
	local image_url="$2"
	shift 2
	local extra_payload="${1:-}"
	[[ -n "$extra_payload" ]] || extra_payload="{}"
	local poll_interval="${2:-${MUAPI_DEFAULT_POLL_INTERVAL}}"
	local timeout="${3:-${MUAPI_DEFAULT_TIMEOUT}}"
	local output_file="${4:-}"
	local webhook="${5:-}"

	if [[ -z "${image_url}" ]]; then
		print_error "Image URL is required (--image)"
		return 1
	fi

	local payload
	payload=$(echo "${extra_payload}" | jq --arg url "${image_url}" '. + {image_url: $url}')

	submit_and_poll "${endpoint}" "${payload}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Face swap (image or video)
cmd_face_swap() {
	local image_url=""
	local face_url=""
	local mode="image"
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--face)
			face_url="$2"
			shift 2
			;;
		--video)
			image_url="$2"
			mode="video"
			shift 2
			;;
		--mode)
			mode="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	if [[ -z "${image_url}" ]]; then
		print_error "Source URL is required (--image or --video)"
		print_info "Usage: muapi-helper.sh face-swap --image URL --face URL [--mode image|video]"
		return 1
	fi

	if [[ -z "${face_url}" ]]; then
		print_error "Face reference URL is required (--face)"
		return 1
	fi

	local endpoint
	case "${mode}" in
	image) endpoint="ai-image-face-swap" ;;
	video) endpoint="ai-video-face-swap" ;;
	*)
		print_error "Unknown mode: ${mode} (use image or video)"
		return 1
		;;
	esac

	local extra
	extra=$(jq -n --arg face "${face_url}" '{face_image: $face}')

	submit_specialized "${endpoint}" "${image_url}" "${extra}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Image upscaling
cmd_upscale() {
	local image_url=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	submit_specialized "ai-image-upscale" "${image_url}" "{}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Background removal
cmd_bg_remove() {
	local image_url=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	submit_specialized "ai-background-remover" "${image_url}" "{}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Dress change
cmd_dress_change() {
	local image_url=""
	local prompt=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${prompt}" ]]; then prompt="$1"; else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done

	local extra
	if [[ -n "${prompt}" ]]; then
		extra=$(jq -n --arg p "${prompt}" '{prompt: $p}')
	else
		extra="{}"
	fi

	submit_specialized "ai-dress-change" "${image_url}" "${extra}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Stylization (Ghibli/Anime)
cmd_stylize() {
	local image_url=""
	local style="ghibli"
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--style)
			style="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	local endpoint
	case "${style}" in
	ghibli) endpoint="ai-ghibli-style" ;;
	anime) endpoint="ai-anime-generator" ;;
	*)
		print_error "Unknown style: ${style} (use ghibli or anime)"
		return 1
		;;
	esac

	submit_specialized "${endpoint}" "${image_url}" "{}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Product shot
cmd_product_shot() {
	local image_url=""
	local prompt=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${prompt}" ]]; then prompt="$1"; else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done

	local extra
	if [[ -n "${prompt}" ]]; then
		extra=$(jq -n --arg p "${prompt}" '{prompt: $p}')
	else
		extra="{}"
	fi

	submit_specialized "ai-product-shot" "${image_url}" "${extra}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Object eraser
cmd_object_erase() {
	local image_url=""
	local mask_url=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--mask)
			mask_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	local extra
	if [[ -n "${mask_url}" ]]; then
		extra=$(jq -n --arg m "${mask_url}" '{mask_url: $m}')
	else
		extra="{}"
	fi

	submit_specialized "ai-object-eraser" "${image_url}" "${extra}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Image extension (outpainting)
cmd_image_extend() {
	local image_url=""
	local prompt=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			if [[ -z "${prompt}" ]]; then prompt="$1"; else
				print_error "Unexpected argument: $1"
				return 1
			fi
			shift
			;;
		esac
	done

	local extra
	if [[ -n "${prompt}" ]]; then
		extra=$(jq -n --arg p "${prompt}" '{prompt: $p}')
	else
		extra="{}"
	fi

	submit_specialized "ai-image-extension" "${image_url}" "${extra}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Skin enhancer
cmd_skin_enhance() {
	local image_url=""
	local poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	local timeout="${MUAPI_DEFAULT_TIMEOUT}"
	local output_file=""
	local webhook=""

	while [[ $# -gt 0 ]]; do
		case "$1" in
		--image)
			image_url="$2"
			shift 2
			;;
		--poll)
			poll_interval="$2"
			shift 2
			;;
		--timeout)
			timeout="$2"
			shift 2
			;;
		--output | -o)
			output_file="$2"
			shift 2
			;;
		--webhook)
			webhook="$2"
			shift 2
			;;
		--*)
			print_error "Unknown option: $1"
			return 1
			;;
		*)
			print_error "Unexpected argument: $1"
			return 1
			;;
		esac
	done

	submit_specialized "ai-skin-enhancer" "${image_url}" "{}" "${poll_interval}" "${timeout}" "${output_file}" "${webhook}"
	return $?
}

# Validate that an option flag received a non-empty value
_require_opt_val() {
	local flag="$1"
	local arg_count="$2"
	local val="$3"
	if [[ "${arg_count}" -lt 2 || -z "${val}" ]]; then
		print_error "${flag} requires a value"
		return 1
	fi
	return 0
}

# Parse arguments for cmd_edit — sets _edit_* globals
_parse_edit_args() {
	_edit_model=""
	_edit_prompt=""
	_edit_images=()
	_edit_aspect_ratio=""
	_edit_resolution=""
	_edit_format=""
	_edit_download=""
	_edit_no_download=0
	_edit_poll_interval="${MUAPI_DEFAULT_POLL_INTERVAL}"
	_edit_timeout="${MUAPI_DEFAULT_TIMEOUT}"
	_edit_output_file=""
	_edit_webhook=""

	while [[ $# -gt 0 ]]; do
		local arg="$1"
		local val="${2:-}"
		case "${arg}" in
		--model | -m)
			_edit_model="${val}"
			shift 2
			;;
		--image)
			_edit_images+=("${val}")
			shift 2
			;;
		--aspect | --aspect-ratio | --ratio)
			_require_opt_val "${arg}" "$#" "${val}" || return 1
			_edit_aspect_ratio="${val}"
			shift 2
			;;
		--resolution)
			_require_opt_val "${arg}" "$#" "${val}" || return 1
			_edit_resolution="${val}"
			shift 2
			;;
		--format | --output-format)
			_require_opt_val "${arg}" "$#" "${val}" || return 1
			_edit_format="${val}"
			shift 2
			;;
		--download | -d)
			_edit_download="${val}"
			shift 2
			;;
		--no-download)
			_edit_no_download=1
			shift
			;;
		--poll)
			_edit_poll_interval="${val}"
			shift 2
			;;
		--timeout)
			_edit_timeout="${val}"
			shift 2
			;;
		--output | -o)
			_edit_output_file="${val}"
			shift 2
			;;
		--webhook)
			_edit_webhook="${val}"
			shift 2
			;;
		--*)
			print_error "Invalid edit flag: ${arg}"
			return 1
			;;
		*)
			if [[ -z "${_edit_prompt}" ]]; then
				_edit_prompt="${arg}"
			else
				print_error "Extra positional edit arg: ${arg}"
				return 1
			fi
			shift
			;;
		esac
	done
	return 0
}

# Derive a safe local destination filename from an output URL and model slug
_muapi_default_download_path() {
	local model_id="$1"
	local media_url="$2"
	local safe_model="${model_id//[^A-Za-z0-9._-]/-}"
	local clean_url="${media_url%%\?*}"
	local ext="${clean_url##*.}"
	case "${ext}" in
	png | jpg | jpeg | webp | gif | mp4 | wav | mp3) ;;
	*) ext="png" ;;
	esac
	printf 'muapi-%s-%s.%s\n' "${safe_model}" "$(date +%Y%m%d-%H%M%S)" "${ext}"
	return 0
}

# Generic image-edit endpoint (GH#42395, GH#43065): submits images_list as a JSON array,
# optional aspect_ratio/resolution/output_format, polls /predictions/{id}/result, and downloads outputs[0] locally.
cmd_edit() {
	_parse_edit_args "$@" || return 1

	if [[ -z "${_edit_model}" ]]; then
		print_error "Model ID is required (--model)"
		print_info "Usage: muapi-helper.sh edit --model <id> --image URL [--image URL] [--aspect RATIO] [--resolution RES] [--format FMT] [--download FILE] \"<prompt>\""
		return 1
	fi
	if [[ ! "${_edit_model}" =~ ^[A-Za-z0-9._/-]+$ || "${_edit_model}" == *".."* ]]; then
		print_error "Invalid model ID: ${_edit_model}"
		return 1
	fi
	if [[ "${#_edit_images[@]}" -eq 0 ]]; then
		print_error "At least one --image URL is required"
		return 1
	fi
	if [[ -z "${_edit_prompt}" ]]; then
		print_error "Edit prompt is required"
		return 1
	fi

	local images_json="" payload=""
	images_json=$(printf '%s\n' "${_edit_images[@]}" | jq -R . | jq -s .) || return 1
	payload=$(jq -n \
		--arg prompt "${_edit_prompt}" \
		--argjson images_list "${images_json}" \
		--arg aspect_ratio "${_edit_aspect_ratio}" \
		--arg resolution "${_edit_resolution}" \
		--arg output_format "${_edit_format}" \
		'{prompt: $prompt, images_list: $images_list}
		+ (if $aspect_ratio != "" then {aspect_ratio: $aspect_ratio} else {} end)
		+ (if $resolution != "" then {resolution: $resolution} else {} end)
		+ (if $output_format != "" then {output_format: $output_format} else {} end)') || return 1

	if [[ -n "${_edit_webhook}" || "${_edit_no_download}" -eq 1 ]]; then
		submit_and_poll "${_edit_model}" "${payload}" \
			"${_edit_poll_interval}" "${_edit_timeout}" \
			"${_edit_output_file}" "${_edit_webhook}"
		return $?
	fi

	local poll_output="" first_url="" dest_path="" poll_line=""
	poll_output=$(submit_and_poll "${_edit_model}" "${payload}" \
		"${_edit_poll_interval}" "${_edit_timeout}" \
		"${_edit_output_file}" "") || return $?

	while IFS= read -r poll_line; do
		if [[ "${poll_line}" =~ ^https?:// ]]; then
			first_url="${poll_line}"
			break
		fi
	done <<<"${poll_output}"
	if [[ -z "${first_url}" ]]; then
		printf '%s\n' "${poll_output}"
		return 0
	fi

	dest_path="${_edit_download}"
	if [[ -z "${dest_path}" ]]; then
		dest_path=$(_muapi_default_download_path "${_edit_model}" "${first_url}")
	fi
	mkdir -p "$(dirname "${dest_path}")" || return 1
	if ! curl -fsSL --max-time "${_edit_timeout}" -o "${dest_path}" "${first_url}"; then
		print_error "Failed to download edited image from ${first_url}"
		return 1
	fi
	print_success "Downloaded edited image: ${dest_path}" >&2
	printf '%s\n' "${dest_path}"
	return 0
}

# List live MuAPI model catalog (GH#42395)
cmd_models() {
	local filter="${1:-}"
	load_api_key || return 1

	local response=""
	response=$(api_request GET "${MUAPI_BASE}/models")
	if [[ -n "${filter}" ]]; then
		printf '%s\n' "${response}" | jq --arg q "${filter}" '
			if type == "array" then map(select((tostring | ascii_downcase) | contains($q | ascii_downcase)))
			elif (.data? | type) == "array" then (.data | map(select((tostring | ascii_downcase) | contains($q | ascii_downcase))))
			else . end' 2>/dev/null || printf '%s\n' "${response}"
		return 0
	fi
	printf '%s\n' "${response}" | jq . 2>/dev/null || printf '%s\n' "${response}"
	return 0
}

# --- Credits & Usage ---

# Check credit balance
cmd_balance() {
	load_api_key || return 1

	local response
	response=$(api_request GET "${MUAPI_BASE}/account/balance")

	echo "${response}" | jq . || echo "${response}"
	return 0
}

# Check usage history
cmd_usage() {
	load_api_key || return 1

	local response
	response=$(api_request GET "${MUAPI_BASE}/payments/usage")

	echo "${response}" | jq . || echo "${response}"
	return 0
}

# Check task status
cmd_status() {
	local request_id="${1:-}"

	if [[ -z "${request_id}" ]]; then
		print_error "Request ID is required"
		print_info "Usage: muapi-helper.sh status <request-id>"
		return 1
	fi

	load_api_key || return 1

	local response
	response=$(api_request GET "${MUAPI_BASE}/predictions/${request_id}/result")

	echo "${response}" | jq . 2>/dev/null || echo "${response}"
	return 0
}

# Help: command listing
_show_help_commands() {
	cat <<'EOF'
MuAPI Helper - REST API client for MuAPI (muapi.ai)

Usage: muapi-helper.sh <command> [arguments] [options]

Commands:
  edit <prompt>           Edit image(s) with any catalog model (--model, --image, --download)
  models [filter]         List live MuAPI model catalog (GET /api/v1/models)
  flux <prompt>           Generate image with Flux Dev
  video-effects <prompt>  Apply AI video effects to an image
  vfx <prompt>            Apply VFX (explosions, etc.) to an image
  motion <prompt>         Apply motion controls to an image
  music <prompt>          Generate music with Suno
  lipsync                 Lip-sync video with audio
  face-swap               Swap faces in images or videos
  upscale                 Upscale image resolution
  bg-remove               Remove image background
  dress-change [prompt]   Change outfit on a subject
  stylize                 Apply Ghibli or anime style
  product-shot [prompt]   Generate product photography background
  object-erase            Remove objects with inpainting
  image-extend [prompt]   Outpaint beyond image borders
  skin-enhance            Professional skin retouching
  balance                 Check credit balance
  usage                   Check usage history
  agent-create <prompt>   Create an AI agent from a goal
  agent-chat <id> <msg>   Chat with an agent
  agent-list              List your agents
  agent-skills            List available agent skills
  status <request-id>     Check task status
  help                    Show this help
EOF
	return 0
}

# Help: per-command option reference
_show_help_options() {
	cat <<'EOF'
Common Options:
  --poll <seconds>        Poll interval (default: 2)
  --timeout <seconds>     Timeout (default: 300)
  --output, -o <file>     Save full response JSON to file
  --webhook <url>         Receive results via webhook instead of polling

Edit Options:
  --model, -m <id>        Catalog model ID (required, e.g., nano-banana-3-edit, seedream-5.5-edit)
  --image <url>           Source image URL (required; repeatable, sent as JSON images_list array)
  --aspect <ratio>        Optional output aspect ratio (aliases: --aspect-ratio, --ratio; e.g., 1:1, 16:9, auto)
  --resolution <res>      Optional output resolution (e.g., 1K, 2K, 4K)
  --format <fmt>          Optional output format (alias: --output-format; e.g., png, jpeg, webp)
  --download, -d <file>   Download outputs[0] to FILE (default: ./muapi-<model>-<ts>.<ext>)
  --no-download           Print output URL(s) instead of downloading locally

Flux Options:
  --image <url>           Reference image for img2img
  --mask <url>            Mask image for inpainting
  --size <WxH>            Output size (default: 1024*1024)
  --steps <n>             Inference steps (default: 28)
  --seed <n>              Seed for reproducibility (-1 = random)
  --guidance <n>          CFG scale (default: 3.5)
  --num <n>               Number of images (1-4, default: 1)
  --strength <n>          Img2img strength (0.0-1.0, default: 0.8)

Effects/VFX/Motion Options:
  --image <url>           Source image URL (required)
  --effect <name>         Effect name (required, e.g., "Cakeify", "Car Explosion", "360 Orbit")
  --ratio <ratio>         Aspect ratio (1:1, 9:16, 16:9, default: 16:9)
  --resolution <res>      Resolution (480p, 720p, default: 480p)
  --quality <q>           Quality (medium, high, default: medium)
  --duration <s>          Duration in seconds (5-10, default: 5)

Music Options:
  --remix                 Remix mode (requires --audio)
  --extend                Extend mode (requires --audio)
  --audio <url>           Source audio URL for remix/extend

Lipsync Options:
  --video <url>           Video URL (required)
  --audio <url>           Audio URL (required)
  --model <name>          Model: sync-lipsync, latentsync, creatify, veed (default: sync-lipsync)

Face Swap Options:
  --image <url>           Source image URL (image mode, required)
  --video <url>           Source video URL (sets mode to video)
  --face <url>            Face reference image URL (required)
  --mode <image|video>    Swap mode (default: image)

Stylize Options:
  --image <url>           Source image URL (required)
  --style <name>          Style: ghibli, anime (default: ghibli)

Object Erase Options:
  --image <url>           Source image URL (required)
  --mask <url>            Mask image URL (white=erase area)
EOF
	return 0
}

# Help: usage examples and environment
_show_help_examples() {
	cat <<'EOF'
Examples:
  # Edit product image and download output
  muapi-helper.sh edit --model nano-banana-3-edit --image https://example.com/product.jpg --download edited.png "make the background pure white"

  # Query live model catalog
  muapi-helper.sh models edit

  # Generate an image
  muapi-helper.sh flux "A cyberpunk city at night" --size 1024*1024

  # Apply video effect
  muapi-helper.sh video-effects "a cute kitten" --image https://example.com/cat.jpg --effect "Cakeify"

  # Apply VFX
  muapi-helper.sh vfx "a car scene" --image https://example.com/car.jpg --effect "Car Explosion"

  # Apply motion
  muapi-helper.sh motion "a portrait" --image https://example.com/person.jpg --effect "360 Orbit"

  # Generate music
  muapi-helper.sh music "upbeat electronic track with synths and bass"

  # Lip-sync
  muapi-helper.sh lipsync --video https://example.com/video.mp4 --audio https://example.com/audio.mp3

  # Face swap
  muapi-helper.sh face-swap --image https://example.com/photo.jpg --face https://example.com/face.jpg

  # Upscale image
  muapi-helper.sh upscale --image https://example.com/lowres.jpg

  # Remove background
  muapi-helper.sh bg-remove --image https://example.com/product.jpg

  # Ghibli stylization
  muapi-helper.sh stylize --image https://example.com/photo.jpg --style ghibli

  # Product photography
  muapi-helper.sh product-shot --image https://example.com/product.jpg "white studio"

  # Check credit balance
  muapi-helper.sh balance

  # Create an agent
  muapi-helper.sh agent-create "I want an agent that creates minimalist brand assets"

  # Chat with an agent
  muapi-helper.sh agent-chat agent_abc123 "Design a Vapor logo"

  # Check task status
  muapi-helper.sh status abc123-def456

Environment:
  MUAPI_API_KEY  API key (get from https://muapi.ai/access-keys)
                 Store via: aidevops secret set MUAPI_API_KEY
EOF
	return 0
}

# Show help
show_help() {
	_show_help_commands
	_show_help_options
	_show_help_examples
	return 0
}

# Main
main() {
	local command="${1:-help}"
	shift 2>/dev/null || true

	case "${command}" in
	edit) cmd_edit "$@" ;;
	models) cmd_models "$@" ;;
	flux) cmd_flux "$@" ;;
	video-effects) cmd_effects "$@" ;;
	vfx) cmd_effects "$@" ;;
	motion) cmd_effects "$@" ;;
	music) cmd_music "$@" ;;
	lipsync) cmd_lipsync "$@" ;;
	face-swap) cmd_face_swap "$@" ;;
	upscale) cmd_upscale "$@" ;;
	bg-remove) cmd_bg_remove "$@" ;;
	dress-change) cmd_dress_change "$@" ;;
	stylize) cmd_stylize "$@" ;;
	product-shot) cmd_product_shot "$@" ;;
	object-erase) cmd_object_erase "$@" ;;
	image-extend) cmd_image_extend "$@" ;;
	skin-enhance) cmd_skin_enhance "$@" ;;
	balance) cmd_balance "$@" ;;
	usage) cmd_usage "$@" ;;
	agent-create) cmd_agent_create "$@" ;;
	agent-chat) cmd_agent_chat "$@" ;;
	agent-list) cmd_agent_list "$@" ;;
	agent-skills) cmd_agent_skills "$@" ;;
	status) cmd_status "$@" ;;
	help | --help | -h) show_help ;;
	*)
		print_error "Unknown command: ${command}"
		show_help
		return 1
		;;
	esac
}

main "$@"
