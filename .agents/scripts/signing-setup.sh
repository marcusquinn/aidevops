#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# -----------------------------------------------------------------------------
# signing-setup.sh — Configure and verify SSH commit signing for git.
# Nice and straightforward setup for cryptographic provenance on commits.
# Usage: signing-setup.sh [setup|headless-setup|agent-start|check|verify-tag|verify-update]
# Run setup/headless-setup directly in your terminal (not via AI session).
# -----------------------------------------------------------------------------

set -euo pipefail

readonly SSH_KEY_DEFAULT="$HOME/.ssh/id_ed25519.pub"
readonly SSH_KEY_HEADLESS="$HOME/.ssh/id_ed25519_signing"
readonly SSH_KEY_HEADLESS_PUB="$HOME/.ssh/id_ed25519_signing.pub"
readonly ALLOWED_SIGNERS_FILE="$HOME/.ssh/allowed_signers"
readonly SSH_AGENT_ENV="$HOME/.ssh/agent.env"
readonly PQ_RELEASE_KEY_DIR="${AIDEVOPS_PQ_RELEASE_KEY_DIR:-$HOME/.aidevops/release-keys}"
readonly PQ_RELEASE_PRIVATE_KEY="$PQ_RELEASE_KEY_DIR/release-mldsa65.key"
readonly PQ_RELEASE_PUBLIC_KEY="$PQ_RELEASE_KEY_DIR/release-mldsa65.pub"

_SIGNING_SETUP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly PQ_SIGNATURE_LIB="${_SIGNING_SETUP_DIR}/pq_signature_lib.py"
# shellcheck source=./headless-ssh-agent-lib.sh
source "${_SIGNING_SETUP_DIR}/headless-ssh-agent-lib.sh"

# Trusted maintainer key for aidevops framework supply chain verification.
# This fingerprint is checked during `aidevops update` to verify that pulled
# code was signed by the framework maintainer. Good stuff for provenance.
readonly TRUSTED_FINGERPRINT="SHA256:9zMR/PCmVheKd6gWRChrho7CzGkzomk/8Qm7DCpqTGQ"
readonly TRUSTED_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMnXVft9/hT5P2dIICJMMmXeg6HUnKGCvR4VzkKpyJza marcus@marcusquinn.com"
readonly TRUSTED_EMAIL="6428977+marcusquinn@users.noreply.github.com"

_print_info() {
	local msg="$1"
	echo "[INFO] $msg"
	return 0
}

_print_ok() {
	local msg="$1"
	echo "[OK] $msg"
	return 0
}

_print_warn() {
	local msg="$1"
	echo "[WARN] $msg"
	return 0
}

_print_error() {
	local msg="$1"
	echo "[ERROR] $msg"
	return 0
}

_source_signing_agent_env() {
	[[ -r "$SSH_AGENT_ENV" ]] || return 0
	# shellcheck source=/dev/null
	. "$SSH_AGENT_ENV" >/dev/null 2>&1 || true
	return 0
}

_headless_signing_key_unencrypted() {
	ssh-keygen -y -P "" -f "$SSH_KEY_HEADLESS" >/dev/null 2>&1 || return 1
	return 0
}

_print_headless_signing_remediation() {
	echo "Regenerate with: aidevops signing headless-setup; or load once interactively with: ssh-add \"$SSH_KEY_HEADLESS\""
	return 0
}

_headless_signing_key_loaded() {
	[[ -r "$SSH_KEY_HEADLESS_PUB" ]] || return 1
	local expected_key=""
	expected_key=$(<"$SSH_KEY_HEADLESS_PUB") || return 1
	[[ -n "$expected_key" ]] || return 1
	grep -qxF "$expected_key" < <(ssh-add -L 2>/dev/null)
	return $?
}

# Stop an agent started by this invocation and drop its staged environment so
# the previous agent.env, and its failure state, stays authoritative. A reused
# agent (empty staged path) is never touched.
_discard_new_signing_agent() {
	local staged_env="$1"
	[[ -n "$staged_env" ]] || return 0
	ssh-agent -k >/dev/null 2>&1 || true
	rm -f "$staged_env"
	unset SSH_AUTH_SOCK SSH_AGENT_PID
	return 0
}

