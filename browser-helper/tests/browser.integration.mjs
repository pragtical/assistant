import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import { BrowserService } from '../main.mjs';
import { engines } from '../engines.mjs';

const layouts = {
  google: '<div id="search"><div class="g"><a href="https://example.com/docs"><h3>One</h3></a><div class="VwiC3b">Snippet</div></div></div>',
  bing: '<ol id="b_results"><li class="b_algo"><h2><a href="https://example.com/docs">One</a></h2><div class="b_caption"><p>Snippet</p></div></li></ol>',
  duckduckgo: '<div class="result"><h2 class="result__title"><a class="result__a" href="https://example.com/docs">One</a></h2><div class="result__snippet">Snippet</div></div>',
  brave: '<div id="results"><div class="snippet" data-type="web"><a class="heading-serpresult" href="https://example.com/docs"><span class="title">One</span></a><div class="snippet-description">Snippet</div></div></div>',
};
async function harness(t, engine = 'google', body = layouts[engine]) {
  let current = body;
  let status = 200;
  let redirectTarget = 'https://example.com/needs-approval';
  let cacheHits = 0;
  let leakedSiteCredentials = 0;
  const server = http.createServer((request, response) => {
    if (request.url === '/site-auth') {
      if (request.headers.authorization) leakedSiteCredentials++;
      response.writeHead(401, { 'WWW-Authenticate': 'Basic realm="Website, not proxy"' });
      response.end('Website authentication required'); return;
    }
    if (request.url === '/cache.js') {
      cacheHits++;
      response.writeHead(200, { 'Content-Type': 'application/javascript', 'Cache-Control': 'public, max-age=3600' });
      response.end('window.cacheFixtureLoaded = true;'); return;
    }
    if (request.url === '/redirect-away') {
      response.writeHead(302, { Location: redirectTarget }); response.end(); return;
    }
    if (request.url === '/redirect-private') {
      response.writeHead(302, { Location: 'https://127.0.0.1/blocked' }); response.end(); return;
    }
    if (request.url === '/redirect-local') {
      response.writeHead(302, { Location: '/' }); response.end(); return;
    }
    if (request.url.startsWith('/goto?')) {
      response.writeHead(302, { Location: 'https://example.com/docs' }); response.end(); return;
    }
    response.statusCode = status; response.setHeader('Content-Type', 'text/html'); response.end('<!doctype html><html><body>' + current + '</body></html>');
  });
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve));
  const origin = `http://127.0.0.1:${server.address().port}`;
  const directory = await fs.mkdtemp(path.join(os.tmpdir(), 'assistant browser '));
  const events = [];
  const service = new BrowserService(message => events.push(message), {
    fixtureOrigin: origin, adapterFor: () => ({ ...engines[engine], url: origin, hosts: ['127.0.0.1'] }),
  });
  t.after(async () => { await service.shutdown(); await new Promise(resolve => server.close(resolve)); await fs.rm(directory, { recursive: true, force: true }); });
  async function wait(predicate) {
    const deadline = Date.now() + 20000;
    while (!predicate() && Date.now() < deadline) await new Promise(resolve => setTimeout(resolve, 20));
    assert.ok(predicate(), JSON.stringify(events));
  }
  const search = (id, extra = {}) => service.command({ id, method: 'search', query: 'synthetic query', limit: 5,
    engine, project: directory, stateDirectory: directory, timeout: 2500, humanTimeout: 10000, searchDelay: 0, ...extra });
  const fetch = (id, extra = {}) => service.command({ id, method: 'fetch', url: origin,
    project: directory, stateDirectory: directory, timeout: 2500, humanTimeout: 10000, ...extra });
  return { service, events, wait, search, fetch, origin, directory, setBody: value => { current = value; },
    cacheHits: () => cacheHits, leakedSiteCredentials: () => leakedSiteCredentials,
    setRedirect: value => { redirectTarget = value; }, setStatus: value => { status = value; } };
}

