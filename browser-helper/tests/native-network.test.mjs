import test from 'node:test';
import assert from 'node:assert/strict';
import http from 'node:http';
import net from 'node:net';
import { createNetworkGuard } from '../native-network.mjs';

const credentials = guard => 'Basic ' + Buffer.from(guard.proxy.username + ':' + guard.proxy.password).toString('base64');
function connect(guard, authority, authenticate = true) {
  const proxy = new URL(guard.proxy.server);
  return new Promise((resolve, reject) => {
    const request = http.request({ hostname: proxy.hostname, port: proxy.port, method: 'CONNECT', path: authority,
      headers: authenticate ? { 'Proxy-Authorization': credentials(guard) } : {} });
    request.on('connect', (response, socket, head) => resolve({ status: response.statusCode, socket, head }));
    request.on('error', reject);
    request.end();
  });
}

test('tunnel requires authentication and refuses private or mixed-DNS destinations', async t => {
  const guard = await createNetworkGuard({ lookup: async () => [{ address: '1.1.1.1' }, { address: '127.0.0.1' }] });
  t.after(() => guard.close());
  for (const [authority, authenticate, status] of [
    ['public.example:443', false, 407], ['127.0.0.1:443', true, 403], ['public.example:443', true, 403],
  ]) {
    const result = await connect(guard, authority, authenticate);
    assert.equal(result.status, status);
    result.socket.destroy();
  }
});

test('tunnel carries opaque bytes unchanged and closes owned connections', async t => {
  const echo = net.createServer(socket => socket.pipe(socket));
  await new Promise(resolve => echo.listen(0, '127.0.0.1', resolve));
  const authority = `127.0.0.1:${echo.address().port}`;
  const guard = await createNetworkGuard({ fixtureOrigin: 'https://' + authority });
  t.after(async () => { await guard.close(); await new Promise(resolve => echo.close(resolve)); });
  const { status, socket, head } = await connect(guard, authority);
  assert.equal(status, 200); assert.equal(head.length, 0);
  const payload = Buffer.from([0x16, 0x03, 0x01, 0, 6, 0xff, 0, 1, 2, 3, 4]);
  const received = new Promise((resolve, reject) => {
    let bytes = Buffer.alloc(0);
    socket.on('data', chunk => {
      bytes = Buffer.concat([bytes, chunk]);
      if (bytes.length >= payload.length) resolve(bytes);
    });
    socket.once('error', reject);
  });
  socket.write(payload);
  assert.deepEqual(await received, payload);
  const ended = new Promise(resolve => socket.once('close', resolve));
  await guard.close();
  await ended;
});

test('production tunnel rejects plain HTTP', async t => {
  const guard = await createNetworkGuard();
  t.after(() => guard.close());
  const proxy = new URL(guard.proxy.server);
  const status = await new Promise((resolve, reject) => {
    const request = http.request({ hostname: proxy.hostname, port: proxy.port,
      path: 'http://public.example/', headers: { 'Proxy-Authorization': credentials(guard) } }, response => {
      response.resume(); resolve(response.statusCode);
    });
    request.on('error', reject); request.end();
  });
  assert.equal(status, 403);
});