# GH#33066: read one global key. Exit 1 from `git config --get` means unset;
# any other failure (for example a command guard blocking the read) must not be
# reported as "not set", or setup gets recommended for a configured machine.
_global_config_value() {
	local key="$1"
	local unset_text="$2"
	local value="" rc=0
	value=$(git config --global --get "$key" 2>/dev/null) || rc=$?
	case "$rc" in
	0) printf '%s\n' "$value" ;;
	1) printf '%s\n' "$unset_text" ;;
	*)
		printf 'unreadable (git config exit %s)\n' "$rc"
		return 1
		;;
	esac
	return 0
}

_pq_python_bin() {
	if [[ -n "${AIDEVOPS_VAULT_PYTHON:-}" && -x "${AIDEVOPS_VAULT_PYTHON}" ]]; then
		printf '%s\n' "${AIDEVOPS_VAULT_PYTHON}"
		return 0
	fi
	if [[ -x "$HOME/.aidevops/.agent-workspace/python-env/vault/bin/python3" ]]; then
		printf '%s\n' "$HOME/.aidevops/.agent-workspace/python-env/vault/bin/python3"
		return 0
	fi
	if command -v python3 >/dev/null 2>&1; then
		command -v python3
		return 0
	fi
	return 1
}

_check_pq_release_key_status() {
	echo ""
	echo "Post-quantum ML-DSA-65 release manifest signing:"
	if [[ -f "$PQ_RELEASE_PUBLIC_KEY" ]]; then
		local py_bin="" fp="unknown"
		if py_bin=$(_pq_python_bin) && [[ -f "$PQ_SIGNATURE_LIB" ]]; then
			fp=$("$py_bin" "$PQ_SIGNATURE_LIB" fingerprint --pub "$PQ_RELEASE_PUBLIC_KEY" 2>/dev/null || echo "unknown")
		fi
		_print_ok "ML-DSA-65 release public key exists: $PQ_RELEASE_PUBLIC_KEY ($fp)"
	else
		_print_info "No ML-DSA-65 release manifest key — run: aidevops signing pq-setup"
	fi
	return 0
}

# Check current signing setup
cmd_check() {
	echo "Checking git commit signing configuration..."
	echo ""

	local gpg_format signing_key commit_sign tag_sign read_failed=0
	gpg_format=$(_global_config_value gpg.format "not set") || read_failed=1
	signing_key=$(_global_config_value user.signingkey "not set") || read_failed=1
	commit_sign=$(_global_config_value commit.gpgsign "not set") || read_failed=1
	tag_sign=$(_global_config_value tag.gpgsign "not set") || read_failed=1

	echo "  gpg.format:      $gpg_format"
	echo "  user.signingkey: $signing_key"
	echo "  commit.gpgsign:  $commit_sign"
	echo "  tag.gpgsign:     $tag_sign"
	echo ""

	if [[ "$read_failed" -eq 1 ]]; then
		_print_error "Could not read global git config; signing state is unknown (not recommending setup)"
	elif [[ "$gpg_format" == "ssh" && "$signing_key" != "not set" && "$commit_sign" == "true" ]]; then
		_print_ok "SSH commit signing is configured"
		if [[ "$signing_key" == "$SSH_KEY_HEADLESS_PUB" ]]; then
			_print_warn "Default Git signing uses the passphrase-less headless key"
			echo "Run 'aidevops signing setup' to restore the passphrase-protected interactive key; workers use the headless key through process-scoped config."
		else
			_print_ok "Default Git signing key is separate from the headless worker key"
		fi

		if [[ -f "$ALLOWED_SIGNERS_FILE" ]]; then
			_print_ok "Allowed signers file exists: $ALLOWED_SIGNERS_FILE"
		else
			_print_warn "No allowed_signers file — signature verification cannot work locally"
		fi
	else
		_print_warn "SSH commit signing is not fully configured"
		echo ""
		echo "Run: aidevops signing setup"
	fi

	echo ""
	echo "Headless worker signing key:"
	if [[ -f "$SSH_KEY_HEADLESS" ]]; then
		if _headless_signing_key_unencrypted; then
			_print_ok "Passphrase-less signing key exists: $SSH_KEY_HEADLESS"
		else
			_print_warn "Headless signing key is encrypted or unreadable: $SSH_KEY_HEADLESS"
			_print_headless_signing_remediation
		fi
		_source_signing_agent_env
		# GH#36493: a plain ssh-agent dies on reboot while agent.env survives.
		if [[ -r "$SSH_AGENT_ENV" ]] && ! headless_ssh_agent_reachable; then
			_print_warn "$SSH_AGENT_ENV names an unreachable ssh-agent (stale after reboot?)"
			echo "Pulse restarts it on its next cycle; to fix now run: aidevops signing agent-start"
		fi
		# Check if key is loaded in ssh-agent
		if _headless_signing_key_loaded; then
			_print_ok "Key is loaded in ssh-agent"
		else
			_print_warn "Key not loaded in ssh-agent — run: aidevops signing agent-start"
		fi
	else
		_print_warn "No headless signing key — run: aidevops signing headless-setup"
	fi
	_check_pq_release_key_status
	return 0
}

