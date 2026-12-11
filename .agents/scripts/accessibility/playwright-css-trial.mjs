#!/usr/bin/env node

// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Playwright CSS Trial — paired before/after axe rule check + element screenshot diff.
// Loads each URL twice in fresh browser contexts (as served, then with candidate CSS
// injected via addStyleTag), runs only the requested axe rules, records probe box and
// computed styles, and compares before/after element screenshots.

import { mkdirSync, readFileSync, realpathSync, statSync } from 'node:fs';
import { createRequire } from 'node:module';
import { homedir } from 'node:os';
import { join, resolve } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  loadPlaywright,
  playwrightRuntimeDir,
  resolvePlaywrightBrowserExecutable,
} from '../playwright-runtime.mjs';

const FREEZE_CSS = '*,*::before,*::after{transition:none!important;animation:none!important}';
const AXE_INSTALL_HINT =
  'Install @axe-core/playwright into the framework-owned Playwright runtime with: ' +
  'node ~/.aidevops/agents/scripts/playwright-runtime.mjs install --with-axe';
const ALLOWED_PROTOCOLS = new Set(['http:', 'https:', 'file:']);

function printUsage() {
  console.log(`Usage: node playwright-css-trial.mjs [options] <url> [url ...]

Options:
  --width <px>            Viewport width in pixels (default: 1440)
  --height <px>           Viewport height in pixels (default: 900)
  --rules <comma-list>    Required axe rule IDs (e.g. color-contrast,target-size)
  --css <snippet|file>    Required candidate CSS snippet or path to a .css file
  --probe <selector>      CSS selector to inspect box and computed styles
  --shot <selector>       CSS selector to capture before/after PNGs and diff
  --out <dir>             Output directory for before/after PNG screenshots
  --delay <seconds>       Delay between URLs in seconds (default: 2)
  --timeout <ms>          Navigation timeout in milliseconds (default: 30000)
  --urls-file <file>      File with one URL per line (# comments allowed)
  --json                  Emit structured JSON output
  --help, -h              Show this help`);
}

function parsePositiveInt(raw, flagName) {
  const value = Number.parseInt(String(raw ?? ''), 10);
  if (!Number.isFinite(value) || value <= 0 || String(value) !== String(raw).trim()) {
    throw new Error(`${flagName} must be a positive integer`);
  }
  return value;
}

function parseNonNegativeNumber(raw, flagName) {
  const value = Number(raw);
  if (!Number.isFinite(value) || value < 0) {
    throw new Error(`${flagName} must be a non-negative number`);
  }
  return value;
}

function nextArg(args, index, flagName) {
  const value = args[index + 1];
  if (value === undefined) {
    throw new Error(`${flagName} requires a value`);
  }
  return value;
}

function loadUrlsFile(filePath) {
  const content = readFileSync(filePath, 'utf8');
  return content
    .split(/\r?\n/)
    .map((line) => line.trim())
    .filter((line) => line.length > 0 && !line.startsWith('#'));
}

function resolveCandidateCss(rawCss) {
  if (!rawCss || !rawCss.trim()) {
    throw new Error('--css is required');
  }
  let stats = null;
  try {
    stats = statSync(rawCss);
  } catch {
    stats = null;
  }
  if (stats?.isFile()) {
    return { source: 'file', path: resolve(rawCss), content: readFileSync(rawCss, 'utf8') };
  }
  if (/\.css$/i.test(rawCss.trim()) && !rawCss.includes('{')) {
    throw new Error(`CSS file not found: ${rawCss}`);
  }
  return { source: 'inline', path: null, content: rawCss };
}

function validateUrl(rawUrl) {
  let parsed;
  try {
    parsed = new URL(rawUrl);
  } catch {
    throw new Error(`Invalid URL: ${rawUrl}`);
  }
  if (!ALLOWED_PROTOCOLS.has(parsed.protocol)) {
    throw new Error(`Unsupported URL scheme (${parsed.protocol}): ${rawUrl}`);
  }
  return parsed.href;
}

function applyFlagOption(options, args, index) {
  const flag = args[index];
  const valueFlags = {
    '--width': (v) => { options.width = parsePositiveInt(v, '--width'); },
    '--height': (v) => { options.height = parsePositiveInt(v, '--height'); },
    '--rules': (v) => { options.rulesRaw = v; },
    '--css': (v) => { options.cssRaw = v; },
    '--probe': (v) => { options.probe = v; },
    '--shot': (v) => { options.shot = v; },
    '--out': (v) => { options.outDir = v; },
    '--delay': (v) => { options.delaySeconds = parseNonNegativeNumber(v, '--delay'); },
    '--timeout': (v) => { options.timeout = parsePositiveInt(v, '--timeout'); },
    '--urls-file': (v) => { options.urlsFile = v; },
  };
  if (Object.hasOwn(valueFlags, flag)) {
    valueFlags[flag](nextArg(args, index, flag));
    return 1;
  }
  if (flag === '--json') {
    options.json = true;
    return 0;
  }
  if (flag === '--help' || flag === '-h') {
    options.help = true;
    return 0;
  }
  throw new Error(`Unknown option: ${flag}`);
}