test('proxy credentials are not sent in response to website authentication challenges', async t => {
  const h = await harness(t);
  await h.fetch('site-auth', { url: h.origin + '/site-auth' });
  await h.wait(() => h.events.some(e => e.event === 'result' || e.event === 'error'));
  assert.equal(h.events.find(e => e.event === 'error')?.code, 'http_error');
  assert.equal(h.leakedSiteCredentials(), 0);
});

test('browser HTTP cache remains enabled between page reads', async t => {
  const h = await harness(t, 'google', '<script src="/cache.js"></script><article>Cache fixture</article>');
  await h.fetch('cache-first');
  await h.wait(() => h.service.warm != null);
  assert.equal(h.cacheHits(), 1);
  await h.fetch('cache-second');
  await h.wait(() => h.events.some(e => e.id === 'cache-second' && e.event === 'result') && h.service.warm != null);
  const warmHits = h.cacheHits();
  await h.fetch('cache-third');
  await h.wait(() => h.events.some(e => e.id === 'cache-third' && e.event === 'result') && h.service.warm != null);
  assert.equal(h.cacheHits(), warmHits);
  assert.equal(h.service.idleExpired(Date.now() + 121000), true);
});

test('script-driven main-page navigation requires origin approval', async t => {
  const h = await harness(t, 'google', '<main></main><script>setTimeout(() => location.href="https://example.com/unapproved", 100)</script>');
  await h.fetch('script-navigation');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention' || e.event === 'error'));
  const event = h.events.find(e => e.event === 'needs_intervention');
  assert.ok(event, JSON.stringify(h.events));
  assert.equal(event.reason, 'origin');
  assert.equal(event.origin, 'https://example.com');
});

test('unsupported browser channels are rejected before queueing work', async t => {
  const h = await harness(t);
  await assert.rejects(h.fetch('invalid-channel', { channel: 'untrusted-browser' }), /Invalid search request/);
  assert.equal(h.service.requests.size, 0);
});

test('search delay spaces consecutive searches and can be cancelled without blocking the queue', async t => {
  const h = await harness(t);
  await h.search('delay-first');
  await h.wait(() => h.service.warm != null);
  const first = h.service.lastSearchAt = Date.now();
  await h.search('delay-second', { searchDelay: 300 });
  await h.wait(() => h.events.some(e => e.id === 'delay-second' && e.event === 'result') && h.service.warm != null);
  assert.ok(h.service.lastSearchAt - first >= 300);
  assert.ok(h.events.some(e => e.id === 'delay-second' && e.stage === 'waiting'));
  await h.search('delay-cancel', { searchDelay: 10000 });
  await h.wait(() => h.events.some(e => e.id === 'delay-cancel' && e.stage === 'waiting'));
  const before = h.service.lastSearchAt;
  await h.service.command({ id: 'delay-cancel', method: 'cancel' });
  await h.service.tail;
  assert.equal(h.service.lastSearchAt, before);
  await h.search('after-delay-cancel');
  await h.wait(() => h.events.some(e => e.id === 'after-delay-cancel' && e.event === 'result'));
});

test('search redirect lookups and page reads never use the Playwright HTTP client', async t => {
  const h = await harness(t);
  await h.search('warm-native');
  await h.wait(() => h.service.warm != null);
  h.service.warm.context.request.get = () => { throw new Error('HTTP replay is forbidden'); };
  h.service.warm.context.request.fetch = () => { throw new Error('HTTP replay is forbidden'); };
  h.setBody(layouts.google.replace('https://example.com/docs', '/goto?url=opaque-token'));
  await h.search('native-redirect');
  await h.wait(() => h.events.some(e => e.id === 'native-redirect' && (e.event === 'result' || e.event === 'error')));
  assert.ok(h.events.some(e => e.id === 'native-redirect' && e.event === 'result'), JSON.stringify(h.events));
  h.setBody('<article>Native page</article>');
  await h.fetch('native-page');
  await h.wait(() => h.events.some(e => e.id === 'native-page' && (e.event === 'result' || e.event === 'error')));
  assert.ok(h.events.some(e => e.id === 'native-page' && e.event === 'result'), JSON.stringify(h.events));
});

