// Run against the output of `just docs-build` with Playwright and its Chromium installed.
const assert = require('node:assert/strict');
const { resolve } = require('node:path');
const { chromium } = require('playwright');

const origin = 'https://docs.test';
const site = resolve('.work/site-html');

async function checkCodeBlocks(page) {
  await page.evaluate(() => document.fonts.ready.then(
    () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve))),
  ));
  return page.evaluate(() => {
    const blocks = [...document.querySelectorAll('main pre')];
    const tables = [...document.querySelectorAll('main table')];
    return {
      blocks: blocks.map(node => ({
        overflows: node.scrollWidth > node.clientWidth,
        tabindex: node.getAttribute('tabindex'),
        role: node.getAttribute('role'),
        ariaLabel: node.getAttribute('aria-label'),
      })),
      tableRoles: tables.map(node => node.getAttribute('role')),
    };
  });
}

function verifyCodeBlockState(problems, label, state) {
  for (const [index, block] of state.blocks.entries()) {
    if (block.overflows) {
      if (block.tabindex !== '0') {
        problems.push(`${label} pre[${index}]: overflowing block missing tabindex="0"`);
      }
      if (block.role !== 'group') {
        problems.push(`${label} pre[${index}]: overflowing block expected role="group", got ${block.role}`);
      }
      const name = block.ariaLabel?.trim() || '';
      if (!name || name.includes('\u00b6')) {
        problems.push(`${label} pre[${index}]: overflowing block needs clean aria-label, got "${block.ariaLabel}"`);
      }
    } else {
      if (block.tabindex !== null || block.role !== null || block.ariaLabel !== null) {
        problems.push(`${label} pre[${index}]: non-overflowing block retained tabindex/role/aria-label`);
      }
    }
  }
  for (const [index, role] of state.tableRoles.entries()) {
    if (role !== null) {
      problems.push(`${label} table[${index}]: expected native table role, got role="${role}"`);
    }
  }
}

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

  for (const path of ['/', '/custom/', '/404.html']) {
    await page.goto(origin + path);
    if (await page.getByRole('contentinfo').count() !== 1) {
      problems.push(`${path}: expected one contentinfo landmark outside main`);
    }
    if (path === '/404.html') {
      const title = await page.title();
      if (!title.startsWith('Page not found') || !title.includes('MQ exporters')) {
        problems.push(`/404.html: expected descriptive title with "Page not found" and "MQ exporters", got "${title}"`);
      }
    }
  }

  for (const [width, height] of [[1280, 800], [1024, 768], [375, 812]]) {
    await page.setViewportSize({ width, height });
    for (const path of ['/', '/404.html']) {
      await page.goto(origin + path);
      const layout = await page.evaluate(() => {
        const main = document.querySelector('main')?.getBoundingClientRect();
        const footer = document.querySelector('footer')?.getBoundingClientRect();
        return main && footer ? { main, footer } : null;
      });
      if (!layout) {
        problems.push(`${path} (${width}x${height}): missing main or footer element`);
        continue;
      }
      if (layout.footer.y < layout.main.y + layout.main.height - 1) {
        problems.push(`${path} (${width}x${height}): footer sits above the bottom of main`);
      }
      if (width > 760) {
        if (
          Math.abs(layout.footer.x - layout.main.x) > 1
          || Math.abs(layout.footer.width - layout.main.width) > 1
        ) {
          problems.push(`${path} (${width}x${height}): footer does not align with main column`);
        }
      }
    }
  }

  await page.setViewportSize({ width: 1280, height: 800 });
  for (const path of ['/', '/custom/']) {
    await page.goto(origin + path);
    const desktop = await checkCodeBlocks(page);
    verifyCodeBlockState(problems, `${path} 1280x800`, desktop);
    await page.setViewportSize({ width: 375, height: 812 });
    const mobile = await checkCodeBlocks(page);
    verifyCodeBlockState(problems, `${path} 375x812`, mobile);
    if (!mobile.blocks.some(block => block.overflows)) {
      problems.push(`${path} 375x812: expected at least one overflowing code block`);
    }
    await page.setViewportSize({ width: 1280, height: 800 });
    const restored = await checkCodeBlocks(page);
    verifyCodeBlockState(problems, `${path} restored 1280x800`, restored);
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
      const trimmed = pathname.replace(/^\/mq-exporter-dist(?=\/|$)/, '') || '/';
      const path = trimmed.endsWith('/') ? `${trimmed}index.html` : trimmed;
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
