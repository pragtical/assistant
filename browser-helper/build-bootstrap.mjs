import fs from 'node:fs/promises';
import { build } from 'esbuild';
await build({ entryPoints: ['install.mjs'], bundle: true, platform: 'node', format: 'cjs',
  outfile: 'bootstrap.cjs', legalComments: 'inline' });
const notices = [];
for (const dependency of ['yauzl', 'pend']) {
  const license = await fs.readFile(`node_modules/${dependency}/LICENSE`, 'utf8');
  notices.push(`${dependency}\n${'='.repeat(dependency.length)}\n\n${license}`);
}
await fs.writeFile('bootstrap.LICENSE', notices.join('\n\n'));
