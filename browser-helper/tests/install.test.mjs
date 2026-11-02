import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { zipSync, strToU8 } from 'fflate';
import { extractBundle } from '../install.mjs';

async function fixture(t, entries) {
  const root = await fs.mkdtemp(path.join(os.tmpdir(), 'assistant bundle '));
  t.after(() => fs.rm(root, { recursive: true, force: true }));
  const zip = path.join(root, 'bundle.zip'), destination = path.join(root, 'destination');
  await fs.writeFile(zip, zipSync(entries));
  return { zip, destination };
}
test('extracts regular files with bounded permissions into paths containing spaces', async t => {
  const { zip, destination } = await fixture(t, { 'helper/main.mjs': strToU8('test') });
  await extractBundle(zip, destination);
  assert.equal(await fs.readFile(path.join(destination, 'helper/main.mjs'), 'utf8'), 'test');
});
for (const name of ['../outside', '/absolute', 'C:/escape', 'helper/CON', 'helper/space.']) {
  test(`rejects unsafe archive path ${name}`, async t => {
    const { zip, destination } = await fixture(t, { [name]: strToU8('unsafe') });
    await assert.rejects(extractBundle(zip, destination));
  });
}
test('rejects symlinks and case-insensitive duplicate entries', async t => {
  let fixtureData = await fixture(t, { link: [strToU8('/etc'), { os: 3, attrs: (0o120777 << 16) >>> 0 }] });
  await assert.rejects(extractBundle(fixtureData.zip, fixtureData.destination));
  fixtureData = await fixture(t, { 'Helper/a': strToU8('a'), 'helper/A': strToU8('b') });
  await assert.rejects(extractBundle(fixtureData.zip, fixtureData.destination));
});
