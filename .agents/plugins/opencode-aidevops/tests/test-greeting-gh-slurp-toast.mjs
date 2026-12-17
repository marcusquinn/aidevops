import assert from "node:assert/strict";
import test from "node:test";

import { buildToast, classifyLines } from "../greeting.mjs";

function assertWarningToast(bannerLine, warningLine, patterns) {
  const buckets = classifyLines(`${bannerLine}\n${warningLine}`);
  assert.deepEqual(buckets.warning, [warningLine]);
  assert.equal(buckets.error.length, 0);

  const toast = buildToast(buckets);
  assert.equal(toast.variant, "warning");
  assert.equal(toast.duration, 15000);
  for (const pattern of patterns) {
    assert.match(toast.message, pattern);
  }
}

test("old gh prerequisite warning becomes OpenCode warning toast", () => {
  assertWarningToast(
    "aidevops v3.15.32 running in OpenCode v1.14.48",
    "[WARN] GitHub CLI (gh) 2.50.0 is too old; gh api --paginate --slurp requires gh >= 2.51.0. Run aidevops setup to upgrade gh.",
    [/GitHub CLI \(gh\) 2\.50\.0 is too old/, /aidevops v3\.15\.32 running in OpenCode/],
  );
});

test("AUTO_UPDATE_DEPLOY_REFUSED escalates to OpenCode warning toast (GH#43134)", () => {
  assertWarningToast(
    "aidevops v3.39.429 running in OpenCode v1.19.6",
    "AUTO_UPDATE_DEPLOY_REFUSED: Refusing incompatible source-access runtime deployment: Run 'aidevops setup --scope source-access' in an attached terminal",
    [/AUTO_UPDATE_DEPLOY_REFUSED:/, /aidevops setup --scope source-access/],
  );
});
