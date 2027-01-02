import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, writeFileSync, rmSync, mkdirSync, existsSync, symlinkSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { test } from 'node:test';

const workflow = readFileSync(new URL('../../.github/workflows/release-tvos.yml', import.meta.url), 'utf8');
const repoRoot = fileURLToPath(new URL('../..', import.meta.url));
const androidWorkflow = readFileSync(new URL('../../.github/workflows/android-release.yml', import.meta.url), 'utf8');
const beta13 = 'v0.5.6-beta.13', beta13Candidate = beta13 + '-candidate.1';
const source = '844782d29a93ae51991bfadc639d50bc3619d40b', code = 'a'.repeat(40), tag = 'v0.5.0-beta.1';
const normalNative = 'a3664c3cbea4d76655b3a3524178fcad5f6e7cdb';
const beta058FirstNative = '4ad78b652dfa09bc2c4c0f3d6f6cb6bc6e4d87ac';
// Keep a separate desktop pin so a mobile change cannot advance the Tauri server implicitly.
const desktopNative = 'a3664c3cbea4d76655b3a3524178fcad5f6e7cdb';
const priorDesktopServer = 'e398eb352b9396ae02e86557a9edd191d51065e9';
const previousDesktopNative = '7b79b45d62dd06716661ff196a845e76330a140f';
const historicalNative = '0c201563c6aa54eeb0545b55ad01582c0c3bcae3';
const beta1RecordedNative = '7e3e68be5bf2b11c65d158c1823be94bd1608d1b';
const playerDigest = '737073f587b4d78c0436d3dc08c40bfab72b26e3d3a3ac3eab11a7a3a1c288d1'; // immutable historical checkout only
const normalPlayerDigest = 'f4e4fcc25a61997ee4e74a7ad155d46192f4d86d7953ce1a352da796b8765672';
const normalPlayerURL = 'https://github.com/VortXTV/VortX/releases/download/vendor-mpvkit-dvfel-ffmpeg9-20261021/mpvkit-dvfel-ffmpeg-9.0.2-candidate.zip';
// Retained selection lines from each immutable workflow: Beta 1 records 7e3e68b;
// Beta 3 records 0c20156. Both authenticated recovery routes still execute 0c20156.
// Never use the executing workflow's new normal pin as historical checkout evidence.
function historicalPinBlocks(recordedNative) {
  return `      - name: Fetch vortx-core (private monorepo, pinned)
        with:
          ref: ${recordedNative}
      - name: Promote the vortx-core engine workspace + verify both engines (fail closed)
        run: |
          set -euo pipefail
          NATIVE_REVISION="$(git -C _vortx_core_src rev-parse HEAD)"
          [ "$NATIVE_REVISION" = ${recordedNative} ] || { echo "::error::native source checkout differs from reviewed pin"; exit 1; }
      - name: Fetch the MPVKit-DVFEL artifacts (pinned, sha256-verified)
        run: |
          EXPECTED="${playerDigest}"
          URL="https://github.com/VortXTV/VortX/releases/download/vendor-mpvkit-dvfel-3/mpvkit-dvfel-artifacts-http-seek-20261009.zip"
      - name: End historical pin fixture
`;
}
const recoveryCuts = [
  { source, tag, releaseId: '407572242', recordedNative: beta1RecordedNative },
  { source: 'bf4aad976aa7ad21e8d77b1b13c1d2a556b5dd39', tag: 'v0.5.0-beta.3', releaseId: '408568690', recordedNative: historicalNative },
];
function step(name, text = workflow) {
  const start = text.indexOf(`      - name: ${name}\n`);
  assert(start >= 0, name);
  const end = text.indexOf('\n      - ', start + 1);
  return text.slice(start, end < 0 ? undefined : end);
}
function script(name, text = workflow) {
  return step(name, text).split('        run: |\n')[1].split('\n').map(line => line.replace(/^          /, '')).join('\n');
}
function fixture(fn) {
  const dir = mkdtempSync(join(tmpdir(), 'vortx-source-recovery-'));
  try { return fn(dir); } finally { rmSync(dir, { recursive: true, force: true }); }
}
function admission(overrides = {}, mutations = {}, workflowText = workflow, cut = recoveryCuts[0]) {
  return fixture(dir => {
    mkdirSync(join(dir, '.github/workflows'), { recursive: true });
    writeFileSync(join(dir, '.github/workflows/release-tvos.yml'), workflowText);
    const records = {
      main: code, comparison: { status: 'ahead', merge_base_commit: { sha: cut.source } },
      tag: { object: { type: 'tag', sha: 'b'.repeat(40) } }, peel: { object: { type: 'commit', sha: cut.source } },
      release: { id: Number(cut.releaseId), tag_name: cut.tag, draft: true, prerelease: false, body: '<!-- vortx-channel: latest-beta -->' },
      ...mutations
    };
    for (const [key, value] of Object.entries(records)) writeFileSync(join(dir, `${key}.json`), JSON.stringify(value));
    const output = join(dir, 'outputs');
    const result = spawnSync('bash', ['-c', `
gh() {
  case "\${*: -1}" in
    */git/ref/heads/main) jq -r . "$RUNNER_TEMP/main.json" ;;
    */compare/*) command cat "$RUNNER_TEMP/comparison.json" ;;
    */git/ref/tags/*) command cat "$RUNNER_TEMP/tag.json" ;;
    */git/tags/*) command cat "$RUNNER_TEMP/peel.json" ;;
    */releases/${cut.releaseId}) command cat "$RUNNER_TEMP/release.json" ;;
    *) return 88 ;;
  esac
}
${script('Validate immutable Beta 1 source recovery', workflowText)}`], { cwd: dir, encoding: 'utf8', env: { ...process.env,
      RUNNER_TEMP: dir, GH_REPO: 'VortXTV/VortX', GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REF: 'refs/heads/main', GITHUB_SHA: code,
      BUILD_SOURCE_SHA: cut.source, TAG: cut.tag, RELEASE_ID: cut.releaseId, VORTX_NATIVE_ONLY: 'true', TVOS_TEST_ONLY: 'false',
      RESUME_HANDOFF: '', MPVKIT_URL: '', MPVKIT_SHA: '', GITHUB_OUTPUT: output, ...overrides } });
    const outputs = existsSync(output) ? readFileSync(output, 'utf8') : '';
    if (result.status !== 0) assert.equal(outputs, '', 'failed admission cannot emit an accepted source or pin');
    return { ...result, outputs };
  });
}

for (const cut of recoveryCuts) test(`actual recovery admission accepts exactly ${cut.tag} on current main with immutable tag peel`, () => {
  const admit = (overrides = {}, mutations = {}, workflowText = workflow) => admission(overrides, mutations, workflowText, cut);
  const result = admit(); assert.equal(result.status, 0, result.stderr);
  assert.equal(result.outputs, `source_sha=${cut.source}\nnative_revision=${historicalNative}\n`);
  assert.equal(admit({}, { tag: { object: { type: 'commit', sha: cut.source } } }).status, 0);
  assert.equal(admit({}, { comparison: { status: 'identical', merge_base_commit: { sha: cut.source } } }).status, 0);
  for (const invalid of [
    { GITHUB_EVENT_NAME: 'push' }, { GITHUB_REF: `refs/tags/${cut.tag}` }, { GITHUB_REF: 'refs/heads/feature' },
    { GH_REPO: 'fork/VortX' }, { BUILD_SOURCE_SHA: code }, { TAG: 'v0.5.0-beta.2' }, { RELEASE_ID: String(Number(cut.releaseId) + 1) },
    { VORTX_NATIVE_ONLY: 'false' }, { TVOS_TEST_ONLY: 'true' }, { RESUME_HANDOFF: '{}' },
    { MPVKIT_URL: 'https://github.com/VortXTV/VortX/releases/download/other/player.zip' }, { MPVKIT_SHA: 'd'.repeat(64) },
    ...recoveryCuts.filter(other => other !== cut).flatMap(other => [
      { BUILD_SOURCE_SHA: other.source }, { TAG: other.tag }, { RELEASE_ID: other.releaseId },
    ])
  ]) assert.notEqual(admit(invalid).status, 0, JSON.stringify(invalid));
  for (const invalid of [
    { main: cut.source }, { comparison: { status: 'diverged', merge_base_commit: { sha: cut.source } } },
    { comparison: { status: 'ahead', merge_base_commit: { sha: code } } },
    { peel: { object: { type: 'commit', sha: code } } }, { peel: { object: { type: 'tree', sha: cut.source } } },
    { peel: { object: { type: 'tag', sha: code } } },
    ...[{ draft: false }, { id: Number(cut.releaseId) + 1 }, { tag_name: 'v0.5.0-beta.2' }, { prerelease: true }, { body: '' },
      { body: 'prefix <!-- vortx-channel: latest-beta -->' }]
      .map(change => ({ release: { id: Number(cut.releaseId), tag_name: cut.tag, draft: true, prerelease: false, body: '<!-- vortx-channel: latest-beta -->', ...change } }))
  ]) assert.notEqual(admit({}, invalid).status, 0, JSON.stringify(invalid));
  const withoutMarker = { release: { id: Number(cut.releaseId), tag_name: cut.tag, draft: true, prerelease: true, body: '' } };
  assert.equal(admit({}, withoutMarker).status === 0, cut.tag === tag, 'Beta 1 keeps its prerelease contract; Beta 3 requires Latest-beta');
  assert.equal(admit({}, { release: { id: Number(cut.releaseId), tag_name: cut.tag, draft: true, prerelease: false,
    body: 'Release notes\r\n<!-- vortx-channel: latest-beta -->\r\n' } }).status, 0);
  const player = step('Fetch the MPVKit-DVFEL artifacts (pinned, sha256-verified)');
  for (const changed of [player.replace(normalPlayerURL, normalPlayerURL.replace('/vendor-', '/vendor-unreviewed-')),
    player.replace(normalPlayerDigest, 'd'.repeat(64))]) {
    assert.notEqual(changed, player, 'negative fixture must mutate the actual current player pair');
    assert.notEqual(admit({}, {}, workflow.replace(player, changed)).status, 0);
  }
});