test('native iframe redirects cannot reach a different private endpoint', async t => {
  let hits = 0;
  const tripwire = http.createServer((_, response) => { hits++; response.end('private'); });
  await new Promise(resolve => tripwire.listen(0, '127.0.0.1', resolve));
  t.after(() => new Promise(resolve => tripwire.close(resolve)));
  const h = await harness(t);
  h.setRedirect(`http://127.0.0.1:${tripwire.address().port}/private`);
  h.setBody('<iframe src="/redirect-away" onload="document.querySelector(\'main\').textContent=\'Public parent loaded\'"></iframe><main></main>');
  await h.fetch('private-frame');
  await h.wait(() => h.events.some(e => e.event === 'result' || e.event === 'error'));
  assert.ok(h.events.some(e => e.event === 'result'), JSON.stringify(h.events));
  assert.equal(hits, 0);
});

test('fetch reads JavaScript-rendered article text and shares the search context', async t => {
  const h = await harness(t);
  await h.search('search-before-page');
  await h.wait(() => h.service.warm != null);
  const context = h.service.warm.context;
  await context.addCookies([{ name: 'verification_fixture', value: 'verified', url: h.origin }]);
  h.setBody('<main id="article"></main><script>setTimeout(() => document.querySelector("main").innerText = "Rendered article\\n" + document.cookie, 250)</script>');
  await h.fetch('page');
  await h.wait(() => h.events.some(e => e.id === 'page' && (e.event === 'result' || e.event === 'error')) && h.service.warm != null);
  const result = h.events.find(e => e.id === 'page' && e.event === 'result');
  assert.ok(result, JSON.stringify(h.events));
  assert.equal(result.kind, 'page');
  assert.match(result.text, /Rendered article\nverification_fixture=verified/);
  assert.equal(h.service.warm.context, context);
});

test('page fetching pauses on HTTP 403 CAPTCHA and resumes the existing tab', async t => {
  const h = await harness(t, 'google', '<form id="challenge-form">Verify you are human</form>');
  h.setStatus(403);
  await h.fetch('protected-page');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention' || e.event === 'error'));
  assert.equal(h.events.some(e => e.event === 'error'), false, JSON.stringify(h.events));
  await h.service.requests.get('protected-page').page.setContent('<article>Verified article text</article>');
  await h.service.command({ id: 'protected-page', method: 'resume' });
  await h.wait(() => h.events.some(e => e.event === 'result'));
  assert.equal(h.events.find(e => e.event === 'result').text, 'Verified article text');
});

test('plain forbidden pages are errors, not article content', async t => {
  const h = await harness(t, 'google', '<p>Forbidden</p>');
  h.setStatus(403);
  await h.fetch('forbidden');
  await h.wait(() => h.events.some(e => e.event === 'error'));
  assert.equal(h.events.find(e => e.event === 'error').code, 'http_error');
  assert.equal(h.events.some(e => e.event === 'result'), false);
  await h.service.tail;
  const context = h.service.warm.context;
  h.setStatus(200); h.setBody('<article>Recovered page</article>');
  await h.fetch('recovered');
  await h.wait(() => h.events.some(e => e.id === 'recovered' && e.event === 'result') && h.service.warm != null);
  assert.equal(h.service.warm.context, context);
});

test('page fetch output stays bounded for large Unicode documents', async t => {
  const h = await harness(t, 'google', '<article>' + '\u4e2d'.repeat(40000) + '</article>');
  await h.fetch('large');
  await h.wait(() => h.events.some(e => e.event === 'result'));
  const result = h.events.find(e => e.event === 'result');
  assert.equal(result.truncated, true);
  assert.ok(Buffer.byteLength(JSON.stringify(result)) < 65536);
  assert.ok(Buffer.byteLength(result.text) <= 16000);
  assert.equal(result.text.includes('\ufffd'), false);
});

test('page redirects require separate origin approval and cancellation releases the queue', async t => {
  const h = await harness(t);
  await h.fetch('redirect', { url: h.origin + '/redirect-away' });
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention'));
  assert.equal(h.events.find(e => e.event === 'needs_intervention').reason, 'origin');
  await h.service.command({ id: 'redirect', method: 'cancel' });
  h.setBody('<article>Next page</article>');
  await h.fetch('after-cancel');
  await h.wait(() => h.events.some(e => e.id === 'after-cancel' && e.event === 'result'));
});

