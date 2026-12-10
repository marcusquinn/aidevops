// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// ML-DSA-65 dual-signature verification for approval receipts and worker grants.
// Uses native node:crypto on Node 24+ and falls back only to a trusted OpenSSL
// 3.5+ binary with a scrubbed environment (never user-writable venvs).

import { execFileSync } from "node:child_process";
import { createHash, createPublicKey, verify as cryptoVerify } from "node:crypto";
import { chmodSync, existsSync, lstatSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join } from "node:path";
import { resolveTrustedExecutable } from "../../scripts/trusted-executable.mjs";

export const DUAL_SIG_ALGORITHM = "ed25519+ml-dsa-65";
export const PQ_SIG_SCHEMA = "aidevops-pq-signature/v1";
export const PQ_SIG_ALGORITHM = "ml-dsa-65";
const TRUST_V2_SCHEMA = "aidevops-source-access-trust/v2";
const MLDSA65_SIG_BYTES = 3309;
const PQ_DOMAIN_PREFIX = "aidevops-mldsa65-v1\n";
const PQ_ENV_KEYS = new Set(["schema", "algorithm", "namespace", "signature"]);
const SCRUBBED_OPENSSL_ENV = Object.freeze({ PATH: "/usr/bin:/bin", LC_ALL: "C" });

let cachedOpensslPath;

export function pathExistsOrSymlink(filePath) {
  if (!filePath) return false;
  try {
    lstatSync(filePath);
    return true;
  } catch {
    return false;
  }
}

export function pqDomainMessage(namespace, payload) {
  if (typeof namespace !== "string" || !namespace || /[\r\n\0]/.test(namespace)) {
    throw new Error("invalid ML-DSA-65 namespace");
  }
  const payloadBuf = Buffer.isBuffer(payload) ? payload : Buffer.from(String(payload), "utf8");
  return Buffer.concat([Buffer.from(`${PQ_DOMAIN_PREFIX}${namespace}\n`, "utf8"), payloadBuf]);
}

function decodeBase64Url(value) {
  if (typeof value !== "string" || !/^[A-Za-z0-9_-]+$/.test(value)) return null;
  const padded = value + "=".repeat((4 - (value.length % 4)) % 4);
  const bytes = Buffer.from(padded.replace(/-/g, "+").replace(/_/g, "/"), "base64");
  return bytes.length === MLDSA65_SIG_BYTES ? bytes : null;
}

export function validatePqEnvelope(pqSignature, namespace) {
  const isObj = Boolean(pqSignature && typeof pqSignature === "object" && !Array.isArray(pqSignature));
  const keys = isObj ? Object.keys(pqSignature) : [];
  const validShape = [
    isObj,
    keys.length === PQ_ENV_KEYS.size,
    keys.every((k) => PQ_ENV_KEYS.has(k)),
    pqSignature?.schema === PQ_SIG_SCHEMA,
    pqSignature?.algorithm === PQ_SIG_ALGORITHM,
    pqSignature?.namespace === namespace,
  ].every(Boolean);
  return validShape ? decodeBase64Url(pqSignature.signature) : null;
}

function tryNativeVerify(publicKeyPem, message, sigBytes) {
  let publicKey;
  try {
    publicKey = createPublicKey(publicKeyPem);
  } catch (error) {
    const unsupported = error?.code === "ERR_OSSL_UNSUPPORTED" || /unsupported/i.test(String(error?.message || ""));
    return { supported: !unsupported, valid: false };
  }
  if (publicKey.asymmetricKeyType !== "ml-dsa-65") {
    return { supported: true, valid: false };
  }
  try {
    return { supported: true, valid: cryptoVerify(null, message, publicKey, sigBytes) };
  } catch {
    return { supported: true, valid: false };
  }
}

function tempBaseDir(tempBase) {
  const base = tempBase || process.env.AIDEVOPS_TEMP_DIR || join(homedir(), ".aidevops", ".agent-workspace", "tmp");
  mkdirSync(base, { recursive: true, mode: 0o700 });
  return base;
}

function trustedMldsaOpenssl(run) {
  if (cachedOpensslPath !== undefined && run === execFileSync) return cachedOpensslPath;
  const candidate = resolveTrustedExecutable("openssl");
  let resolved = "";
  if (candidate && existsSync(candidate)) {
    try {
      const out = run(candidate, ["list", "-signature-algorithms"], {
        env: SCRUBBED_OPENSSL_ENV,
        encoding: "utf8",
        stdio: ["ignore", "pipe", "ignore"],
        timeout: 5000,
      });
      if (String(out).includes("ML-DSA-65")) resolved = candidate;
    } catch {
      resolved = "";
    }
  }
  if (run === execFileSync) cachedOpensslPath = resolved;
  return resolved;
}