for (const cut of recoveryCuts) test(`recovered checkout accepts only clean exact ${cut.tag} source and pinned inputs`, () => fixture(dir => {
  mkdirSync(join(dir, '.github/workflows'), { recursive: true });
  const historicalWorkflow = historicalPinBlocks(cut.recordedNative);
  const otherCut = recoveryCuts.find(other => other.source !== cut.source);
  const verify = (head = cut.source, status = '', workflowText = historicalWorkflow, verifierWorkflow = workflow, buildSource = cut.source) => {
    writeFileSync(join(dir, '.github/workflows/release-tvos.yml'), workflowText);
    return spawnSync('bash', ['-c', `
git() {
  case "$*" in
    'rev-parse HEAD') printf '%s' "$CHECKOUT_HEAD" ;;
    'status --porcelain') printf '%s' "$CHECKOUT_STATUS" ;;
    *) return 88 ;;
  esac
}
${script('Verify immutable recovered source checkout', verifierWorkflow)}`], { cwd: dir, encoding: 'utf8', env: { ...process.env,
      BUILD_SOURCE_SHA: buildSource, CHECKOUT_HEAD: head, CHECKOUT_STATUS: status } });
  };
  assert.equal(verify().status, 0);
  assert.notEqual(verify(code).status, 0, 'wrong checkout');
  assert.notEqual(verify(cut.source, ' M app/fixture.swift').status, 0, 'dirty checkout');
  assert.notEqual(verify(code, '', historicalWorkflow, workflow, code).status, 0, 'unadmitted source cannot select a recorded profile');
  for (const changed of [
    historicalWorkflow.replace(`ref: ${cut.recordedNative}`, `ref: ${code}`),
    historicalWorkflow.replace(`ref: ${cut.recordedNative}`, `ref: ${normalNative}`),
    historicalWorkflow.replace(`ref: ${cut.recordedNative}`, `ref: ${otherCut.recordedNative}`),
    historicalWorkflow.replace(`"$NATIVE_REVISION" = ${cut.recordedNative}`, `"$NATIVE_REVISION" = ${otherCut.recordedNative}`),
    historicalWorkflow.replace(`"$NATIVE_REVISION" = ${cut.recordedNative}`, `"$NATIVE_REVISION" = ${normalNative}`),
    historicalPinBlocks(otherCut.recordedNative),
    historicalWorkflow.replace('vendor-mpvkit-dvfel-3/', 'vendor-mpvkit-dvfel-4/'),
    historicalWorkflow.replace(playerDigest, 'd'.repeat(64)),
    historicalWorkflow.replace(`ref: ${cut.recordedNative}`, '') + `\n# ref: ${cut.recordedNative}\n`,
    historicalWorkflow.replace(`          [ "$NATIVE_REVISION" = ${cut.recordedNative} ]`, '          true'),
    workflow,
  ]) assert.notEqual(verify(cut.source, '', changed).status, 0, 'wrong historical pin blocks');
  const wrongProfile = workflow.replace(`${cut.source}) RECORDED_NATIVE_PIN=${cut.recordedNative}`,
    `${cut.source}) RECORDED_NATIVE_PIN=${otherCut.recordedNative}`);
  assert.notEqual(wrongProfile, workflow, 'negative fixture must mutate the actual source-specific profile');
  assert.notEqual(verify(cut.source, '', historicalWorkflow, wrongProfile).status, 0, 'wrong-cut source profile');
}));

function selection(overrides = {}, workflowText = workflow) {
  return fixture(dir => {
    const output = join(dir, 'outputs');
    const result = spawnSync('/bin/bash', ['-c', `
git() {
  case "$*" in
    'rev-parse HEAD') printf '%s' "$CHECKOUT_HEAD" ;;
    'status --porcelain') printf '%s' "$CHECKOUT_STATUS" ;;
    *) return 88 ;;
  esac
}
${script('Select the authenticated native source revision', workflowText)}`], { cwd: dir, encoding: 'utf8', env: { ...process.env,
      GITHUB_OUTPUT: output, GITHUB_SHA: code, BUILD_SOURCE_SHA: code, CHECKOUT_HEAD: code, CHECKOUT_STATUS: '',
      NORMAL_NATIVE_REVISION: workflowText.match(/^      NORMAL_NATIVE_REVISION: (.+)$/m)?.[1] ?? '',
      RECOVERY_SOURCE: '', RECOVERY_OUTCOME: 'skipped', ADMITTED_SOURCE: '', ADMITTED_NATIVE_REVISION: '', ...overrides } });
    const outputs = existsSync(output) ? readFileSync(output, 'utf8') : '';
    if (result.status !== 0) assert.equal(outputs, '', 'failed selection must emit no revision');
    return { ...result, outputs };
  });
}

test('actual normal source selection emits only the new immutable pin and rejects ambiguous provenance', () => {
  const valid = selection();
  assert.equal(valid.status, 0, valid.stderr);
  assert.equal(valid.outputs, `revision=${normalNative}\n`);
  for (const invalid of [
    { CHECKOUT_HEAD: source }, { CHECKOUT_STATUS: ' M app/fixture.swift' }, { BUILD_SOURCE_SHA: source },
    { GITHUB_SHA: source }, { NORMAL_NATIVE_REVISION: historicalNative }, { NORMAL_NATIVE_REVISION: 'main' },
    { NORMAL_NATIVE_REVISION: '' }, { RECOVERY_OUTCOME: 'success' }, { RECOVERY_OUTCOME: '' },
    { ADMITTED_SOURCE: source }, { ADMITTED_NATIVE_REVISION: historicalNative }, { RECOVERY_SOURCE: source },
  ]) assert.notEqual(selection(invalid).status, 0, JSON.stringify(invalid));
});

for (const cut of recoveryCuts) test(`actual ${cut.tag} selection consumes only successful exact historical admission outputs`, () => {
  const admitted = admission({}, {}, workflow, cut);
  assert.equal(admitted.status, 0, admitted.stderr);
  const outputs = Object.fromEntries(admitted.outputs.trim().split('\n').map(line => line.split('=')));
  const env = { BUILD_SOURCE_SHA: cut.source, CHECKOUT_HEAD: cut.source, RECOVERY_SOURCE: cut.source,
    RECOVERY_OUTCOME: 'success', ADMITTED_SOURCE: outputs.source_sha, ADMITTED_NATIVE_REVISION: outputs.native_revision };
  const valid = selection(env);
  assert.equal(valid.status, 0, valid.stderr);
  assert.equal(valid.outputs, `revision=${historicalNative}\n`);
  for (const invalid of [
    { RECOVERY_OUTCOME: 'skipped' }, { RECOVERY_OUTCOME: 'failure' }, { RECOVERY_OUTCOME: '' },
    { RECOVERY_SOURCE: '' }, { RECOVERY_SOURCE: code }, { ADMITTED_SOURCE: '' }, { ADMITTED_SOURCE: code },
    { ADMITTED_NATIVE_REVISION: '' }, { ADMITTED_NATIVE_REVISION: normalNative }, { ADMITTED_NATIVE_REVISION: code },
    { ADMITTED_NATIVE_REVISION: 'main' }, { CHECKOUT_HEAD: code }, { CHECKOUT_STATUS: '?? untracked' },
    { BUILD_SOURCE_SHA: code },
    { BUILD_SOURCE_SHA: code, CHECKOUT_HEAD: code, RECOVERY_SOURCE: code, ADMITTED_SOURCE: code },
  ]) assert.notEqual(selection({ ...env, ...invalid }).status, 0, JSON.stringify(invalid));
  const admissionName = 'Validate immutable Beta 1 source recovery';
  const altered = workflow.replace(step(admissionName), step(admissionName).replace(`native_revision=${historicalNative}`, `native_revision=${normalNative}`));
  assert.notEqual(altered, workflow, 'negative fixture must alter the actual admission output');
  const badAdmission = admission({}, {}, altered, cut);
  assert.equal(badAdmission.status, 0);
  const badPin = Object.fromEntries(badAdmission.outputs.trim().split('\n').map(line => line.split('='))).native_revision;
  assert.notEqual(selection({ ...env, ADMITTED_NATIVE_REVISION: badPin }).status, 0, 'normal pin cannot replace the historical profile');
});

