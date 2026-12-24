import { readFileSync, mkdirSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';
import { createHash } from 'node:crypto';
import assert from 'node:assert/strict';
import { build } from 'esbuild';

const text = path => readFileSync(path, 'utf8');
const hash = content => createHash('sha256').update(content).digest('hex');
const lock = JSON.parse(text('package-lock.json')).packages;
const tables = 'node_modules/htmlparser2/node_modules/entities/dist/esm';
assert.equal(process.version, 'v22.24.0');
// Decode immutable entity data once during generation. The provider starts
// without browser globals and should not have to parse Base64 on every launch.
const dataModules = new Map();
for (const [format, expected] of [
  ['html', '87a45d0860ca0a779f51d677c26eead435a98990d8df16b8f1b6bfc167acba6f'],
  ['xml', '77ee4bd19e1f47fe1a1cc0b323ac8fcf17e64ba264742d66d285749a75af6109'],
]) {
  const file = resolve(tables, 'generated/decode-data-' + format + '.js');
  const input = text(file);
  assert.equal(hash(input), expected);
  const b64 = input.match(/decodeBase64\("([A-Za-z0-9+/=]+)"\)/)[1];
  const bytes = Buffer.from(b64, 'base64');
  assert.equal(bytes.length % 2, 0);
  const words = Array.from({ length: bytes.length / 2 }, (_, i) => bytes.readUInt16LE(i * 2));
  const roundTrip = Buffer.alloc(bytes.length);
  words.forEach((word, i) => roundTrip.writeUInt16LE(word, i * 2));
  assert.equal(roundTrip.toString('base64'), b64);
  dataModules.set(file, 'export const ' + format + 'DecodeTree = new Uint16Array(' +
    JSON.stringify(words) + ');');
}
const result = await build({
  entryPoints: ['entry.cjs'], outfile: 'cheerio.bundle.js', bundle: true, write: false,
  platform: 'browser', format: 'cjs', target: 'es2020', charset: 'ascii', minify: true,
  alias: { domutils: './domutils-adapter.mjs' },
  define: { Buffer: 'undefined' }, legalComments: 'external', metafile: true,
  plugins: [{
    name: 'standalone-entity-data',
    setup(b) {
      b.onLoad({ filter: /[\\/]generated[\\/]decode-data-(html|xml)\.js$/ }, ({ path }) => {
        if (!dataModules.has(path)) return;
        return { contents: dataModules.get(path), loader: 'js' };
      });
    },
  }],
});
const info = result.metafile.outputs['cheerio.bundle.js'];
assert.deepEqual(info.imports, []);
assert.equal(result.outputFiles.length, 1, 'Inspect extra outputs for third-party notices');
const bundle = result.outputFiles[0].text;
assert(!/\b(?:Buffer|process|require|fetch|import|XMLHttpRequest|WebSocket|WebTransport|EventSource|window|TextDecoder|TextEncoder|atob|btoa|eval|Function|globalThis)\b/.test(bundle));
assert(!bundle.includes('\x00'));
const embedded = new Set();
for (const [file, input] of Object.entries(result.metafile.inputs)) {
  // esbuild lowers class fields to an inline helper for ES2020. Its synthetic
  // input has no source specifier. The output must still have zero imports.
  for (const item of input.imports.filter(i => i.external)) {
    assert.deepEqual(item, { path: '<runtime>', kind: 'import-statement', external: true },
      'External import in ' + file);
  }
  if (file === 'entry.cjs' || file === 'domutils-adapter.mjs') continue;
  const key = file.match(/^(.*node_modules\/(?:@[^/]+\/)?[^/]+)\//)?.[1];
  assert(key && lock[key], 'Unexpected bundle source ' + file);
  if (info.inputs[file]?.bytesInOutput) embedded.add(key);
}
const root = 'node_modules/cheerio';
assert(embedded.has(root));
for (const name of ['undici', 'parse5-parser-stream', 'encoding-sniffer', 'whatwg-mimetype']) {
  assert(!embedded.has('node_modules/' + name), 'Node entry point reached');
}
mkdirSync('dist', {recursive: true});
writeFileSync('dist/cheerio.bundle.js', bundle);
console.log('cheerio.bundle.js', bundle.length, hash(bundle));
writeFileSync('dist/cheerio-MIT.txt', readFileSync(join(root, 'LICENSE')));
const notices = ['Third-party components in cheerio.bundle.js'];
const report = [];
for (const key of [...embedded].sort()) {
  const { name, version, license } = JSON.parse(text(join(key, 'package.json')));
  assert.equal(version, lock[key].version);
  assert.equal(license, lock[key].license);
  report.push({ name, version, license, path: key });
  if (key === root) continue;
  const notice = key === 'node_modules/boolbase' && version === '1.0.0' && license === 'ISC'
    ? text('boolbase-ISC.txt') : text(join(key, 'LICENSE'));
  assert(notice.trim().length > 300);
  notices.push(name + ' ' + version + ' (' + license + ')\n\n' + notice.replace(/^[ \t]+$/gm, '').trimEnd());
}
writeFileSync('dist/cheerio-dependencies.txt', notices.join('\n\n' + '-'.repeat(72) + '\n\n') + '\n');
writeFileSync('embedded.json', JSON.stringify(report, null, 2) + '\n');
