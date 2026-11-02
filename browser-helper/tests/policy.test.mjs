import test from 'node:test';
import assert from 'node:assert/strict';
import { publicAddress, resultUrl, searchUrl, validateDestination } from '../policy.mjs';
import { adapterFor, normalizeResults } from '../engines.mjs';

test('private, reserved, loopback, link-local and mapped IPv6 are not public', () => {
  for (const address of ['127.0.0.1', '10.1.2.3', '172.16.0.1', '192.168.1.1', '169.254.169.254',
    '0.0.0.0', '224.1.1.1', '::1', 'fc00::1', 'fe80::1', '::ffff:127.0.0.1', '::ffff:7f00:1']) {
    assert.equal(publicAddress(address), false, address);
  }
  assert.equal(publicAddress('8.8.8.8'), true);
  assert.equal(publicAddress('2606:4700:4700::1111'), true);
});
test('destination checks reject mixed DNS answers and unsafe URLs', async () => {
  for (const value of ['file:///etc/passwd', 'http://example.com', 'https://localhost',
    'https://user:password@example.com', 'https://[::ffff:127.0.0.1]/']) {
    await assert.rejects(validateDestination(value));
  }
  await assert.rejects(validateDestination('https://example.com', { lookup: async () => [
    { address: '8.8.8.8' }, { address: '10.0.0.1' }
  ] }));
  assert.equal((await validateDestination('https://example.com', {
    lookup: async () => [{ address: '8.8.8.8' }]
  })).hostname, 'example.com');
});
test('templates encode queries and reject ambiguous or credential-bearing URLs', () => {
  assert.equal(searchUrl('https://example.com/?q={query}', 'a & b'), 'https://example.com/?q=a%20%26%20b');
  for (const template of ['https://example.com', 'https://example.com/{query}/{query}',
    'javascript:{query}', 'https://user:pass@example.com/{query}', 'https://example.com/#{query}']) {
    assert.throws(() => searchUrl(template, 'test'));
  }
});
test('search adapters reject invalid configuration and normalize wrapped links', () => {
  assert.throws(() => adapterFor({ engine: 'unknown', query: 'test' }));
  assert.throws(() => adapterFor({ engine: 'custom', template: 'https://example.com?q={query}', query: 'test' }));
  assert.equal(resultUrl('/url?q=https%3A%2F%2Fexample.com%2Fdocs', 'google', 'https://www.google.com'), 'https://example.com/docs');
  assert.equal(resultUrl('https://duckduckgo.com/l/?uddg=https%3A%2F%2Fexample.com', 'duckduckgo'), 'https://example.com/');
  assert.equal(resultUrl('javascript:alert(1)', 'custom'), null);
  assert.equal(resultUrl('https://127.0.0.1', 'custom'), null);
  const rows = [
    { title: 'One', href: 'https://example.com#one', snippet: 'Alpha' },
    { title: 'Duplicate', href: 'https://example.com#two', snippet: '' },
    { title: 'Unsafe', href: 'file:///etc/passwd', snippet: '' },
  ];
  assert.equal(normalizeResults(rows, 'google', 'https://www.google.com', 10).length, 1);
});
