// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Axe summarization, PNG comparison (pngjs or byte fallback), and report formatting
// for playwright-css-trial.mjs.

import { readFileSync } from 'node:fs';

function accumulateRuleCounts(items, byRule, bucket) {
  let total = 0;
  for (const item of items || []) {
    const count = item.nodes?.length || 0;
    total += count;
    if (!byRule[item.id]) byRule[item.id] = { violations: 0, incomplete: 0 };
    byRule[item.id][bucket] += count;
  }
  return total;
}

export function summarizeAxe(results, rules) {
  const byRule = Object.fromEntries(rules.map((id) => [id, { violations: 0, incomplete: 0 }]));
  const violations = accumulateRuleCounts(results.violations, byRule, 'violations');
  const incomplete = accumulateRuleCounts(results.incomplete, byRule, 'incomplete');
  return { violations, incomplete, totalNodes: violations + incomplete, byRule };
}

function countDifferingPixels(dataA, dataB) {
  let diffPixels = 0;
  for (let i = 0; i < dataA.length; i += 4) {
    const same =
      dataA[i] === dataB[i] &&
      dataA[i + 1] === dataB[i + 1] &&
      dataA[i + 2] === dataB[i + 2] &&
      dataA[i + 3] === dataB[i + 3];
    if (!same) diffPixels += 1;
  }
  return diffPixels;
}

export function compareShots(beforeShot, afterShot, PNG) {
  if (!beforeShot && !afterShot) return null;
  const method = PNG ? 'pngjs' : 'byte';
  if (!beforeShot?.found || !afterShot?.found) {
    return { method, identical: false, diffPixels: null, totalPixels: null, summary: 'selector missing in before or after run' };
  }
  const beforeBuf = readFileSync(beforeShot.path);
  const afterBuf = readFileSync(afterShot.path);
  if (!PNG) {
    const identical = beforeBuf.equals(afterBuf);
    return { method, identical, diffPixels: identical ? 0 : null, totalPixels: null, summary: identical ? 'identical' : 'differs (byte compare)' };
  }
  const imgA = PNG.sync.read(beforeBuf);
  const imgB = PNG.sync.read(afterBuf);
  const totalPixels = imgA.width * imgA.height;
  if (imgA.width !== imgB.width || imgA.height !== imgB.height) {
    return { method, identical: false, diffPixels: null, totalPixels, summary: `differs (dimensions ${imgA.width}x${imgA.height} vs ${imgB.width}x${imgB.height})` };
  }
  const diffPixels = countDifferingPixels(imgA.data, imgB.data);
  return { method, identical: diffPixels === 0, diffPixels, totalPixels, summary: diffPixels === 0 ? 'identical' : `${diffPixels} px differ` };
}

export function urlSubdirName(rawUrl, index) {
  const parsed = new URL(rawUrl);
  const rawSlug = `${parsed.hostname || 'local'}_${parsed.pathname}`.replace(/[^a-zA-Z0-9]+/g, '-');
  const slug = rawSlug.replace(/^-+|-+$/g, '').slice(0, 48) || 'page';
  return `${String(index + 1).padStart(2, '0')}-${slug}`;
}

function formatProbeLine(label, probe) {
  if (!probe.found) return `    ${label}: selector not found`;
  const r = probe.rect;
  const s = probe.styles;
  return (
    `    ${label}: box x=${r.x} y=${r.y} w=${r.width} h=${r.height} | ` +
    `display=${s.display} position=${s.position} z-index=${s.zIndex} ` +
    `color=${s.color} bg=${s.backgroundColor} font-size=${s.fontSize} ` +
    `line-height=${s.lineHeight} padding=${s.padding} margin=${s.margin}`
  );
}

export function printTextReport(results) {
  for (const item of results) {
    const bAxe = item.before.axe;
    const aAxe = item.after.axe;
    console.log(`URL: ${item.url} (${item.viewport.width}x${item.viewport.height})`);
    console.log(
      `  axe (${item.rules.join(',')}): violations ${bAxe.violations} -> ${aAxe.violations}, ` +
      `incomplete ${bAxe.incomplete} -> ${aAxe.incomplete} (total nodes ${bAxe.totalNodes} -> ${aAxe.totalNodes})`,
    );
    for (const ruleId of item.rules) {
      const bRule = bAxe.byRule[ruleId] || { violations: 0, incomplete: 0 };
      const aRule = aAxe.byRule[ruleId] || { violations: 0, incomplete: 0 };
      console.log(`    ${ruleId}: violations ${bRule.violations} -> ${aRule.violations}, incomplete ${bRule.incomplete} -> ${aRule.incomplete}`);
    }
    if (item.before.probe) {
      console.log(`  probe (${item.before.probe.selector}):`);
      console.log(formatProbeLine('before', item.before.probe));
      console.log(formatProbeLine('after ', item.after.probe));
    }
    if (item.diff) {
      console.log(`  shot (${item.before.shot.selector}): ${item.diff.summary}`);
      if (item.before.shot?.path) console.log(`    before: ${item.before.shot.path}`);
      if (item.after.shot?.path) console.log(`    after:  ${item.after.shot.path}`);
    }
  }
}
