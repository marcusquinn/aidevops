<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Post-Quantum Cryptography: External Constraints and Classification

Reference for PQC audit Phase 5 (GH#41231, parent GH#41209). Distinguishes
confirmed local uses, inferred defaults, external provider/protocol dependencies,
and documentation-only mentions so migrations preserve interoperability.

## Classification Table

| Surface | Locations | Classification | Status / Action |
| --- | --- | --- | --- |
| GitHub App JWTs (`RS256`) | `.agents/scripts/github_app_auth.py`, `.agents/scripts/worker-token-helper.sh`, `.agents/scripts/github-runner-org-helper.sh` | External dependency | Preserved (`RS256` required by GitHub API). Keep <=10m JWT lifetime, scoped installation tokens, and `0600` keys. Track GitHub ML-DSA support. |
| Google OAuth service-account JWTs (`RS256`) | `.agents/scripts/youtube-helper.sh` | External dependency | Preserved (`RS256` required by Google OAuth2 token endpoint). Track Google ML-DSA / workload identity federation adoption. |
| WaterCrawl `API_ENCRYPTION_KEY` (Fernet) | `.agents/scripts/watercrawl-helper.sh` | External dependency (inferred consumer default) | Preserved 32-byte URL-safe base64 Fernet format (AES-128-CBC + HMAC-SHA256) required by upstream WaterCrawl; fixed non-URL-safe `openssl` fallback and enforced `0600` `.env` permissions. Do not lengthen key as a pseudo-AES-256 upgrade. |
| FluentSMTP connection keys (`md5($sender)`) | `.agents/scripts/wp-fluentsmtp.php`, `.agents/scripts/wp-fluentsmtp-migrate.php` | External dependency | Preserved verbatim: FluentSMTP indexes connections by `md5($sender)`. Not a password or security hash. |
| Memory embedding content hash | `.agents/scripts/memory-embeddings-helper-engine.sh` | Confirmed use | Migrated MD5 to SHA-256; stale cache entries refresh automatically on next index. |
| CI failure-miner / merge-stuck dedup IDs | `.agents/scripts/gh-failure-miner-issues.sh`, `.agents/scripts/pulse-merge-stuck.sh` | Confirmed use | Removed MD5 fallback; standardized SHA-256 across `sha256sum`, `shasum`, `openssl`, and Python. |
| WP backup directory slug | `.agents/scripts/wp-config-file.php` | Confirmed use | Migrated new directories to 16-hex SHA-256 while preserving read/write fallback to existing 12-hex MD5 directories. |
| Media frame comparison hashes | `.agents/scripts/media-qa-helper.sh` | Confirmed use | Migrated FFmpeg `framemd5` to `framehash -hash sha256`. |
| Algorithm-drift canary probe | `.agents/scripts/cch-canary.sh` | Confirmed non-security diagnostic | Preserved intentionally: probes deterministic 3-hex digest output only. |
| Git SHA-1 object IDs & npm `shasum` | `.github/workflows/cloudron-catalog-publish-reusable.yml`, `worktree_archive_*.py`, `release-candidate-helper.sh` | External dependency | Separate interoperability project (Git SHA-256 repos require remote/forge and collaborator migration). Do not substitute digests under SHA-1 object IDs. |
| SSH user/host auth (`ssh-ed25519`) | `signing-setup.sh`, `tool-install-developer.sh`, `security-posture-helper-user.sh`, `ssh-key-audit-helper.sh` | External dependency | OpenSSH 10.x supports PQ-hybrid key exchange (`mlkem768x25519-sha256`), not ML-DSA user/host authentication keys yet. Retain Ed25519 until OpenSSH/GitHub ship ML-DSA SSH auth. |
| Email (OpenPGP / S/MIME / DKIM) & messaging docs | `.agents/services/email/*.md`, `.agents/services/communications/*.md`, `.agents/tools/security/opsec.md`, `.agents/tools/pdf/libpdf.md` | Documentation-only | Classical RSA/Curve25519/secp256k1 examples are not PQ-safe; adopt PQ OpenPGP (RFC 9580 / GnuPG 2.5+), PQ CMS/S/MIME, and protocol-native ML-KEM/ML-DSA only when upstream clients interoperate. |

## Upstream Tracking Milestones

1. **GitHub & Google OAuth:** monitor for ML-DSA JWT signing (`alg`) or workload-identity alternatives before modifying JWT generation.
2. **OpenSSH authentication:** monitor OpenSSH release notes for standardized ML-DSA host/user key types (`ssh -Q sig`); PQ-hybrid key exchange (`mlkem768x25519-sha256` / `sntrup761x25519-sha512`) is already active independently.
3. **Git SHA-256:** track GitHub repository SHA-256 interoperability before planning any repository object-format migration.
4. **WaterCrawl:** confirm upstream encryption-key rotation/format support before proposing any AES-256-GCM migration.