test('page fetch refuses private destinations before browser startup', async t => {
  const h = await harness(t);
  await h.fetch('private', { url: 'https://127.0.0.1/private' });
  await h.wait(() => h.events.some(e => e.event === 'error'));
  assert.match(h.events.find(e => e.event === 'error').message, /Private|reserved|link-local/);
  assert.equal(h.service.warm, undefined);
});

test('same-origin page redirects work but private redirect destinations are blocked', async t => {
  const h = await harness(t, 'google', '<article>Redirected page</article>');
  await h.fetch('local-redirect', { url: h.origin + '/redirect-local' });
  await h.wait(() => h.events.some(e => e.id === 'local-redirect' && e.event === 'result'));
  assert.equal(h.events.find(e => e.id === 'local-redirect' && e.event === 'result').url, h.origin + '/');
  await h.fetch('private-redirect', { url: h.origin + '/redirect-private' });
  await h.wait(() => h.events.some(e => e.id === 'private-redirect' && e.event === 'error'));
  assert.equal(h.events.some(e => e.id === 'private-redirect' && e.event === 'result'), false);
});
for (const engine of Object.keys(layouts)) {
  test(`${engine} extracts actual DOM results through headless Chromium`, async t => {
    const h = await harness(t, engine);
    await h.search('one');
    await h.wait(() => h.events.some(e => e.event === 'result' || e.event === 'error'));
    const result = h.events.find(e => e.event === 'result');
    assert.ok(result, JSON.stringify(h.events));
    assert.equal(result.results[0].title, 'One');
    assert.equal(result.results[0].url, 'https://example.com/docs');
    assert.equal(result.results[0].snippet, 'Snippet');
  });
}
test('Google opaque goto links resolve without visiting the result site', async t => {
  const h = await harness(t, 'google', layouts.google.replace('https://example.com/docs', '/goto?url=opaque-token'));
  await h.search('opaque');
  await h.wait(() => h.events.some(e => e.event === 'result' || e.event === 'error'));
  const result = h.events.find(e => e.event === 'result');
  assert.ok(result, JSON.stringify(h.events));
  assert.equal(result.results[0].url, 'https://example.com/docs');
});
test('CAPTCHA pauses, remains pending on Resume, and completes after human-style page change', async t => {
  const h = await harness(t, 'google', '<form id="challenge-form">Verify you are human</form>');
  await h.search('challenge');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention'));
  await h.service.command({ id: 'challenge', method: 'resume' });
  assert.equal(h.events.filter(e => e.event === 'needs_intervention').length, 2);
  assert.equal(h.events.some(e => e.event === 'result'), false);
  const request = h.service.requests.get('challenge');
  await request.page.setContent(layouts.google);
  await h.service.command({ id: 'challenge', method: 'resume' });
  await h.wait(() => h.events.some(e => e.event === 'result'));
  assert.equal(h.events.filter(e => e.event === 'result').length, 1);
});
test('cancel during a challenge releases the queue and ignores late resume', async t => {
  const h = await harness(t, 'bing', '<form id="challenge-form">Verify you are human</form>');
  await h.search('cancelled');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention'));
  await h.search('next');
  h.setBody(layouts.bing);
  await h.service.command({ id: 'cancelled', method: 'cancel' });
  await h.service.command({ id: 'cancelled', method: 'resume' });
  await h.wait(() => h.events.some(e => e.id === 'next' && (e.event === 'result' || e.event === 'error')));
  assert.ok(h.events.some(e => e.id === 'next' && e.event === 'result'), JSON.stringify(h.events));
  assert.equal(h.events.filter(e => e.id === 'cancelled' && e.event === 'error').length, 1);
});
test('explicit no-results differs from an unsupported layout', async t => {
  const h = await harness(t, 'bing', '<p>No results found</p>');
  await h.search('empty');
  await h.wait(() => h.events.some(e => e.event === 'result'));
  assert.equal(h.events.find(e => e.event === 'result').results.length, 0);
  h.setBody('<p>Unrecognized layout</p>');
  await h.search('unknown');
  await h.wait(() => h.events.some(e => e.id === 'unknown' && e.event === 'error'));
  assert.equal(h.events.find(e => e.id === 'unknown' && e.event === 'error').code, 'extraction_timeout');
});

