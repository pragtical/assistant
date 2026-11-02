import fs from 'node:fs/promises';
import path from 'node:path';
const directory = process.argv[2];
const merged = { version: '1.0.0', platforms: {} };
for (const name of await fs.readdir(directory)) {
  if (!name.startsWith('manifest-') || !name.endsWith('.json')) continue;
  const manifest = JSON.parse(await fs.readFile(path.join(directory, name)));
  if (manifest.version !== merged.version) throw new Error('Bundle versions differ.');
  Object.assign(merged.platforms, manifest.platforms);
  await fs.unlink(path.join(directory, name));
}
if (Object.keys(merged.platforms).length !== 3) throw new Error('Expected a verified bundle for each OS.');
await fs.writeFile(path.join(directory, 'manifest.json'), JSON.stringify(merged, null, 2));
