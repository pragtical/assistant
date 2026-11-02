import fs from 'node:fs/promises';
import path from 'node:path';
import crypto from 'node:crypto';
import { zipSync } from 'fflate';

// Run only in the release workflow, after npm ci and playwright install chromium.
const platform = `${process.platform}-${process.arch}`;
if (!['linux-x64', 'linux-arm64', 'darwin-x64', 'darwin-arm64', 'win32-x64', 'win32-arm64'].includes(platform)) {
  throw new Error(`Unsupported bundle platform ${platform}`);
}
const version = JSON.parse(await fs.readFile('package.json')).version;
const output = path.resolve('dist');
await fs.mkdir(output, { recursive: true });
const entries = {};
async function collect(source, prefix) {
  for (const item of await fs.readdir(source, { withFileTypes: true })) {
    if (item.name.startsWith('.')) continue;
    const file = path.join(source, item.name), name = `${prefix}/${item.name}`;
    const info = await fs.stat(file); // Dereference packaged links; installer never creates them.
    if (info.isDirectory()) await collect(file, name);
    else if (info.isFile()) entries[name] = [new Uint8Array(await fs.readFile(file)),
      { level: 1, os: 3, attrs: ((0o100000 | (info.mode & 0o111 ? 0o755 : 0o644)) << 16) >>> 0 }];
  }
}
for (const file of ['main.mjs', 'engines.mjs', 'policy.mjs', 'native-network.mjs', 'package.json', 'package-lock.json']) {
  entries[`helper/${file}`] = new Uint8Array(await fs.readFile(file));
}
for (const dependency of ['playwright', 'playwright-core', 'ipaddr.js']) {
  await collect(path.resolve('node_modules', dependency), `helper/node_modules/${dependency}`);
}
if (!process.env.PLAYWRIGHT_BROWSERS_PATH) throw new Error('Set PLAYWRIGHT_BROWSERS_PATH to the browser directory to package.');
await collect(process.env.PLAYWRIGHT_BROWSERS_PATH, 'browsers');
const nodeName = `node-${platform}${process.platform === 'win32' ? '.exe' : ''}`;
const bundleName = `browser-${platform}.zip`;
const node = await fs.readFile(process.execPath), bundle = Buffer.from(zipSync(entries));
await fs.writeFile(path.join(output, nodeName), node);
await fs.writeFile(path.join(output, bundleName), bundle);
const base = `https://github.com/pragtical/assistant/releases/download/browser-v${version}/`;
const artifact = (name, data) => ({ url: base+name, sha256: crypto.createHash('sha256').update(data).digest('hex'), bytes: data.length });
await fs.writeFile(path.join(output, `manifest-${platform}.json`), JSON.stringify({ version, platforms: {
  [platform]: { node: artifact(nodeName, node), bundle: artifact(bundleName, bundle) }
} }, null, 2));