test('actual private promotion exports only the fetched commit matching authenticated selection', () => fixture(dir => {
  const body = script('Promote the vortx-core engine workspace + verify it (fail closed)');
  // Stop before filesystem promotion; execute the exact pin checks and provenance export.
  const guard = body.slice(0, body.indexOf('\nrm -rf vortx-core'));
  assert(guard.includes('VORTX_ENGINE_SOURCE_REVISION='));
  for (const selected of [normalNative, historicalNative]) {
    for (const actual of [selected, selected === normalNative ? historicalNative : normalNative, code, '', 'main']) {
      const output = join(dir, 'env');
      writeFileSync(output, '');
      const result = spawnSync('/bin/bash', ['-c', `git() { [ "$*" = '-C _vortx_core_src rev-parse HEAD^{commit}' ] || return 88; printf '%s' "$ACTUAL"; }\n${guard}`],
        { encoding: 'utf8', env: { ...process.env, GITHUB_ENV: output, EXPECTED_NATIVE_REVISION: selected, ACTUAL: actual } });
      assert.equal(result.status === 0, actual === selected, `selected=${selected}, actual=${actual}`);
      assert.equal(readFileSync(output, 'utf8'), actual === selected ? `VORTX_ENGINE_SOURCE_REVISION=${actual}\n` : '');
    }
  }
  for (const selected of ['', 'main', normalNative + '\ninjected=true']) {
    const result = spawnSync('/bin/bash', ['-c', `git() { printf '%s' "$EXPECTED_NATIVE_REVISION"; }\n${guard}`],
      { encoding: 'utf8', env: { ...process.env, GITHUB_ENV: join(dir, 'invalid'), EXPECTED_NATIVE_REVISION: selected } });
    assert.notEqual(result.status, 0);
  }
}));

const androidWorkflows = ['android.yml', 'android-release.yml'].map(name =>
  readFileSync(new URL(`../../.github/workflows/${name}`, import.meta.url), 'utf8'));
function assertNativeWiring(text = workflow, android = androidWorkflows) {
  assert.equal(text.match(/^      NORMAL_NATIVE_REVISION: (.+)$/m)?.[1], normalNative);
  const fetch = step('Fetch vortx-core (private monorepo, pinned)', text);
  assert.deepEqual(fetch.match(/^          ref: .*$/gm), ['          ref: ${{ steps.native_source.outputs.revision }}']);
  const selector = step('Select the authenticated native source revision', text);
  for (const binding of [
    'RECOVERY_SOURCE: ${{ inputs.recovery_source_commit }}', 'RECOVERY_OUTCOME: ${{ steps.recovery.outcome }}',
    'ADMITTED_SOURCE: ${{ steps.recovery.outputs.source_sha }}', 'ADMITTED_NATIVE_REVISION: ${{ steps.recovery.outputs.native_revision }}',
  ]) assert(selector.includes(`          ${binding}\n`), binding);
  assert.doesNotMatch(selector, /^        if:/m);
  const promote = step('Promote the vortx-core engine workspace + verify it (fail closed)', text);
  assert(promote.includes('EXPECTED_NATIVE_REVISION: ${{ steps.native_source.outputs.revision }}'));
  assert(promote.includes('[ "$NATIVE_REVISION" = "$EXPECTED_NATIVE_REVISION" ]'));
  assert(promote.includes('echo "VORTX_ENGINE_SOURCE_REVISION=$NATIVE_REVISION" >> "$GITHUB_ENV"'));
  const admission = step('Validate immutable Beta 1 source recovery', text);
  assert(admission.includes(`echo 'native_revision=${historicalNative}' >> "$GITHUB_OUTPUT"`));
  assert(admission.indexOf('echo "source_sha=') > admission.indexOf('then $latest != null and .prerelease == false'));
  const cache = step('Cache vortx-ffi xcframework', text);
  assert.match(cache, /^          key: .*\$\{\{ env\.VORTX_ENGINE_SOURCE_REVISION \}\}.*hashFiles/m);
  assert.doesNotMatch(cache, /restore-keys:/);
  const abi = step('Verify complete native engine ABI', text);
  assert(abi.includes('EXPECTED_NATIVE_REVISION: ${{ steps.native_source.outputs.revision }}'));
  const abiScript = script('Verify complete native engine ABI', text);
  assert(abiScript.includes('case "$EXPECTED_NATIVE_REVISION" in'));
  assert(abiScript.includes(`${normalNative})\n    ./scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework protected-recovery ;;`));
  assert(abiScript.includes(`${beta058FirstNative})\n    ./scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework owner-history ;;`));
  const rust = script('Rust nightly with rust-src (tvOS is a tier 3 target)', text);
  assert(rust.includes(`${normalNative}) toolchain=nightly-2026-12-13 ;;`));
  assert(rust.includes(`${historicalNative}) toolchain=nightly-2026-07-19 ;;`));
  assert(rust.includes('echo "NATIVE_RUST_TOOLCHAIN=$toolchain" >> "$GITHUB_ENV"'));
  assert(script('Verify native account and episode ABI against the reviewed engine', text)
    .includes('cargo "+$NATIVE_RUST_TOOLCHAIN" build --locked'));
  assert(abiScript.includes(`${historicalNative})\n    ./scripts/verify-native-engine-abi.sh apple app/Vendor/VortxEngine.xcframework resource-host ;;`));
  assert(abiScript.includes('*) echo "::error::native ABI mode has no admitted source revision"; exit 1 ;;'));
  const ordered = ['Validate immutable Beta 1 source recovery', "Preserve the workflow revision's native acceptance tool",
    'Checkout the immutable recovered app source', 'Verify immutable recovered source checkout',
    'Select the authenticated native source revision', 'Bind native acceptance tooling to workflow and source provenance',
    'Fetch vortx-core (private monorepo, pinned)', 'Promote the vortx-core engine workspace + verify it (fail closed)',
    'Cache vortx-ffi xcframework', 'Capture exact native SDK and player inputs before app compilation'];
  const offsets = ordered.map(name => text.indexOf(`      - name: ${name}\n`));
  assert(offsets.every(value => value >= 0));
  assert.deepEqual(offsets, [...offsets].sort((a, b) => a - b));
  for (const lane of android) {
    const checkout = step('Fetch vortx-core (private monorepo, pinned)', lane);
    assert.deepEqual(checkout.match(/^          ref: .*$/gm), [`          ref: ${normalNative}`]);
    const promotion = step('Promote the vortx-core workspace + record the exact private source pin', lane);
    assert(promotion.includes(`test "$vortx_sha" = "${normalNative}"`));
    assert(promotion.includes('echo "VORTX_ENGINE_SOURCE_SHA=$vortx_sha" >> "$GITHUB_ENV"'));
    assert.match(lane, /^          key: .*\$\{\{ env\.VORTX_ENGINE_SOURCE_SHA \}\}.*hashFiles/m);
  }
}

