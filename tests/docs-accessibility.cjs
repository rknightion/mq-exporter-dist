// Run against the output of `just docs-build` with Playwright and its Chromium installed.
const assert = require('node:assert/strict');
const { resolve } = require('node:path');
const { chromium } = require('playwright');

const origin = 'https://docs.test';
const site = resolve('.work/site-html');

async function structure(page) {
  const problems = [];
  for (const path of ['/', '/custom/']) {
    await page.goto(origin + path);
    const landmarks = page.getByRole('complementary');
    const count = await landmarks.count();
    const names = await landmarks.evaluateAll(nodes =>
      nodes.map(node => node.getAttribute('aria-label')?.trim()));
    if (count !== 2 || !names.every(Boolean) || new Set(names).size !== 2) {
      problems.push(`${path}: expected two distinctly named complementary landmarks`);
    }
    const headers = page.getByRole('columnheader');
    const unnamed = page.getByRole('columnheader', { name: '', exact: true });
    if (!await headers.count() || await unnamed.count()) {
      problems.push(`${path}: expected column headers with no empty names`);
    }
  }
  assert.ok(!problems.length, problems.join('\n'));
}

async function searchStatus(page) {
  const problems = [];
  const docs = [
    { location: 'https://outside.test/', title: 'External', text: 'fixture boundary' },
    ...Array.from({ length: 9 }, (_, i) => ({
      location: `/#example-${i}`,
      title: `Example ${i}`,
      text: `fixture ${i < 8 ? 'boundary' : ''} ${i === 0 ? 'single' : ''}`,
    })),
  ];
  const { promise, resolve: releaseIndex } = Promise.withResolvers();
  const indexPath = '**/search/search_index.json';
  await page.route(indexPath, async route => {
    await promise;
    await route.fulfill({ json: { docs } });
  });
  await page.goto(origin);
  const input = page.getByRole('searchbox');
  const region = page.getByRole('region', { name: 'Search documentation' });
  const links = region.getByRole('link');
  const status = region.getByRole('status');
  const statusNode = region.getByRole('status', { includeHidden: true });
  const empty = async phase => {
    if (await status.count() !== 1 || await statusNode.textContent() !== '') {
      problems.push(`Expected an exposed empty search status ${phase}`);
    }
  };
  await empty('before input');
  await statusNode.evaluate(node => {
    window.statusUpdates = [];
    new MutationObserver(records => {
      for (const record of records) {
        for (const added of record.addedNodes) window.statusUpdates.push(added.textContent);
      }
    }).observe(node, { childList: true });
  });
  const requested = page.waitForRequest(indexPath);
  await input.fill('fixture');
  await requested;
  await empty('while the index loads');
  await input.fill('single');
  releaseIndex();

  const verify = async (query, count, wording) => {
    await status.filter({ hasText: /\S/ }).waitFor();
    const text = await status.textContent();
    const shown = await links.count();
    if (shown !== count || !wording.test(text)) {
      problems.push(`${query}: expected ${count} results and ${wording}; got ${shown} and "${text}"`);
    }
    if (!await input.evaluate(node => node === document.activeElement)) {
      problems.push(`${query}: focus left the search box`);
    }
  };
  await verify('single', 1, /^1 match\b/);
  if (await page.evaluate(() => window.statusUpdates.length) !== 1) {
    problems.push('Expected only the latest query to write a search status');
  }
  for (const [query, count, wording] of [
    ['boundary', 8, /^8 matches\b/],
    ['fixture', 8, /8 of 9 matches/],
    ['unmatched', 0, /no matches/i],
  ]) {
    await input.fill(query);
    await verify(query, count, wording);
  }
  await input.fill('');
  await empty('after clearing input');
  assert.ok(!problems.length, problems.join('\n'));
}

async function main() {
  const check = process.argv[2];
  assert.ok(check === 'structure' || check === 'search', 'Choose the structure or search check');
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
    page.setDefaultTimeout(5000);
    await page.route(`${origin}/**`, route => {
      const { pathname } = new URL(route.request().url());
      const path = pathname.endsWith('/') ? `${pathname}index.html` : pathname;
      return route.fulfill({ path: resolve(site, `.${path}`) });
    });
    await (check === 'structure' ? structure : searchStatus)(page);
    console.log(`Built docs: ${check} check passed`);
  } finally {
    await browser.close();
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