function defaultOutDir() {
  const now = new Date();
  const pad = (n) => String(n).padStart(2, '0');
  const stamp =
    `${now.getFullYear()}${pad(now.getMonth() + 1)}${pad(now.getDate())}_` +
    `${pad(now.getHours())}${pad(now.getMinutes())}${pad(now.getSeconds())}`;
  return join(homedir(), '.aidevops', 'reports', 'accessibility-audit', `css-trial_${stamp}`);
}

function parseArgs(argv) {
  const options = {
    width: 1440,
    height: 900,
    rulesRaw: '',
    cssRaw: '',
    probe: null,
    shot: null,
    outDir: null,
    delaySeconds: 2,
    timeout: 30000,
    urlsFile: null,
    json: false,
    help: false,
    urls: [],
  };

  for (let i = 0; i < argv.length; i += 1) {
    const token = argv[i];
    if (token === '--') {
      options.urls.push(...argv.slice(i + 1));
      break;
    }
    if (token.startsWith('-')) {
      i += applyFlagOption(options, argv, i);
    } else {
      options.urls.push(token);
    }
  }

  if (options.help) {
    return options;
  }

  const rules = options.rulesRaw
    .split(',')
    .map((rule) => rule.trim())
    .filter(Boolean);
  if (rules.length === 0) {
    throw new Error('--rules is required (comma-separated axe rule IDs)');
  }

  const css = resolveCandidateCss(options.cssRaw);
  const allUrls = [
    ...(options.urlsFile ? loadUrlsFile(options.urlsFile) : []),
    ...options.urls,
  ].map(validateUrl);

  if (allUrls.length === 0) {
    throw new Error('At least one URL (or --urls-file) is required');
  }

  return {
    ...options,
    rules,
    css,
    outDir: options.outDir ? resolve(options.outDir) : defaultOutDir(),
    urls: allUrls,
  };
}

function moduleResolutionAnchors() {
  return [
    join(playwrightRuntimeDir(), 'package.json'),
    fileURLToPath(import.meta.url),
    join(process.cwd(), '.aidevops-css-trial-resolver.cjs'),
  ];
}

function resolvePackagePath(packageName, envOverrideName) {
  const explicit = envOverrideName ? process.env[envOverrideName]?.trim() : '';
  if (explicit) {
    return explicit.startsWith('file:') ? explicit : pathToFileURL(realpathSync(explicit)).href;
  }
  for (const anchor of moduleResolutionAnchors()) {
    try {
      const require = createRequire(pathToFileURL(anchor));
      return pathToFileURL(realpathSync(require.resolve(packageName))).href;
    } catch {
      // Try next resolution anchor.
    }
  }
  return null;
}

async function loadAxeBuilder() {
  const resolved = resolvePackagePath('@axe-core/playwright', 'AIDEVOPS_AXE_PLAYWRIGHT_MODULE');
  if (!resolved) {
    throw new Error(`@axe-core/playwright is not importable. ${AXE_INSTALL_HINT}`);
  }
  const imported = await import(resolved);
  const AxeBuilder = imported.AxeBuilder || imported.default?.AxeBuilder || imported.default;
  if (typeof AxeBuilder !== 'function') {
    throw new Error(`Invalid @axe-core/playwright export from ${resolved}`);
  }
  return AxeBuilder;
}

async function loadOptionalPngjs() {
  const resolved = resolvePackagePath('pngjs', 'AIDEVOPS_PNGJS_MODULE');
  if (!resolved) {
    return null;
  }
  try {
    const imported = await import(resolved);
    const PNG = imported.PNG || imported.default?.PNG;
    return PNG?.sync?.read ? PNG : null;
  } catch {
    return null;
  }
}

async function waitForPageReady(page, timeout) {
  await page.waitForLoadState('load', { timeout });
  await page.evaluate(async () => {
    if (document.fonts?.ready) {
      let timeoutId;
      await Promise.race([
        document.fonts.ready,
        new Promise((done) => { timeoutId = setTimeout(done, 2000); }),
      ]);
      if (timeoutId) clearTimeout(timeoutId);
    }
    const nextFrame = () => new Promise((done) => {
      let settled = false;
      let frameId;
      let timeoutId;
      const finish = () => {
        if (settled) return;
        settled = true;
        if (frameId) cancelAnimationFrame(frameId);
        if (timeoutId) clearTimeout(timeoutId);
        done();
      };
      frameId = requestAnimationFrame(finish);
      timeoutId = setTimeout(finish, 100);
    });
    await nextFrame();
    await nextFrame();
  });
}

