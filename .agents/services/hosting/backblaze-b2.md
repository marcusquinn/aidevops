---
description: Guarded Backblaze B2 cloud storage operations through rclone and the official B2 MCP
mode: subagent
tools:
  read: true
  bash: true
  backblaze-b2_*: true
mcp:
  - backblaze-b2
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2026 Marcus Quinn -->

# Backblaze B2 Agent

<!-- AI-CONTEXT-START -->

## Quick Reference

- **Deterministic storage operations**: `object-storage-helper.sh` with an explicit `backblaze-b2` account alias.
- **MCP**: `@backblaze-labs/b2-mcp@0.2.1`, disabled globally and activated only by this agent.
- **Authentication**: Store only `B2_APPLICATION_KEY_ID` and `B2_APPLICATION_KEY` with `aidevops secret`. Never request, store, or pass B2 master keys.
- **Activation**: Connect `backblaze-b2`, inspect the actual MCP tool schemas, then disconnect when finished.
- **Large transfers and backup verification**: Prefer the helper/rclone and presigned byte paths over MCP payload transfers.

<!-- AI-CONTEXT-END -->

## Safe operating boundary

Backblaze B2 cloud storage is distinct from the Backblaze desktop backup client.
Use this agent only for B2 buckets and B2/S3-compatible storage operations.

For B2 objects streamed through a Node route, see [Proxied object storage](../../tools/runtime/node-server-admin.md#proxied-object-storage) for bounded SDK clients, abort forwarding, socket-pool diagnosis, and the public/private cache split.

Read-only discovery may use the connected MCP after confirming the account alias and
target. The baseline blocks destructive calls, key management, partner/group
administration, durable-secret output, inline secrets, and arbitrary local-file
access. Do not infer tool names or parameters: inspect the connected schema first.

Bucket migration to or from another S3-compatible account uses `object-storage-helper.sh migrate-plan|migrate-run|migrate-retire-source <src-account> <dst-account>` (rclone >= 1.70, resumable, verified with `rclone check --one-way`; policies and ACLs are not copied). Source retirement is the only delete exception: one bucket per call, `VERIFIED` status, exact `retire:<src>:<dst>:<bucket>` token, and an immediate re-check before purge.

For backup verification, use the bounded helper rather than a broad MCP listing:

```bash
object-storage-helper.sh readiness <account-alias>
object-storage-helper.sh verify-backups <account-alias> <allowed-bucket>
```

The helper keeps rclone credentials outside its config, constrains account aliases
and bucket allowlists, and leaves transfers in dry-run mode. Before any future
mutation workflow, require an exact target, an explicit approved operation, and
read-back verification. Disconnect the MCP after a completed B2 task or failure.

## Storage Growth, Versioning, and Lifecycle Rules

Design bucket lifecycle and versioning deliberately so backups stay bounded instead of accumulating invisible billed versions:

- **Do not stack duplicate versioning layers:** Backblaze B2 buckets default to **Keep all versions**. If a backup tool already manages its own snapshots/retention (such as Restic, Borg, Kopia, pgBackRest, or Cloudron backups) or uploads unique timestamped archives, leaving **Keep all versions** turns every prune/delete into a hidden prior version that bills indefinitely. Use **Keep only the last version** (`daysFromHidingToDeleting: 1`) when Object Lock is not used, or set an explicit finite grace window (`daysFromHidingToDeleting: 7`–`14`).
- **Pair Object Lock with a Custom lifecycle rule (not the preset):** Object Lock requires bucket versioning, and the B2 UI preset **Keep only the last version** cannot be combined with an age-based hide rule. For immutable timestamped dumps with Object Lock (for example 30-day Governance retention), configure a **Custom lifecycle rule** with **both** `daysFromUploadingToHiding` strictly greater than the lock period (for example `35`) **and** `daysFromHidingToDeleting: 1`. Never leave `daysFromHidingToDeleting` empty (`null`), or hidden objects remain billed forever after hiding.
- **Expire unfinished large/multipart uploads:** Ensure aborted multipart uploads are cancelled/expired (1–7 days) so failed uploads do not accumulate silent storage charges.
- **Isolate keys per workload on the same account:** Consolidating under one B2 account avoids extra billing overhead, but do not reuse a broad or delete-capable application key (such as a Cloudron backup key) on another host. Create a dedicated bucket and a single-bucket, least-privilege key (`writeFiles` and `listBuckets` only for write-only immutable backup senders).
- **Monitor total billed bytes, not just active listings:** Periodically check bucket size including hidden versions and unfinished large files to catch lifecycle misconfiguration early.
