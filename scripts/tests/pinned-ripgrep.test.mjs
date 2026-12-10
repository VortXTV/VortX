import assert from 'node:assert/strict';
import { execFileSync, spawnSync } from 'node:child_process';
import { mkdtempSync, mkdirSync, readdirSync, readFileSync, writeFileSync, existsSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';

// Contract scripts need ripgrep. Homebrew no longer builds bottles for Intel macOS runners, so
// `brew install ripgrep` there compiles ripgrep, Rust and their dependencies from source and the
// job times out before its first check. CI installs the official release binary instead: one exact
// version, admitted only when its SHA-256 matches the pin.
const root = new URL('../../', import.meta.url);
const read = path => readFileSync(new URL(path, root), 'utf8');
const SCRIPT = 'scripts/install-pinned-ripgrep.sh';
const VERSION = '15.2.0';
const PINS = {
  'x86_64-apple-darwin': 'af7825fcc69a2afc7a7aea55fc9af90e26421d8f20fe59df32e233c0b8a231c1',
  'aarch64-apple-darwin': '3750b2e93f37e0c692657da574d7019a101c0084da05a790c83fd335bad973e4',
};
const workflowDir = new URL('.github/workflows/', root);
const workflows = Object.fromEntries(readdirSync(workflowDir).filter(name => /\.ya?ml$/.test(name))
  .map(name => [name, readFileSync(new URL(name, workflowDir), 'utf8')]));
const code = text => text.split('\n').filter(line => !/^\s*#/.test(line)).join('\n');

function assertPinnedInstall(files = workflows, script = read(SCRIPT)) {
  for (const [name, text] of Object.entries(files)) {
    assert.doesNotMatch(code(text), /brew\s+(install|upgrade|reinstall)\b[^\n]*\bripgrep\b/,
      `${name}: ripgrep must come from the pinned release, not a moving Homebrew formula`);
  }
  const contracts = code(files['source-contracts.yml']);
  const installs = contracts.match(/^\s+run: bash scripts\/install-pinned-ripgrep\.sh$/gm) ?? [];
  assert.equal(installs.length, 2, 'source-contracts.yml: both Apple jobs install the pinned ripgrep');
  const body = code(script);
  assert.match(body, /^set -euo pipefail$/m, 'the installer must stop on the first error');
  assert.match(body, new RegExp(`^RIPGREP_VERSION="${VERSION.replaceAll('.', '\\.')}"$`, 'm'), 'one exact version');
  for (const [target, digest] of Object.entries(PINS)) {
    assert(body.includes(`target="${target}"`) && body.includes(`sha256="${digest}"`),
      `the installer pins ${target} to its release digest`);
  }
  assert.equal((body.match(/sha256="[0-9a-f]{64}"/g) ?? []).length, Object.keys(PINS).length,
    'no digest beyond the reviewed pins');
  const verify = body.indexOf('shasum -a 256 -c');
  const extract = body.indexOf('tar -xzf');
  assert(verify > 0 && extract > verify, 'the archive is verified before it is extracted');
  assert(body.indexOf('GITHUB_PATH') > extract, 'the binary reaches PATH only after verification');
  assert.doesNotMatch(body, /\|\|\s*true|set \+e/, 'no step may ignore a failure');
}

test('CI installs ripgrep from a pinned, verified release', () => {
  assertPinnedInstall();
});

test('the contract rejects every way back to an unpinned or unverified ripgrep', () => {
  const script = read(SCRIPT);
  const withWorkflow = (name, before, after) => {
    const changed = { ...workflows, [name]: workflows[name].replace(before, after) };
    assert(changed[name] !== workflows[name], `${name}: mutation must alter the workflow`);
    return changed;
  };
  const withScript = (before, after) => {
    const changed = script.replace(before, after);
    assert(changed !== script, `mutation must alter the installer (${before})`);
    return changed;
  };
  assert.throws(() => assertPinnedInstall(withWorkflow('source-contracts.yml',
    'run: bash scripts/install-pinned-ripgrep.sh', 'run: HOMEBREW_NO_AUTO_UPDATE=1 brew install ripgrep')), 'brew');
  assert.throws(() => assertPinnedInstall(withWorkflow('desktop.yml', /^jobs:\n/m,
    'jobs:\n  tools:\n    runs-on: macos-26-intel\n    steps:\n      - run: brew install jq ripgrep\n')), 'brew elsewhere');
  assert.throws(() => assertPinnedInstall(workflows, withScript(PINS['x86_64-apple-darwin'], '0'.repeat(64))), 'digest');
  assert.throws(() => assertPinnedInstall(workflows, withScript(`RIPGREP_VERSION="${VERSION}"`, 'RIPGREP_VERSION="16.0.0"')), 'version');
  assert.throws(() => assertPinnedInstall(workflows, withScript(/^shasum -a 256 -c[^\n]*\n/m, '')), 'no verification');
  assert.throws(() => assertPinnedInstall(workflows,
    withScript(/^(shasum -a 256 -c[^\n]*)\n/m, '$1 || true\n')), 'ignored verification');
  assert.throws(() => assertPinnedInstall(workflows, withScript('set -euo pipefail', 'set -uo pipefail')), 'errexit');
});

test('an archive that does not match the pin is refused and never reaches PATH', { skip: process.platform !== 'darwin' }, () => {
  const work = mkdtempSync(join(tmpdir(), 'pinned-ripgrep-'));
  const arch = execFileSync('uname', ['-m'], { encoding: 'utf8' }).trim();
  const target = arch === 'arm64' ? 'aarch64-apple-darwin' : 'x86_64-apple-darwin';
  const name = `ripgrep-${VERSION}-${target}`;
  // A stand-in release: the right name and layout, the wrong bytes.
  mkdirSync(join(work, 'release', VERSION), { recursive: true });
  mkdirSync(join(work, 'payload', name), { recursive: true });
  writeFileSync(join(work, 'payload', name, 'rg'), '#!/bin/sh\necho planted\n', { mode: 0o755 });
  execFileSync('tar', ['-czf', join(work, 'release', VERSION, `${name}.tar.gz`), '-C', join(work, 'payload'), name]);
  mkdirSync(join(work, 'runner'));
  const pathFile = join(work, 'github-path');
  writeFileSync(pathFile, '');
  const run = spawnSync('bash', [new URL(SCRIPT, root).pathname], {
    encoding: 'utf8',
    env: { ...process.env, RUNNER_TEMP: join(work, 'runner'), GITHUB_PATH: pathFile,
      RIPGREP_RELEASE_BASE_URL: `file://${join(work, 'release')}` },
  });
  assert.notEqual(run.status, 0, `a mismatched archive must fail the install\n${run.stdout}\n${run.stderr}`);
  assert.equal(readFileSync(pathFile, 'utf8'), '', 'nothing may be added to PATH');
  const extracted = readdirSync(join(work, 'runner'), { recursive: true }).filter(entry => String(entry).endsWith('/rg'));
  assert.deepEqual(extracted, [], 'the planted binary must not be extracted');
  assert(!existsSync(join(work, 'runner', name)), 'no extraction directory at the runner temp root');
});