function summarizeAxe(results, rules) {
  const byRule = {};
  for (const ruleId of rules) {
    byRule[ruleId] = { violations: 0, incomplete: 0 };
  }
  let violationNodes = 0;
  for (const item of results.violations || []) {
    const count = item.nodes?.length || 0;
    violationNodes += count;
    if (!byRule[item.id]) byRule[item.id] = { violations: 0, incomplete: 0 };
    byRule[item.id].violations += count;
  }
  let incompleteNodes = 0;
  for (const item of results.incomplete || []) {
    const count = item.nodes?.length || 0;
    incompleteNodes += count;
    if (!byRule[item.id]) byRule[item.id] = { violations: 0, incomplete: 0 };
    byRule[item.id].incomplete += count;
  }
  return {
    violations: violationNodes,
    incomplete: incompleteNodes,
    totalNodes: violationNodes + incompleteNodes,
    byRule,
  };
}

async function measureProbe(page, selector) {
  if (!selector) return null;
  const locator = page.locator(selector).first();
  if ((await locator.count()) === 0) {
    return { selector, found: false };
  }
  const metrics = await locator.evaluate((el) => {
    const rect = el.getBoundingClientRect();
    const st = window.getComputedStyle(el);
    const round = (v) => Math.round(v * 100) / 100;
    return {
      rect: {
        x: round(rect.x),
        y: round(rect.y),
        width: round(rect.width),
        height: round(rect.height),
      },
      styles: {
        display: st.display,
        position: st.position,
        zIndex: st.zIndex,
        color: st.color,
        backgroundColor: st.backgroundColor,
        fontSize: st.fontSize,
        lineHeight: st.lineHeight,
        padding: st.padding,
        margin: st.margin,
        width: st.width,
        height: st.height,
      },
    };
  });
  return { selector, found: true, ...metrics };
}

async function captureShot(page, selector, outputPath) {
  if (!selector) return null;
  const locator = page.locator(selector).first();
  if ((await locator.count()) === 0) {
    return { selector, found: false, path: null };
  }
  await locator.screenshot({ path: outputPath, animations: 'disabled' });
  return { selector, found: true, path: outputPath };
}

function comparePngBuffers(beforeBuf, afterBuf, PNG) {
  if (PNG) {
    const imgA = PNG.sync.read(beforeBuf);
    const imgB = PNG.sync.read(afterBuf);
    if (imgA.width !== imgB.width || imgA.height !== imgB.height) {
      return {
        method: 'pngjs',
        identical: false,
        diffPixels: null,
        totalPixels: imgA.width * imgA.height,
        summary: `differs (dimensions ${imgA.width}x${imgA.height} vs ${imgB.width}x${imgB.height})`,
      };
    }
    let diffPixels = 0;
    const totalPixels = imgA.width * imgA.height;
    for (let i = 0; i < imgA.data.length; i += 4) {
      if (
        imgA.data[i] !== imgB.data[i] ||
        imgA.data[i + 1] !== imgB.data[i + 1] ||
        imgA.data[i + 2] !== imgB.data[i + 2] ||
        imgA.data[i + 3] !== imgB.data[i + 3]
      ) {
        diffPixels += 1;
      }
    }
    return {
      method: 'pngjs',
      identical: diffPixels === 0,
      diffPixels,
      totalPixels,
      summary: diffPixels === 0 ? 'identical' : `${diffPixels} px differ`,
    };
  }

  const identical = beforeBuf.equals(afterBuf);
  return {
    method: 'byte',
    identical,
    diffPixels: identical ? 0 : null,
    totalPixels: null,
    summary: identical ? 'identical' : 'differs (byte compare)',
  };
}

function compareShots(beforeShot, afterShot, PNG) {
  if (!beforeShot && !afterShot) return null;
  if (!beforeShot?.found || !afterShot?.found) {
    return {
      method: PNG ? 'pngjs' : 'byte',
      identical: false,
      diffPixels: null,
      totalPixels: null,
      summary: 'selector missing in before or after run',
    };
  }
  const beforeBuf = readFileSync(beforeShot.path);
  const afterBuf = readFileSync(afterShot.path);
  return comparePngBuffers(beforeBuf, afterBuf, PNG);
}