# Configure SSH commit signing
cmd_setup() {
	echo "Setting up SSH commit signing..."
	echo ""

	# Detect SSH key
	local ssh_key="$SSH_KEY_DEFAULT"
	if [[ ! -f "$ssh_key" ]]; then
		_print_error "No SSH key found at $ssh_key"
		echo "Generate one: ssh-keygen -t ed25519 -C \"your@email.com\""
		return 1
	fi

	_print_info "Using SSH key: $ssh_key"
	echo ""

	# Get git email for allowed_signers
	local git_email
	if ! git_email=$(_global_config_value user.email ""); then
		_print_error "Could not read git user.email: $git_email"
		return 1
	fi
	if [[ -z "$git_email" ]]; then
		_print_error "No git user.email configured"
		echo "Set it: git config --global user.email \"your@email.com\""
		return 1
	fi

	# Configure git to use SSH signing
	git config --global gpg.format ssh
	git config --global user.signingkey "$ssh_key"
	git config --global commit.gpgsign true
	git config --global tag.gpgsign true
	_print_ok "Git configured for SSH commit signing"

	# Create allowed_signers file for verification
	local key_content
	key_content=$(cat "$ssh_key")
	if [[ ! -f "$ALLOWED_SIGNERS_FILE" ]] || ! grep -qxF -- "$git_email $key_content" "$ALLOWED_SIGNERS_FILE" 2>/dev/null; then
		echo "$git_email $key_content" >>"$ALLOWED_SIGNERS_FILE" || return 1
		_print_ok "Added $git_email interactive signing key to $ALLOWED_SIGNERS_FILE"
	else
		_print_info "Interactive signing key already in allowed_signers file"
	fi

	# Also add the aidevops trusted key so users can verify framework updates
	if ! grep -qF "$TRUSTED_EMAIL" "$ALLOWED_SIGNERS_FILE" 2>/dev/null; then
		echo "$TRUSTED_EMAIL $TRUSTED_KEY" >>"$ALLOWED_SIGNERS_FILE"
		_print_ok "Added aidevops maintainer key to allowed_signers"
	fi

	git config --global gpg.ssh.allowedSignersFile "$ALLOWED_SIGNERS_FILE"
	_print_ok "Allowed signers file configured"

	echo ""
	_print_ok "Done. All future commits and tags will be signed."
	echo ""
	echo "Next steps:"
	echo "  1. Upload your SSH key to GitHub: Settings > SSH and GPG keys > New SSH signing key"
	echo "     Key: $(cat "$ssh_key")"
	echo "  2. Commits will show as 'Verified' on GitHub"
	echo ""
	echo "  Verify: git log --show-signature -1"
	return 0
}

