#!/usr/bin/env node

// SPDX-License-Identifier: MIT
// SPDX-FileCopyrightText: 2025-2026 Marcus Quinn

// Playwright CSS Trial — paired before/after axe rule check + element screenshot diff.
// Loads each URL twice in fresh browser contexts (as served, then with candidate CSS
// injected via addStyleTag), runs only the requested axe rules, records probe box and
// computed styles, and compares before/after element screenshots.

import { mkdirSync, realpathSync } from 'node:fs';
import { createRequire } from 'node:module';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import {
  loadPlaywright,
  playwrightRuntimeDir,
  resolvePlaywrightBrowserExecutable,
} from '../playwright-runtime.mjs';
import { parseArgs, printUsage } from './css-trial-lib.mjs';
import {
  compareShots,
  printTextReport,
  summarizeAxe,
  urlSubdirName,
} from './css-trial-report.mjs';

const FREEZE_CSS = '*,*::before,*::after{transition:none!important;animation:none!important}';
const AXE_INSTALL_HINT =
  'Install @axe-core/playwright into the framework-owned Playwright runtime with: ' +
  'node ~/.aidevops/agents/scripts/playwright-runtime.mjs install --with-axe';

function resolvePackagePath(packageName, envOverrideName) {
  const explicit = envOverrideName ? process.env[envOverrideName]?.trim() : '';
  if (explicit) {
    return explicit.startsWith('file:') ? explicit : pathToFileURL(realpathSync(explicit)).href;
  }
  const anchors = [
    join(playwrightRuntimeDir(), 'package.json'),
    fileURLToPath(import.meta.url),
    join(process.cwd(), '.aidevops-css-trial-resolver.cjs'),
  ];
  for (const anchor of anchors) {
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
  if (!resolved) return null;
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
      let timer;
      await Promise.race([
        document.fonts.ready,
        new Promise((done) => { timer = setTimeout(done, 2000); }),
      ]);
      if (timer) clearTimeout(timer);
    }
    const nextFrame = () => new Promise((done) => {
      let settled = false;
      let frameId;
      let timer;
      const finish = () => {
        if (settled) return;
        settled = true;
        if (frameId) cancelAnimationFrame(frameId);
        if (timer) clearTimeout(timer);
        done();
      };
      frameId = requestAnimationFrame(finish);
      timer = setTimeout(finish, 100);
    });
    await nextFrame();
    await nextFrame();
  });
}

async function measureProbe(page, selector) {
  if (!selector) return null;
  const locator = page.locator(selector).first();
  if ((await locator.count()) === 0) return { selector, found: false };
  const metrics = await locator.evaluate((el) => {
    const rect = el.getBoundingClientRect();
    const st = window.getComputedStyle(el);
    const round = (v) => Math.round(v * 100) / 100;
    return {
      rect: { x: round(rect.x), y: round(rect.y), width: round(rect.width), height: round(rect.height) },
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
  if ((await locator.count()) === 0) return { selector, found: false, path: null };
  await locator.screenshot({ path: outputPath, animations: 'disabled' });
  return { selector, found: true, path: outputPath };
}

async function runSinglePass({ browser, AxeBuilder, url, options, candidateCss, shotPath }) {
  const context = await browser.newContext({
    viewport: { width: options.width, height: options.height },
    reducedMotion: 'reduce',
    bypassCSP: true,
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
    return {
      axe: summarizeAxe(axeRaw, options.rules),
      probe: await measureProbe(page, options.probe),
      shot: await captureShot(page, options.shot, shotPath),
    };
  } finally {
    await context.close().catch(() => {});
  }
}

async function runTrialForUrl({ browser, AxeBuilder, PNG, url, index, options }) {
  const targetDir = options.urls.length > 1
    ? join(options.outDir, urlSubdirName(url, index))
    : options.outDir;
  if (options.shot) mkdirSync(targetDir, { recursive: true });
  const beforePath = options.shot ? join(targetDir, 'before.png') : null;
  const afterPath = options.shot ? join(targetDir, 'after.png') : null;

  const before = await runSinglePass({ browser, AxeBuilder, url, options, candidateCss: null, shotPath: beforePath });
  if (options.delaySeconds > 0) await sleepMs(Math.round(options.delaySeconds * 1000));
  const after = await runSinglePass({ browser, AxeBuilder, url, options, candidateCss: options.css.content, shotPath: afterPath });
  return {
    url,
    viewport: { width: options.width, height: options.height },
    rules: options.rules,
    before,
    after,
    diff: compareShots(before.shot, after.shot, PNG),
  };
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
    if (executablePath) launchOptions.executablePath = executablePath;

    browser = await runtime.chromium.launch(launchOptions);
    const results = [];
    for (let i = 0; i < options.urls.length; i += 1) {
      if (i > 0 && options.delaySeconds > 0) await sleepMs(Math.round(options.delaySeconds * 1000));
      results.push(await runTrialForUrl({ browser, AxeBuilder, PNG, url: options.urls[i], index: i, options }));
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
