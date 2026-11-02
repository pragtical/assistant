import fs from 'node:fs/promises';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright';
import { adapterFor, engines, inspectDOM, normalizeResults } from './engines.mjs';
import { resultUrl, validateDestination } from './policy.mjs';
import { createNetworkGuard, guardRedirects } from './native-network.mjs';

const PROTOCOL = 1;
const CHANNELS = ['chromium', 'chrome', 'msedge'];
export class BrowserService {
  constructor(emit, options = {}) {
    this.emit = emit;
    this.options = options;
    this.requests = new Map();
    this.tail = Promise.resolve();
    this.closed = false;
    this.networkGuards = new Set();
    this.lastActivity = Date.now();
    this.lastSearchAt = 0;
  }
  event(request, event, fields = {}) {
    if (!request.finished) this.emit({ id: request.id, event, ...fields });
  }
  idleExpired(now = Date.now()) {
    return !this.requests.size && !(this.warm?.headed && !this.warm.page.isClosed())
      && now - this.lastActivity > 120000;
  }
  async setWindowState(request, windowState) {
    let session;
    try {
      session = await request.context.newCDPSession(request.page);
      const { windowId, bounds } = await session.send('Browser.getWindowForTarget');
      if (bounds.windowState !== 'normal' && bounds.windowState !== windowState) {
        await session.send('Browser.setWindowBounds', { windowId, bounds: { windowState: 'normal' } });
      }
      await session.send('Browser.setWindowBounds', { windowId, bounds: { windowState } });
    } catch (error) {
      process.stderr.write('Could not change browser window state: ' + String(error.message).slice(0, 300) + '\n');
    } finally { await session?.detach().catch(() => {}); }
  }
  async finish(request, event, fields = {}) {
    if (request.finished) return;
    this.event(request, event, fields);
    request.finished = true;
    clearTimeout(request.timer);
    clearTimeout(request.delayTimer);
    request.releaseDelay?.();
    this.requests.delete(request.id);
    this.lastActivity = Date.now();
    try {
      if (request.launching) await request.launching.catch(() => {});
      const keepSession = event === 'result' || (event === 'error'
        && ['http_error', 'rate_limited', 'provider_error', 'extraction_timeout'].includes(fields.code));
      if (keepSession && !this.closed && request.context && request.page && !request.page.isClosed()) {
        let reusable = true;
        try { if (!request.headed) await request.page.goto('about:blank', { timeout: 5000 }); }
        catch { reusable = false; }
        if (reusable) {
          if (request.headed && (request.mode || 'headless') === 'headless') await this.setWindowState(request, 'minimized');
          request.context._assistantRequest = null;
          this.warm = { context: request.context, page: request.page, profile: request.profile, lock: request.lock,
            lockOwned: request.lockOwned, project: request.project, persistent: request.persistent,
            headed: request.headed, channel: request.channel, requestedMode: request.mode || 'headless' };
          request.context = null; request.profile = null; request.lockOwned = false;
        }
      }
      try { await request.context?.close(); } catch { /* Already closed after cancellation/crash. */ }
      if (request.profile && !request.persistent) await fs.rm(request.profile, { recursive: true, force: true, maxRetries: 5 });
      if (request.lockOwned) await fs.rm(request.lock, { recursive: true, force: true, maxRetries: 5 });
    } catch (error) {
      process.stderr.write('Browser cleanup failed: ' + String(error.message).slice(0, 500) + '\n');
    } finally {
      request.release?.();
    }
  }
  async launch(request, headed) {
    await request.context?.close();
    if (request.finished) return;
    request.headed = headed;
    const network = await createNetworkGuard(this.options);
    if (request.finished) { await network.close(); return; }
    this.networkGuards.add(network);
    request.launching = chromium.launchPersistentContext(request.profile, {
      headless: !headed, chromiumSandbox: true, acceptDownloads: false,
      channel: request.channel,
      args: ['--force-webrtc-ip-handling-policy=disable_non_proxied_udp'],
      serviceWorkers: 'block', viewport: { width: 1280, height: 900 },
      timeout: 20000,
      proxy: { server: network.proxy.server, bypass: network.proxy.bypass },
    });
    let context;
    try { context = await request.launching; }
    catch (error) {
      await network.close(); this.networkGuards.delete(network); throw error;
    }
    context.on('close', () => network.close().finally(() => this.networkGuards.delete(network)));
    request.launching = null;
    request.context = context;
    context._assistantNetworkCredentials = network.proxy;
    if (request.finished) { await context.close(); return; }
    context._assistantRequest = request;
    await context.routeWebSocket('**/*', socket => socket.close());
    // Closing the last persistent-context tab can terminate the headed browser.
    request.page = context.pages()[0] || await context.newPage();
    await guardRedirects(context, request.page, async target => {
      const active = context._assistantRequest;
      if (!active || active.finished) return false;
      await validateDestination(target.href, this.options);
      if ((!target.port && active.adapter.hosts.includes(target.hostname)) || active.origins.has(target.origin)) return true;
      active.blockedOrigin = target.origin;
      active.blockedUrl = target.href;
      if (!active.navigating) this.intervention(active, 'origin', target.origin);
      return false;
    }, network.proxy);
    for (const page of context.pages()) if (page !== request.page) await page.close();
    context.on('page', page => {
      const active = context._assistantRequest;
      if (!active || (!active.creatingPage && page !== active.page)) page.close().catch(() => {});
    });
    request.page.on('download', download => download.cancel().catch(() => {}));
    context.on('close', () => {
      const active = context._assistantRequest;
      if (active && active.context === context && !active.relaunching && !active.finished) {
        this.finish(active, 'error', { code: 'browser_closed', message: 'Browser closed before search completed.' }).catch(() => {});
      }
    });
  }
  async navigate(request, url) {
    if (request.method === 'search' && !request.searchStarted) {
      const delay = Math.max(0, Math.min(request.searchDelay, request.searchDelay - (Date.now() - this.lastSearchAt)));
      if (delay > 0) {
        this.event(request, 'progress', { stage: 'waiting', delayMs: delay });
        await new Promise(resolve => { request.releaseDelay = resolve; request.delayTimer = setTimeout(resolve, delay); });
        request.releaseDelay = null;
      }
      if (request.finished) return;
      request.searchStarted = true;
      this.lastSearchAt = Date.now();
    }
    request.blockedOrigin = null;
    request.navigating = true;
    let response;
    try { response = await request.page.goto(url, { waitUntil: 'domcontentloaded', timeout: request.timeout }); }
    catch (error) { if (!request.blockedOrigin && !request.finished) throw error; }
    finally { request.navigating = false; }
    if (request.finished) return;
    if (request.blockedOrigin) {
      return this.intervention(request, 'origin', request.blockedOrigin);
    }
    request.responseStatus = response?.status();
    request.retryAfter = response?.headers()['retry-after'];
    if (response && (response.status() < 200 || response.status() >= 300) && response.status() !== 403 && response.status() !== 429) {
      return this.finish(request, 'error', { code: 'http_error', message: `HTTP ${response.status()} from requested website.` });
    }
    await this.inspect(request);
  }
  intervention(request, reason, origin) {
    request.waiting = true;
    request.reason = reason;
    request.attempts = (request.attempts || 0) + 1;
    if (request.attempts > 8) return this.finish(request, 'error', { code: 'challenge_limit', message: 'Verification attempt limit reached.' });
    clearTimeout(request.timer);
    request.timer = setTimeout(() => this.finish(request, 'error', {
      code: 'intervention_timeout', message: 'Human verification timed out.' }).catch(() => {}), request.humanTimeout);
    this.event(request, 'needs_intervention', { reason, origin, engine: request.engine, headed: request.headed });
  }
  async resolveGoogleLink(request, url, timeout) {
    let page, session, destination;
    try {
      request.creatingPage = true;
      try { page = await request.context.newPage(); }
      finally { request.creatingPage = false; }
      session = await guardRedirects(request.context, page, async target => {
        await validateDestination(target.href, this.options);
        if (engines.google.hosts.includes(target.hostname) || target.origin === this.options.fixtureOrigin) return true;
        destination = resultUrl(target.href, request.engine, url.href);
        return false;
      }, request.context._assistantNetworkCredentials);
      try { await page.goto(url.href, { timeout, waitUntil: 'domcontentloaded' }); }
      catch (error) { if (!destination && !request.finished) throw error; }
      return destination;
    } finally {
      await session?.detach().catch(() => {});
      await page?.close().catch(() => {});
    }
  }
  async resolveRows(request, rows) {
    if (request.engine !== 'google') return rows;
    const deadline = Date.now() + request.timeout;
    const resolved = [];
    let redirects = 0;
    for (const row of rows) {
      if (request.finished) break;
      const url = new URL(row.href, request.page.url());
      if (request.engine === 'google' && url.pathname === '/goto'
        && (engines.google.hosts.includes(url.hostname) || url.origin === this.options.fixtureOrigin)) {
        if (++redirects > request.limit * 2) continue;
        if (Date.now() >= deadline) break;
        await validateDestination(url.href, this.options);
        // Use Chromium for the lookup too; stop before visiting the result site.
        const target = await this.resolveGoogleLink(request, url, Math.max(1, Math.min(5000, deadline - Date.now())));
        if (target) resolved.push({ ...row, href: target });
      } else resolved.push(row);
      if (normalizeResults(resolved, request.engine, request.page.url(), request.limit).length >= request.limit) break;
    }
    return resolved;
  }
  async inspect(request) {
    if (request.inspecting || request.finished) return;
    request.inspecting = true;
    request.waiting = false;
    clearTimeout(request.timer);
    try {
      const deadline = Date.now() + request.timeout;
      while (!request.finished && !request.waiting && Date.now() < deadline) {
        let page;
        try { page = await request.page.evaluate(inspectDOM, request.adapter); }
        catch (error) {
          if (!request.finished && /execution context was destroyed|cannot find context/i.test(error.message)) {
            await new Promise(resolve => setTimeout(resolve, 100));
            continue;
          }
          throw error;
        }
        if (request.finished) return;
        if (request.waiting) return;
        if (page.state === 'intervention') return this.intervention(request, page.reason);
        // Search engines also serve interactive verification pages with HTTP 429.
        if (request.responseStatus === 429) return this.finish(request, 'error', {
          code: 'rate_limited',
          message: 'HTTP 429: search engine rate limited this browser. Do not retry immediately.',
          retry_after: request.retryAfter });
        if (request.adapter.page && request.responseStatus >= 400) return this.finish(request, 'error', {
          code: 'http_error', message: `HTTP ${request.responseStatus} from requested website.` });
        if (page.state === 'page') {
          const bytes = Buffer.from(page.text.replace(/[\x00-\x08\x0b\x0c\x0e-\x1f]/g, ''));
          const text = new TextDecoder().decode(bytes.subarray(0, 16000), { stream: true });
          return this.finish(request, 'result', { kind: 'page', url: request.page.url(), title: page.title,
            status: request.responseStatus || 200, text, truncated: page.truncated || bytes.length > 16000 });
        }
        if (page.state === 'provider_error') return this.finish(request, 'error', {
          code: 'provider_error', message: 'The search engine reported an error loading results. Try again later or choose another engine.' });
        if (page.state === 'results' || page.state === 'empty') {
          const rows = await this.resolveRows(request, page.rows);
          if (request.finished) return;
          const results = normalizeResults(rows, request.engine, request.page.url(), request.limit);
          if (page.state === 'results' && !results.length) throw new Error('No usable result URLs could be extracted.');
          return this.finish(request, 'result', { engine: request.engine, query: request.query,
            url: request.page.url(), results, truncated: results.length < page.rows.length });
        }
        await new Promise(resolve => setTimeout(resolve, 200));
      }
      if (!request.finished && !request.waiting) await this.finish(request, 'error', {
        code: 'extraction_timeout', message: request.adapter.page
          ? 'No readable page text appeared before the timeout.' : 'Search layout was not recognized before the timeout.' });
    } finally { request.inspecting = false; }
  }
  async start(request) {
    if (request.finished) return;
    try {
      this.event(request, 'progress', { stage: 'starting' });
      request.adapter = request.method === 'fetch' ? { url: request.url, hosts: [], page: true }
        : this.options.adapterFor ? this.options.adapterFor(request) : adapterFor(request);
      await validateDestination(request.adapter.url, this.options);
      request.origins.add(new URL(request.adapter.url).origin);
      if (request.finished) return;
      const warm = this.warm;
      if (warm && warm.project === request.project && warm.persistent === request.persistent
        && warm.channel === request.channel && warm.requestedMode === (request.mode || 'headless') && !warm.page.isClosed()) {
        Object.assign(request, warm);
        this.warm = null;
        // Stop the previous page's scripts before assigning a new request or
        // waiting out its search delay; leave visible results intact while idle.
        if (request.headed) await request.page.goto('about:blank', { timeout: 5000 });
        if (request.finished) return;
        request.context._assistantRequest = request;
        request.page.on('download', download => download.cancel().catch(() => {}));
        return await this.navigate(request, request.adapter.url);
      }
      await this.closeWarm();
      const root = path.resolve(request.stateDirectory);
      await fs.mkdir(root, { recursive: true, mode: 0o700 });
      if (request.finished) return;
      const identity = request.channel === 'chromium' ? request.project : request.project + '\0' + request.channel;
      const key = crypto.createHash('sha256').update(identity).digest('hex');
      request.profile = request.persistent ? path.join(root, key) : await fs.mkdtemp(path.join(root, 'temporary-'));
      if (request.finished) {
        if (!request.persistent) await fs.rm(request.profile, { recursive: true, force: true });
        return;
      }
      request.lock = `${request.profile}.lock`;
      try { await fs.mkdir(request.lock, { mode: 0o700 }); request.lockOwned = true; }
      catch { throw new Error('Browser profile is locked by another process. Close its browser or reset the unused profile.'); }
      if (request.finished) {
        await fs.rm(request.lock, { recursive: true, force: true });
        if (!request.persistent) await fs.rm(request.profile, { recursive: true, force: true });
        return;
      }
      await fs.mkdir(request.profile, { recursive: true, mode: 0o700 });
      request.relaunching = true;
      await this.launch(request, request.mode === 'visible');
      request.relaunching = false;
      if (!request.finished) await this.navigate(request, request.adapter.url);
    } catch (error) {
      await this.finish(request, 'error', { code: 'browser_failure', message: String(error.message).slice(0, 1200) });
    }
  }
  async command(message) {
    if (message.method === 'initialize') {
      if (message.protocol !== PROTOCOL) throw new Error('Unsupported browser protocol version.');
      this.emit({ id: message.id, event: 'ready', protocol: PROTOCOL, engines: Object.keys(engines),
        methods: ['search', 'fetch'], channels: CHANNELS });
      return;
    }
    if (message.method === 'shutdown') return this.shutdown();
    if (message.method === 'search' || message.method === 'fetch') {
      if (this.closed || this.requests.size >= 16 || this.requests.has(message.id)) throw new Error('Search queue is full or request ID is duplicated.');
      const invalidInput = message.method === 'fetch'
        ? typeof message.url !== 'string' || message.url.length > 4096
        : typeof message.query !== 'string' || !message.query.trim() || message.query.length > 2048
          || !Number.isInteger(message.limit) || message.limit < 1 || message.limit > 10;
      if (typeof message.id !== 'string' || message.id.length > 128 || invalidInput || typeof message.project !== 'string'
        || typeof message.stateDirectory !== 'string' || !path.isAbsolute(message.stateDirectory)
        || (message.channel !== undefined && !CHANNELS.includes(message.channel))) throw new Error('Invalid search request.');
      const searchDelay = Number(message.searchDelay ?? 3000);
      const request = { ...message, channel: message.channel || 'chromium',
        searchDelay: Number.isFinite(searchDelay) ? Math.max(0, Math.min(60000, searchDelay)) : 3000,
        timeout: Math.max(1000, Math.min(60000, Number(message.timeout) || 20000)),
        humanTimeout: Math.max(1000, Math.min(900000, Number(message.humanTimeout) || 300000)), origins: new Set() };
      this.requests.set(request.id, request);
      this.event(request, 'progress', { stage: 'queued' });
      this.tail = this.tail.then(async () => {
        if (request.finished) return;
        const done = new Promise(resolve => { request.release = resolve; });
        await this.start(request);
        await done;
      }).catch(error => this.finish(request, 'error', { code: 'internal_error', message: String(error.message).slice(0, 1000) }));
      return;
    }
    const request = this.requests.get(message.id);
    if (!request || request.finished) return;
    if (message.method === 'cancel') return this.finish(request, 'error', { code: 'cancelled', message: 'Search cancelled.' });
    if (!request.waiting) return;
    try {
      if (message.method === 'intervene') {
        request.waiting = false;
        if (!request.headed) {
          request.relaunching = true;
          await this.launch(request, true);
          request.relaunching = false;
          if (!request.finished) await this.navigate(request, request.adapter.url);
        } else {
          await this.setWindowState(request, 'normal');
          await request.page.bringToFront();
          this.intervention(request, 'verify');
        }
      } else if (message.method === 'resume') {
        request.waiting = false;
        // Verification may have navigated to a successful response in the same tab.
        request.responseStatus = null;
        if (request.blockedOrigin) {
          this.intervention(request, 'origin', request.blockedOrigin);
        } else await this.inspect(request);
      } else if (message.method === 'approve_origin' && request.reason === 'origin' && request.blockedOrigin) {
        request.waiting = false;
        request.origins.add(request.blockedOrigin);
        await this.navigate(request, request.blockedUrl);
      }
    } catch (error) { await this.finish(request, 'error', { code: 'intervention_failed', message: String(error.message).slice(0, 1000) }); }
  }
  async shutdown() {
    this.closed = true;
    await Promise.all([...this.requests.values()].map(request => this.finish(request, 'error', { code: 'cancelled', message: 'Browser helper stopped.' })));
    await this.tail;
    await this.closeWarm();
    await Promise.all([...this.networkGuards].map(network => network.close()));
  }
  async closeWarm() {
    const warm = this.warm;
    this.warm = null;
    if (!warm) return;
    await warm.context.close().catch(() => {});
    if (!warm.persistent) await fs.rm(warm.profile, { recursive: true, force: true });
    if (warm.lockOwned) await fs.rm(warm.lock, { recursive: true, force: true });
  }
}

