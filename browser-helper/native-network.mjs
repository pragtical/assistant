import http from 'node:http';
import net from 'node:net';
import crypto from 'node:crypto';
import { resolveDestination } from './policy.mjs';

// Tunnel TLS unchanged. DNS is checked and pinned before opening each socket,
// including connections caused by redirects and out-of-process frames.
export async function createNetworkGuard(options = {}) {
  const sockets = new Set();
  let closed = false;
  let closing;
  const password = crypto.randomBytes(24).toString('hex');
  const authorization = 'Basic ' + Buffer.from('assistant:' + password).toString('base64');
  const authorized = request => request.headers['proxy-authorization'] === authorization;
  const track = socket => {
    sockets.add(socket);
    socket.on('error', () => {});
    socket.on('close', () => sockets.delete(socket));
    socket.setTimeout(120000, () => socket.destroy());
    return socket;
  };
  const server = http.createServer(async (request, response) => {
    if (!authorized(request)) {
      response.writeHead(407, { 'Proxy-Authenticate': 'Basic realm="Assistant"' }); response.end(); return;
    }
    // Plain HTTP is allowed only by the explicit in-process test fixture.
    try {
      const url = new URL(request.url);
      if (!options.fixtureOrigin || url.origin !== options.fixtureOrigin || closed) throw new Error('HTTP is not allowed.');
      const headers = { ...request.headers, host: url.host };
      delete headers['proxy-authorization']; delete headers['proxy-connection'];
      const upstream = http.request(url, { method: request.method, headers }, incoming => {
        response.writeHead(incoming.statusCode, incoming.headers); incoming.pipe(response);
      });
      upstream.on('socket', track);
      upstream.on('error', () => { if (!response.headersSent) response.writeHead(502); response.end(); });
      response.on('close', () => upstream.destroy());
      request.pipe(upstream);
    } catch { response.writeHead(403); response.end(); }
  });
  server.on('connection', socket => {
    if (closed || sockets.size >= 256) { socket.destroy(); return; }
    track(socket);
  });
  server.on('connect', async (request, client, head) => {
    options.onNetworkEvent?.({ stage: 'connect', authenticated: authorized(request), authority: request.url });
    if (!authorized(request)) {
      client.end('HTTP/1.1 407 Proxy Authentication Required\r\nProxy-Authenticate: Basic realm="Assistant"\r\nContent-Length: 0\r\n\r\n'); return;
    }
    try {
      const { url, addresses } = await resolveDestination('https://' + request.url, options);
      options.onNetworkEvent?.({ stage: 'resolved', host: url.hostname });
      if (closed || client.destroyed) return;
      const address = addresses.find(item => net.isIP(item.address) === 4) || addresses[0];
      const upstream = track(net.connect({ host: address.address, port: Number(url.port) || 443 }));
      const timer = setTimeout(() => upstream.destroy(), 10000);
      upstream.once('connect', () => {
        options.onNetworkEvent?.({ stage: 'connected', host: url.hostname });
        clearTimeout(timer);
        if (closed || client.destroyed) { upstream.destroy(); return; }
        client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
        if (head.length) upstream.write(head);
        client.pipe(upstream); upstream.pipe(client);
      });
      upstream.once('close', () => { clearTimeout(timer); client.destroy(); });
      client.once('close', () => upstream.destroy());
    } catch { client.end('HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\n\r\n'); }
  });
  server.on('clientError', (_, socket) => socket.destroy());
  await new Promise((resolve, reject) => {
    server.once('error', reject); server.listen(0, '127.0.0.1', resolve);
  });
  return {
    proxy: { server: `http://127.0.0.1:${server.address().port}`, username: 'assistant', password, bypass: '<-loopback>' },
    async close() {
      if (closing) return closing;
      closed = true;
      closing = new Promise(resolve => server.close(resolve));
      for (const socket of sockets) socket.destroy();
      return closing;
    },
  };
}

// Guard top-level navigation and redirects; bodies and TLS stay inside Chromium.
// The tunnel independently protects every frame/resource destination.
export async function guardRedirects(context, page, allowRedirect, proxyCredentials) {
  const session = await context.newCDPSession(page);
  const { frameTree } = await session.send('Page.getFrameTree');
  const authenticationAttempts = new Set();
  if (proxyCredentials) session.on('Fetch.authRequired', async event => {
    let response = 'CancelAuth';
    try {
      if (event.authChallenge.source === 'Proxy'
        && new URL(event.authChallenge.origin).origin === new URL(proxyCredentials.server).origin
        && !authenticationAttempts.has(event.requestId)) {
        authenticationAttempts.add(event.requestId);
        response = 'ProvideCredentials';
      }
      await session.send('Fetch.continueWithAuth', { requestId: event.requestId,
        authChallengeResponse: response === 'ProvideCredentials'
          ? { response, username: proxyCredentials.username, password: proxyCredentials.password } : { response } });
    } catch {
      await session.send('Fetch.failRequest', { requestId: event.requestId, errorReason: 'BlockedByClient' }).catch(() => {});
    }
  });
  session.on('Fetch.requestPaused', async event => {
    try {
      const location = event.responseHeaders?.find(header => header.name.toLowerCase() === 'location')?.value;
      const requestStage = event.responseStatusCode === undefined && !event.responseErrorReason;
      if (!requestStage) authenticationAttempts.delete(event.requestId);
      if (event.frameId === frameTree.frame.id && (requestStage
        || (event.responseStatusCode >= 300 && event.responseStatusCode < 400 && location))) {
        const target = new URL(requestStage ? event.request.url : location, event.request.url);
        if (!await allowRedirect(target)) {
          await session.send('Fetch.failRequest', { requestId: event.requestId, errorReason: 'BlockedByClient' }); return;
        }
      }
      await session.send(requestStage ? 'Fetch.continueRequest' : 'Fetch.continueResponse', { requestId: event.requestId });
    } catch {
      await session.send('Fetch.failRequest', { requestId: event.requestId, errorReason: 'BlockedByClient' }).catch(() => {});
    }
  });
  await session.send('Fetch.enable', { handleAuthRequests: Boolean(proxyCredentials), patterns: [
    { resourceType: 'Document', requestStage: 'Request' },
    { resourceType: 'Document', requestStage: 'Response' },
  ] });
  return session;
}
