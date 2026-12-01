#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# gsc-auth-lib.sh -- Google Search Console Application Default Credentials
# =============================================================================
# Shared by seo-export-gsc.sh and keyword-research-helper-webmaster.sh so both
# GSC paths resolve the same credential file and request the same scoped token
# (GH#36898). Callers check GSC_ACCESS_TOKEN first; this library covers ADC:
#
#   1. GOOGLE_APPLICATION_CREDENTIALS (authoritative when set)
#   2. ~/.config/aidevops/gsc-credentials.json
#   3. gcloud default ADC: ${CLOUDSDK_CONFIG:-~/.config/gcloud}/application_default_credentials.json
#      written by `gcloud auth application-default login`, including keyless
#      `--impersonate-service-account=<sa>` setups
#
# Tokens request the read-only scope unless the caller passes scopes; Search Console
# rejects unscoped service-account ADC tokens (GH#32843). Functions never log
# credentials. Token functions print results only and callers own their error
# messages; gsc_resolve_quota_project prints its own actionable errors.
#
# Usage: source "${SCRIPT_DIR}/gsc-auth-lib.sh"
# =============================================================================

# Include guard
[[ -n "${_GSC_AUTH_LIB_LOADED:-}" ]] && return 0
_GSC_AUTH_LIB_LOADED=1

GSC_ADC_SCOPE="https://www.googleapis.com/auth/webmasters.readonly"
GSC_SITE_VERIFICATION_SCOPE="https://www.googleapis.com/auth/siteverification"
GSC_WEBMASTERS_SCOPE="https://www.googleapis.com/auth/webmasters"

# Print the ADC file to use, or nothing when none is configured.
gsc_adc_credential_file() {
	local _aidevops_file="$HOME/.config/aidevops/gsc-credentials.json"
	local _gcloud_file="${CLOUDSDK_CONFIG:-$HOME/.config/gcloud}/application_default_credentials.json"
	if [[ -n "${GOOGLE_APPLICATION_CREDENTIALS:-}" ]]; then
		printf '%s\n' "$GOOGLE_APPLICATION_CREDENTIALS"
	elif [[ -f "$_aidevops_file" ]]; then
		printf '%s\n' "$_aidevops_file"
	elif [[ -f "$_gcloud_file" ]]; then
		printf '%s\n' "$_gcloud_file"
	fi
	return 0
}

# gsc_adc_access_token <credential-file> [comma-separated-scopes]
# Print a Search Console-scoped access token; return 1 when gcloud cannot
# produce one (missing file, missing gcloud, or a refresh/reauth failure).
gsc_adc_access_token() {
	local _cred_file="$1"
	local _scopes="${2:-$GSC_ADC_SCOPE}"
	local _token=""
	[[ -n "$_cred_file" && -f "$_cred_file" ]] || return 1
	_token=$(GOOGLE_APPLICATION_CREDENTIALS="$_cred_file" \
		gcloud auth application-default print-access-token --scopes="$_scopes" 2>/dev/null) || _token=""
	[[ -n "$_token" ]] || return 1
	printf '%s\n' "$_token"
	return 0
}

_gsc_auth_error() {
	local _msg="$1"
	if declare -F print_error >/dev/null 2>&1; then
		print_error "$_msg"
	else
		printf 'ERROR: %s\n' "$_msg" >&2
	fi
	return 0
}

# Print the quota project for the x-goog-user-project header, or nothing when
# none applies. Callers load GSC_QUOTA_PROJECT and GSC_ACCESS_TOKEN first.
# An explicit GSC_QUOTA_PROJECT wins; a static GSC_ACCESS_TOKEN needs none;
# user (authorized_user) ADC must carry quota_project_id. Returns 1 with an
# actionable message on stderr when the value is missing or invalid.
gsc_resolve_quota_project() {
	local _quota_project="${GSC_QUOTA_PROJECT:-}"
	if [[ -n "$_quota_project" ]]; then
		if [[ "$_quota_project" == *$'\r'* ]] || [[ "$_quota_project" == *$'\n'* ]]; then
			_gsc_auth_error "GSC_QUOTA_PROJECT contains invalid newline characters"
			return 1
		fi
		printf '%s\n' "$_quota_project"
		return 0
	fi

	if [[ -n "${GSC_ACCESS_TOKEN:-}" ]]; then
		return 0
	fi

	local _cred_file
	_cred_file=$(gsc_adc_credential_file)
	if [[ -z "$_cred_file" || ! -f "$_cred_file" ]]; then
		return 0
	fi

	local _credential_type
	_credential_type=$(jq -r '.type // empty' "$_cred_file" 2>/dev/null) || {
		_gsc_auth_error "Unable to read GOOGLE_APPLICATION_CREDENTIALS as JSON"
		return 1
	}

	if [[ "$_credential_type" != "authorized_user" ]]; then
		return 0
	fi

	_quota_project=$(jq -r '.quota_project_id // empty' "$_cred_file" 2>/dev/null) || {
		_gsc_auth_error "Unable to read quota_project_id from GOOGLE_APPLICATION_CREDENTIALS"
		return 1
	}

	if [[ -z "$_quota_project" ]]; then
		_gsc_auth_error "User ADC is missing a quota project"
		_gsc_auth_error "Run: gcloud auth application-default set-quota-project <project>"
		_gsc_auth_error "Or set GSC_QUOTA_PROJECT in ~/.config/aidevops/credentials.sh"
		return 1
	fi

	if [[ "$_quota_project" == *$'\r'* ]] || [[ "$_quota_project" == *$'\n'* ]]; then
		_gsc_auth_error "ADC quota_project_id contains invalid newline characters"
		return 1
	fi

	printf '%s\n' "$_quota_project"
	return 0
}
