import { copyFile, lstat, mkdir, readdir, writeFile } from 'node:fs/promises';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const root = dirname(fileURLToPath(import.meta.url));
const out = join(root, '.pages-output');
const assets = ['patafix-icon.svg', 'patafix-icon-192.png',
  'patafix-icon-512.png', 'patafix-icon-512-maskable.png'];
const shell = ['index.html', 'manifest.webmanifest', 'service-worker.js', 'platform-console.html'];
const generated = ['404.html', '_headers'];

async function checkDirectory(path, allowed) {
  const directory = await lstat(path);
  if (!directory.isDirectory() || directory.isSymbolicLink()) throw new Error(`Unsafe output directory: ${path}`);
  for (const entry of await readdir(path, { withFileTypes: true })) {
    if (!allowed.includes(entry.name) || entry.isSymbolicLink() ||
      (entry.name === 'assets' ? !entry.isDirectory() : !entry.isFile())) {
      throw new Error(`Unexpected deployment output: ${join(path, entry.name)}`);
    }
  }
}

await mkdir(out, { recursive: true });
await checkDirectory(out, [...shell, ...generated, 'assets']);
await mkdir(join(out, 'assets'), { recursive: true });
await checkDirectory(join(out, 'assets'), assets);
for (const file of [...shell, ...assets.map(name => `assets/${name}`)]) {
  const source = join(root, file);
  const stat = await lstat(source);
  if (!stat.isFile() || stat.isSymbolicLink()) throw new Error(`Unsafe source file: ${file}`);
  await copyFile(source, join(out, file));
}
await writeFile(join(out, '404.html'), '<!doctype html><html lang="en"><meta charset="utf-8"><title>Page not found</title><h1>Page not found</h1><a href="/">Return to PataFix</a></html>\n');
const headers = ['/', '/platform-console'].map(path => `${path}\n  Cache-Control: no-cache\n`).join('')
  + '/service-worker.js\n  Cache-Control: no-cache\n'
  + '/manifest.webmanifest\n  Content-Type: application/manifest+json\n';
await writeFile(join(out, '_headers'), headers);
console.log(`Cloudflare Pages output: ${out}`);