test('successful searches reuse a warm context without sharing it across projects', async t => {
  const h = await harness(t);
  await h.search('first');
  await h.wait(() => h.service.warm != null);
  const context = h.service.warm.context;
  await h.search('second');
  await h.wait(() => h.events.some(e => e.id === 'second' && e.event === 'result') && h.service.warm != null);
  assert.equal(h.service.warm.context, context);
  await h.search('other', { project: 'another-project' });
  await h.wait(() => h.events.some(e => e.id === 'other' && e.event === 'result') && h.service.warm != null);
  assert.notEqual(h.service.warm.context, context);
});
test('cancellation during startup completes once and drains the queue', async t => {
  const h = await harness(t);
  await h.search('cancel-early');
  await h.service.command({ id: 'cancel-early', method: 'cancel' });
  await h.search('after-cancel');
  await h.wait(() => h.events.some(e => e.id === 'after-cancel' && e.event === 'result'));
  assert.equal(h.events.filter(e => e.id === 'cancel-early' && e.event === 'error').length, 1);
});
test('profile lock failures never delete another process lock', async t => {
  const h = await harness(t);
  const key = crypto.createHash('sha256').update(h.directory).digest('hex');
  const lock = path.join(h.directory, key + '.lock');
  await fs.mkdir(lock);
  await fs.writeFile(path.join(lock, 'sentinel'), 'owned by another process');
  await h.search('locked', { persistent: true });
  await h.wait(() => h.events.some(e => e.id === 'locked' && e.event === 'error'));
  await h.service.tail;
  assert.equal(await fs.readFile(path.join(lock, 'sentinel'), 'utf8'), 'owned by another process');
});
test('HTTP 429 is a concise rate-limit failure rather than an empty search', async t => {
  const h = await harness(t);
  h.setStatus(429);
  await h.search('rate-limit');
  await h.wait(() => h.events.some(e => e.event === 'error'));
  assert.equal(h.events.find(e => e.event === 'error').code, 'rate_limited');
  assert.equal(h.events.some(e => e.event === 'result'), false);
});
test('HTTP 429 CAPTCHA remains open for human verification', async t => {
  const h = await harness(t, 'google', '<form id="challenge-form">Verify you are human</form>');
  h.setStatus(429);
  await h.search('rate-challenge');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention' || e.event === 'error'));
  assert.equal(h.events.some(e => e.event === 'error'), false, JSON.stringify(h.events));
  const request = h.service.requests.get('rate-challenge');
  await request.page.setContent(layouts.google);
  await h.service.command({ id: 'rate-challenge', method: 'resume' });
  await h.wait(() => h.events.some(e => e.event === 'result'));
});

