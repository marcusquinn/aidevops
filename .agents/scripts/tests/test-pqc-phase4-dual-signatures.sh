#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# SPDX-FileCopyrightText: 2025-2026 Marcus Quinn
# =============================================================================
# test-pqc-phase4-dual-signatures.sh — Phase 4b ML-DSA-65 dual-signature tests
# =============================================================================
# Verifies GH#41230 Phase 4b across approval-helper, source-access (Python+Node),
# worker-permission-grant, ssh_binding_helper, signing-setup release manifests,
# and setup/modules/source-access.sh in an isolated temp directory.

set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPTS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${SCRIPTS_DIR}/../.." && pwd)"
PLUGIN_DIR="${REPO_ROOT}/.agents/plugins/opencode-aidevops"

TEMP_BASE="${AIDEVOPS_TEMP_DIR:-${HOME}/.aidevops/.agent-workspace/tmp}"
mkdir -p "$TEMP_BASE"
chmod 700 "$TEMP_BASE"
TEST_ROOT="$(mktemp -d "${TEMP_BASE}/pqc-phase4b.XXXXXX")"
chmod 700 "$TEST_ROOT"

cleanup() {
	rm -rf "$TEST_ROOT"
	return 0
}
trap cleanup EXIT

PASS_COUNT=0
FAIL_COUNT=0

pass() {
	PASS_COUNT=$((PASS_COUNT + 1))
	printf '  PASS  %s\n' "$1"
	return 0
}

fail() {
	FAIL_COUNT=$((FAIL_COUNT + 1))
	printf '  FAIL  %s%s\n' "$1" "${2:+ — $2}"
	return 0
}

PY_BIN=""
ensure_pq_test_python() {
	local requirements="${REPO_ROOT}/.agents/configs/vault-requirements.txt"
	local candidate=""
	for candidate in \
		"${AIDEVOPS_VAULT_PYTHON:-}" \
		"${HOME}/.aidevops/.agent-workspace/python-env/vault/bin/python3" \
		"$(command -v python3 2>/dev/null || true)"; do
		if [[ -n "$candidate" && -x "$candidate" ]] &&
			"$candidate" "${SCRIPTS_DIR}/pq_signature_lib.py" runtime-check >/dev/null 2>&1; then
			PY_BIN="$candidate"
			return 0
		fi
	done
	local test_env="${TEST_ROOT}/python-env"
	(umask 077 && python3 -m venv --copies "$test_env") >/dev/null 2>&1 || return 1
	"$test_env/bin/python3" -m pip install --quiet --disable-pip-version-check --no-input --only-binary=:all: -r "$requirements" >/dev/null 2>&1 || return 1
	"$test_env/bin/python3" "${SCRIPTS_DIR}/pq_signature_lib.py" runtime-check >/dev/null 2>&1 || return 1
	PY_BIN="${test_env}/bin/python3"
	return 0
}

if ! ensure_pq_test_python; then
	_rc=0
	python3 "${SCRIPTS_DIR}/pq_signature_lib.py" runtime-check >/dev/null 2>&1 || _rc=$?
	if [[ "$_rc" -eq 5 ]]; then
		echo "SKIP: ML-DSA-65 runtime unavailable (verified fail-closed exit 5)"
		exit 0
	fi
	echo "FAIL: pq_signature_lib runtime-check exited ${_rc}, expected 5 without ML-DSA runtime" >&2
	exit 1
fi
export AIDEVOPS_VAULT_PYTHON="$PY_BIN"
export AIDEVOPS_APPROVAL_TEST_MODE=1
export AIDEVOPS_TEMP_DIR="$TEST_ROOT/tmp"
mkdir -p "$AIDEVOPS_TEMP_DIR"
chmod 700 "$AIDEVOPS_TEMP_DIR"

NODE_MLDSA_AVAILABLE=0
_ossl_sig_algs=$(openssl list -signature-algorithms 2>/dev/null || true)
if node --input-type=module -e 'import { generateKeyPairSync } from "node:crypto"; generateKeyPairSync("ml-dsa-65");' >/dev/null 2>&1 ||
	[[ "$_ossl_sig_algs" == *"ML-DSA-65"* ]]; then
	NODE_MLDSA_AVAILABLE=1
fi
export NODE_MLDSA_AVAILABLE

echo "Phase 4b ML-DSA-65 dual-signature tests (Python: ${PY_BIN}, Node ML-DSA: ${NODE_MLDSA_AVAILABLE})"

