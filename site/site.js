/* Local preferences and static documentation search. No external requests. */
(() => {
  const root = document.documentElement;
  const theme = document.getElementById('theme-toggle');
  const applyTheme = (value) => {
    root.dataset.theme = value === 'dark' ? 'dark' : 'light';
    theme.textContent = value === 'dark' ? 'Light theme' : 'Dark theme';
  };
  try { applyTheme(localStorage.getItem('mq-docs-theme')); } catch { applyTheme('light'); }
  theme.hidden = false;
  theme.addEventListener('click', () => {
    applyTheme(root.dataset.theme === 'dark' ? 'light' : 'dark');
    try { localStorage.setItem('mq-docs-theme', root.dataset.theme); } catch { /* Optional preference. */ }
  });
  if (matchMedia('(max-width: 760px)').matches) document.querySelector('.guide-menu').open = false;
  // Put wide tables and command examples in the tab order only when they scroll.
  const scrollable = document.querySelectorAll('main pre, main table');
  const codeLabels = new WeakMap();
  let currentHeading = '';
  for (const node of document.querySelectorAll('main h1, main h2, main h3, main h4, main h5, main h6, main pre')) {
    if (node.tagName === 'PRE') {
      codeLabels.set(node, currentHeading ? `Code example: ${currentHeading}` : 'Code example');
      continue;
    }
    const clone = node.cloneNode(true);
    for (const link of clone.querySelectorAll('.headerlink')) link.remove();
    currentHeading = clone.textContent.trim();
  }
  function updateTabOrder() {
    for (const block of scrollable) {
      if (block.scrollWidth > block.clientWidth) {
        block.tabIndex = 0;
        if (block.tagName === 'PRE') {
          block.setAttribute('role', 'group');
          block.setAttribute('aria-label', codeLabels.get(block) || 'Code example');
        }
      } else {
        block.removeAttribute('tabindex');
        if (block.tagName === 'PRE') {
          block.removeAttribute('role');
          block.removeAttribute('aria-label');
        }
      }
    }
  }
  document.fonts.ready.then(updateTabOrder);
  window.addEventListener('resize', updateTabOrder);
  const search = document.querySelector('.search');
  const input = document.getElementById('search-input');
  const status = document.getElementById('search-status');
  const results = document.getElementById('search-results');
  let index;
  let request = 0;
  search.hidden = false;
  input.addEventListener('input', async () => {
    const current = ++request;
    const terms = input.value.toLowerCase().trim().split(/\s+/).filter(Boolean);
    results.replaceChildren();
    status.textContent = '';
    if (!terms.length) return;
    try {
      if (!index) index = fetch(search.dataset.index).then(response => {
        if (!response.ok) throw new Error('Index unavailable');
        return response.json();
      });
      const data = await index;
      if (current !== request) return;
      const limit = 8;
      const base = new URL(search.dataset.root, location.href);
      let total = 0;
      for (const doc of data.docs) {
        const text = (doc.title + ' ' + doc.text).toLowerCase();
        if (!terms.every(term => text.includes(term))) continue;
        const target = new URL(doc.location, base);
        if (target.origin !== location.origin) continue;
        total += 1;
        if (total > limit) continue;
        const link = document.createElement('a');
        link.href = target.href;
        link.textContent = doc.title;
        const item = document.createElement('li');
        item.append(link);
        results.append(item);
      }
      if (!total) status.textContent = 'No matches. Try a shorter search.';
      else if (total > limit) status.textContent = `Showing ${limit} of ${total} matches.`;
      else status.textContent = `${total} ${total === 1 ? 'match' : 'matches'}.`;
    } catch {
      index = undefined;
      if (current === request) status.textContent = 'Search is unavailable. Use the documentation menu.';
    }
  });
})();