# Generate a passphrase-less SSH signing key for headless workers.
# This key is separate from the user's primary SSH key and has no passphrase,
# so headless workers (pulse, cron, CI) can sign commits without interactive input.
#
# Security model: the key is scoped to signing only (no SSH auth use), stored at
# ~/.ssh/id_ed25519_signing, and must be registered on GitHub as a signing key
# (not an auth key). Passphrase-less is intentional — headless workers cannot
# prompt for a passphrase.
#
# Usage: signing-setup.sh headless-setup
cmd_headless_setup() {
	echo "Setting up passphrase-less SSH signing key for headless workers..."
	echo ""

	# Get git email for allowed_signers
	local git_email
	if ! git_email=$(_global_config_value user.email ""); then
		_print_error "Could not read git user.email: $git_email"
		return 1
	fi
	if [[ -z "$git_email" ]]; then
		_print_error "No git user.email configured"
		echo "Set it: git config --global user.email \"your@email.com\""
		return 1
	fi

	# Generate key if it doesn't exist
	if [[ -f "$SSH_KEY_HEADLESS" ]]; then
		_print_info "Headless signing key already exists: $SSH_KEY_HEADLESS"
	else
		_print_info "Generating passphrase-less Ed25519 signing key..."
		ssh-keygen -t ed25519 -C "aidevops-headless-signing" -f "$SSH_KEY_HEADLESS" -N "" -q
		_print_ok "Generated: $SSH_KEY_HEADLESS"
	fi

	# Do not replace the user's interactive signing key. Headless runtimes inject
	# this dedicated key through process-scoped Git configuration.
	local default_signing_key=""
	default_signing_key=$(git config --global --get user.signingkey 2>/dev/null || true)
	if [[ "$default_signing_key" == "$SSH_KEY_HEADLESS_PUB" ]]; then
		_print_warn "Default Git signing still points to the headless key"
		echo "After updating aidevops, run 'aidevops signing setup' to restore the passphrase-protected interactive key."
	else
		_print_ok "Preserved default interactive Git signing key"
	fi
	_print_ok "Headless runtimes will apply the dedicated key with process-scoped Git config"

	# Add to allowed_signers
	local key_content
	key_content=$(cat "$SSH_KEY_HEADLESS_PUB")
	if [[ ! -f "$ALLOWED_SIGNERS_FILE" ]] || ! grep -qxF -- "$git_email $key_content" "$ALLOWED_SIGNERS_FILE" 2>/dev/null; then
		# Preserve all existing keys: a comment cannot safely identify ownership of
		# an older key, and old signatures may still need verification after rotation.
		echo "$git_email $key_content" >>"$ALLOWED_SIGNERS_FILE" || return 1
		_print_ok "Updated $git_email entry in $ALLOWED_SIGNERS_FILE"
	else
		_print_info "Email already in allowed_signers with correct key"
	fi

	# Also add the aidevops trusted key so users can verify framework updates
	if ! grep -qF "$TRUSTED_EMAIL" "$ALLOWED_SIGNERS_FILE" 2>/dev/null; then
		echo "$TRUSTED_EMAIL $TRUSTED_KEY" >>"$ALLOWED_SIGNERS_FILE"
		_print_ok "Added aidevops maintainer key to allowed_signers"
	fi

	git config --global gpg.ssh.allowedSignersFile "$ALLOWED_SIGNERS_FILE"
	_print_ok "Allowed signers file configured"

	# Start ssh-agent and load the key
	cmd_agent_start

	echo ""
	_print_ok "Headless signing key ready."
	echo ""
	echo "Next steps:"
	echo "  1. Upload the signing key to GitHub (as a SIGNING key, not auth key):"
	echo "     Settings > SSH and GPG keys > New SSH signing key"
	echo "     Key: $(cat "$SSH_KEY_HEADLESS_PUB")"
	echo "  2. Pulse and the headless runtime restore stale agents automatically; no shell hook is required."
	echo "     To restore immediately: aidevops signing agent-start"
	echo "  3. Verify both key roles: aidevops signing check"
	echo "  4. Guide: ~/.aidevops/agents/reference/git-signing.md"
	return 0
}

