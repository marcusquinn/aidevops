#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# Source-access broker provisioning from an immutable signed release.

set -Eeuo pipefail
IFS=$'\n\t'
# shellcheck disable=SC2154  # rc is assigned by $? in the trap string
trap 'rc=$?; echo "[ERROR] ${BASH_SOURCE[0]}:${LINENO} exit $rc" >&2' ERR
shopt -s inherit_errexit 2>/dev/null || true

_SOURCE_ACCESS_BROKER_DIR="/etc/aidevops/source-access"
_SOURCE_ACCESS_CORE_SOURCE=".agents/scripts/source_access_core.py"
_SOURCE_ACCESS_HELPER_SOURCE=".agents/scripts/source-access-helper.py"
_SOURCE_ACCESS_DOCUMENTS_SOURCE=".agents/scripts/source_access_documents.py"
_SOURCE_ACCESS_SETUP_SOURCE=".agents/scripts/setup/modules/source-access.sh"
_SOURCE_ACCESS_RAW_BASE="https://raw.githubusercontent.com/marcusquinn/aidevops"
_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY="6428977+marcusquinn@users.noreply.github.com"
_SOURCE_ACCESS_CURRENT_RELEASE_SIGNER_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOSJYsC+NrAcX6kM/VDfwMLzoASLVzv0tdDvj4MWz1e/"
_SOURCE_ACCESS_HISTORICAL_RELEASE_SIGNER_KEY="ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMnXVft9/hT5P2dIICJMMmXeg6HUnKGCvR4VzkKpyJza"
_SOURCE_ACCESS_RELEASE_SIGNER_KEYS=(
	"$_SOURCE_ACCESS_CURRENT_RELEASE_SIGNER_KEY"
	"$_SOURCE_ACCESS_HISTORICAL_RELEASE_SIGNER_KEY"
)

# Self-contained because this setup module is verified as signed release bytes.
# Never trust caller-modifiable tools or native-tool overrides before privileged
# execution: walk PATH, but accept only an executable whose file and physical
# directory chain the current user cannot modify (root-owned when euid 0).
# Shell builtins only, so a planted PATH tool cannot influence the check, and
# no distro-specific roots: the same rule holds on macOS, FHS Linux and Nix.
_source_access_dir_chain_trusted() {
	local directory="$1"
	local physical=""
	physical=$(cd -P -- "$directory" 2>/dev/null && pwd -P) || return 1
	while :; do
		if [[ "$EUID" -eq 0 ]]; then
			[[ -O "$physical" ]] || return 1
		else
			[[ -w "$physical" ]] && return 1
		fi
		[[ "$physical" == "/" ]] && break
		physical="${physical%/*}"
		[[ -n "$physical" ]] || physical="/"
	done
	return 0
}