function assertDesktopNativeSource(manifest, lock) {
  const repository = 'https://github.com/VortXTV/vortx-core';
  // librqbit-dualstack-sockets and librqbit-upnp are vendored inside vortx-core from 7b79b45d6 on and resolve
  // from the same pin.
  const expected = ['librqbit', 'librqbit-dualstack-sockets', 'librqbit-upnp', 'vortx-archive', 'vortx-nntp', 'vortx-nzb',
    'vortx-streaming-server'];
  assert.match(desktopNative, /^[0-9a-f]{40}$/, 'Desktop engine source must be a full immutable SHA');
  const dependencies = manifest.match(/^vortx-streaming-server = .+\r?$/gm) ?? [];
  assert.equal(dependencies.length, 1, 'Desktop must declare one engine dependency');
  const dependency = dependencies[0].match(/^vortx-streaming-server = \{ git = "([^"]+)", rev = "([0-9a-f]{40})" \}\r?$/);
  assert.ok(dependency, 'Desktop engine dependency must retain its explicit Git repository/full revision');
  assert.equal(dependency[1], repository, 'Desktop engine repository changed');
  assert.equal(dependency[2], desktopNative, 'Desktop engine revision differs from its separately reviewed pin');
  const expectedSource = 'git+' + repository + '?rev=' + desktopNative + '#' + desktopNative;
  const observed = [];
  for (const block of lock.split(/^\[\[package\]\]\r?$/m)) {
    const names = [...block.matchAll(/^name = "([^"]+)"\r?$/gm)];
    const sources = [...block.matchAll(/^source = "([^"]+)"\r?$/gm)];
    const name = names[0]?.[1];
    if (!expected.includes(name) && !name?.startsWith('vortx-') && !/vortx-core/i.test(block)) continue;
    assert.equal(names.length, 1, 'Engine lock record must have one package identity');
    assert(expected.includes(name), 'Unexpected private engine package: ' + name);
    assert.equal(sources.length, 1, 'Engine lock record must have one Git source: ' + name);
    assert.equal(sources[0][1], expectedSource, 'Engine lock repository/query/resolved commit differs: ' + name);
    observed.push(name);
  }
  assert.deepEqual(observed.sort(), [...expected].sort(),
    'Desktop engine lock roster must contain exactly the seven reviewed packages');
}

test('Desktop manifest and all engine lock records retain their separately reviewed source', () => {
  assertDesktopNativeSource(
    readFileSync(new URL('../../desktop/src-tauri/Cargo.toml', import.meta.url), 'utf8'),
    readFileSync(new URL('../../desktop/src-tauri/Cargo.lock', import.meta.url), 'utf8'));
});

test('Desktop engine source invariant rejects actual pure pin and lock mutations', () => {
  const repository = 'https://github.com/VortXTV/vortx-core';
  const manifest = '[dependencies]\nvortx-streaming-server = { git = "' + repository + '", rev = "' + desktopNative + '" }\n';
  const record = name => '[[package]]\nname = "' + name + '"\nversion = "0.0.1"\nsource = "git+' +
    repository + '?rev=' + desktopNative + '#' + desktopNative + '"\n\n';
  const blocks = ['librqbit', 'librqbit-dualstack-sockets', 'librqbit-upnp', 'vortx-archive', 'vortx-nntp', 'vortx-nzb',
    'vortx-streaming-server'].map(record);
  const lock = 'version = 4\n\n' + blocks.join('');
  const oldPin = '39bc4e7e6d34be71e3bb6d4f6407f49a182b89b9';
  const sourceLine = 'source = "git+' + repository + '?rev=' + desktopNative + '#' + desktopNative + '"';
  assertDesktopNativeSource(manifest, lock);
  const mutations = [
    ['old manifest pin', manifest.replace(desktopNative, oldPin), lock],
    ['short manifest pin', manifest.replace(desktopNative, desktopNative.slice(0, 7)), lock],
    ['previous desktop server', manifest.replaceAll(desktopNative, priorDesktopServer), lock.replaceAll(desktopNative, priorDesktopServer)],
    ['superseded desktop revision', manifest.replaceAll(desktopNative, previousDesktopNative), lock.replaceAll(desktopNative, previousDesktopNative)],
    ['wrong manifest repository', manifest.replace(repository, 'https://github.com/Other/vortx-core'), lock],
    ['duplicate manifest dependency', manifest + manifest.split('\n')[1] + '\n', lock],
    ['old query revision', manifest, lock.replace('?rev=' + desktopNative, '?rev=' + oldPin)],
    ['old resolved commit', manifest, lock.replace('#' + desktopNative, '#' + oldPin)],
    ['short query revision', manifest, lock.replace('?rev=' + desktopNative, '?rev=' + desktopNative.slice(0, 7))],
    ['wrong lock repository', manifest, lock.replace(repository, repository + '-other')],
    ['missing private package', manifest, lock.replace(blocks[0], '')],
    ['duplicate private package', manifest, lock + blocks[0]],
    ['registry rqbit beside the reviewed Git package', manifest, lock + '[[package]]\nname = "librqbit"\nversion = "8.1.1"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n'],
    ['registry rqbit replacing the reviewed Git package', manifest, lock.replace(blocks[0], '[[package]]\nname = "librqbit"\nversion = "8.1.1"\nsource = "registry+https://github.com/rust-lang/crates.io-index"\n')],
    ['unexpected private package', manifest, lock + record('vortx-extra')],
    ['unexpected differently named engine package', manifest, lock + record('unexpected-private-engine')],
    ['duplicate source field', manifest, lock.replace(sourceLine, sourceLine + '\n' + sourceLine)],
    ['duplicate identity field', manifest, lock.replace('name = "vortx-archive"', 'name = "vortx-archive"\nname = "vortx-archive"')],
  ];
  for (const [name, changedManifest, changedLock] of mutations) {
    assert(changedManifest !== manifest || changedLock !== lock, name + ': mutation must alter its input');
    assert.throws(() => assertDesktopNativeSource(changedManifest, changedLock), name);
  }
});

test('normal and historical native selection wiring rejects scoped workflow mutations', () => {
  assertNativeWiring();
  const mutations = [
    ['Fetch vortx-core (private monorepo, pinned)', '${{ steps.native_source.outputs.revision }}', normalNative],
    ['Select the authenticated native source revision', '${{ steps.recovery.outputs.native_revision }}', '${{ inputs.recovery_source_commit }}'],
    ['Promote the vortx-core engine workspace + verify it (fail closed)', '${{ steps.native_source.outputs.revision }}', historicalNative],
    ['Promote the vortx-core engine workspace + verify it (fail closed)', '[ "$NATIVE_REVISION" = "$EXPECTED_NATIVE_REVISION" ]', 'true'],
    ['Validate immutable Beta 1 source recovery', `native_revision=${historicalNative}`, `native_revision=${normalNative}`],
    ['Cache vortx-ffi xcframework', '${{ env.VORTX_ENGINE_SOURCE_REVISION }}', 'unbound'],
    ['Rust nightly with rust-src (tvOS is a tier 3 target)', 'nightly-2026-12-13', 'nightly-2026-07-19'],
    ['Verify complete native engine ABI', 'VortxEngine.xcframework protected-recovery ;;', 'VortxEngine.xcframework owner-history ;;'],
    ['Verify complete native engine ABI', 'VortxEngine.xcframework owner-history ;;', 'VortxEngine.xcframework resource-host ;;'],
    ['Verify complete native engine ABI', '${{ steps.native_source.outputs.revision }}', '${{ inputs.recovery_source_commit }}'],
  ];
  for (const [name, before, after] of mutations) {
    const original = step(name), changed = original.replace(before, after);
    assert.notEqual(changed, original, name);
    assert.throws(() => assertNativeWiring(workflow.replace(original, changed)), name);
  }
  const wrongNormal = workflow.replace(`NORMAL_NATIVE_REVISION: ${normalNative}`, `NORMAL_NATIVE_REVISION: ${historicalNative}`);
  assert.throws(() => assertNativeWiring(wrongNormal));
  assert.notEqual(selection({}, wrongNormal).status, 0);
  for (let index = 0; index < androidWorkflows.length; index++) {
    for (const [before, after] of [[`ref: ${normalNative}`, `ref: ${historicalNative}`],
      [`test "$vortx_sha" = "${normalNative}"`, 'true'], ['${{ env.VORTX_ENGINE_SOURCE_SHA }}', 'unbound']]) {
      const changed = [...androidWorkflows];
      changed[index] = changed[index].replace(before, after);
      assert.notEqual(changed[index], androidWorkflows[index]);
      assert.throws(() => assertNativeWiring(workflow, changed));
    }
  }
});