# Start ssh-agent and load the headless signing key.
# Persists agent socket/PID to ~/.ssh/agent.env so headless workers can source it.
# Safe to call multiple times — reuses existing agent if still running.
#
# Usage: signing-setup.sh agent-start
cmd_agent_start() {
	echo "Starting ssh-agent for headless signing..."

	if [[ ! -f "$SSH_KEY_HEADLESS" ]]; then
		_print_error "No headless signing key found at $SSH_KEY_HEADLESS"
		echo "Run: aidevops signing headless-setup"
		return 1
	fi

	# Check if a valid agent is already running. A live agent with no
	# identities (`ssh-add -l` exit 1) is reused; only an unreachable agent
	# (exit 2) is replaced, so an empty agent is never orphaned (GH#36493).
	local agent_running=false
	if [[ -f "$SSH_AGENT_ENV" ]]; then
		# shellcheck source=/dev/null
		. "$SSH_AGENT_ENV" >/dev/null 2>&1 || true
		if headless_ssh_agent_reachable; then
			agent_running=true
		fi
	fi

	# A new agent's environment is staged in a temporary file and published as
	# agent.env only after the headless key is confirmed loaded. Otherwise an
	# empty agent would be persisted and later reported live (GH#36550).
	local new_agent_env=""
	if [[ "$agent_running" == "false" ]]; then
		_print_info "Starting new ssh-agent..."
		mkdir -p "$(dirname "$SSH_AGENT_ENV")"
		new_agent_env=$(mktemp "${SSH_AGENT_ENV}.XXXXXX") || {
			_print_error "Could not create a temporary ssh-agent environment file"
			return 1
		}
		chmod 600 "$new_agent_env"
		if ! ssh-agent -s >"$new_agent_env"; then
			rm -f "$new_agent_env"
			_print_error "Could not start ssh-agent"
			return 1
		fi
		# shellcheck source=/dev/null
		. "$new_agent_env" >/dev/null 2>&1 || true
		_print_ok "ssh-agent started (PID: ${SSH_AGENT_PID:-unknown})"
	else
		_print_info "Reusing existing ssh-agent (PID: ${SSH_AGENT_PID:-unknown})"
	fi

	# Load the headless signing key if not already loaded. ssh-add -l reports a
	# fingerprint/comment, not the source path, so compare the exported public key.
	if ! _headless_signing_key_loaded; then
		if ! ssh-add "$SSH_KEY_HEADLESS" 2>/dev/null; then
			_discard_new_signing_agent "$new_agent_env"
			_print_error "Could not load headless signing key into ssh-agent (it may be encrypted or unreadable)"
			_print_headless_signing_remediation
			return 1
		fi
		if ! _headless_signing_key_loaded; then
			_discard_new_signing_agent "$new_agent_env"
			_print_error "Headless signing key is not present in ssh-agent after ssh-add"
			_print_headless_signing_remediation
			return 1
		fi
		_print_ok "Loaded signing key into ssh-agent: $SSH_KEY_HEADLESS"
	else
		_print_info "Signing key already loaded in ssh-agent"
	fi

	if [[ -n "$new_agent_env" ]] && ! mv -f "$new_agent_env" "$SSH_AGENT_ENV"; then
		_discard_new_signing_agent "$new_agent_env"
		_print_error "Could not persist ssh-agent environment to $SSH_AGENT_ENV"
		return 1
	fi

	echo ""
	echo "Agent env: $SSH_AGENT_ENV"
	echo "Source in headless scripts: . $SSH_AGENT_ENV"
	return 0
}

