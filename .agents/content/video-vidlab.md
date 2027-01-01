---
description: VidLab image, video and audio API — free estimates, fallback pricing, completion time quotes and async job recovery
mode: subagent
tools:
  read: true
  write: false
  edit: false
  bash: true
  glob: false
  grep: false
  webfetch: true
  task: false
---

<!-- SPDX-License-Identifier: MIT -->
<!-- SPDX-FileCopyrightText: 2025-2027 Marcus Quinn -->

# VidLab media API

<!-- AI-CONTEXT-START -->

Use this guide for VidLab requests or when comparing cost and turnaround for
a specific image, video or audio job. Start with **estimates only**.
`content/media-generation-providers.md` owns provider selection. A catalogue
entry, API key or positive balance does not authorise generation.

## Estimate without a key

Base: `https://vidlab.ai/v1`. Discover IDs with `GET /models`. Check
`GET /models/{id}` for current `params`, prices and billing units, and
`GET /status` for availability, not speed. Use public settings only; omit
prompts, uploads and private URLs. If content affects cost, label a synthetic
estimate as approximate rather than sending the user's material.

```bash
curl -fsS --max-time 20 https://vidlab.ai/v1/estimate -H 'Content-Type: application/json' --data '{"model":"nano-banana-pro","input":{"resolution":"4k","n":1}}'
curl -fsS --max-time 20 https://vidlab.ai/v1/estimate -H 'Content-Type: application/json' --data '{"model":"veo-3.1-fast","input":{"resolution":"720p","duration":8,"generate_audio":true}}'
curl -fsS --max-time 20 https://vidlab.ai/v1/estimate -H 'Content-Type: application/json' --data '{"model":"elevenlabs-v3","input":{"text":"Synthetic price check."}}'
```

- On `400` or `422`, check the model schema. Report unavailable options;
  never silently substitute a different duration, model or quality tier.
- Read `data.variant`, `unit`, `units` and `price_usd`. This is the **request
  total**, not a rate to multiply by duration again. Report `up_to_usd` and
  `price_note` when present: an automatic backup route can cost more.
- Match model version, native vs enhanced resolution, audio, references and
  output count across providers. A `+video_input` rate can bill reference
  seconds too; supply `extra.video_seconds` for the actual reference length
  when quoting. Check for picture fees and model-specific minimums.
- Return the settings, source, time checked, listed and maximum cost per job
  and batch (including takes). Mark missing ceilings or timing as unknown.
  Stop here for comparisons unless an account quote was authorised.

## Quote before spending

WARNING: Never paste secret values into AI chat. Run the command in your terminal and enter the value at the hidden prompt.

```bash
aidevops secret set VIDLAB_API_KEY
```

Use `aidevops secret VIDLAB_API_KEY -- <client>` with a trusted client that
reads the key from its environment and sets `Authorization` in memory using
the Bearer scheme for VidLab only. Keep keys out of arguments, logs and downloads.

1. Require approval to send any private inputs. Before sending them or generating,
   verify official API capacity for the intended route and any fallback.
   Reject shared consumer accounts.
   If sourcing, [rights](https://vidlab.ai/terms) or
   [retention](https://vidlab.ai/privacy) are unresolved, stay with public
   estimates. Prompts and settings can persist while the account is open.
2. `POST /generations/quote` with the intended `model` and `input`. Do not
   submit unless `data.enough_credit` is true. Budget for `reserved_usd`,
   not just `quoted_usd`. Re-quote changed inputs. Require
   explicit approval for the workload and maximum total spend; stop if the
   ceiling is unknown or exceeds the remaining budget. Use a per-key spend
   limit for a hard cap. A quote is not a price lock.
3. Report `estimated_seconds` when returned as VidLab's approximate p90 for
   recent completions at that resolution, scaled to job length. It is neither
   a deadline nor a measured advantage over another provider. Compare actual
   submit-to-result times separately, using authorised jobs only.

## Submit and recover an authorised job

- `POST /generations` with the approved `model` and `input`. Persist a fresh
  UUID as `Idempotency-Key` before submission. On uncertain delivery retry
  only the identical request with the **same key**. Save `data.id` at once.
- Read `data.status`. For `queued` or `running`, use bounded long polling
  (`GET /generations/{id}?wait=60`, client timeout above 60 seconds). Honour
  `Retry-After`. On timeout report the pending ID and resume it, never start
  a replacement. Webhooks are unsigned: re-read the known job before acting.
- On `succeeded`, download `data.outputs[].url` promptly without API headers.
  Keep signed links private; re-read the job to refresh expired links. Verify
  the saved files and report paths, elapsed time and actual `data.price_usd`.
- On `failed`, the hold is released; `price_usd` is not a charge. Report the
  error code, not raw inputs. A new attempt needs a fresh key and a new
  budget check. Stop on policy, credential or spend-limit errors.

<!-- AI-CONTEXT-END -->

## First-party references

[Model list](https://docs.vidlab.ai/model-list) · [Rates](https://vidlab.ai/pricing) · [Estimates and quotes](https://docs.vidlab.ai/price-it-first) · [Billing](https://docs.vidlab.ai/billing) · [Results](https://docs.vidlab.ai/get-the-result) · [Errors](https://docs.vidlab.ai/errors)