test('five Apple parts only for an incremental Beta 5 or a default full integration rehearsal', () => {
  const build = workflow.split('  build-tvos:\n')[1].split('  assemble-apple:\n')[0];
  const matrix = build.split('        apple_job: >-\n')[1].split('\n    if:')[0].trim().replace(/\s+/g, ' ');
  assert.equal(matrix, "${{ fromJSON(github.event_name == 'workflow_dispatch' && " +
    "((github.ref == 'refs/tags/v0.5.8-beta.5' && inputs.prerelease_id != '') || " +
    "(github.ref == 'refs/heads/beta-native-engine-integration-20261008' && inputs.prerelease_id == '' && " +
    "inputs.native_only == true && inputs.tvos_test_only != true && inputs.apple_only != true && " +
    "inputs.publish_release != true && inputs.publish_existing_055 != true && inputs.release_tag == '' && " +
    "inputs.recovery_source_commit == '' && inputs.resume_handoff == '' && inputs.release_id == '' && " +
    "inputs.altstore_note == '' && inputs.mpvkit_artifacts_url == '' && inputs.mpvkit_artifacts_sha256 == '')) && " +
    "'[\"build-tvos\",\"ios-device\",\"macos-device\",\"tvos-simulator\",\"ios-simulator\"]' || '[\"build-tvos\"]') }}");
  assert.match(build, /^    name: \$\{\{ matrix\.apple_job \}\}$/m);
  assert.match(build, /^    timeout-minutes: \$\{\{ matrix\.apple_job == 'build-tvos' && 360 \|\| 240 \}\}$/m);
  const smoke = step('Smoke-test tvOS launch in a simulator (fail closed)');
  const ios = step('Gate iOS-simulator link + dSYM (fail closed)');
  assert.match(smoke, /^        if: strategy\.job-total == 1 \|\| matrix\.apple_job == 'tvos-simulator'$/m);
  assert.match(ios, /^        if: inputs\.tvos_test_only != true && \(strategy\.job-total == 1 \|\| matrix\.apple_job == 'ios-simulator'\)$/m);
  for (const gate of [smoke, ios]) assert.match(gate, /^        timeout-minutes: 120$/m);
  for (const name of ['Build tvOS (Full)', 'Build tvOS (Lite)', 'Save verified native SDK component before unrelated later gates',
    'Save cargo dependency cache (release tags only)', 'Upload the immutable feed handoff']) {
    assert.match(step(name), /^        if: .*matrix\.apple_job == 'build-tvos'$/m, name);
  }
  for (const name of ['Retain app dSYMs to the private symbols vault (guarded)', 'Upload the immutable app handoff']) {
    assert.match(step(name), /^        if: .*strategy\.job-total == 1$/m, name);
  }
  for (const name of ['Build iOS', 'Build macOS', 'Final-sign macOS before native app acceptance']) {
    const role = name === 'Build iOS' ? 'ios-device' : 'macos-device';
    assert(step(name).includes("if: inputs.tvos_test_only != true && (strategy.job-total == 1 || matrix.apple_job == '" + role + "')"));
  }
  for (const name of ['Package the IPAs', 'Verify exact native app selection and linked inputs',
    'Verify packaged Apple Aether linkage', 'Audit bundle symlinks (fail closed)']) {
    assert.match(step(name), /^        if: .*\(matrix\.apple_job == 'build-tvos' \|\| matrix\.apple_job == 'ios-device' \|\| matrix\.apple_job == 'macos-device'\)$/m, name);
  }
  const assembler = workflow.split('  assemble-apple:\n')[1].split('  attach-release:\n')[0];
  assert.match(assembler, /^    needs: build-tvos\n    if: needs\.build-tvos.outputs\.split == 'true'$/m);
  assert.match(assembler, /^    permissions:\n      contents: read\n      actions: read$/m);
  assert.doesNotMatch(assembler, /secrets\.|environment:|: write|always\(\)/);
  assert.match(assembler, /^        run: python3 -B scripts\/verify_prerelease_build.py assemble-apple$/m);
  assert.match(assembler, /^          name: VortX-tvOS-ci$/m);
  assert.match(step('Upload verified Apple part'), /apple-part\/\*/);
  const attach = workflow.split('  attach-release:\n')[1];
  assert.match(attach, /^    needs: \[build-tvos\]$/m);
  assert.match(attach, /^    timeout-minutes: 35$/m);
});

test('native app acceptance checks exactly the products built on each Apple runner', () => {
  for (const [role, split, testOnly, expected] of [
    ['build-tvos', false, true, ['tvos']],
    ['build-tvos', false, false, ['tvos', 'tvos-lite', 'ios', 'macos']],
    ['build-tvos', true, false, ['tvos', 'tvos-lite']],
    ['ios-device', true, false, ['ios']],
    ['macos-device', true, false, ['macos']],
  ]) {
    const run = spawnSync('/bin/bash', ['-c', 'python3() { printf "%s\\n" "$*"; }\n' +
      script('Verify exact native app selection and linked inputs')], { encoding: 'utf8', env: {
      NATIVE_PACKAGE_VERIFIER_DIR: '/reviewed verifier', APPLE_JOB: role,
      VORTX_APPLE_SPLIT: String(split), TVOS_TEST_ONLY: String(testOnly),
    } });
    assert.equal(run.status, 0, run.stderr);
    assert.deepEqual(run.stdout.trim().split('\n').map(line => line.match(/--receipt out\/native-(.+)\.json$/)?.[1]), expected);
  }
});

