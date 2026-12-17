import assert from "node:assert/strict";
import test from "node:test";

import { buildToast, classifyLines } from "../greeting.mjs";

test("AUTO_UPDATE_DEPLOY_REFUSED escalates to OpenCode warning toast (GH#43134)", () => {
  const refusalLine =
    "AUTO_UPDATE_DEPLOY_REFUSED: Refusing incompatible source-access runtime deployment: Run 'aidevops setup --scope source-access' in an attached terminal";
  const buckets = classifyLines(`aidevops v3.39.429 running in OpenCode v1.19.6\n${refusalLine}`);

  assert.deepEqual(buckets.warning, [refusalLine]);
  assert.equal(buckets.error.length, 0);

  const toast = buildToast(buckets);
  assert.equal(toast.variant, "warning");
  assert.equal(toast.duration, 15000);
  assert.match(toast.message, /AUTO_UPDATE_DEPLOY_REFUSED:/);
  assert.match(toast.message, /aidevops setup --scope source-access/);
});