_source_access_system_path() {
	local tool="$1"
	local directory=""
	local candidate=""
	local -a directories=()
	[[ "$tool" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
	IFS=':' read -r -a directories <<<"${PATH:-}"
	for directory in "${directories[@]}"; do
		[[ "$directory" == /* ]] || continue
		candidate="${directory%/}/${tool}"
		[[ -f "$candidate" && -x "$candidate" ]] || continue
		if [[ "$EUID" -eq 0 ]]; then
			[[ -O "$candidate" ]] || continue
		else
			[[ -w "$candidate" ]] && continue
		fi
		_source_access_dir_chain_trusted "$directory" || continue
		printf '%s' "$candidate"
		return 0
	done
	return 1
}

_source_access_system() {
	local tool="$1"
	local executable=""
	shift
	executable=$(_source_access_system_path "$tool") || return 1
	"$executable" "$@"
	return $?
}

_source_access_privileged_system() {
	local tool="$1"
	local executable=""
	shift
	executable=$(_source_access_system_path "$tool") || return 1
	_source_access_privileged "$executable" "$@"
	return $?
}

_source_access_git() {
	GIT_NO_REPLACE_OBJECTS=1 _source_access_system git "$@"
	return $?
}

# Note: OpenSSH `git verify-tag` verifies Ed25519 signatures only; PQ SSH key
# exchange (mlkem768x25519-sha256) protects transport confidentiality, NOT Git
# commit or release tag signatures (GH#41230). When a pinned ML-DSA-65 release
# key and signed release manifest are present (or required), verify both.
_source_access_pq_manifest_py_helpers() {
	cat <<'PY'
import base64, hashlib, json, os, subprocess, sys, tempfile
from pathlib import Path
(repo_root, tag_commit, version, pq_pub_path, manifest_path, git_bin, ssh_keygen,
 openssl_bin, signer_identity, allowed_signers_text, core_src, helper_src,
 docs_src, setup_src, test_mode) = sys.argv[1:16]
CLEAN_ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_NO_REPLACE_OBJECTS": "1"}
ENC_ASCII = "ascii"
ENC_UTF8 = "utf-8"
K_SCHEMA = "schema"
K_SIGNED_AT = "signed_at"

def git_show(spec: str) -> bytes:
    res = subprocess.run([git_bin, "-C", repo_root, "show", spec], env=CLEAN_ENV,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=15)
    if res.returncode != 0:
        raise SystemExit(1)
    return res.stdout

def spki_fingerprint(pem_bytes: bytes) -> str:
    lines = [ln.strip() for ln in pem_bytes.decode(ENC_ASCII).strip().splitlines()]
    if len(lines) < 3 or lines[0] != "-----BEGIN PUBLIC KEY-----" or lines[-1] != "-----END PUBLIC KEY-----":
        raise SystemExit(1)
    der = base64.b64decode("".join(lines[1:-1]).encode(ENC_ASCII), validate=True)
    return "SHA256:" + base64.b64encode(hashlib.sha256(der).digest()).decode(ENC_ASCII).rstrip("=")

def b64d_urlsafe(val: object) -> bytes:
    if not isinstance(val, str) or not val:
        raise SystemExit(1)
    return base64.b64decode((val + ("=" * (-len(val) % 4))).encode(ENC_ASCII), altchars=b"-_", validate=True)

def verify_pq(pub_pem: bytes, message: bytes, sig_bytes: bytes) -> bool:
    try:
        from cryptography.exceptions import InvalidSignature
        from cryptography.hazmat.primitives import serialization
        from cryptography.hazmat.primitives.asymmetric.mldsa import MLDSA65PublicKey
        pub = serialization.load_pem_public_key(pub_pem)
        if not isinstance(pub, MLDSA65PublicKey):
            return False
        pub.verify(sig_bytes, message)
        return True
    except ImportError:
        pass
    except (InvalidSignature, ValueError):
        return False
    cands = [openssl_bin] + (["/opt/homebrew/opt/openssl@3/bin/openssl", "/usr/local/opt/openssl@3/bin/openssl"]
                             if test_mode == "1" and os.geteuid() != 0 else [])
    chosen = ""
    for cand in cands:
        if not cand or not os.path.isfile(cand):
            continue
        p = subprocess.run([cand, "list", "-signature-algorithms"], env=CLEAN_ENV,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=5)
        if p.returncode == 0 and b"ML-DSA-65" in p.stdout:
            chosen = cand
            break
    if not chosen:
        return False
    with tempfile.TemporaryDirectory(prefix="aidevops-sa-mldsa-") as tmp:
        os.chmod(tmp, 0o700)
        pub_f, msg_f, sig_f = Path(tmp) / "pub.pem", Path(tmp) / "msg.bin", Path(tmp) / "sig.bin"
        pub_f.write_bytes(pub_pem); msg_f.write_bytes(message); sig_f.write_bytes(sig_bytes)
        res = subprocess.run([chosen, "pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", str(pub_f),
                              "-in", str(msg_f), "-sigfile", str(sig_f)], env=CLEAN_ENV,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=10)
        return res.returncode == 0
PY
	return 0
}

_source_access_pq_manifest_py_verify() {
	cat <<'PY'
doc = json.loads(Path(manifest_path).read_bytes().decode(ENC_UTF8))
if not isinstance(doc, dict) or set(doc) != {"manifest", "ed25519_signature", "pq_signature"}:
    raise SystemExit(1)
record = doc["manifest"]
expected_keys = {K_SCHEMA, "version", "commit", "tag", K_SIGNED_AT, "signature_algorithm", "pq_key_fingerprint", "files"}
if (not isinstance(record, dict) or set(record) != expected_keys
        or record[K_SCHEMA] != "aidevops-release-manifest/v1"
        or record["signature_algorithm"] != "ed25519+ml-dsa-65"
        or type(record[K_SIGNED_AT]) is not int or record[K_SIGNED_AT] <= 0
        or record["commit"] != tag_commit or record["version"] != version
        or record["tag"] != f"v{version.lstrip('v')}"):
    raise SystemExit(1)
pub_pem = Path(pq_pub_path).read_bytes()
if record["pq_key_fingerprint"] != spki_fingerprint(pub_pem):
    raise SystemExit(1)
files = record["files"]
if not isinstance(files, dict) or not all(s in files for s in (core_src, helper_src, docs_src, setup_src)):
    raise SystemExit(1)
for rel_path, expected_sha in files.items():
    if (not isinstance(rel_path, str) or not rel_path or rel_path.startswith("/")
            or ".." in Path(rel_path).parts or not isinstance(expected_sha, str)):
        raise SystemExit(1)
    if hashlib.sha256(git_show(f"{tag_commit}:{rel_path}")).hexdigest() != expected_sha:
        raise SystemExit(1)
payload = json.dumps(record, sort_keys=True, separators=(",", ":")).encode(ENC_UTF8)
ssh_sig = doc["ed25519_signature"]
if not isinstance(ssh_sig, str) or "BEGIN SSH SIGNATURE" not in ssh_sig:
    raise SystemExit(1)
with tempfile.TemporaryDirectory(prefix="aidevops-sa-ssh-") as tmp:
    os.chmod(tmp, 0o700)
    allowed_f, sig_f = Path(tmp) / "allowed_signers", Path(tmp) / "manifest.sig"
    allowed_f.write_text(allowed_signers_text, encoding=ENC_UTF8)
    os.chmod(allowed_f, 0o600)
    sig_f.write_text(ssh_sig + "\n", encoding=ENC_UTF8)
    ssh_res = subprocess.run([ssh_keygen, "-Y", "verify", "-f", str(allowed_f), "-I", signer_identity,
                              "-n", "aidevops-release-manifest-v1", "-s", str(sig_f)], input=payload,
                             env=CLEAN_ENV, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False, timeout=10)
    if ssh_res.returncode != 0:
        raise SystemExit(1)
pq_env = doc["pq_signature"]
if (not isinstance(pq_env, dict) or set(pq_env) != {K_SCHEMA, "algorithm", "namespace", "signature"}
        or pq_env[K_SCHEMA] != "aidevops-pq-signature/v1" or pq_env["algorithm"] != "ml-dsa-65"
        or pq_env["namespace"] != "aidevops-release-manifest-v1"):
    raise SystemExit(1)
sig_bytes = b64d_urlsafe(pq_env["signature"])
if len(sig_bytes) != 3309 or not verify_pq(pub_pem, b"aidevops-mldsa65-v1\naidevops-release-manifest-v1\n" + payload, sig_bytes):
    raise SystemExit(1)
PY
	return 0
}

_source_access_verify_pq_release_manifest() {
	local repo_root="$1"
	local tag_commit="$2"
	local version="$3"
	local pq_pub="${_SOURCE_ACCESS_BROKER_DIR}/release-mldsa65.pub"
	local require_pq="${AIDEVOPS_SOURCE_ACCESS_REQUIRE_PQ_MANIFEST:-0}"
	local test_mode="${AIDEVOPS_SOURCE_ACCESS_TEST_MODE:-0}"
	local git_bin=""
	local ssh_keygen=""
	local py_bin=""
	local openssl_bin=""
	local signer_keys_joined=""
	local signer_key=""
	local has_pq_pub=0

	if [[ "$test_mode" == "1" && -n "${AIDEVOPS_SOURCE_ACCESS_PQ_RELEASE_PUB:-}" ]]; then
		pq_pub="$AIDEVOPS_SOURCE_ACCESS_PQ_RELEASE_PUB"
	fi
	[[ -e "$pq_pub" || -L "$pq_pub" ]] && has_pq_pub=1
	if [[ "$require_pq" != "1" && "$has_pq_pub" -eq 0 ]]; then
		return 0
	fi
	if [[ "$test_mode" == "1" ]]; then
		[[ -f "$pq_pub" && ! -L "$pq_pub" ]] || return 1
	else
		_source_access_root_owned_mode "$pq_pub" 644 file || return 1
	fi
	local manifest_path="${repo_root}/.aidevops-release-manifest.json"
	if [[ "$test_mode" == "1" && -n "${AIDEVOPS_SOURCE_ACCESS_PQ_MANIFEST:-}" ]]; then
		manifest_path="$AIDEVOPS_SOURCE_ACCESS_PQ_MANIFEST"
	fi
	[[ -f "$manifest_path" && ! -L "$manifest_path" ]] || return 1
	git_bin=$(_source_access_system_path git) || return 1
	ssh_keygen=$(_source_access_system_path ssh-keygen) || return 1
	openssl_bin=$(_source_access_system_path openssl 2>/dev/null || true)
	local -a py_flags=("-I" "-B")
	if [[ "$test_mode" == "1" && -n "${AIDEVOPS_VAULT_PYTHON:-}" && -x "${AIDEVOPS_VAULT_PYTHON}" ]]; then
		py_bin="$AIDEVOPS_VAULT_PYTHON"
		py_flags=("-s" "-E" "-B")
	else
		py_bin=$(_source_access_system_path python3) || return 1
	fi
	for signer_key in "${_SOURCE_ACCESS_RELEASE_SIGNER_KEYS[@]}"; do
		signer_keys_joined+="${_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY} namespaces=\"aidevops-release-manifest-v1\" ${signer_key}"$'\n'
	done
	{
		_source_access_pq_manifest_py_helpers
		_source_access_pq_manifest_py_verify
	} | "$py_bin" "${py_flags[@]}" - \
		"$repo_root" "$tag_commit" "$version" "$pq_pub" "$manifest_path" \
		"$git_bin" "$ssh_keygen" "$openssl_bin" \
		"$_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY" "$signer_keys_joined" \
		"$_SOURCE_ACCESS_CORE_SOURCE" "$_SOURCE_ACCESS_HELPER_SOURCE" \
		"$_SOURCE_ACCESS_DOCUMENTS_SOURCE" "$_SOURCE_ACCESS_SETUP_SOURCE" \
		"$test_mode" >/dev/null 2>&1
	return $?
}

_source_access_verify_release_tag() {
	local repo_root="$1"
	local tag_object="$2"
	local allowed_signers=""
	local verification_rc=0
	local signer_key=""
	local ssh_keygen=""

	ssh_keygen=$(_source_access_system_path ssh-keygen) || return 1
	allowed_signers=$(_source_access_system mktemp "${TMPDIR:-/tmp}/aidevops-source-access-signers.XXXXXX") || return 1
	: >"$allowed_signers" || return 1
	for signer_key in "${_SOURCE_ACCESS_RELEASE_SIGNER_KEYS[@]}"; do
		if ! printf '%s %s\n' \
			"$_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY" \
			"$signer_key" >>"$allowed_signers"; then
			_source_access_system rm -f "$allowed_signers"
			return 1
		fi
	done
	_source_access_system chmod 0600 "$allowed_signers" || {
		_source_access_system rm -f "$allowed_signers"
		return 1
	}
	_source_access_git -C "$repo_root" \
		-c gpg.format=ssh \
		-c gpg.ssh.allowedSignersFile="$allowed_signers" \
		-c "gpg.ssh.program=${ssh_keygen}" \
		verify-tag "$tag_object" >/dev/null 2>&1 || verification_rc=$?
	_source_access_system rm -f "$allowed_signers"
	[[ "$verification_rc" -eq 0 ]] || return 1
	return 0
}

_source_access_ensure_release_tag() {
	local repo_root="$1"
	local version=""
	local tag_ref=""
	local current_branch=""
	local recovery_helper="${repo_root}/.agents/scripts/canonical-recovery-helper.sh"
	local git_bin=""

	[[ -r "$repo_root/VERSION" ]] || return 1
	IFS= read -r version <"$repo_root/VERSION" || return 1
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	tag_ref="refs/tags/v${version}"
	if _source_access_git -C "$repo_root" show-ref --verify --quiet "$tag_ref"; then
		return 0
	fi
	[[ -f "$recovery_helper" ]] || return 1
	current_branch=$(_source_access_git -C "$repo_root" symbolic-ref --quiet --short HEAD 2>/dev/null) || return 1
	[[ -n "$current_branch" ]] || return 1
	git_bin=$(_source_access_system_path git) || return 1
	AIDEVOPS_REAL_GIT_BIN="$git_bin" _source_access_system bash "$recovery_helper" fast-forward-current \
		--repo "$repo_root" --branch "$current_branch" --reason aidevops-update \
		--confirm FAST_FORWARD_CANONICAL_BRANCH >/dev/null || return 1
	_source_access_git -C "$repo_root" show-ref --verify --quiet "$tag_ref"
	return $?
}

_source_access_release_commit() {
	local repo_root="$1"
	local version=""
	local tag_name=""
	local tag_object=""
	local tag_type=""
	local tag_commit=""
	local tagged_version=""

	[[ -r "$repo_root/VERSION" ]] || return 1
	IFS= read -r version <"$repo_root/VERSION" || return 1
	[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
	tag_name="v${version}"
	tag_object=$(_source_access_git -C "$repo_root" rev-parse --verify "refs/tags/${tag_name}^{tag}" 2>/dev/null) || return 1
	[[ "$tag_object" =~ ^[0-9a-f]{40}$ ]] || return 1
	tag_type=$(_source_access_git -C "$repo_root" cat-file -t "$tag_object" 2>/dev/null) || return 1
	[[ "$tag_type" == "tag" ]] || return 1
	_source_access_verify_release_tag "$repo_root" "$tag_object" || return 1
	tag_commit=$(_source_access_git -C "$repo_root" rev-parse --verify "${tag_object}^{commit}" 2>/dev/null) || return 1
	[[ "$tag_commit" =~ ^[0-9a-f]{40}$ ]] || return 1
	_source_access_git -C "$repo_root" merge-base --is-ancestor "$tag_commit" HEAD 2>/dev/null || return 1
	tagged_version=$(_source_access_git -C "$repo_root" show "${tag_commit}:VERSION" 2>/dev/null) || return 1
	[[ "$tagged_version" == "$version" ]] || return 1
	_source_access_git -C "$repo_root" cat-file -e "${tag_commit}:${_SOURCE_ACCESS_CORE_SOURCE}" 2>/dev/null || return 1
	_source_access_git -C "$repo_root" cat-file -e "${tag_commit}:${_SOURCE_ACCESS_HELPER_SOURCE}" 2>/dev/null || return 1
	_source_access_git -C "$repo_root" cat-file -e "${tag_commit}:${_SOURCE_ACCESS_SETUP_SOURCE}" 2>/dev/null || return 1
	_source_access_verify_pq_release_manifest "$repo_root" "$tag_commit" "$version" || return 1

	printf '%s\n' "$tag_commit"
	return 0
}

_source_access_file_matches() {
	local repo_root="$1"
	local tag_commit="$2"
	local source_path="$3"
	local installed_path="$4"

	[[ -f "$installed_path" && ! -L "$installed_path" ]] || return 1
	if _source_access_git -C "$repo_root" show "${tag_commit}:${source_path}" 2>/dev/null |
		_source_access_system cmp -s - "$installed_path"; then
		return 0
	fi
	return 1
}

_source_access_setup_source_current() {
	local repo_root="$1"
	local tag_commit="$2"
	local setup_path="${repo_root}/${_SOURCE_ACCESS_SETUP_SOURCE}"

	_source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_SETUP_SOURCE" "$setup_path"
	return $?
}

_source_access_path_identity() {
	local path="$1"
	local identity=""

	# Keep this signed module standalone; isolated system Python is already a
	# broker prerequisite and provides portable metadata without unsigned sources.
	identity=$(_source_access_system python3 -I -c \
		'import os,sys; info=os.lstat(sys.argv[1]); print(f"{info.st_uid}:{info.st_mode & 0o7777:o}")' \
		"$path" 2>/dev/null) || return 1
	printf '%s\n' "$identity"
	return 0
}

_source_access_root_owned_mode() {
	local path="$1"
	local expected_mode="$2"
	local expected_kind="$3"
	local identity=""

	[[ ! -L "$path" ]] || return 1
	case "$expected_kind" in
	file) [[ -f "$path" ]] || return 1 ;;
	directory) [[ -d "$path" ]] || return 1 ;;
	*) return 1 ;;
	esac
	identity=$(_source_access_path_identity "$path") || return 1
	[[ "$identity" == "0:${expected_mode}" ]]
	return $?
}

_source_access_root_owned_secure_directory() {
	local path="$1"
	local identity=""
	local owner=""
	local mode=""

	[[ -d "$path" && ! -L "$path" ]] || return 1
	identity=$(_source_access_path_identity "$path") || return 1
	owner="${identity%%:*}"
	mode="${identity#*:}"
	[[ "$owner" == "0" && "$mode" =~ ^[0-7]{3,4}$ ]] || return 1
	(((8#$mode & 8#022) == 0)) || return 1
	return 0
}

_source_access_broker_metadata_current() {
	local core_path="${_SOURCE_ACCESS_BROKER_DIR}/source_access_core.py"
	local helper_path="${_SOURCE_ACCESS_BROKER_DIR}/source-access-helper.py"

	_source_access_root_owned_mode "$_SOURCE_ACCESS_BROKER_DIR" 755 directory || return 1
	_source_access_root_owned_mode "$core_path" 644 file || return 1
	_source_access_root_owned_mode "$helper_path" 644 file || return 1
	_source_access_root_owned_mode "${_SOURCE_ACCESS_BROKER_DIR}/source_access_documents.py" 644 file || return 1
	return 0
}

_source_access_broker_current() {
	local repo_root="$1"
	local tag_commit="$2"
	local core_path="${_SOURCE_ACCESS_BROKER_DIR}/source_access_core.py"
	local helper_path="${_SOURCE_ACCESS_BROKER_DIR}/source-access-helper.py"

	[[ -d "$_SOURCE_ACCESS_BROKER_DIR" && ! -L "$_SOURCE_ACCESS_BROKER_DIR" ]] || return 1
	_source_access_broker_metadata_current || return 1
	_source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_CORE_SOURCE" "$core_path" || return 1
	_source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_HELPER_SOURCE" "$helper_path" || return 1
	_source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_DOCUMENTS_SOURCE" \
		"${_SOURCE_ACCESS_BROKER_DIR}/source_access_documents.py" || return 1
	return 0
}

_source_access_trust_v2_pq_matches() {
	local marker_pq_sha="$1"
	local marker_checkpoint="$2"
	local pq_pub="${_SOURCE_ACCESS_BROKER_DIR}/source-access-mldsa65.pub"
	local actual_sha=""

	_source_access_root_owned_mode "$pq_pub" 644 file || return 1
	[[ "$marker_pq_sha" == pq_public_key_sha256=* ]] || return 1
	[[ "$marker_checkpoint" == pq_checkpoint_at=* ]] || return 1
	[[ "${marker_checkpoint#pq_checkpoint_at=}" =~ ^[1-9][0-9]*$ ]] || return 1
	actual_sha=$(_source_access_system python3 -I -c \
		'import hashlib,sys; from pathlib import Path; print(hashlib.sha256(Path(sys.argv[1]).read_bytes()).hexdigest())' \
		"$pq_pub" 2>/dev/null) || return 1
	[[ "${marker_pq_sha#pq_public_key_sha256=}" == "$actual_sha" ]]
	return $?
}

_source_access_trust_current() {
	local public_key="${_SOURCE_ACCESS_BROKER_DIR}/source-access.pub"
	local trust_marker="${_SOURCE_ACCESS_BROKER_DIR}/source-access.trust"
	local marker_schema=""
	local marker_key_source=""
	local marker_public_key=""
	local marker_pq_sha=""
	local marker_checkpoint=""
	local marker_extra=""
	local public_key_value=""
	local public_key_extra=""
	local public_key_type=""
	local public_key_data=""
	local public_key_comment=""

	# Unprivileged setup cannot traverse root-only private-key directories. The
	# root-owned marker attests the last configured binding; trust-check verifies
	# the live private key whenever setup already holds sudo.
	_source_access_root_owned_mode "$_SOURCE_ACCESS_BROKER_DIR" 755 directory || return 1
	_source_access_root_owned_mode "$public_key" 644 file || return 1
	_source_access_root_owned_mode "$trust_marker" 644 file || return 1
	{
		IFS= read -r marker_schema &&
			IFS= read -r marker_key_source &&
			IFS= read -r marker_public_key
	} <"$trust_marker" || return 1
	if [[ "$marker_schema" == "schema=aidevops-source-access-trust/v2" ]]; then
		{
			IFS= read -r _ &&
				IFS= read -r _ &&
				IFS= read -r _ &&
				IFS= read -r marker_pq_sha &&
				IFS= read -r marker_checkpoint &&
				! IFS= read -r marker_extra
		} <"$trust_marker" || return 1
		_source_access_trust_v2_pq_matches "$marker_pq_sha" "$marker_checkpoint" || return 1
	elif [[ "$marker_schema" == "schema=aidevops-source-access-trust/v1" ]]; then
		local pq_pub="${_SOURCE_ACCESS_BROKER_DIR}/source-access-mldsa65.pub"
		if [[ -e "$pq_pub" || -L "$pq_pub" ]]; then
			return 1
		fi
		{
			IFS= read -r _ &&
				IFS= read -r _ &&
				IFS= read -r _ &&
				! IFS= read -r marker_extra
		} <"$trust_marker" || return 1
	else
		return 1
	fi
	{
		IFS= read -r public_key_value &&
			! IFS= read -r public_key_extra
	} <"$public_key" || return 1
	[[ "$marker_key_source" == "key_source=dedicated" ]] || return 1
	[[ "$marker_public_key" == public_key=* ]] || return 1
	marker_public_key="${marker_public_key#public_key=}"
	[[ "$marker_public_key" == "$public_key_value" ]] || return 1
	IFS=' ' read -r public_key_type public_key_data public_key_comment <<<"$public_key_value" || return 1
	[[ "$public_key_type" == "ssh-ed25519" && -n "$public_key_data" && -z "$public_key_comment" ]] || return 1
	return 0
}

_source_access_install_target_safe() {
	local broker_parent="${_SOURCE_ACCESS_BROKER_DIR%/*}"

	if [[ -e "$broker_parent" || -L "$broker_parent" ]]; then
		_source_access_root_owned_secure_directory "$broker_parent" || return 1
	fi
	if [[ -e "$_SOURCE_ACCESS_BROKER_DIR" || -L "$_SOURCE_ACCESS_BROKER_DIR" ]]; then
		_source_access_root_owned_secure_directory "$_SOURCE_ACCESS_BROKER_DIR" || return 1
	fi
	return 0
}

# GH#42042: automated sessions (even with a PTY) must never block on a sudo prompt.
_source_access_automated_session() {
	local val=""
	for val in "${AIDEVOPS_NON_INTERACTIVE:-}" "${CI:-}" "${AIDEVOPS_HEADLESS:-}"; do
		case "$val" in
		true | 1) return 0 ;;
		esac
	done
	[[ -n "${OPENCODE:-}" || -n "${CLAUDECODE:-}" || -n "${CODEX_SANDBOX:-}" ||
		-n "${ANTIGRAVITY_AGENT:-}" || -n "${CURSOR_AGENT:-}" || -n "${GEMINI_CLI:-}" ]] && return 0
	return 1
}

_source_access_acquire_privilege() {
	_source_access_system_path sudo >/dev/null || return 1
	[[ "${AIDEVOPS_SOURCE_ACCESS_INTERACTIVE:-false}" == "true" && -t 0 ]] || return 2
	if _source_access_automated_session && ! _source_access_system sudo -n true >/dev/null 2>&1; then
		return 2
	fi
	print_info "Source-access broker provisioning requires one sudo confirmation"
	_source_access_system sudo -k
	_source_access_system sudo -v || return 1
	return 0
}

_source_access_privileged() {
	_source_access_system sudo -n "$@"
	return $?
}

_source_access_release_privilege() {
	_source_access_system sudo -k >/dev/null 2>&1 || true
	return 0
}

_source_access_cleanup_staging() {
	local core_stage="$1"
	local helper_stage="$2"
	local documents_stage="${3:-}"

	if [[ -n "$documents_stage" ]]; then
		_source_access_privileged_system rm -f -- "$documents_stage" >/dev/null 2>&1 || true
	fi
	if [[ -n "$core_stage" && -n "$helper_stage" ]]; then
		_source_access_privileged_system rm -f -- "$core_stage" "$helper_stage" >/dev/null 2>&1 || true
	elif [[ -n "$core_stage" ]]; then
		_source_access_privileged_system rm -f -- "$core_stage" >/dev/null 2>&1 || true
	elif [[ -n "$helper_stage" ]]; then
		_source_access_privileged_system rm -f -- "$helper_stage" >/dev/null 2>&1 || true
	fi
	return 0
}

_source_access_fetch_file() {
	local tag_commit="$1"
	local source_path="$2"
	local destination="$3"
	local source_url="${_SOURCE_ACCESS_RAW_BASE}/${tag_commit}/${source_path}"

	_source_access_privileged_system curl --disable --fail --location --silent --show-error \
		--proto '=https' --proto-redir '=https' --tlsv1.2 \
		"$source_url" --output "$destination"
	return $?
}

_source_access_install_broker_files() {
	local repo_root="$1"
	local tag_commit="$2"
	local core_stage=""
	local helper_stage=""
	local documents_stage=""
	local core_path="${_SOURCE_ACCESS_BROKER_DIR}/source_access_core.py"
	local helper_path="${_SOURCE_ACCESS_BROKER_DIR}/source-access-helper.py"
	local documents_path="${_SOURCE_ACCESS_BROKER_DIR}/source_access_documents.py"

	_source_access_install_target_safe || {
		print_warning "Source-access install target ownership or permissions are unsafe"
		return 1
	}
	_source_access_privileged_system install -d -o 0 -g 0 -m 0755 "$_SOURCE_ACCESS_BROKER_DIR" || return 1
	_source_access_root_owned_mode "$_SOURCE_ACCESS_BROKER_DIR" 755 directory || return 1
	core_stage=$(_source_access_privileged_system mktemp "${_SOURCE_ACCESS_BROKER_DIR}/.source_access_core.py.XXXXXX") || return 1
	helper_stage=$(_source_access_privileged_system mktemp "${_SOURCE_ACCESS_BROKER_DIR}/.source-access-helper.py.XXXXXX") || {
		_source_access_cleanup_staging "$core_stage" ""
		return 1
	}
	documents_stage=$(_source_access_privileged_system mktemp "${_SOURCE_ACCESS_BROKER_DIR}/.source_access_documents.py.XXXXXX") || {
		_source_access_cleanup_staging "$core_stage" "$helper_stage"
		return 1
	}
	if ! _source_access_fetch_file "$tag_commit" "$_SOURCE_ACCESS_CORE_SOURCE" "$core_stage" ||
		! _source_access_fetch_file "$tag_commit" "$_SOURCE_ACCESS_HELPER_SOURCE" "$helper_stage" ||
		! _source_access_fetch_file "$tag_commit" "$_SOURCE_ACCESS_DOCUMENTS_SOURCE" "$documents_stage"; then
		_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
		return 1
	fi
	_source_access_privileged_system chmod 0644 "$core_stage" "$helper_stage" "$documents_stage" || {
		_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
		return 1
	}
	if ! _source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_CORE_SOURCE" "$core_stage" ||
		! _source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_HELPER_SOURCE" "$helper_stage" ||
		! _source_access_file_matches "$repo_root" "$tag_commit" "$_SOURCE_ACCESS_DOCUMENTS_SOURCE" "$documents_stage"; then
		print_warning "Downloaded source-access broker bytes do not match the signed release"
		_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
		return 1
	fi
	_source_access_privileged_system rm -f -- "$core_path" "$helper_path" "$documents_path" || {
		_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
		return 1
	}
	if ! _source_access_privileged_system install -o 0 -g 0 -m 0644 "$core_stage" "$core_path" ||
		! _source_access_privileged_system install -o 0 -g 0 -m 0644 "$helper_stage" "$helper_path" ||
		! _source_access_privileged_system install -o 0 -g 0 -m 0644 "$documents_stage" "$documents_path"; then
		_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
		return 1
	fi
	_source_access_cleanup_staging "$core_stage" "$helper_stage" "$documents_stage"
	_source_access_broker_current "$repo_root" "$tag_commit"
	return $?
}

_source_access_setup_trust() {
	local helper_path="${_SOURCE_ACCESS_BROKER_DIR}/source-access-helper.py"

	if _source_access_trust_current &&
		_source_access_privileged_system python3 -I -B "$helper_path" trust-check >/dev/null; then
		return 0
	fi
	[[ "${AIDEVOPS_SOURCE_ACCESS_INTERACTIVE:-false}" == "true" && -t 0 ]] || return 2
	print_info "Configuring root-only source-access signing trust"
	_source_access_privileged_system python3 -I -B "$helper_path" setup || return 1
	_source_access_trust_current || return 1
	_source_access_privileged_system python3 -I -B "$helper_path" trust-check >/dev/null
	return $?
}

setup_source_access_broker() {
	local repo_root="${INSTALL_DIR:?INSTALL_DIR not set}"
	local tag_commit=""
	local helper_path="${_SOURCE_ACCESS_BROKER_DIR}/source-access-helper.py"
	local privilege_rc=0
	local trust_rc=0

	_source_access_ensure_release_tag "$repo_root" || {
		print_warning "Source-access broker deferred: the installed release tag is unavailable from the official remote"
		return 1
	}
	tag_commit=$(_source_access_release_commit "$repo_root") || {
		print_warning "Source-access broker deferred: the installed release tag could not be verified"
		return 1
	}
	_source_access_setup_source_current "$repo_root" "$tag_commit" || {
		print_warning "Source-access broker deferred: setup code does not match the signed release"
		return 1
	}
	_source_access_install_target_safe || {
		print_warning "Source-access broker deferred: install target ownership or permissions are unsafe"
		return 1
	}
	if _source_access_broker_current "$repo_root" "$tag_commit" && _source_access_trust_current; then
		print_success "Source-access broker matches signed release ${tag_commit:0:12}"
		return 0
	fi

	_source_access_acquire_privilege || privilege_rc=$?
	if [[ "$privilege_rc" -ne 0 ]]; then
		print_warning "Source-access broker deferred; run aidevops setup --scope source-access from an interactive terminal"
		return "$privilege_rc"
	fi
	if ! _source_access_broker_current "$repo_root" "$tag_commit"; then
		print_info "Installing source-access broker directly from signed release ${tag_commit:0:12}"
		if ! _source_access_install_broker_files "$repo_root" "$tag_commit"; then
			_source_access_release_privilege
			return 1
		fi
	fi

	_source_access_setup_trust || trust_rc=$?
	if [[ "$trust_rc" -eq 2 ]]; then
		_source_access_release_privilege
		print_warning "Source-access trust setup needs an interactive terminal; run aidevops setup --scope source-access there"
		return 2
	fi
	if [[ "$trust_rc" -ne 0 ]]; then
		_source_access_release_privilege
		return 1
	fi
	if ! _source_access_privileged_system python3 -I -B "$helper_path" trust-check >/dev/null; then
		_source_access_release_privilege
		return 1
	fi
	_source_access_release_privilege
	print_success "Source-access broker installed and verified from signed release ${tag_commit:0:12}"
	return 0
}

setup_source_access_broker_nonfatal() {
	local setup_rc=0

	setup_source_access_broker || setup_rc=$?
	if [[ "$setup_rc" -ne 0 ]]; then
		print_warning "Source-access remains fail-closed until broker provisioning completes"
	fi
	return 0
}