# -----------------------------------------------------------------------------
# 1. Core pq_signature_lib.py + pq-signature-verify.mjs 3-way interop
# -----------------------------------------------------------------------------
test_core_pq_interop() {
	local dir="${TEST_ROOT}/core"
	mkdir -p "$dir"
	local backend=""
	backend=$("$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" runtime-check) || true
	if [[ "$backend" == "python-cryptography" || "$backend" == "openssl" ]]; then
		pass "pq_signature_lib runtime-check reports ${backend}"
	else
		fail "pq_signature_lib runtime-check" "got=${backend}"
		return 0
	fi

	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" keygen \
		--private "${dir}/pq.key" --public "${dir}/pq.pub" >/dev/null
	printf 'phase4b-payload-bytes' >"${dir}/payload.txt"
	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" sign \
		--key "${dir}/pq.key" --namespace "aidevops-test-ns" \
		--payload "${dir}/payload.txt" --output "${dir}/sig.json" >/dev/null
	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" sign \
		--key "${dir}/pq.key" --namespace "aidevops-test-ns" \
		--payload "${dir}/payload.txt" --armored --output "${dir}/sig.armor" >/dev/null

	if "$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" verify \
		--pub "${dir}/pq.pub" --namespace "aidevops-test-ns" \
		--signature "${dir}/sig.json" --payload "${dir}/payload.txt" >/dev/null 2>&1; then
		pass "Python verifies ML-DSA-65 JSON signature"
	else
		fail "Python verifies ML-DSA-65 JSON signature"
	fi

	if "$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" verify \
		--pub "${dir}/pq.pub" --namespace "aidevops-test-ns" \
		--signature "${dir}/sig.armor" --payload "${dir}/payload.txt" >/dev/null 2>&1; then
		pass "Python verifies ML-DSA-65 armored signature"
	else
		fail "Python verifies ML-DSA-65 armored signature"
	fi

	if ! "$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" verify \
		--pub "${dir}/pq.pub" --namespace "aidevops-wrong-ns" \
		--signature "${dir}/sig.json" --payload "${dir}/payload.txt" >/dev/null 2>&1; then
		pass "ML-DSA-65 rejects namespace mismatch"
	else
		fail "ML-DSA-65 rejects namespace mismatch"
	fi

	if node --input-type=module -e '
		import { readFileSync } from "node:fs";
		import { pathToFileURL } from "node:url";
		const { verifyPqSignature } = await import(pathToFileURL(process.argv[1]).href);
		const sig = JSON.parse(readFileSync(process.argv[3], "utf8"));
		const ok = verifyPqSignature({
			publicKeyPath: process.argv[2],
			namespace: "aidevops-test-ns",
			payload: "phase4b-payload-bytes",
			pqSignature: sig,
			tempBase: process.argv[4],
		});
		const badPayload = verifyPqSignature({
			publicKeyPath: process.argv[2],
			namespace: "aidevops-test-ns",
			payload: "tampered-payload",
			pqSignature: sig,
			tempBase: process.argv[4],
		});
		const badAlg = verifyPqSignature({
			publicKeyPath: process.argv[2],
			namespace: "aidevops-test-ns",
			payload: "phase4b-payload-bytes",
			pqSignature: { ...sig, algorithm: "slh-dsa-999" },
			tempBase: process.argv[4],
		});
		const expectOk = process.env.NODE_MLDSA_AVAILABLE === "1";
		if (ok !== expectOk || badPayload || badAlg) process.exit(1);
	' "${PLUGIN_DIR}/pq-signature-verify.mjs" "${dir}/pq.pub" "${dir}/sig.json" "$AIDEVOPS_TEMP_DIR"; then
		pass "Node verifies Python ML-DSA-65 signature and rejects tampering/unsupported alg"
	else
		fail "Node verifies Python ML-DSA-65 signature and rejects tampering/unsupported alg"
	fi
	return 0
}