function tryOpensslVerify({ publicKeyPath, message, sigBytes, tempBase, run }) {
  const openssl = trustedMldsaOpenssl(run);
  if (!openssl) return { supported: false, valid: false };
  const dir = mkdtempSync(join(tempBaseDir(tempBase), "pq-verify-"));
  try {
    chmodSync(dir, 0o700);
    const msgPath = join(dir, "msg.bin");
    const sigPath = join(dir, "sig.bin");
    writeFileSync(msgPath, message, { mode: 0o600 });
    writeFileSync(sigPath, sigBytes, { mode: 0o600 });
    run(
      openssl,
      ["pkeyutl", "-verify", "-rawin", "-pubin", "-inkey", publicKeyPath, "-in", msgPath, "-sigfile", sigPath],
      { env: SCRUBBED_OPENSSL_ENV, stdio: ["ignore", "ignore", "ignore"], timeout: 10000 },
    );
    return { supported: true, valid: true };
  } catch {
    return { supported: true, valid: false };
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

export function verifyPqSignature({
  publicKeyPath,
  namespace,
  payload,
  pqSignature,
  tempBase = "",
  run = execFileSync,
}) {
  const sigBytes = validatePqEnvelope(pqSignature, namespace);
  if (!sigBytes || !publicKeyPath || !existsSync(publicKeyPath)) return false;
  let message;
  try {
    message = pqDomainMessage(namespace, payload);
  } catch {
    return false;
  }
  const publicKeyPem = readFileSync(publicKeyPath, "utf8");
  const native = tryNativeVerify(publicKeyPem, message, sigBytes);
  if (native.supported) return native.valid;
  const ossl = tryOpensslVerify({ publicKeyPath, message, sigBytes, tempBase, run });
  return ossl.supported && ossl.valid;
}

function trustPqShaMatches(fields, pqPublicKeyPath) {
  if (!pqPublicKeyPath || !existsSync(pqPublicKeyPath)) return true;
  const expectedSha = createHash("sha256").update(readFileSync(pqPublicKeyPath)).digest("hex");
  return fields.get("pq_public_key_sha256") === expectedSha;
}

export function readTrustPqCheckpoint(trustPath, pqPublicKeyPath = "") {
  if (!trustPath || !existsSync(trustPath)) return null;
  try {
    const fields = new Map();
    for (const rawLine of readFileSync(trustPath, "utf8").split("\n")) {
      const line = rawLine.trim();
      const eq = line.indexOf("=");
      if (eq > 0) fields.set(line.slice(0, eq), line.slice(eq + 1));
    }
    const rawCheckpoint = fields.get("pq_checkpoint_at") || "";
    const valid =
      fields.get("schema") === TRUST_V2_SCHEMA &&
      /^[1-9][0-9]*$/.test(rawCheckpoint) &&
      trustPqShaMatches(fields, pqPublicKeyPath);
    return valid ? Number.parseInt(rawCheckpoint, 10) : null;
  } catch {
    return null;
  }
}

export function assertSupportedSignatureAlgorithm(sigAlg, requireValid) {
  requireValid(sigAlg === undefined || sigAlg === DUAL_SIG_ALGORITHM);
}

export function verifyReceiptPqPolicy({
  receiptData,
  namespace,
  canonicalPayload,
  trustedRegularFile,
  requireValidReceipt,
}) {
  const { payload, publicKeyPath, receipt, run, trustUid = 0 } = receiptData;
  const sigAlg = receipt.signature_algorithm;
  requireValidReceipt(sigAlg === undefined || sigAlg === DUAL_SIG_ALGORITHM);
  const pqPublicKeyPath = receiptData.pqPublicKeyPath || companionPqPublicKeyPath(publicKeyPath);
  const pqAnchorExists = pathExistsOrSymlink(pqPublicKeyPath);
  if (pqAnchorExists) {
    requireValidReceipt(trustedRegularFile(pqPublicKeyPath, trustUid));
  }
  const requirePq = Boolean(
    receiptData.requirePqSignatures || process.env.AIDEVOPS_REQUIRE_PQ_SIGNATURES === "1",
  );
  const hasPqFields = sigAlg === DUAL_SIG_ALGORITHM || receipt.pq_signature !== undefined;
  if (!requirePq && !pqAnchorExists && !hasPqFields) return;
  if (!hasPqFields && !requirePq && pqAnchorExists) {
    const trustPath = join(dirname(publicKeyPath), "source-access.trust");
    const checkpointAt = trustedRegularFile(trustPath, trustUid)
      ? readTrustPqCheckpoint(trustPath, pqPublicKeyPath)
      : null;
    if (checkpointAt !== null && Number.isInteger(payload.issued_at) && payload.issued_at < checkpointAt) {
      return;
    }
  }
  requireValidReceipt(pqAnchorExists && sigAlg === DUAL_SIG_ALGORITHM && Boolean(receipt.pq_signature));
  requireValidReceipt(
    verifyPqSignature({
      publicKeyPath: pqPublicKeyPath,
      namespace,
      payload: canonicalPayload,
      pqSignature: receipt.pq_signature,
      tempBase: tempBaseDir(""),
      run,
    }),
  );
}

export function companionPqPublicKeyPath(edPublicKeyPath) {
  if (!edPublicKeyPath) return "";
  if (edPublicKeyPath.endsWith("approval.pub")) {
    return edPublicKeyPath.slice(0, -"approval.pub".length) + "approval-mldsa65.pub";
  }
  if (edPublicKeyPath.endsWith("source-access.pub")) {
    return edPublicKeyPath.slice(0, -"source-access.pub".length) + "source-access-mldsa65.pub";
  }
  return `${edPublicKeyPath}.mldsa65.pub`;
}