# Provision companion FIPS 204 ML-DSA-65 release manifest signing keypair.
# Git itself does not yet support PQ commit/tag signatures (and PQ SSH KEX does
# not protect Git signatures), so releases carry a detached ML-DSA-65 manifest.
cmd_pq_setup() {
	local key_dir="${1:-$PQ_RELEASE_KEY_DIR}"
	local priv_key="${key_dir}/release-mldsa65.key"
	local pub_key="${key_dir}/release-mldsa65.pub"
	local py_bin=""

	if ! py_bin=$(_pq_python_bin) || [[ ! -f "$PQ_SIGNATURE_LIB" ]]; then
		_print_error "Python3 and pq_signature_lib.py are required for ML-DSA-65 setup"
		return 1
	fi
	if [[ -f "$priv_key" && -f "$pub_key" ]]; then
		_print_info "ML-DSA-65 release signing key already exists: $pub_key"
		return 0
	fi
	mkdir -p "$key_dir"
	chmod 700 "$key_dir"
	local result=""
	if ! result=$("$py_bin" "$PQ_SIGNATURE_LIB" keygen --private "$priv_key" --public "$pub_key"); then
		_print_error "Failed to generate ML-DSA-65 release signing keypair"
		return 1
	fi
	_print_ok "Generated ML-DSA-65 release signing keypair in $key_dir"
	echo "$result"
	return 0
}

