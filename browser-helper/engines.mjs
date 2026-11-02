import { resultUrl, searchUrl } from './policy.mjs';

export const engines = {
  google: {
    template: 'https://www.google.com/search?q={query}',
    hosts: ['www.google.com', 'google.com', 'consent.google.com', 'sorry.google.com'],
    rows: '#search .MjjYud, #search .g, #rso .g',
    title: 'h3', link: 'a:has(h3)', snippet: '.VwiC3b, .IsZvec, [data-sncf]',
    empty: 'did not match any documents|no results found',
  },
  bing: {
    template: 'https://www.bing.com/search?q={query}', hosts: ['www.bing.com', 'bing.com'],
    rows: '#b_results > .b_algo', title: 'h2', link: 'h2 a', snippet: '.b_caption p, p',
    empty: 'there are no results for|no results found',
  },
  duckduckgo: {
    template: 'https://duckduckgo.com/?q={query}',
    hosts: ['duckduckgo.com', 'www.duckduckgo.com', 'html.duckduckgo.com', 'lite.duckduckgo.com'],
    rows: 'article[data-testid="result"], .result:not(.result--ad)',
    title: 'h2, .result__title', link: 'a[data-testid="result-title-a"], .result__a',
    snippet: '[data-result="snippet"], .result__snippet', empty: 'no results found|no results\.',
  },
  brave: {
    template: 'https://search.brave.com/search?q={query}', hosts: ['search.brave.com'],
    rows: '#results .snippet[data-type="web"], #results .snippet',
    title: '.title, .snippet-title', link: 'a.heading-serpresult, a:has(.title)',
    snippet: '.snippet-description, .snippet-content', empty: 'no results found|no matching results',
  },
};

export function adapterFor(request) {
  if (request.engine !== 'custom') {
    const adapter = engines[request.engine];
    if (!adapter) throw new Error('Unsupported search engine.');
    return { ...adapter, url: searchUrl(adapter.template, request.query) };
  }
  const selectors = request.selectors;
  if (!selectors || ['rows', 'title', 'link'].some(key => typeof selectors[key] !== 'string'
    || selectors[key].length === 0 || selectors[key].length > 512)) {
    throw new Error('Custom engines require bounded rows, title, and link CSS selectors.');
  }
  if (selectors.snippet != null && (typeof selectors.snippet !== 'string' || selectors.snippet.length > 512)) {
    throw new Error('Invalid snippet selector.');
  }
  const url = searchUrl(request.template, request.query);
  return { ...selectors, url, hosts: [new URL(url).hostname], empty: 'no results found' };
}

// This function executes in the page. Only trusted adapter selectors are passed in.
export function inspectDOM(adapter) {
  const text = (document.body?.innerText || '').slice(0, 50000);
  const title = document.title.toLowerCase();
  const hasResults = adapter.page ? Boolean(document.querySelector('article, main')?.innerText.trim())
    : Array.from(document.querySelectorAll(adapter.rows)).some(row => row.querySelector(adapter.link) && row.querySelector(adapter.title));
  const challenge = document.querySelector('form#challenge-form, #captcha-form, #challenge-running, #challenge-stage, #cf-challenge-running, iframe[src*="recaptcha"][title*="challenge"], form[action*="/sorry/"]')
    || (!hasResults && document.querySelector('iframe[src*="challenges.cloudflare.com"]'))
    || /^(captcha|just a moment|attention required)/.test(title)
    || (!hasResults && /select all (?:images|squares)|verify (?:that )?you are (?:a )?human|unusual traffic from your computer/i.test(text));
  const consent = location.hostname.startsWith('consent.')
    || document.querySelector('form[action*="consent"]')
    || (!hasResults && /before you continue to google/i.test(text));
  if (challenge || consent) return { state: 'intervention', reason: consent ? 'consent' : 'captcha' };
  if (adapter.page) {
    const root = document.querySelector('article') || document.querySelector('main') || document.body;
    const content = root?.innerText || '';
    if (!content.trim()) return { state: 'waiting' };
    return { state: 'page', title: document.title.slice(0, 400), text: content.slice(0, 32000), truncated: content.length > 32000 };
  }
  if (!hasResults && /unexpected error\. please try again|error loading (?:search )?results/i.test(text)) return { state: 'provider_error' };
  const rows = [];
  for (const row of document.querySelectorAll(adapter.rows)) {
    if (row.closest('[data-text-ad], .b_ad, .result--ad, [data-type="ad"]')) continue;
    const link = row.querySelector(adapter.link);
    const heading = row.querySelector(adapter.title);
    if (link && heading && heading.innerText.trim()) rows.push({
      title: heading.innerText.trim().slice(0, 400),
      href: link.href,
      snippet: (adapter.snippet ? row.querySelector(adapter.snippet)?.innerText || '' : '').trim().slice(0, 1500),
    });
    if (rows.length >= 100) break;
  }
  if (rows.length) return { state: 'results', rows };
  if (new RegExp(adapter.empty, 'i').test(text)) return { state: 'empty', rows: [] };
  return { state: 'waiting' };
}

export function normalizeResults(rows, engine, base, limit) {
  const results = [], seen = new Set();
  let bytes = 0;
  for (const row of rows) {
    const url = resultUrl(row.href, engine, base);
    if (!url || seen.has(url) || url.length > 4096) continue;
    if (engines[engine]?.hosts.includes(new URL(url).hostname)) continue;
    const item = { title: row.title, url, snippet: row.snippet };
    bytes += Buffer.byteLength(JSON.stringify(item));
    if (bytes > 14000) break;
    seen.add(url); results.push(item);
    if (results.length >= limit) break;
  }
  return results;
}