function urlSubdirName(rawUrl, index) {
  const parsed = new URL(rawUrl);
  const rawSlug = `${parsed.hostname || 'local'}_${parsed.pathname}`.replace(/[^a-zA-Z0-9]+/g, '-');
  const slug = rawSlug.replace(/^-+|-+$/g, '').slice(0, 48) || 'page';
  return `${String(index + 1).padStart(2, '0')}-${slug}`;
}

async function runSinglePass(browser, AxeBuilder, url, options, candidateCss, shotPath) {
  const context = await browser.newContext({
    viewport: { width: options.width, height: options.height },
    reducedMotion: 'reduce',
  });
  try {
    const page = await context.newPage();
    await page.goto(url, { waitUntil: 'load', timeout: options.timeout });
    await page.addStyleTag({ content: FREEZE_CSS });
    if (candidateCss !== null) {
      await page.addStyleTag({ content: candidateCss });
    }
    await waitForPageReady(page, options.timeout);
    const axeRaw = await new AxeBuilder({ page }).withRules(options.rules).analyze();
    const axe = summarizeAxe(axeRaw, options.rules);
    const probe = await measureProbe(page, options.probe);
    const shot = await captureShot(page, options.shot, shotPath);
    return { axe, probe, shot };
  } finally {
    await context.close().catch(() => {});
  }
}

async function runTrialForUrl(browser, AxeBuilder, PNG, url, index, options) {
  const targetDir = options.urls.length > 1
    ? join(options.outDir, urlSubdirName(url, index))
    : options.outDir;
  if (options.shot) {
    mkdirSync(targetDir, { recursive: true });
  }
  const beforePath = options.shot ? join(targetDir, 'before.png') : null;
  const afterPath = options.shot ? join(targetDir, 'after.png') : null;

  const before = await runSinglePass(browser, AxeBuilder, url, options, null, beforePath);
  const after = await runSinglePass(browser, AxeBuilder, url, options, options.css.content, afterPath);
  const diff = compareShots(before.shot, after.shot, PNG);

  return {
    url,
    viewport: { width: options.width, height: options.height },
    rules: options.rules,
    before,
    after,
    diff,
  };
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

function printTextReport(results) {
  for (const item of results) {
    const bAxe = item.before.axe;
    const aAxe = item.after.axe;
    console.log(`URL: ${item.url} (${item.viewport.width}x${item.viewport.height})`);
    console.log(
      `  axe (${item.rules.join(',')}): ` +
      `violations ${bAxe.violations} -> ${aAxe.violations}, ` +
      `incomplete ${bAxe.incomplete} -> ${aAxe.incomplete} ` +
      `(total nodes ${bAxe.totalNodes} -> ${aAxe.totalNodes})`,
    );
    for (const ruleId of item.rules) {
      const bRule = bAxe.byRule[ruleId] || { violations: 0, incomplete: 0 };
      const aRule = aAxe.byRule[ruleId] || { violations: 0, incomplete: 0 };
      console.log(
        `    ${ruleId}: violations ${bRule.violations} -> ${aRule.violations}, ` +
        `incomplete ${bRule.incomplete} -> ${aRule.incomplete}`,
      );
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

function sleepMs(ms) {
  return new Promise((done) => setTimeout(done, ms));
}

async function main() {
  let options;
  try {
    options = parseArgs(process.argv.slice(2));
  } catch (error) {
    console.error(`ERROR: ${error.message}`);
    printUsage();
    process.exit(1);
  }

  if (options.help) {
    printUsage();
    process.exit(0);
  }

  let browser;
  try {
    const runtime = await loadPlaywright();
    const AxeBuilder = await loadAxeBuilder();
    const PNG = await loadOptionalPngjs();

    const launchOptions = { headless: true, args: ['--no-sandbox', '--disable-gpu'] };
    const executablePath = resolvePlaywrightBrowserExecutable(runtime);
    if (executablePath) {
      launchOptions.executablePath = executablePath;
    }

    browser = await runtime.chromium.launch(launchOptions);
    const results = [];
    for (let i = 0; i < options.urls.length; i += 1) {
      if (i > 0 && options.delaySeconds > 0) {
        await sleepMs(Math.round(options.delaySeconds * 1000));
      }
      const trial = await runTrialForUrl(browser, AxeBuilder, PNG, options.urls[i], i, options);
      results.push(trial);
    }

    if (options.json) {
      console.log(JSON.stringify({ outDir: options.outDir, results }, null, 2));
    } else {
      printTextReport(results);
    }
    await browser.close().catch(() => {});
    process.exit(0);
  } catch (error) {
    console.error(`ERROR: ${error.message}`);
    if (browser) await browser.close().catch(() => {});
    process.exit(1);
  }
}

main();