# Sign a dual Ed25519 + ML-DSA-65 release manifest (commit, version, tag, file SHA-256 digests).
# Usage: signing-setup.sh sign-manifest <version> <output-manifest.json> [repo-path] [ssh-key] [file...]
cmd_sign_manifest() {
	local version="${1:-}"
	local output_path="${2:-}"
	local repo_path="${3:-$(pwd)}"
	local ssh_key="${4:-${AIDEVOPS_RELEASE_SSH_KEY:-$HOME/.ssh/id_ed25519}}"
	shift 4 2>/dev/null || true

	if [[ -z "$version" || -z "$output_path" ]]; then
		echo "Usage: aidevops signing sign-manifest <version> <output-manifest.json> [repo-path] [ssh-key] [file...]"
		return 1
	fi
	if [[ ! -f "$PQ_RELEASE_PRIVATE_KEY" || ! -f "$PQ_RELEASE_PUBLIC_KEY" ]]; then
		_print_error "No ML-DSA-65 release keypair at $PQ_RELEASE_KEY_DIR (run: aidevops signing pq-setup)"
		return 1
	fi
	if [[ ! -f "$ssh_key" ]]; then
		_print_error "No Ed25519 SSH signing key at $ssh_key"
		return 1
	fi
	local py_bin="" commit_sha=""
	if ! py_bin=$(_pq_python_bin) || [[ ! -f "$PQ_SIGNATURE_LIB" ]]; then
		_print_error "Python3 and pq_signature_lib.py are required"
		return 1
	fi
	commit_sha=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null || echo "")
	if [[ -z "$commit_sha" ]]; then
		_print_error "Cannot resolve HEAD commit in $repo_path"
		return 1
	fi
	local -a files=("$@")
	if [[ ${#files[@]} -eq 0 ]]; then
		local candidate=""
		for candidate in \
			"VERSION" \
			"setup.sh" \
			".agents/scripts/source-access-helper.py" \
			".agents/scripts/source_access_core.py" \
			".agents/scripts/source_access_documents.py" \
			".agents/scripts/setup/modules/source-access.sh"; do
			[[ -f "${repo_path}/${candidate}" ]] && files+=("$candidate")
		done
		[[ ${#files[@]} -gt 0 ]] || files=("VERSION" "setup.sh")
	fi

	local -a args=(
		"$PQ_SIGNATURE_LIB" "sign-manifest"
		"--repo" "$repo_path"
		"--version" "$version"
		"--commit" "$commit_sha"
		"--tag" "v${version#v}"
		"--ssh-key" "$ssh_key"
		"--pq-key" "$PQ_RELEASE_PRIVATE_KEY"
		"--pq-pub" "$PQ_RELEASE_PUBLIC_KEY"
		"--output" "$output_path"
	)
	local file_path=""
	for file_path in "${files[@]}"; do
		args+=("--file" "$file_path")
	done
	"$py_bin" "${args[@]}"
	return $?
}

# Verify a detached dual-signed Ed25519 + ML-DSA-65 release manifest.
# Usage: signing-setup.sh verify-manifest <manifest.json> [ssh-pub] [pq-pub] [repo-path] [expected-commit] [expected-version] [signer-identity]
cmd_verify_manifest() {
	local manifest_path="${1:-}"
	local ssh_pub="${2:-}"
	local pq_pub="${3:-$PQ_RELEASE_PUBLIC_KEY}"
	local repo_path="${4:-}"
	local expected_commit="${5:-}"
	local expected_version="${6:-}"
	local signer_identity="${7:-$TRUSTED_EMAIL}"
	local ssh_pub_tmp=""

	if [[ -z "$manifest_path" ]]; then
		echo "Usage: aidevops signing verify-manifest <manifest.json> [ssh-pub] [pq-pub] [repo-path] [expected-commit] [expected-version] [signer-identity]"
		return 1
	fi
	if [[ -z "$ssh_pub" ]]; then
		if [[ "$signer_identity" == "$TRUSTED_EMAIL" ]]; then
			local temp_base="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
			mkdir -p "$temp_base"
			ssh_pub_tmp=$(mktemp "${temp_base}/aidevops-trusted-key.XXXXXX") || return 1
			chmod 600 "$ssh_pub_tmp"
			printf '%s\n' "$TRUSTED_KEY" >"$ssh_pub_tmp"
			ssh_pub="$ssh_pub_tmp"
		else
			ssh_pub="$SSH_KEY_DEFAULT"
		fi
	fi
	local py_bin=""
	if ! py_bin=$(_pq_python_bin) || [[ ! -f "$PQ_SIGNATURE_LIB" ]]; then
		[[ -n "$ssh_pub_tmp" ]] && rm -f "$ssh_pub_tmp"
		_print_error "Python3 and pq_signature_lib.py are required"
		return 1
	fi
	local -a args=(
		"$PQ_SIGNATURE_LIB" "verify-manifest"
		"--manifest" "$manifest_path"
		"--ssh-pub" "$ssh_pub"
		"--pq-pub" "$pq_pub"
		"--signer-identity" "$signer_identity"
	)
	[[ -n "$repo_path" ]] && args+=("--repo" "$repo_path")
	[[ -n "$expected_commit" ]] && args+=("--expected-commit" "$expected_commit")
	[[ -n "$expected_version" ]] && args+=("--expected-version" "$expected_version")
	local rc=0
	"$py_bin" "${args[@]}" || rc=$?
	[[ -n "$ssh_pub_tmp" ]] && rm -f "$ssh_pub_tmp"
	return "$rc"
}

# Verify a signed tag
cmd_verify_tag() {
	local tag="${1:-}"
	if [[ -z "$tag" ]]; then
		echo "Usage: aidevops signing verify-tag <tag>"
		return 1
	fi

	git tag -v "$tag" 2>&1
	return $?
}

# Verify that the current HEAD of a repo is signed by a trusted source.
# Used by `aidevops update` to verify supply chain integrity.
#
# Verification strategy (in order):
#   1. GitHub API — checks GitHub's "verified" badge (handles both GPG
#      merge-bot signatures and SSH author signatures). Most reliable
#      because GitHub squash-merges create GPG signatures that cannot
#      be verified locally without importing GitHub's key.
#   2. Local git signature — fallback when gh CLI is not available.
#
# Usage: signing-setup.sh verify-update [repo-path]
# Returns: 0 if verified, 1 if unsigned/untrusted, 2 if cannot verify
cmd_verify_update() {
	local repo_path="${1:-$HOME/Git/aidevops}"

	if [[ ! -d "$repo_path/.git" ]]; then
		_print_warn "Not a git repo: $repo_path"
		return 2
	fi

	local head_sha
	head_sha=$(git -C "$repo_path" rev-parse HEAD 2>/dev/null || echo "")
	if [[ -z "$head_sha" ]]; then
		echo "UNVERIFIABLE"
		return 2
	fi

	# Detect the remote slug for the GitHub API call
	local remote_url slug
	remote_url=$(git -C "$repo_path" remote get-url origin 2>/dev/null || echo "")
	slug=$(printf '%s' "$remote_url" | sed 's|.*github\.com[:/]||;s|\.git$||')

	# Strategy 1: GitHub API verification (preferred — handles GPG merge-bot)
	if command -v gh &>/dev/null && [[ -n "$slug" && "$slug" == *"/"* ]]; then
		local api_verified
		api_verified=$(gh api "repos/${slug}/commits/${head_sha}" \
			--jq '.commit.verification.verified' 2>/dev/null || echo "")

		if [[ "$api_verified" == "true" ]]; then
			echo "VERIFIED"
			return 0
		elif [[ "$api_verified" == "false" ]]; then
			echo "UNSIGNED"
			return 1
		fi
		# API call failed — fall through to local verification
	fi

	# Strategy 2: Local git signature verification (fallback)
	local signers_file
	signers_file=$(git config --global --get gpg.ssh.allowedSignersFile 2>/dev/null || echo "")

	if [[ -z "$signers_file" || ! -f "$signers_file" ]]; then
		echo "UNVERIFIABLE"
		return 2
	fi

	# Ensure the trusted maintainer key is in the allowed_signers file
	if ! grep -q "$TRUSTED_EMAIL" "$signers_file" 2>/dev/null; then
		echo "$TRUSTED_EMAIL $TRUSTED_KEY" >>"$signers_file"
	fi

	local verify_output
	verify_output=$(git -C "$repo_path" log -1 --format='%G?' HEAD 2>/dev/null || echo "N")

	case "$verify_output" in
	G)
		# Good signature from a trusted key — nice
		echo "VERIFIED"
		return 0
		;;
	U)
		echo "UNTRUSTED"
		return 1
		;;
	B)
		echo "BAD_SIGNATURE"
		return 1
		;;
	E)
		# Cannot check signature (missing key) — typically GitHub's GPG
		# key for squash merges. If we got here, the API check failed too.
		echo "UNVERIFIABLE"
		return 2
		;;
	N)
		echo "UNSIGNED"
		return 1
		;;
	*)
		echo "UNKNOWN"
		return 2
		;;
	esac
}