test('signing precedes first native app acceptance and packaging contains no signing mutation', () => fixture(dir => {
  const signing = 'Final-sign macOS before native app acceptance', acceptance = 'Verify exact native app selection and linked inputs';
  assert(workflow.indexOf(`- name: ${signing}`) < workflow.indexOf(`- name: ${acceptance}`));
  const packaging = step('Package the IPAs');
  assert.doesNotMatch(packaging, /codesign.*(?:--force|--sign|--remove-signature)/);
  assert.match(packaging, /codesign --verify --deep --strict/);
  assert.match(packaging, /verify-archive --app-receipt out\/native-macos.json/);
  const result = spawnSync('/bin/bash', ['-c', `
codesign() { printf 'codesign:%s\\n' "$*"; }
${script(signing)}
python3() { printf 'accept:%s\\n' "$*"; }
${script(acceptance)}`], { encoding: 'utf8', cwd: repoRoot, env: { ...process.env, TVOS_TEST_ONLY: 'false', NATIVE_PACKAGE_VERIFIER_DIR: '/reviewed verifier',
    APPLE_JOB: 'build-tvos', VORTX_APPLE_SPLIT: 'false',
    GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REF: 'refs/heads/main', AETHER_RELEASE_MODE: 'unprotected',
    RELEASE_TAG: '', RECOVERY_SOURCE: '' } });
  assert.equal(result.status, 0, result.stderr);
  assert.match(result.stdout, /^codesign:--force --deep --sign - .*VortX.app\ncodesign:--verify --deep --strict .*VortX.app\naccept:/);
  assert(result.stdout.includes('--receipt out/native-macos.json'));
  assert.equal((workflow.match(/codesign --force --deep --sign -/g) ?? []).length, 1);
  // The signing proof follows the resolve step's mode (the verifier's PACKAGES_BY_REF), never a ref list
  // of its own: a protected dispatch signs through the verifier whatever its ref. Without the protected mode,
  // the step asks the verifier's release_build_mode itself (the real one, run from the repository root) and
  // signs ad hoc only when that is unprotected too; a historical recovery cut skips the resolve by design.
  assert.match(step(signing), /^          AETHER_RELEASE_MODE: \$\{\{ steps\.aether_release\.outputs\.mode \}\}$/m);
  assert.doesNotMatch(step(signing), /refs\/tags\//);
  const sign = (overrides) => spawnSync('/bin/bash', ['-c', `
codesign() { printf 'codesign:%s\\n' "$*"; }
python3() { if [ "$1" = -B ]; then command python3 "$@"; else printf '%s\\n' "$@"; fi; }
${script(signing)}`], { encoding: 'utf8', cwd: repoRoot, env: { ...process.env, GITHUB_EVENT_NAME: 'workflow_dispatch',
      AETHER_RELEASE_PACKAGES: '/fixture packages', AETHER_RELEASE_LOCK: '/fixture lock',
      AETHER_RELEASE_EVIDENCE: '/fixture evidence', AETHER_MACOS_SIGNING_PROOF: '/private proof/receipt.json',
      RELEASE_TAG: '', RECOVERY_SOURCE: '', ...overrides } });
  for (const candidateTag of ['v0.5.6-beta.12-candidate.3', beta13Candidate, 'v0.5.8-beta.1-candidate.1', 'v9.9.9-beta.1-candidate.1']) {
    const candidate = sign({ GITHUB_REF: 'refs/tags/' + candidateTag, AETHER_RELEASE_MODE: 'protected' });
    assert.equal(candidate.status, 0, candidate.stderr);
    assert.deepEqual(candidate.stdout.trimEnd().split('\n'), ['scripts/verify-protected-apple-aether.py',
      '--sign-macos', '--key', 'macos', '--packages', '/fixture packages', '--lock', '/fixture lock',
      '--resolution-receipt', '/fixture evidence/aether-resolved.json', '--app',
      'app/build/ci-mac/Build/Products/Release/VortX.app', '--derived', 'app/build/ci-mac',
      '--output', '/private proof/receipt.json']);
  }
  const adHoc = /^codesign:--force --deep --sign - app\/build\/ci-mac\/Build\/Products\/Release\/VortX\.app\ncodesign:--verify --deep --strict app\/build\/ci-mac\/Build\/Products\/Release\/VortX\.app\n$/;
  for (const overrides of [
    { GITHUB_REF: 'refs/heads/main', AETHER_RELEASE_MODE: 'unprotected' },
    { GITHUB_REF: 'refs/heads/main', AETHER_RELEASE_MODE: '' },
    { GITHUB_REF: 'refs/heads/main', AETHER_RELEASE_MODE: '', RELEASE_TAG: tag, RECOVERY_SOURCE: source },
    { GITHUB_REF: 'refs/tags/v0.5.8-beta.1-candidate.1', AETHER_RELEASE_MODE: 'protected', GITHUB_EVENT_NAME: 'release' }]) {
    const unprotected = sign(overrides);
    assert.equal(unprotected.status, 0, unprotected.stderr);
    assert.match(unprotected.stdout, adHoc, JSON.stringify(overrides));
  }
  // A protected ref whose resolve step was skipped or reported unprotected stops before any signing.
  for (const overrides of [
    { GITHUB_REF: 'refs/tags/v0.5.8-beta.1-candidate.1', AETHER_RELEASE_MODE: '' },
    { GITHUB_REF: 'refs/tags/' + beta13Candidate, AETHER_RELEASE_MODE: 'unprotected' }]) {
    const stopped = sign(overrides);
    assert.notEqual(stopped.status, 0, JSON.stringify(overrides));
    assert(stopped.stdout.includes(`::error::protected Apple Aether release ${overrides.GITHUB_REF} reached macOS signing`),
      stopped.stdout + stopped.stderr);
    assert.doesNotMatch(stopped.stdout, /codesign:/);
  }
  // A release ref with no reviewed package map fails in the verifier itself, still before signing.
  const unlisted = sign({ GITHUB_REF: 'refs/tags/v9.9.9-beta.1-candidate.1', AETHER_RELEASE_MODE: '' });
  assert.notEqual(unlisted.status, 0);
  assert.match(unlisted.stderr, /no reviewed Aether package map/);
  assert.doesNotMatch(unlisted.stdout, /codesign:/);
}));

test('Beta 13 Apple guard refuses final refs, unreviewed candidates, and all non-artifact inputs', () => fixture(dir => {
  mkdirSync(join(dir, 'out'));
  const receipt = join(dir, 'out/native-ci-dispatch.json');
  const inputs = { native_only: true, publish_release: false, publish_existing_055: false,
    tvos_test_only: false, apple_only: false, release_tag: '', recovery_source_commit: '',
    resume_handoff: '', mpvkit_artifacts_url: '', mpvkit_artifacts_sha256: '', release_id: '', altstore_note: '' };
  const run = (overrides = {}, actual = inputs) => {
    writeFileSync(receipt, JSON.stringify({ inputs: actual }));
    return spawnSync('/bin/bash', ['-c', script('Verify protected Beta 13 artifact-only dispatch')], {
      cwd: dir, encoding: 'utf8', env: { ...process.env, GITHUB_EVENT_NAME: 'workflow_dispatch',
        GITHUB_REPOSITORY: 'VortXTV/VortX', GITHUB_REF: 'refs/tags/' + beta13Candidate,
        BUILD_SOURCE_SHA: code, GITHUB_SHA: code, RELEASE_TAG: '', ...overrides }
    });
  };
  assert.equal(run().status, 0);
  assert.equal(run({ GITHUB_REF: 'refs/heads/main', GITHUB_EVENT_NAME: 'push' }).status, 0);
  for (const env of [{ GITHUB_REF: 'refs/tags/' + beta13 },
    { GITHUB_REF: 'refs/tags/' + beta13 + '-candidate.2' }, { RELEASE_TAG: beta13 },
    { GITHUB_REF: 'refs/heads/main', RELEASE_TAG: beta13Candidate }, { GITHUB_SHA: source },
    { GITHUB_REPOSITORY: 'fork/VortX' }, { GITHUB_EVENT_NAME: 'push' }]) {
    assert.notEqual(run(env).status, 0, JSON.stringify(env));
  }
  for (const [key, value] of Object.entries(inputs)) {
    const wrong = typeof value === 'boolean' ? !value : 'unexpected';
    assert.notEqual(run({}, { ...inputs, [key]: wrong }).status, 0, key);
  }
  const writeAdmission = workflow.split('  attach-release:\n')[1].split('    concurrency:')[0];
  assert(writeAdmission.includes(`github.ref != 'refs/tags/${beta13}' && inputs.release_tag != '${beta13}'`));
  assert(writeAdmission.includes(`!startsWith(github.ref, 'refs/tags/${beta13}-candidate.')`));
  assert(writeAdmission.includes(`!startsWith(inputs.release_tag, '${beta13}-candidate.')`));
}));

test('Android accepts only exact protected candidate ref/input pairs and excludes them from draft writes', () => {
  const binder = script('Bind the build to the requested release tag (fail closed)', androidWorkflow);
  const run = (tag, ref = 'refs/tags/' + tag, overrides = {}) => spawnSync('/bin/bash', ['-c', `
git() {
  case "$1" in
    check-ref-format|show-ref) return 0 ;;
    rev-parse) printf '%s\\n' "${code}" ;;
    *) return 99 ;;
  esac
}
${binder}`], { encoding: 'utf8', env: { ...process.env, GITHUB_ENV: '/dev/null',
    GITHUB_EVENT_NAME: 'workflow_dispatch', GITHUB_REPOSITORY: 'VortXTV/VortX',
    GITHUB_REF: ref, GITHUB_SHA: code, RELEASE_TAG: tag, ...overrides } });
  const previous = 'v0.5.6-beta.12-candidate.3';
  for (const tag of [beta13Candidate, previous, 'v0.5.6-beta.11-candidate.1']) {
    assert.equal(run(tag).status, 0, tag);
  }
  for (const [tag, ref, env] of [[beta13], [beta13 + '-candidate.2'],
    [previous, 'refs/tags/' + beta13Candidate], [beta13Candidate, 'refs/tags/' + previous],
    [beta13Candidate, 'refs/heads/main'], [beta13, 'refs/heads/main'],
    ['v0.5.6-beta.11', 'refs/tags/' + beta13],
    [beta13Candidate, undefined, { GITHUB_SHA: source }],
    [beta13Candidate, undefined, { GITHUB_REPOSITORY: 'fork/VortX' }],
    [beta13Candidate, undefined, { GITHUB_EVENT_NAME: 'push' }]]) {
    assert.notEqual(run(tag, ref, env).status, 0, String(tag) + ' ' + String(ref));
  }
  const attach = step('Create or append to the draft release', androidWorkflow).split('        env:')[0];
  for (const prefix of ['v0.5.6-beta.12-candidate.', beta13 + '-candidate.']) {
    assert(attach.includes(`!startsWith(github.ref, 'refs/tags/${prefix}')`));
    assert(attach.includes(`!startsWith(inputs.release_tag, '${prefix}')`));
  }
  assert(attach.includes(`github.ref != 'refs/tags/${beta13}' && inputs.release_tag != '${beta13}'`));
});

test('recovery preserves only the verifier outside the source checkout and retains native, feed and environment gates', () => {
  const preserve = workflow.indexOf('- name: Preserve the workflow revision\'s native acceptance tool');
  const checkout = workflow.indexOf('- name: Checkout the immutable recovered app source');
  assert(preserve < checkout);
  assert.match(step('Checkout the immutable recovered app source'), /ref: \$\{\{ env.BUILD_SOURCE_SHA \}\}/);
  assert.match(step('Verify immutable recovered source checkout'), /git status --porcelain/);
  assert.match(workflow, /environment: engine-ci/);
  assert.match(workflow, /environment: release-approval/);
  assertNativeWiring();
  const currentPlayer = step('Fetch the MPVKit-DVFEL artifacts (pinned, sha256-verified)');
  assert(currentPlayer.includes(`EXPECTED="${normalPlayerDigest}"`));
  assert(currentPlayer.includes(`URL="${normalPlayerURL}"`));
  assert.match(step('Build the content-addressed release feed artifact'), /--source-commit "\$BUILD_SOURCE_SHA"/);
  assert.doesNotMatch(step('Build the content-addressed release feed artifact'), /\$GITHUB_SHA/);
  assert.match(step('Bind the draft release, tag commit, and monotonic source before any write'), /TAG_SHA" = "\$BUILD_SOURCE_SHA/);
  assert.doesNotMatch(workflow, /(?:^|\n)\s*(?:export )?GITHUB_SHA=/);
});

test('verifier location is created at step runtime and exported with the exact accepted tool bytes', () => fixture(dir => {
  const jobEnvironment = workflow.match(/^    env:\n([\s\S]*?)^    steps:/m)?.[1];
  assert(jobEnvironment, 'build job environment exists');
  assert.doesNotMatch(jobEnvironment, /\b(?:runner|env|steps)\./, 'runner/step contexts are unavailable in job-level env');
  mkdirSync(join(dir, 'scripts'));
  const bytes = '# fixture verifier bytes retained without execution\n';
  writeFileSync(join(dir, 'scripts/verify-native-apple-package.py'), bytes);
  const result = spawnSync('/bin/bash', ['-c', script("Preserve the workflow revision's native acceptance tool")], {
    cwd: dir, encoding: 'utf8', env: { ...process.env, RUNNER_TEMP: dir, GITHUB_ENV: join(dir, 'environment'), GITHUB_OUTPUT: join(dir, 'outputs') }
  });
  assert.equal(result.status, 0, result.stderr);
  const exported = readFileSync(join(dir, 'environment'), 'utf8').trim();
  assert(exported.startsWith(`NATIVE_PACKAGE_VERIFIER_DIR=${dir}/native-acceptance.`));
  const verifierDirectory = exported.split('=', 2)[1];
  assert.equal(readFileSync(join(verifierDirectory, 'verify-native-apple-package.py'), 'utf8'), bytes);
  assert.equal(readFileSync(join(dir, 'outputs'), 'utf8'), `verifier_sha256=${createHash('sha256').update(bytes).digest('hex')}\n`);
  assert.match(step('Capture exact native SDK and player inputs before app compilation'),
    /python3 "\$NATIVE_PACKAGE_VERIFIER_DIR"\/verify-native-apple-package\.py snapshot/);
}));

for (const cut of recoveryCuts) test(`coordinator checks ${cut.tag} verifier against GitHub workflow bytes and exact run provenance`, () => fixture(dir => {
  mkdirSync(join(dir, 'out'));
  const verifier = 'reviewed acceptance tool bytes\n', digest = createHash('sha256').update(verifier).digest('hex');
  const receipt = { schemaVersion: 1, sourceCommit: cut.source, workflowCommit: code, verifierSha256: digest, tag: cut.tag, runId: 123, attempt: 2 };
  const identity = script('Bind the draft release, tag commit, and monotonic source before any write');
  const prefix = identity.slice(0, identity.indexOf('\njq -e --arg tag "$TAG" --arg commit'));
  const verify = (changes = {}) => {
    writeFileSync(join(dir, 'out/native-workflow-provenance.json'), JSON.stringify({ ...receipt, ...changes }));
    return spawnSync('bash', ['-c', `
gh() { printf '%s' '${JSON.stringify({ content: Buffer.from(verifier).toString('base64') })}'; }
${prefix}`], { cwd: dir, encoding: 'utf8', env: { ...process.env, RUNNER_TEMP: dir, GH_REPO: 'VortXTV/VortX', TAG: cut.tag,
      BUILD_SOURCE_SHA: cut.source, BUILD_WORKFLOW_SHA: code, BUILD_RUN_ID: '123', BUILD_ATTEMPT: '2' } });
  };
  const result = verify(); assert.equal(result.status, 0, result.stderr);
  for (const change of [{ sourceCommit: code }, { workflowCommit: cut.source }, { verifierSha256: 'd'.repeat(64) },
    { tag: 'v0.5.0-beta.2' }, { runId: 124 }, { attempt: 1 }, { schemaVersion: 2 }]) {
    assert.notEqual(verify(change).status, 0, JSON.stringify(change));
  }
}));

const sha256 = bytes => createHash('sha256').update(bytes).digest('hex');
function zip(entries) {
  const generated = spawnSync('python3', ['-c', `
import base64, io, json, sys, zipfile
archive = io.BytesIO()
with zipfile.ZipFile(archive, 'w', compression=zipfile.ZIP_STORED) as output:
    for entry in json.load(sys.stdin):
        info = zipfile.ZipInfo(entry['name'])
        info.create_system = 3
        info.external_attr = entry.get('mode', 0o100600) << 16
        output.writestr(info, base64.b64decode(entry['base64']))
sys.stdout.buffer.write(archive.getvalue())`], { input: JSON.stringify(entries.map(({ bytes, ...entry }) =>
    ({ ...entry, base64: Buffer.from(bytes).toString('base64') }))) });
  assert.equal(generated.status, 0, generated.stderr?.toString());
  return generated.stdout;
}
function handoffBytes(label = 'accepted') {
  const packages = [['tvOS', 'ipa'], ['tvOS-lite', 'ipa'], ['iOS', 'ipa'], ['macOS', 'dmg']].map(([platform, extension]) =>
    ({ name: `VortX-${platform}-${tag}-ci.${extension}`, bytes: Buffer.from(`${label} ${platform} payload`) }));
  const checksum = packages.map(file => `${sha256(file.bytes)}  ${file.name}\n`).join('');
  const manifest = { schemaVersion: 2, tag, sourceCommit: source, build: '260', releaseId: '407572242',
    assets: Object.fromEntries(packages.map(file => [file.name, { name: file.name, size: file.bytes.length, sha256: sha256(file.bytes) }])) };
  const apps = [...packages, { name: 'SHA256SUMS-ci.txt', bytes: checksum },
    { name: 'native-workflow-provenance.json', bytes: JSON.stringify({ sourceCommit: source, workflowCommit: code }) }];
  const feed = [{ name: 'source.json', bytes: '{}' }, { name: 'appcast.json', bytes: '{}' },
    { name: 'manifest.json', bytes: JSON.stringify(manifest) }, { name: 'SHA256SUMS-ci.txt', bytes: checksum }];
  return { apps, feed, appsZip: zip(apps), feedZip: zip(feed) };
}
const acceptedBytes = handoffBytes();
const uploadStep = name => ({ name, status: 'completed', conclusion: 'success',
  started_at: '2026-10-09T12:00:00Z', completed_at: '2026-10-09T12:01:00Z' });
function uploadLog(data) {
  return ['apps', 'feed'].flatMap((key, index) => {
    const artifact = data[key], second = 30 + index;
    return [
      `2026-10-09T12:00:${second}.1000000Z SHA256 digest of uploaded artifact is ${artifact.digest.slice(7)}`,
      `2026-10-09T12:00:${second}.2000000Z Artifact ${artifact.name} successfully finalized. Artifact ID ${artifact.id}`,
      `2026-10-09T12:00:${second}.3000000Z Artifact ${artifact.name} has been successfully uploaded! Final size is ${artifact.size_in_bytes} bytes. Artifact ID is ${artifact.id}`,
    ];
  }).join('\n') + '\n';
}
function downloadEvidence() {
  const run = { id: 123, run_attempt: 2, repository: { id: 1, full_name: 'VortXTV/VortX' }, head_repository: { id: 1, full_name: 'VortXTV/VortX' },
    path: '.github/workflows/release-tvos.yml', event: 'workflow_dispatch', head_sha: code, head_branch: 'main', status: 'in_progress' };
  const jobs = [{ id: 321, name: 'build-tvos', head_sha: code, run_id: 123, run_attempt: 2, status: 'completed', conclusion: 'success',
    steps: [uploadStep('Upload the immutable app handoff'), uploadStep('Upload the immutable feed handoff')] }];
  const artifact = (id, name, bytes) => ({ id, name, expired: false, size_in_bytes: bytes.length, digest: `sha256:${sha256(bytes)}`,
    created_at: '2026-10-09T12:00:30Z', workflow_run: { id: 123, head_sha: code, head_branch: 'main', repository_id: 1, head_repository_id: 1 } });
  const data = { run, jobs, apps: artifact(456, 'VortX-tvOS-ci', acceptedBytes.appsZip), feed: artifact(457, 'VortX-release-feed', acceptedBytes.feedZip),
    appsZip: acceptedBytes.appsZip, feedZip: acceptedBytes.feedZip };
  data.log = uploadLog(data);
  return data;
}
function downloadHandoff(data, before = () => {}) {
  return fixture(dir => {
    for (const key of ['run', 'jobs', 'apps', 'feed']) writeFileSync(join(dir, `${key}.json`), JSON.stringify(data[key]));
    writeFileSync(join(dir, 'apps.zip'), data.appsZip);
    writeFileSync(join(dir, 'feed.zip'), data.feedZip);
    writeFileSync(join(dir, 'build-upload.log'), data.log);
    before(dir);
    const result = spawnSync('bash', ['-c', `
gh() {
  printf '%s\\n' "$*" >> "$RUNNER_TEMP/api-calls"
  case "\${*: -1}" in
    repos/VortXTV/VortX/actions/runs/123) command cat "$RUNNER_TEMP/run.json" ;;
    repos/VortXTV/VortX/actions/runs/123/attempts/2/jobs?per_page=100) jq '[{jobs:.}]' "$RUNNER_TEMP/jobs.json" ;;
    repos/VortXTV/VortX/actions/jobs/321/logs) command cat "$RUNNER_TEMP/build-upload.log" ;;
    repos/VortXTV/VortX/actions/artifacts/456) command cat "$RUNNER_TEMP/apps.json" ;;
    repos/VortXTV/VortX/actions/artifacts/457) command cat "$RUNNER_TEMP/feed.json" ;;
    repos/VortXTV/VortX/actions/artifacts/456/zip) command cat "$RUNNER_TEMP/apps.zip" ;;
    repos/VortXTV/VortX/actions/artifacts/457/zip) command cat "$RUNNER_TEMP/feed.zip" ;;
    *) echo 'unapproved endpoint or mutation' >&2; return 88 ;;
  esac
}
${script('Download and authenticate immutable handoff archives')}
printf 'reached coordinator mutation boundary\\n' > "$RUNNER_TEMP/coordinator-writes"
`], { cwd: dir, encoding: 'utf8', env: { ...process.env, RUNNER_TEMP: dir, GH_REPO: 'VortXTV/VortX', TAG: tag,
      APPS_ID: '456', FEED_ID: '457', BUILD_RUN_ID: '123', BUILD_ATTEMPT: '2', BUILD_WORKFLOW_SHA: code, BUILD_BRANCH: 'main' } });
    return { ...result, writes: existsSync(join(dir, 'coordinator-writes')), appsExist: existsSync(join(dir, 'out')),
      feedExists: existsSync(join(dir, 'feed-artifact')), calls: readFileSync(join(dir, 'api-calls'), 'utf8'),
      payload: existsSync(join(dir, 'out', acceptedBytes.apps[0].name)) ? readFileSync(join(dir, 'out', acceptedBytes.apps[0].name)) : null,
      sentinel: existsSync(join(dir, 'sentinel')) ? readFileSync(join(dir, 'sentinel'), 'utf8') : null };
  });
}
function authenticateChangedZip(data, key, entries) {
  data[`${key}Zip`] = zip(entries);
  data[key].digest = `sha256:${sha256(data[`${key}Zip`])}`;
  data[key].size_in_bytes = data[`${key}Zip`].length;
  // Keep authenticated upload evidence coherent so archive mutations exercise
  // the actual ZIP gate instead of failing early at the separate log-proof gate.
  data.log = uploadLog(data);
}

test('exact API IDs download once and the same authenticated ZIP bytes reach the coordinator', () => {
  const result = downloadHandoff(downloadEvidence());
  assert.equal(result.status, 0, result.stderr);
  assert.equal(result.writes, true);
  assert.equal(result.feedExists, true);
  assert.deepEqual(result.payload, acceptedBytes.apps[0].bytes);
  assert.equal((result.calls.match(/artifacts\/456\/zip/g) ?? []).length, 1);
  assert.equal((result.calls.match(/artifacts\/457\/zip/g) ?? []).length, 1);
  assert.equal((result.calls.match(/jobs\/321\/logs/g) ?? []).length, 1);
  assert.doesNotMatch(result.calls, /--method|POST|PATCH|PUT|DELETE/);
  assert.match(result.stdout, /both authenticated artifact ZIPs extracted after exact digest/);
});

for (const [name, mutate] of Object.entries({
  'missing API digest': e => { delete e.apps.digest; },
  'invalid API digest': e => { e.apps.digest = 'sha256:wrong'; },
  'wrong API digest': e => { e.apps.digest = `sha256:${'d'.repeat(64)}`; },
  'altered apps ZIP bytes': e => { e.appsZip = Buffer.concat([e.appsZip, Buffer.from('changed archive')]); },
  'altered feed ZIP after valid apps ZIP': e => { e.feedZip = Buffer.concat([e.feedZip, Buffer.from('changed archive')]); },
  'self-consistent altered package and manifest ZIPs': e => {
    const changed = handoffBytes('substituted');
    const manifest = JSON.parse(changed.feed.find(file => file.name === 'manifest.json').bytes);
    assert.equal(manifest.assets[changed.apps[0].name].sha256, sha256(changed.apps[0].bytes));
    e.appsZip = changed.appsZip; e.feedZip = changed.feedZip;
  },
  'wrong latest run attempt': e => { e.run.run_attempt++; },
  'wrong build job attempt': e => { e.jobs[0].run_attempt--; },
  'previous attempt artifact timestamp': e => { e.apps.created_at = '2026-10-08T12:00:30Z'; },
  'failed uploader step': e => { e.jobs[0].steps[0].conclusion = 'failure'; },
  'wrong exact artifact ID': e => { e.apps.id++; },
  'wrong exact artifact name': e => { e.feed.name = 'other-feed'; },
  'wrong artifact run': e => { e.feed.workflow_run.id++; },
  'wrong artifact workflow SHA': e => { e.apps.workflow_run.head_sha = source; },
  'wrong artifact repository': e => { e.apps.workflow_run.repository_id++; },
  'expired archive': e => { e.apps.expired = true; },
  'no successful build': e => { e.jobs[0].conclusion = 'failure'; },
  'duplicate build evidence': e => { e.jobs.push(e.jobs[0]); },
  'archive path traversal': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, { name: '../escape', bytes: 'escape' }]); },
  'archive absolute path': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, { name: '/escape', bytes: 'escape' }]); },
  'archive backslash path': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, { name: '..\\escape', bytes: 'escape' }]); },
  'archive symlink': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, { name: 'native-link.json', bytes: '../escape', mode: 0o120777 }]); },
  'archive special file': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, { name: 'native-pipe.json', bytes: 'pipe', mode: 0o010600 }]); },
  'duplicate archive member': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps, acceptedBytes.apps[0]]); },
  'unexpected executable script': e => { authenticateChangedZip(e, 'feed', [...acceptedBytes.feed, { name: 'run.py', bytes: 'malicious code' }]); },
  'missing required package': e => { authenticateChangedZip(e, 'apps', acceptedBytes.apps.slice(1)); },
  'oversized declared member': e => {
    e.appsZip = Buffer.from(e.appsZip);
    e.appsZip.writeUInt32LE(1024 ** 3 + 1, 22);
    e.appsZip.writeUInt32LE(1024 ** 3 + 1, e.appsZip.indexOf(Buffer.from([0x50, 0x4b, 0x01, 0x02])) + 24);
    e.apps.digest = `sha256:${sha256(e.appsZip)}`;
    e.log = uploadLog(e);
  },
  'authenticated ZIP with corrupt member CRC': e => {
    e.appsZip = Buffer.from(e.appsZip);
    e.appsZip[e.appsZip.indexOf(acceptedBytes.apps[0].bytes)] ^= 1;
    e.apps.digest = `sha256:${sha256(e.appsZip)}`;
    e.log = uploadLog(e);
  },
  'excessive archive members': e => { authenticateChangedZip(e, 'apps', [...acceptedBytes.apps,
    ...Array.from({ length: 65 }, (_, index) => ({ name: `native-extra-${index}.json`, bytes: '{}' }))]); }
})) {
  test(`hard archive gate rejects ${name} before accepted handoff and coordinator writes`, () => {
    const data = downloadEvidence(); mutate(data);
    const result = downloadHandoff(data);
    assert.notEqual(result.status, 0, name);
    assert.equal(result.writes, false, name);
    assert.equal(result.appsExist, false, 'neither accepted output directory exists on failure');
    assert.equal(result.feedExists, false, 'neither accepted output directory exists on failure');
    assert.doesNotMatch(result.calls, /--method|POST|PATCH|PUT|DELETE/);
  });
}