export async function main() {
  if (Number(process.versions.node.split('.')[0]) < 22) throw new Error('Browser search requires Node.js 22 or newer.');
  if (process.argv.includes('--check')) {
    const channelArgument = process.argv.find(arg => arg.startsWith('--channel='));
    const channel = channelArgument === undefined ? 'chromium' : channelArgument.slice('--channel='.length);
    if (!CHANNELS.includes(channel)) throw new Error('Unsupported browser channel.');
    const browser = await chromium.launch({ channel, headless: true, chromiumSandbox: true });
    const version = browser.version();
    await browser.close();
    process.stdout.write(JSON.stringify({ ready: true, protocol: PROTOCOL, node: process.versions.node,
      channel, version, browser: channel === 'chromium' ? chromium.executablePath() : channel }) + '\n');
    return;
  }
  const service = new BrowserService(value => process.stdout.write(JSON.stringify(value) + '\n'));
  let buffer = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', chunk => {
    buffer += chunk;
    if (Buffer.byteLength(buffer) > 65536) { process.stderr.write('Protocol frame too large.\n'); process.stdin.destroy(); service.shutdown().finally(() => process.exit(1)); return; }
    let index;
    while ((index = buffer.indexOf('\n')) >= 0) {
      const line = buffer.slice(0, index); buffer = buffer.slice(index + 1);
      let message;
      try { message = JSON.parse(line); }
      catch { process.stderr.write('Malformed protocol JSON.\n'); continue; }
      service.command(message).catch(error => service.emit({ id: message.id, event: 'error', code: 'invalid_request', message: String(error.message).slice(0, 1000) }));
    }
  });
  process.stdin.on('end', () => service.shutdown().finally(() => process.exit(0)));
  for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => service.shutdown().finally(() => process.exit(0)));
  const timer = setInterval(() => {
    if (service.idleExpired()) {
      clearInterval(timer); service.shutdown().finally(() => process.exit(0));
    }
  }, 1000);
  timer.unref();
}
if (process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url)) {
  main().catch(error => { process.stderr.write(String(error.message).slice(0, 1500) + '\n'); process.exitCode = 1; });
}