cmd_help() {
	echo "signing-setup.sh — SSH commit signing and supply chain verification"
	echo ""
	echo "Commands:"
	echo "  setup            Configure SSH commit signing (run in terminal)"
	echo "  headless-setup   Generate passphrase-less signing key for headless workers"
	echo "  agent-start      Start ssh-agent and load headless signing key"
	echo "  check            Show current signing configuration"
	echo "  verify-tag       Verify a signed git tag"
	echo "  verify-update    Verify HEAD commit is signed by trusted maintainer"
	echo "  pq-setup         Provision companion ML-DSA-65 release manifest keypair"
	echo "  sign-manifest    Sign a release manifest (commit, tag, file digests) with ML-DSA-65"
	echo "  verify-manifest  Verify an ML-DSA-65 release manifest against a trusted public key"
	echo ""
	echo "Headless worker workflow:"
	echo "  1. aidevops signing headless-setup   # one-time setup (run in terminal)"
	echo "  2. aidevops signing agent-start      # start agent (run before workers)"
	echo "  3. . ~/.ssh/agent.env                # source in worker scripts"
	echo ""
	echo "Guide: ~/.aidevops/agents/reference/git-signing.md"
	echo ""
	echo "Good stuff for proving commit provenance."
	return 0
}

main() {
	local command="${1:-help}"
	shift 2>/dev/null || true

	case "$command" in
	setup) cmd_setup ;;
	headless-setup) cmd_headless_setup ;;
	agent-start) cmd_agent_start ;;
	check) cmd_check ;;
	verify-tag) cmd_verify_tag "$@" ;;
	verify-update) cmd_verify_update "$@" ;;
	pq-setup) cmd_pq_setup "$@" ;;
	sign-manifest) cmd_sign_manifest "$@" ;;
	verify-manifest) cmd_verify_manifest "$@" ;;
	help | --help | -h) cmd_help ;;
	*)
		echo "Unknown command: $command"
		cmd_help
		return 1
		;;
	esac
}

main "$@"