test('dedicated persistent cookies survive warm reuse and browser restart', async t => {
  const h = await harness(t);
  await h.search('cookie-first', { persistent: true });
  await h.wait(() => h.service.warm != null);
  const profile = h.service.warm.profile;
  await h.service.warm.context.addCookies([{ name: 'verification_fixture', value: 'verified',
    url: 'http://127.0.0.1', expires: Date.now() / 1000 + 3600 }]);
  await h.search('cookie-warm', { persistent: true });
  await h.wait(() => h.events.some(e => e.id === 'cookie-warm' && e.event === 'result') && h.service.warm != null);
  assert.ok((await h.service.warm.context.cookies()).some(c => c.name === 'verification_fixture'));
  await h.service.warm.context.close();
  await h.search('cookie-restart', { persistent: true });
  await h.wait(() => h.events.some(e => e.id === 'cookie-restart' && e.event === 'result') && h.service.warm != null);
  assert.equal(h.service.warm.profile, profile);
  assert.ok((await h.service.warm.context.cookies()).some(c => c.name === 'verification_fixture'));
});
test('waits for JavaScript-rendered results rather than a fixed initial snapshot', async t => {
  const h = await harness(t, 'google', '<script>setTimeout(() => document.body.innerHTML = ' + JSON.stringify(layouts.google) + ', 250)</script>');
  await h.search('delayed');
  await h.wait(() => h.events.some(e => e.event === 'result'));
  assert.equal(h.events.find(e => e.event === 'result').results.length, 1);
});
test('does not mistake search results about CAPTCHA for an actual challenge', async t => {
  const h = await harness(t, 'google', layouts.google.replace('Snippet', 'How to verify you are human'));
  await h.search('captcha-topic');
  await h.wait(() => h.events.some(e => e.event === 'result' || e.event === 'needs_intervention'));
  assert.ok(h.events.some(e => e.event === 'result'));
});
test('reports explicit provider errors instead of an extraction timeout', async t => {
  const h = await harness(t, 'duckduckgo', '<p>Unexpected error. Please try again.</p>');
  await h.search('provider-error');
  await h.wait(() => h.events.some(e => e.event === 'error'));
  assert.equal(h.events.find(e => e.event === 'error').code, 'provider_error');
});

test('headless-to-visible verification retains a live tab and reuses the visible session', {
  skip: process.platform === 'linux' && !process.env.DISPLAY && !process.env.WAYLAND_DISPLAY,
}, async t => {
  const h = await harness(t, 'google', '<form id="challenge-form">Synthetic verification</form>');
  await h.search('visible-verification');
  await h.wait(() => h.events.some(e => e.event === 'needs_intervention'));
  await h.service.command({ id: 'visible-verification', method: 'intervene' });
  const request = h.service.requests.get('visible-verification');
  assert.ok(request && request.headed, JSON.stringify(h.events));
  await request.page.setContent(layouts.google);
  await h.service.command({ id: 'visible-verification', method: 'resume' });
  await h.wait(() => h.service.warm != null);
  const context = h.service.warm.context;
  const windowState = async page => {
    const session = await context.newCDPSession(page);
    try { return (await session.send('Browser.getWindowForTarget')).bounds.windowState; }
    finally { await session.detach(); }
  };
  assert.equal(await windowState(h.service.warm.page), 'minimized');
  assert.equal(context.pages().length, 1);
  h.setBody(layouts.google);
  await h.search('visible-followup');
  await h.wait(() => h.events.some(e => e.id === 'visible-followup' && e.event === 'result') && h.service.warm != null);
  assert.equal(h.service.warm.context, context);
  assert.equal(h.service.warm.headed, true);
  assert.equal(await windowState(h.service.warm.page), 'minimized');
  assert.equal(h.service.warm.page.url(), h.origin + '/');
  assert.match(await h.service.warm.page.locator('body').innerText(), /One/);
  assert.equal(h.service.idleExpired(Date.now() + 121000), false);
  h.setBody('<form id="challenge-form">Another verification</form>');
  await h.search('challenge-again');
  await h.wait(() => h.events.some(e => e.id === 'challenge-again' && e.event === 'needs_intervention'));
  await h.service.command({ id: 'challenge-again', method: 'intervene' });
  assert.equal(await windowState(h.service.requests.get('challenge-again').page), 'normal');
  await h.service.command({ id: 'challenge-again', method: 'cancel' });
  await h.service.tail;
  assert.equal(h.service.idleExpired(Date.now() + 121000), true);
});

test('explicit visible mode does not minimize completed searches', {
  skip: process.platform === 'linux' && !process.env.DISPLAY && !process.env.WAYLAND_DISPLAY,
}, async t => {
  const h = await harness(t);
  await h.search('always-visible', { mode: 'visible' });
  await h.wait(() => h.service.warm != null);
  const session = await h.service.warm.context.newCDPSession(h.service.warm.page);
  try { assert.notEqual((await session.send('Browser.getWindowForTarget')).bounds.windowState, 'minimized'); }
  finally { await session.detach(); }
});