# -----------------------------------------------------------------------------
# 2. approval-helper.sh + approval-pq-helper.sh dual signatures & checkpoint
# -----------------------------------------------------------------------------
_run_approval_pq_verify() {
	local body="$1"
	local payload="$2"
	local ed_pub="$3"
	local created_at="${4:-}"
	local updated_at="${5:-}"
	bash -c '
		set -euo pipefail
umask 022
		SCRIPT_DIR="$1"
		APPROVAL_NAMESPACE="aidevops-approve"
		_print_error() { :; }
		_extract_fenced_block() {
			local b="$1" idx="$2"
			awk -v target="$idx" '\''
				/^```/ { if (in_block) { in_block = 0; if (count == target) exit; } else { in_block = 1; count++; } next }
				in_block && count == target { print }
			'\'' <<<"$b"
		}
		source "$1/approval-pq-helper.sh"
		_approval_verify_pq_comment "$2" "$3" "$4" verify "$5" "$6"
	' _ "$SCRIPTS_DIR" "$body" "$payload" "$ed_pub" "$created_at" "$updated_at"
	return $?
}

test_approval_helper_dual_sig() {
	local dir="${TEST_ROOT}/approval"
	local priv="${dir}/private"
	mkdir -p "$priv"
	chmod 700 "$dir" "$priv"

	ssh-keygen -t ed25519 -N "" -C "approval@aidevops.sh" -f "${priv}/approval.key" -q
	mv "${priv}/approval.key.pub" "${dir}/approval.pub"
	chmod 600 "${priv}/approval.key"
	chmod 644 "${dir}/approval.pub"

	if AIDEVOPS_APPROVAL_TEST_MODE=1 AIDEVOPS_APPROVAL_DIR="$dir" \
		bash "${SCRIPTS_DIR}/approval-helper.sh" setup-pq >/dev/null 2>&1 &&
		[[ -f "${priv}/approval-mldsa65.key" && -f "${dir}/approval-mldsa65.pub" && -f "${dir}/approval-pq-checkpoint.json" ]]; then
		pass "approval-helper setup-pq provisions ML-DSA-65 keypair and dual-signed checkpoint"
	else
		fail "approval-helper setup-pq provisions ML-DSA-65 keypair and dual-signed checkpoint"
		return 0
	fi

	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" write-checkpoint \
		--ssh-key "${priv}/approval.key" --ssh-pub "${dir}/approval.pub" \
		--pq-key "${priv}/approval-mldsa65.key" --pq-pub "${dir}/approval-mldsa65.pub" \
		--output "${dir}/approval-pq-checkpoint.json" --checkpoint-at 1790000000 >/dev/null

	local payload_post='{"issued_at":"2026-12-10T12:00:00Z","target":{"kind":"issue","number":99,"repo":"owner/repo"},"version":2}'
	local payload_pre='{"issued_at":"2026-01-01T00:00:00Z","target":{"kind":"issue","number":99,"repo":"owner/repo"},"version":2}'
	local sig_post_ed="" sig_pre_ed="" sig_post_pq="" bad_pq=""
	sig_post_ed=$(printf '%s' "$payload_post" | ssh-keygen -Y sign -f "${priv}/approval.key" -n aidevops-approve -q -)
	sig_pre_ed=$(printf '%s' "$payload_pre" | ssh-keygen -Y sign -f "${priv}/approval.key" -n aidevops-approve -q -)
	sig_post_pq=$(printf '%s' "$payload_post" | "$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" sign --key "${priv}/approval-mldsa65.key" --namespace aidevops-approve --armored)
	bad_pq="${sig_post_pq/signature: A/signature: B}"
	[[ "$bad_pq" == "$sig_post_pq" ]] && bad_pq="${sig_post_pq/signature: /signature: X}" && bad_pq="${bad_pq%?}"

	local body_dual="<!-- aidevops-signed-approval -->"$'\n''```'$'\n'"${payload_post}"$'\n''```'$'\n''```'$'\n'"${sig_post_ed}"$'\n''```'$'\n''```'$'\n'"${sig_post_pq}"$'\n''```'
	local body_classical="<!-- aidevops-signed-approval -->"$'\n''```'$'\n'"${payload_post}"$'\n''```'$'\n''```'$'\n'"${sig_post_ed}"$'\n''```'
	local body_corrupt="<!-- aidevops-signed-approval -->"$'\n''```'$'\n'"${payload_post}"$'\n''```'$'\n''```'$'\n'"${sig_post_ed}"$'\n''```'$'\n''```'$'\n'"${bad_pq}"$'\n''```'
	local body_unsup="<!-- aidevops-signed-approval -->"$'\n''```'$'\n'"${payload_post}"$'\n''```'$'\n''```'$'\n'"${sig_post_ed}"$'\n''```'$'\n''```'$'\n''-----BEGIN AIDEVOPS SLH-DSA-999 SIGNATURE-----'$'\n''algorithm: slh-dsa-999'$'\n''-----END AIDEVOPS SLH-DSA-999 SIGNATURE-----'$'\n''```'
	local body_pre="<!-- aidevops-signed-approval -->"$'\n''```'$'\n'"${payload_pre}"$'\n''```'$'\n''```'$'\n'"${sig_pre_ed}"$'\n''```'

	if _run_approval_pq_verify "$body_dual" "$payload_post" "${dir}/approval.pub"; then pass "approval-pq-helper verifies dual-signed Ed25519+ML-DSA-65 approval"; else fail "approval-pq-helper verifies dual-signed Ed25519+ML-DSA-65 approval"; fi
	if ! _run_approval_pq_verify "$body_classical" "$payload_post" "${dir}/approval.pub"; then pass "approval-pq-helper rejects post-checkpoint classical-only Ed25519 forgery"; else fail "approval-pq-helper rejects post-checkpoint classical-only Ed25519 forgery"; fi
	if ! _run_approval_pq_verify "$body_corrupt" "$payload_post" "${dir}/approval.pub"; then pass "approval-pq-helper rejects corrupted ML-DSA-65 signature with valid Ed25519"; else fail "approval-pq-helper rejects corrupted ML-DSA-65 signature with valid Ed25519"; fi
	if ! _run_approval_pq_verify "$body_unsup" "$payload_post" "${dir}/approval.pub"; then pass "approval-pq-helper rejects unsupported PQ block algorithm"; else fail "approval-pq-helper rejects unsupported PQ block algorithm"; fi
	if _run_approval_pq_verify "$body_pre" "$payload_pre" "${dir}/approval.pub" "2026-01-01T00:00:00Z" "2026-01-01T00:00:00Z"; then pass "approval-pq-helper permits verified pre-checkpoint historical Ed25519 approval"; else fail "approval-pq-helper permits verified pre-checkpoint historical Ed25519 approval"; fi
	if ! _run_approval_pq_verify "$body_pre" "$payload_pre" "${dir}/approval.pub" "2026-12-10T12:00:00Z" "2026-12-10T12:00:00Z"; then pass "approval-pq-helper blocks backdated issued_at on post-checkpoint comment"; else fail "approval-pq-helper blocks backdated issued_at on post-checkpoint comment"; fi
	if ! _run_approval_pq_verify "$body_pre" "$payload_pre" "${dir}/approval.pub" "2026-01-01T00:00:00Z" "2026-12-10T12:00:00Z"; then pass "approval-pq-helper blocks edited pre-checkpoint historical comment"; else fail "approval-pq-helper blocks edited pre-checkpoint historical comment"; fi
	if ! AIDEVOPS_REQUIRE_PQ_SIGNATURES=1 _run_approval_pq_verify "$body_pre" "$payload_pre" "${dir}/approval.pub" "2026-01-01T00:00:00Z" "2026-01-01T00:00:00Z"; then pass "approval-pq-helper rejects pre-checkpoint Ed25519 when AIDEVOPS_REQUIRE_PQ_SIGNATURES=1"; else fail "approval-pq-helper rejects pre-checkpoint Ed25519 when AIDEVOPS_REQUIRE_PQ_SIGNATURES=1"; fi

	jq '.checkpoint.checkpoint_at = 2000000000' "${dir}/approval-pq-checkpoint.json" >"${dir}/cp.tampered"
	mv "${dir}/cp.tampered" "${dir}/approval-pq-checkpoint.json"
	if ! _run_approval_pq_verify "$body_pre" "$payload_pre" "${dir}/approval.pub" "2026-01-01T00:00:00Z" "2026-01-01T00:00:00Z"; then pass "approval-pq-helper rejects tampered PQ checkpoint"; else fail "approval-pq-helper rejects tampered PQ checkpoint"; fi
	return 0
}

# -----------------------------------------------------------------------------
# 3. source-access Python + Node dual-signature receipts & v2 trust marker
# -----------------------------------------------------------------------------
_sa_dual_sig_py_setup() {
	cat <<'PY'
import hashlib, importlib.util, json, os, subprocess, sys, time
from pathlib import Path
scripts_dir, plugin_dir, work_dir, temp_dir = map(Path, sys.argv[1:5])
sys.path.insert(0, str(scripts_dir))
import source_access_core as core
spec = importlib.util.spec_from_file_location("sa_helper", scripts_dir / "source-access-helper.py")
sa_helper = importlib.util.module_from_spec(spec); spec.loader.exec_module(sa_helper)
repo_dir = work_dir / "repo"; repo_dir.mkdir()
subprocess.run(["git", "-C", str(repo_dir), "init", "-q"], check=True)
subprocess.run(["git", "-C", str(repo_dir), "config", "user.email", "test@example.com"], check=True)
subprocess.run(["git", "-C", str(repo_dir), "config", "user.name", "Test"], check=True)
target = repo_dir / "sample.py"; target.write_text("print('phase4b')\n", encoding="utf-8")
subprocess.run(["git", "-C", str(repo_dir), "add", "sample.py"], check=True)
subprocess.run(["git", "-C", str(repo_dir), "-c", "commit.gpgsign=false", "commit", "-q", "-m", "init"], check=True)
cfg_dir, state_dir = work_dir / "etc", work_dir / "state"
cfg_dir.mkdir(mode=0o755); state_dir.mkdir(mode=0o755)
uid = os.getuid()
cfg = core.Config(config_dir=cfg_dir, state_dir=state_dir, trust_uid=uid)
cfg.private_key.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
subprocess.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-C", "source-access@aidevops.sh", "-f", str(cfg.private_key), "-q"], check=True)
(cfg.private_key.parent / "source-access.key.pub").rename(cfg.public_key)
os.chmod(cfg.private_key, 0o600); os.chmod(cfg.public_key, 0o644)
core.setup_pq_key_material(cfg)
assert cfg.pq_private_key.is_file() and cfg.pq_public_key.is_file()
assert "aidevops-source-access-trust/v2" in cfg.trust_marker.read_text(encoding="utf-8")
core.validate_key_material(cfg)
now = int(time.time()) + 5
session_id, reason = "sess-pqc-4b", core.OVERRIDABLE_REASON
canonical_target = str(target.resolve())
approval_id = core.scope_id(session_id, uid, canonical_target, reason)
snap_dir = state_dir / "snapshots" / str(uid); snap_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
snapshot_path = snap_dir / f"{approval_id}.source"
content_bytes = target.read_bytes(); snapshot_path.write_bytes(content_bytes); os.chmod(snapshot_path, 0o644)
payload = {
    "schema": core.SCHEMA_PAYLOAD, "approval_id": approval_id, "path": canonical_target,
    "repo_root": str(repo_dir.resolve()), "relative_path": "sample.py",
    "content_sha256": hashlib.sha256(content_bytes).hexdigest(), "snapshot_path": str(snapshot_path.resolve()),
    "session_id": session_id, "uid": uid, "reason": reason, "issued_at": now, "expires_at": now + 600, "approved_by": "owner",
}
PY
	return 0
}

_sa_dual_sig_py_checks() {
	cat <<'PY'
ed_sig = sa_helper._sign_payload(cfg, payload)
dual_receipt = sa_helper._attach_pq_signature(cfg, {"schema": core.SCHEMA_RECEIPT, "payload": payload, "signature": ed_sig}, payload)
assert dual_receipt["signature_algorithm"] == core.DUAL_SIG_ALGORITHM and isinstance(dual_receipt.get("pq_signature"), dict)
assert sa_helper._verify_signature(cfg, payload, ed_sig, receipt=dual_receipt)
classical_post = {"schema": core.SCHEMA_RECEIPT, "payload": payload, "signature": ed_sig}
assert not sa_helper._verify_signature(cfg, payload, ed_sig, receipt=classical_post)
bad_pq = json.loads(json.dumps(dual_receipt))
sv = bad_pq["pq_signature"]["signature"]
bad_pq["pq_signature"]["signature"] = ("B" if sv[0] != "B" else "A") + sv[1:]
assert not sa_helper._verify_signature(cfg, payload, ed_sig, receipt=bad_pq)
unsup = json.loads(json.dumps(dual_receipt)); unsup["signature_algorithm"] = "ed25519+slh-dsa-999"
assert not sa_helper._verify_signature(cfg, payload, ed_sig, receipt=unsup)
old_p = {**payload, "issued_at": now - 300, "expires_at": now + 300}
old_sig = sa_helper._sign_payload(cfg, old_p)
hist_r = {"schema": core.SCHEMA_RECEIPT, "payload": old_p, "signature": old_sig}
assert sa_helper._verify_signature(cfg, old_p, old_sig, receipt=hist_r)
os.environ["AIDEVOPS_REQUIRE_PQ_SIGNATURES"] = "1"
try:
    assert not sa_helper._verify_signature(cfg, old_p, old_sig, receipt=hist_r)
finally:
    os.environ.pop("AIDEVOPS_REQUIRE_PQ_SIGNATURES", None)
approvals_dir = state_dir / "approvals" / str(uid); approvals_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
receipt_file = approvals_dir / f"{approval_id}.json"
def run_node(obj, req_pq=False):
    receipt_file.write_text(json.dumps(obj) + "\n", encoding="utf-8"); os.chmod(receipt_file, 0o644)
    sc = ('import { pathToFileURL } from "node:url";'
          'const { verifySourceAccessReceipt } = await import(pathToFileURL(process.argv[1]).href);'
          'process.exit(verifySourceAccessReceipt({filePath:process.argv[2],sessionId:"sess-pqc-4b",'
          'reason:process.argv[7],now:Number(process.argv[8]),stateDir:process.argv[3],'
          'publicKeyPath:process.argv[4],trustUid:Number(process.argv[5]),requirePqSignatures:process.argv[6]==="1"})?0:1);')
    r = subprocess.run(["node", "--input-type=module", "-e", sc, str(plugin_dir / "source-access-approval.mjs"),
                        canonical_target, str(state_dir), str(cfg.public_key), str(uid), "1" if req_pq else "0", reason, str(now + 10)],
                       capture_output=True, text=True, check=False)
    return r.returncode == 0
expect_node_pq = os.environ.get("NODE_MLDSA_AVAILABLE") == "1"
assert (run_node(dual_receipt) == expect_node_pq) and not run_node(classical_post) and not run_node(bad_pq) and not run_node(unsup)
assert run_node(hist_r, False) and not run_node(hist_r, True)
cfg.pq_public_key.write_text(cfg.pq_public_key.read_text(encoding="utf-8") + "\n# tampered\n", encoding="utf-8")
try:
    core.validate_key_material(cfg); raise AssertionError("missed tampered PQ pub")
except core.SourceAccessError:
    pass
PY
	return 0
}

test_source_access_dual_sig() {
	local dir="${TEST_ROOT}/source-access"
	mkdir -p "$dir"
	if { _sa_dual_sig_py_setup; _sa_dual_sig_py_checks; } | "$PY_BIN" - "$SCRIPTS_DIR" "$PLUGIN_DIR" "$dir" "$AIDEVOPS_TEMP_DIR"; then
		pass "source-access Python + Node dual-sig receipts, anti-downgrade, checkpoint & v2 trust"
	else
		fail "source-access Python + Node dual-sig receipts, anti-downgrade, checkpoint & v2 trust"
	fi
	return 0
}

# -----------------------------------------------------------------------------
# 4. worker-permission-grant-verification.mjs dual signatures
# -----------------------------------------------------------------------------
test_worker_permission_grant_dual_sig() {
	local dir="${TEST_ROOT}/worker-grant"
	mkdir -p "$dir"
	ssh-keygen -t ed25519 -N "" -C "approval@aidevops.sh" -f "${dir}/approval.key" -q
	mv "${dir}/approval.key.pub" "${dir}/approval.pub"
	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" keygen \
		--private "${dir}/approval-mldsa65.key" --public "${dir}/approval-mldsa65.pub" >/dev/null

	local payload='{"schema":"aidevops-worker-permission-grant/v1","repo":"owner/repo","issue":42}'
	local ed_sig="" pq_sig=""
	ed_sig=$(printf '%s' "$payload" | ssh-keygen -Y sign -f "${dir}/approval.key" -n aidevops-approve -q -)
	pq_sig=$(printf '%s' "$payload" | "$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" sign --key "${dir}/approval-mldsa65.key" --namespace aidevops-approve)

	if node --input-type=module -e '
		import { writeFileSync } from "node:fs";
		import { join } from "node:path";
		import { pathToFileURL } from "node:url";
		const { verifyPermissionGrant } = await import(pathToFileURL(process.argv[1]).href);
		const dir = process.argv[2];
		const pub = process.argv[3];
		const payload = process.argv[4];
		const edSig = process.argv[5];
		const pqSig = JSON.parse(process.argv[6]);
		const tempBase = process.argv[7];

		const writeGrant = (name, obj) => {
			const p = join(dir, name + ".json");
			writeFileSync(p, JSON.stringify(obj));
			return p;
		};

		const dual = verifyPermissionGrant(
			writeGrant("dual", { payload, signature: edSig, signature_algorithm: "ed25519+ml-dsa-65", pq_signature: pqSig }),
			{ publicKey: pub, tempBase },
		);
		const expectedDual = process.env.NODE_MLDSA_AVAILABLE === "1" ? "verified" : "grant_pq_signature_invalid";
		if (dual.reason !== expectedDual) throw new Error("dual failed: " + dual.reason);

		const classical = verifyPermissionGrant(
			writeGrant("classical", { payload, signature: edSig }),
			{ publicKey: pub, tempBase },
		);
		if (classical.reason !== "grant_pq_signature_required") throw new Error("classical failed: " + classical.reason);

		const badPq = verifyPermissionGrant(
			writeGrant("bad-pq", {
				payload,
				signature: edSig,
				signature_algorithm: "ed25519+ml-dsa-65",
				pq_signature: { ...pqSig, signature: (pqSig.signature[0] === "A" ? "B" : "A") + pqSig.signature.slice(1) },
			}),
			{ publicKey: pub, tempBase },
		);
		if (badPq.reason !== "grant_pq_signature_invalid") throw new Error("badPq failed: " + badPq.reason);

		const unsup = verifyPermissionGrant(
			writeGrant("unsup", { payload, signature: edSig, signature_algorithm: "ed25519+slh-dsa-999", pq_signature: pqSig }),
			{ publicKey: pub, tempBase },
		);
		if (unsup.reason !== "grant_algorithm_unsupported") throw new Error("unsup failed: " + unsup.reason);
	' "${PLUGIN_DIR}/worker-permission-grant-verification.mjs" "$dir" "${dir}/approval.pub" "$payload" "$ed_sig" "$pq_sig" "$AIDEVOPS_TEMP_DIR"; then
		pass "worker-permission-grant verifies dual sig and rejects classical/bad-PQ/unsupported alg"
	else
		fail "worker-permission-grant verifies dual sig and rejects classical/bad-PQ/unsupported alg"
	fi
	return 0
}

# -----------------------------------------------------------------------------
# 5. ssh_binding_helper.py dual signatures
# -----------------------------------------------------------------------------
test_ssh_binding_dual_sig() {
	local fake_home="${TEST_ROOT}/ssh-home"
	local repo="${TEST_ROOT}/ssh-repo"
	mkdir -p "${fake_home}/.aidevops/approval-keys/private" "$repo"
	chmod 700 "${fake_home}/.aidevops/approval-keys/private"

	git -C "$repo" init -q
	git -C "$repo" remote add origin https://github.com/owner/example.git

	ssh-keygen -t ed25519 -N "" -C "approval@aidevops.sh" -f "${fake_home}/.aidevops/approval-keys/private/approval.key" -q
	mv "${fake_home}/.aidevops/approval-keys/private/approval.key.pub" "${fake_home}/.aidevops/approval-keys/approval.pub"
	"$PY_BIN" "${SCRIPTS_DIR}/pq_signature_lib.py" keygen \
		--private "${fake_home}/.aidevops/approval-keys/private/approval-mldsa65.key" \
		--public "${fake_home}/.aidevops/approval-keys/approval-mldsa65.pub" >/dev/null

	local argv_json='["ssh","-F","/dev/null","-o","ProxyCommand=none","-o","ProxyJump=none","-o","ClearAllForwardings=yes","-o","PermitLocalCommand=no","-o","BatchMode=yes","-o","StrictHostKeyChecking=yes","-o","HostName=example.com","-l","deploy","-p","22","prod","uptime"]'

	local prep_out="" grant_file=""
	prep_out=$(HOME="$fake_home" "$PY_BIN" "${SCRIPTS_DIR}/ssh_binding_helper.py" prepare --argv-json "$argv_json" --cwd "$repo")
	grant_file=$(printf '%s\n' "$prep_out" | awk -F': ' '/^Unsigned request: /{print $2}')

	if [[ -f "$grant_file" ]] && jq -e '.signature_algorithm == "ed25519+ml-dsa-65"' "$grant_file" >/dev/null; then
		pass "ssh_binding_helper prepare sets ed25519+ml-dsa-65 when PQ key exists"
	else
		fail "ssh_binding_helper prepare sets ed25519+ml-dsa-65 when PQ key exists"
		return 0
	fi

	# Sign Ed25519 only first -> must fail closed when PQ key exists
	ssh-keygen -Y sign -f "${fake_home}/.aidevops/approval-keys/private/approval.key" -n aidevops-ssh-binding-v1 -q <"$grant_file" >"${grant_file}.sig"
	if ! HOME="$fake_home" "$PY_BIN" "${SCRIPTS_DIR}/ssh_binding_helper.py" verify --argv-json "$argv_json" --cwd "$repo" >/dev/null 2>&1; then
		pass "ssh_binding_helper rejects classical-only Ed25519 grant when PQ anchor exists"
	else
		fail "ssh_binding_helper rejects classical-only Ed25519 grant when PQ anchor exists"
	fi

	# Add ML-DSA-65 signature -> must pass
	HOME="$fake_home" "$PY_BIN" "${SCRIPTS_DIR}/ssh_binding_helper.py" sign-pq --argv-json "$argv_json" --cwd "$repo" >/dev/null
	if HOME="$fake_home" "$PY_BIN" "${SCRIPTS_DIR}/ssh_binding_helper.py" verify --argv-json "$argv_json" --cwd "$repo" >/dev/null 2>&1; then
		pass "ssh_binding_helper verifies dual-signed Ed25519+ML-DSA-65 grant"
	else
		fail "ssh_binding_helper verifies dual-signed Ed25519+ML-DSA-65 grant"
	fi

	# Corrupt .pqsig -> must fail closed
	sed 's/signature: ./signature: Z/' "${grant_file}.pqsig" >"${grant_file}.pqsig.bad"
	if cmp -s "${grant_file}.pqsig" "${grant_file}.pqsig.bad"; then
		sed 's/signature: ./signature: Y/' "${grant_file}.pqsig" >"${grant_file}.pqsig.bad"
	fi
	mv "${grant_file}.pqsig.bad" "${grant_file}.pqsig"
	if ! HOME="$fake_home" "$PY_BIN" "${SCRIPTS_DIR}/ssh_binding_helper.py" verify --argv-json "$argv_json" --cwd "$repo" >/dev/null 2>&1; then
		pass "ssh_binding_helper rejects corrupted ML-DSA-65 .pqsig"
	else
		fail "ssh_binding_helper rejects corrupted ML-DSA-65 .pqsig"
	fi
	return 0
}

# -----------------------------------------------------------------------------
# 6. signing-setup.sh + setup/modules/source-access.sh dual-signed release manifest
# -----------------------------------------------------------------------------
test_release_manifest_dual_sig() {
	local dir="${TEST_ROOT}/release"
	local repo="${dir}/repo"
	local keys="${dir}/release-keys"
	mkdir -p "$repo/.agents/scripts" "$keys"

	cp "${SCRIPTS_DIR}/pq_signature_lib.py" "${SCRIPTS_DIR}/_pq_manifest_checkpoint.py" "${repo}/.agents/scripts/"
	printf '3.99.0\n' >"${repo}/VERSION"
	printf '#!/usr/bin/env bash\necho ok\n' >"${repo}/setup.sh"
	git -C "$repo" init -q
	git -C "$repo" config user.email "release@example.com"
	git -C "$repo" config user.name "Release"
	git -C "$repo" add VERSION setup.sh .agents/scripts/pq_signature_lib.py .agents/scripts/_pq_manifest_checkpoint.py
	git -C "$repo" -c commit.gpgsign=false commit -q -m "release v3.99.0"
	local head_sha=""
	head_sha=$(git -C "$repo" rev-parse HEAD)

	ssh-keygen -t ed25519 -N "" -C "release@example.com" -f "${dir}/release_ed25519" -q
	local manifest="${repo}/.aidevops-release-manifest.json"

	if AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" pq-setup >/dev/null &&
		AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" sign-manifest \
			"3.99.0" "$manifest" "$repo" "${dir}/release_ed25519" VERSION setup.sh >/dev/null; then
		pass "signing-setup pq-setup and sign-manifest create dual-signed release manifest"
	else
		fail "signing-setup pq-setup and sign-manifest create dual-signed release manifest"
		return 0
	fi

	if AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" verify-manifest \
		"$manifest" "${dir}/release_ed25519.pub" "${keys}/release-mldsa65.pub" \
		"$repo" "$head_sha" "3.99.0" "release@example.com" >/dev/null; then
		pass "signing-setup verify-manifest accepts intact dual-signed manifest"
	else
		fail "signing-setup verify-manifest accepts intact dual-signed manifest"
	fi

	# Corrupt ML-DSA-65 signature while keeping Ed25519 valid
	jq '.pq_signature.signature = ((if (.pq_signature.signature | startswith("A")) then "B" else "A" end) + .pq_signature.signature[1:])' \
		"$manifest" >"${dir}/manifest.badpq.json"
	if ! AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" verify-manifest \
		"${dir}/manifest.badpq.json" "${dir}/release_ed25519.pub" "${keys}/release-mldsa65.pub" \
		"$repo" "$head_sha" "3.99.0" "release@example.com" >/dev/null 2>&1; then
		pass "signing-setup verify-manifest rejects corrupted ML-DSA-65 signature"
	else
		fail "signing-setup verify-manifest rejects corrupted ML-DSA-65 signature"
	fi

	# Tamper tracked file content -> digest mismatch fails closed
	printf '3.99.1-tampered\n' >"${repo}/VERSION"
	if ! AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" verify-manifest \
		"$manifest" "${dir}/release_ed25519.pub" "${keys}/release-mldsa65.pub" \
		"$repo" "$head_sha" "3.99.0" "release@example.com" >/dev/null 2>&1; then
		pass "signing-setup verify-manifest rejects tampered release file digest"
	else
		fail "signing-setup verify-manifest rejects tampered release file digest"
	fi
	printf '3.99.0\n' >"${repo}/VERSION"
	_test_source_access_manifest_hook "$dir" "$keys"
	return 0
}

_test_source_access_manifest_hook() {
	local dir="$1"
	local keys="$2"
	local broker_repo="${dir}/broker-repo"
	mkdir -p "${broker_repo}/.agents/scripts/setup/modules"
	printf '3.99.0\n' >"${broker_repo}/VERSION"
	printf '#!/usr/bin/env bash\necho ok\n' >"${broker_repo}/setup.sh"
	printf 'core-v1\n' >"${broker_repo}/.agents/scripts/source_access_core.py"
	printf 'helper-v1\n' >"${broker_repo}/.agents/scripts/source-access-helper.py"
	printf 'docs-v1\n' >"${broker_repo}/.agents/scripts/source_access_documents.py"
	printf 'setup-v1\n' >"${broker_repo}/.agents/scripts/setup/modules/source-access.sh"
	git -C "$broker_repo" init -q
	git -C "$broker_repo" config user.email "release@example.com"
	git -C "$broker_repo" config user.name "Release"
	git -C "$broker_repo" add VERSION setup.sh \
		.agents/scripts/source_access_core.py \
		.agents/scripts/source-access-helper.py \
		.agents/scripts/source_access_documents.py \
		.agents/scripts/setup/modules/source-access.sh
	git -C "$broker_repo" -c commit.gpgsign=false commit -q -m "release broker commit"
	local broker_sha=""
	broker_sha=$(git -C "$broker_repo" rev-parse HEAD)

	local broker_manifest="${broker_repo}/.aidevops-release-manifest.json"
	AIDEVOPS_PQ_RELEASE_KEY_DIR="$keys" bash "${SCRIPTS_DIR}/signing-setup.sh" sign-manifest \
		"3.99.0" "$broker_manifest" "$broker_repo" "${dir}/release_ed25519" >/dev/null
	local ed_pub_line=""
	ed_pub_line=$(<"${dir}/release_ed25519.pub")
	ed_pub_line="${ed_pub_line% release@example.com}"

	if (
		# shellcheck source=../setup/modules/source-access.sh
		source "${SCRIPTS_DIR}/setup/modules/source-access.sh"
		_SOURCE_ACCESS_RELEASE_SIGNER_KEYS=("$ed_pub_line")
		_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY="release@example.com"
		AIDEVOPS_SOURCE_ACCESS_TEST_MODE=1 \
			AIDEVOPS_SOURCE_ACCESS_PQ_RELEASE_PUB="${keys}/release-mldsa65.pub" \
			AIDEVOPS_SOURCE_ACCESS_REQUIRE_PQ_MANIFEST=1 \
			_source_access_verify_pq_release_manifest "$broker_repo" "$broker_sha" "3.99.0"
	); then
		pass "setup/modules/source-access verifies intact dual-signed PQ release manifest against commit blobs"
	else
		fail "setup/modules/source-access verifies intact dual-signed PQ release manifest against commit blobs"
	fi

	rm -f "$broker_manifest"
	if ! (
		# shellcheck source=../setup/modules/source-access.sh
		source "${SCRIPTS_DIR}/setup/modules/source-access.sh"
		_SOURCE_ACCESS_RELEASE_SIGNER_KEYS=("$ed_pub_line")
		_SOURCE_ACCESS_RELEASE_SIGNER_IDENTITY="release@example.com"
		AIDEVOPS_SOURCE_ACCESS_TEST_MODE=1 \
			AIDEVOPS_SOURCE_ACCESS_PQ_RELEASE_PUB="${keys}/release-mldsa65.pub" \
			_source_access_verify_pq_release_manifest "$broker_repo" "$broker_sha" "3.99.0"
	); then
		pass "setup/modules/source-access fails closed when pinned PQ key exists and manifest is missing"
	else
		fail "setup/modules/source-access fails closed when pinned PQ key exists and manifest is missing"
	fi
	return 0
}

test_core_pq_interop
test_approval_helper_dual_sig
test_source_access_dual_sig
test_worker_permission_grant_dual_sig
test_ssh_binding_dual_sig
test_release_manifest_dual_sig

echo ""
echo "${PASS_COUNT} passed, ${FAIL_COUNT} failed"
[[ "$FAIL_COUNT" -eq 0 ]]
