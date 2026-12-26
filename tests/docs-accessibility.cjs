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

async function main() {
  assert.equal(process.argv[2], 'structure', 'Choose the structure check');
  const browser = await chromium.launch();
  try {
    const page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
    page.setDefaultTimeout(5000);
    await page.route(`${origin}/**`, route => {
      const { pathname } = new URL(route.request().url());
      const path = pathname.endsWith('/') ? `${pathname}index.html` : pathname;
      return route.fulfill({ path: resolve(site, `.${path}`) });
    });
    await structure(page);
    console.log('Built docs: structure check passed');
  } finally {
    await browser.close();
  }
}

main().catch(error => {
  console.error(error);
  process.exitCode = 1;
});