test('hard archive gate refuses a preexisting symlink destination without changing its target', () => {
  const result = downloadHandoff(downloadEvidence(), dir => {
    writeFileSync(join(dir, 'sentinel'), 'preserved');
    symlinkSync(dir, join(dir, 'out'));
  });
  assert.notEqual(result.status, 0);
  assert.equal(result.writes, false);
  assert.equal(result.feedExists, false);
  assert.equal(result.sentinel, 'preserved');
});

test('actual Apple ABI gate binds the new server contract and both historical modes', () => fixture(dir => {
  mkdirSync(join(dir, 'scripts'), { recursive: true });
  const receipt = join(dir, 'abi-arguments');
  writeFileSync(join(dir, 'scripts/verify-native-engine-abi.sh'),
    '#!/usr/bin/env bash\nset -euo pipefail\nprintf "%s\\n" "$*" > "$ABI_ARGUMENTS"\n', { mode: 0o755 });
  for (const [revision, mode] of [[normalNative, 'protected-recovery'], [beta058FirstNative, 'owner-history'],
    [historicalNative, 'resource-host'],
    ['', null], ['main', null], ['af29b22e4c45740a1f5b6cb415b81f8430f55b9f', null], ['a'.repeat(40), null]]) {
    writeFileSync(receipt, '');
    const result = spawnSync('/bin/bash', ['-c', script('Verify complete native engine ABI')], {
      cwd: dir, encoding: 'utf8', env: { ...process.env, EXPECTED_NATIVE_REVISION: revision, ABI_ARGUMENTS: receipt }
    });
    assert.equal(result.status === 0, mode !== null, revision);
    assert.equal(readFileSync(receipt, 'utf8'), mode === null ? '' :
      `apple app/Vendor/VortxEngine.xcframework ${mode}\n`);
  }
}));
