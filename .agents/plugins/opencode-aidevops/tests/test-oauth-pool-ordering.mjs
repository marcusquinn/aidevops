// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

import assert from "node:assert/strict";
import test from "node:test";

import {
  compareByReset,
  describeUsage,
  seatOrderingKey,
  usageUpdateFromHeaders,
} from "../oauth-pool-ordering.mjs";
import { codexUsageUpdateFromHeaders } from "../openai-codex-usage.mjs";

const NOW = 1_800_000_000_000;
const HOUR = 3_600_000;

test("usageUpdateFromHeaders captures both 7d and 5h Anthropic headers simultaneously", () => {
  const headers = new Headers({
    "anthropic-ratelimit-unified-7d-reset": String(Math.floor((NOW + 72 * HOUR) / 1000)),
    "anthropic-ratelimit-unified-7d-utilization": "0.25",
    "anthropic-ratelimit-unified-7d-status": "allowed",
    "anthropic-ratelimit-unified-5h-reset": String(Math.floor((NOW + 3 * HOUR) / 1000)),
    "anthropic-ratelimit-unified-5h-utilization": "0.60",
    "anthropic-ratelimit-unified-5h-status": "allowed",
  });
  const patch = usageUpdateFromHeaders({}, headers, NOW);
  assert.ok(patch);
  assert.equal(patch.usageRemainingPct, 75);
  assert.equal(patch.usage7dRemainingPct, 75);
  assert.equal(patch.usage5hRemainingPct, 40);
  assert.equal(patch.usageWindow, "seven_day");
  assert.equal(patch.usage5hStatus, "allowed");
});

test("codexUsageUpdateFromHeaders parses x-codex primary (5h) and secondary (7d) headers", () => {
  const headers = new Headers({
    "x-codex-primary-used-percent": "22",
    "x-codex-primary-reset-after-seconds": "7200",
    "x-codex-secondary-used-percent": "40",
    "x-codex-secondary-reset-after-seconds": "172800",
  });
  const patch = codexUsageUpdateFromHeaders({}, headers, NOW);
  assert.ok(patch);
  assert.equal(patch.usageRemainingPct, 60);
  assert.equal(patch.usage7dRemainingPct, 60);
  assert.equal(patch.usage5hRemainingPct, 78);
  assert.equal(patch.usageWindow, "seven_day");
  assert.equal(patch.usage5hResetAt, NOW + 7_200_000);
  assert.equal(patch.usage7dResetAt, NOW + 172_800_000);
});

test("weekly Codex primary ignores an empty secondary and updates pacing aliases", () => {
  const headers = new Headers({
    "x-codex-primary-window-minutes": "10080",
    "x-codex-primary-used-percent": "1",
    "x-codex-primary-reset-after-seconds": "536400",
    "x-codex-secondary-window-minutes": "0",
    "x-codex-secondary-used-percent": "0",
  });
  const patch = codexUsageUpdateFromHeaders({}, headers, NOW);
  assert.equal(patch.usage7dRemainingPct, 99);
  assert.equal(patch.usage7dResetAt, NOW + 149 * HOUR);
  assert.equal(patch.usageResetAt, patch.usage7dResetAt);
  assert.equal(patch.usageRemainingPct, 99);
  assert.equal(patch.usage5hRemainingPct, undefined);
  assert.equal(patch.usage5hResetAt, undefined);

  headers.set("x-codex-secondary-window-minutes", "300");
  headers.set("x-codex-secondary-reset-after-seconds", "3600");
  const both = codexUsageUpdateFromHeaders({}, headers, NOW);
  assert.equal(both.usage5hRemainingPct, 100);
  assert.equal(both.usage5hResetAt, NOW + HOUR);
  assert.equal(both.usage7dRemainingPct, 99);
});

test("a reset-less secondary without a duration cannot invent weekly quota", () => {
  const headers = new Headers({ "x-codex-secondary-used-percent": "0" });
  assert.equal(codexUsageUpdateFromHeaders({}, headers, NOW), null);
});

test("freshly-reset seats stop starving behind seats with future resets", () => {
  const freshlyReset = {
    usageResetAt: NOW - 48 * HOUR,
    usageRemainingPct: 10,
    usageObservedAt: NOW - 96 * HOUR,
  };
  const futureSlow = {
    usageResetAt: NOW + 58 * HOUR,
    usageRemainingPct: 99,
    usageObservedAt: NOW - HOUR,
  };
  const urgentSoon = {
    usageResetAt: NOW + 12 * HOUR,
    usageRemainingPct: 90,
    usageObservedAt: NOW - HOUR,
  };
  assert.ok(compareByReset(freshlyReset, futureSlow, NOW) < 0, "freshly reset seat beats 58h future seat");
  assert.ok(compareByReset(urgentSoon, freshlyReset, NOW) < 0, "imminently expiring 90%/12h seat beats freshly reset seat");
  assert.match(describeUsage(freshlyReset, NOW), /reset \(ready to refresh\)/);
});

test("budget pace prefers higher surplus/hour and burst guard deprioritizes <=15% 5h seats", () => {
  const richSeat = {
    usageResetAt: NOW + 58 * HOUR,
    usageRemainingPct: 99,
    usage5hResetAt: NOW + 4 * HOUR,
    usage5hRemainingPct: 95,
    usageObservedAt: NOW - 1000,
  };
  const drainedSeat = {
    usageResetAt: NOW + 48 * HOUR,
    usageRemainingPct: 20,
    usage5hResetAt: NOW + 4 * HOUR,
    usage5hRemainingPct: 80,
    usageObservedAt: NOW - 1000,
  };
  const burstGuarded = {
    usageResetAt: NOW + 12 * HOUR,
    usageRemainingPct: 90,
    usage5hResetAt: NOW + 2 * HOUR,
    usage5hRemainingPct: 10,
    usageObservedAt: NOW - 1000,
  };
  const unknownSeat = {};
  assert.ok(compareByReset(richSeat, drainedSeat, NOW) < 0, "higher surplus pace wins");
  assert.equal(seatOrderingKey(burstGuarded, NOW).group, 2);
  assert.ok(compareByReset(richSeat, burstGuarded, NOW) < 0, "healthy seat beats 5h burst-guarded seat");
  assert.ok(compareByReset(unknownSeat, burstGuarded, NOW) < 0, "unknown seat beats 5h burst-guarded seat");
  assert.match(describeUsage(richSeat, NOW), /5h: 95% left/);
});
