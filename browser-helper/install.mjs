import fs from 'node:fs';
import fsp from 'node:fs/promises';
import path from 'node:path';
import { pipeline } from 'node:stream/promises';
import { Transform } from 'node:stream';
import yauzl from 'yauzl';

export async function extractBundle(archive, destination) {
  await fsp.mkdir(destination, { recursive: true, mode: 0o700 });
  const root = path.resolve(destination);
  const zip = await new Promise((resolve, reject) => yauzl.open(archive,
    { lazyEntries: true, validateEntrySizes: true, strictFileNames: true }, (error, value) => error ? reject(error) : resolve(value)));
  let total = 0, files = 0;
  const seen = new Set();
  try {
    await new Promise((resolve, reject) => {
      zip.on('error', reject); zip.on('end', resolve);
      zip.on('entry', entry => {
        (async () => {
          const name = entry.fileName;
          const parts = name.replace(/\/$/, '').split('/');
          if (++files > 30000 || !name || parts.some(part => !part || part === '.' || part === '..'
            || /[\\:\x00-\x1f]/.test(part) || /[. ]$/.test(part)
            || /^(con|prn|aux|nul|com[0-9]|lpt[0-9])(?:\.|$)/i.test(part))) {
            throw new Error('Unsafe bundle archive entry.');
          }
          const mode = (entry.externalFileAttributes >>> 16) & 0xffff;
          const kind = mode & 0o170000;
          if (kind && kind !== 0o100000 && kind !== 0o040000) throw new Error('Bundle links and special files are not allowed.');
          const key = name.replace(/\/$/, '').toLowerCase();
          if (seen.has(key)) throw new Error('Duplicate bundle archive entry.');
          seen.add(key);
          const target = path.resolve(root, ...parts);
          if (!target.startsWith(root + path.sep)) throw new Error('Archive path escapes destination.');
          if (name.endsWith('/')) await fsp.mkdir(target, { recursive: true, mode: 0o700 });
          else {
            if (entry.uncompressedSize > 700 * 1024 * 1024 || total + entry.uncompressedSize > 2 * 1024 ** 3) {
              throw new Error('Bundle expansion limit exceeded.');
            }
            await fsp.mkdir(path.dirname(target), { recursive: true, mode: 0o700 });
            const input = await new Promise((yes, no) => zip.openReadStream(entry, (error, stream) => error ? no(error) : yes(stream)));
            let actual = 0;
            await pipeline(input, new Transform({ transform(chunk, _, next) {
              actual += chunk.length; total += chunk.length;
              if (actual > entry.uncompressedSize || total > 2 * 1024 ** 3) next(new Error('Bundle expansion limit exceeded.'));
              else next(null, chunk);
            } }), fs.createWriteStream(target, { flags: 'wx', mode: mode & 0o111 ? 0o700 : 0o600 }));
          }
          zip.readEntry();
        })().catch(reject);
      });
      zip.readEntry();
    });
  } finally { zip.close(); }
}

if (process.argv[2] === '--extract') {
  extractBundle(process.argv[3], process.argv[4]).then(() => {
    process.stdout.write('Bundle extracted.\n');
  }).catch(error => { process.stderr.write(error.message + '\n'); process.exitCode = 1; });
} else if (process.argv[2] === '--remove-profiles') {
  const directory = process.argv[3];
  if (!directory || !path.isAbsolute(directory) || path.basename(directory) !== 'profiles') {
    throw new Error('Expected an absolute Assistant profiles directory.');
  }
  fsp.rm(directory, { recursive: true, force: true }).catch(error => {
    process.stderr.write(error.message + '\n'); process.exitCode = 1;
  });
}
