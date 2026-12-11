import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

// Engine-derived caches must never be saved where a pull request can read them.
//
// GitHub lets every pull_request run, fork PRs included, restore caches saved under its base branch
// and under the default branch, and actions/cache prints its key in public run logs, so a branch-scoped
// entry is readable by anyone who can open a PR with a workflow that restores that literal key. A tag
// scope is readable only by runs on that same tag. Every workflow that fetches the private engine
// therefore saves its cargo, target and engine artifact caches from release-tag runs only.
const ENGINE_WORKFLOWS = ['release-tvos.yml', 'android.yml', 'android-release.yml', 'desktop.yml'];
const ANDROID_WORKFLOWS = ['android.yml', 'android-release.yml'];
const TAG_ONLY = "startsWith(github.ref, 'refs/tags/')";
const read = path => readFileSync(new URL(`../../${path}`, import.meta.url), 'utf8');
const current = Object.fromEntries(ENGINE_WORKFLOWS.map(name => [name, read(`.github/workflows/${name}`)]));
const gradleProperties = read('android/gradle.properties');

const isBlankOrComment = line => /^\s*(#|$)/.test(line);
const indentOf = line => line.match(/^ */)[0].length;

// Top-level trigger names of a block-style `on:` mapping.
function triggers(text) {
  const lines = text.split('\n');
  const start = lines.findIndex(line => /^on:\s*$/.test(line));
  assert(start >= 0, 'workflow has no block-style on: mapping');
  const names = [];
  for (const line of lines.slice(start + 1)) {
    if (isBlankOrComment(line)) continue;
    if (indentOf(line) === 0) break;
    const match = line.match(/^  ([A-Za-z_]+):/);
    if (match) names.push(match[1]);
  }
  return names;
}

// Parse one step's top-level keys (scalars joined across continuation lines) and its `with:` inputs
// (block scalars become trimmed line arrays). Comment lines are ignored everywhere.
function parseStep({ indent, lines }) {
  const pad = indent + 2, withPad = indent + 4;
  const step = { with: {} };
  let section = null, blockKey = null;
  for (const line of lines) {
    if (isBlankOrComment(line)) continue;
    const lead = indentOf(line);
    if (lead === pad) {
      const [, key, value = ''] = line.slice(pad).match(/^([A-Za-z0-9_-]+):\s*(.*)$/) ?? [];
      section = key ?? null;
      blockKey = null;
      if (key && !['with', 'env', 'run'].includes(key)) step[key] = value;
      continue;
    }
    if (section === 'with' && lead === withPad) {
      const [, key, value = ''] = line.slice(withPad).match(/^([A-Za-z0-9_-]+):\s*(.*)$/) ?? [];
      if (!key) continue;
      blockKey = value === '|' ? key : null;
      step.with[key] = value === '|' ? [] : value;
    } else if (section === 'with' && blockKey && lead > withPad) {
      step.with[blockKey].push(line.trim());
    } else if (section && !['with', 'env', 'run'].includes(section) && lead > pad && step[section] !== undefined) {
      step[section] = `${step[section]} ${line.trim()}`.trim();
    }
  }
  step.action = (step.uses ?? '').split(/\s+#/)[0].trim().split('@')[0].toLowerCase();
  step.label = step.name ?? step.id ?? step.uses ?? '(unnamed step)';
  return step;
}

// Every step of every job, in file order.
function steps(text) {
  const blocks = [];
  let listIndent = null, current = null;
  for (const line of text.split('\n')) {
    const stepsKey = line.match(/^( *)steps:\s*$/);
    if (stepsKey) {
      listIndent = stepsKey[1].length + 2;
      current = null;
      continue;
    }
    if (listIndent === null) continue;
    if (isBlankOrComment(line)) {
      if (current) current.lines.push(line);
      continue;
    }
    const lead = indentOf(line);
    if (lead < listIndent) {
      listIndent = null;
      current = null;
      continue;
    }
    if (lead === listIndent && line.slice(listIndent).startsWith('- ')) {
      current = { indent: listIndent, lines: [' '.repeat(listIndent + 2) + line.slice(listIndent + 2)] };
      blocks.push(current);
      continue;
    }
    if (current) current.lines.push(line);
  }
  return blocks.map(parseStep);
}

function assertTagOnly(condition, where) {
  assert(condition, `${where}: a cache save needs an if: that admits release tags only`);
  const expression = condition.replace(/^\$\{\{\s*/, '').replace(/\s*\}\}$/, '').trim();
  assert(!expression.includes('||'), `${where}: a tag-only save condition must not contain ||`);
  const conjuncts = expression.split('&&').map(part => part.trim());
  assert(conjuncts.includes(TAG_ONLY), `${where}: the save must require ${TAG_ONLY}`);
}

function assertEngineCacheScope(workflows = current, properties = gradleProperties) {
  for (const name of ENGINE_WORKFLOWS) {
    const all = steps(workflows[name]);
    const cacheSteps = all.filter(step => /^actions\/cache(\/|$)|^swatinem\/rust-cache$/.test(step.action));
    assert(cacheSteps.length > 0, `${name}: no cache step was found; the parser or the workflow changed`);
    for (const step of all) {
      const where = `${name}: ${step.label}`;
      assert.notEqual(step.action, 'actions/cache',
        `${where}: actions/cache saves from its post step in every scope; use actions/cache/restore plus a ` +
        'release-tag-only actions/cache/save');
      if (step.action === 'actions/cache/save') assertTagOnly(step.if, where);
      if (step.action === 'swatinem/rust-cache') {
        assert.equal(step.with['save-if'], `\${{ ${TAG_ONLY} }}`,
          `${where}: rust-cache must save from release tags only`);
      }
      if (step.action === 'actions/cache/restore') {
        assert(step.id, `${where}: a restore step needs an id so its save can reuse the primary key`);
        const keys = [step.with.key, `\${{ steps.${step.id}.outputs.cache-primary-key }}`];
        const saves = all.filter(other => other.action === 'actions/cache/save' &&
          keys.includes(other.with.key) && JSON.stringify(other.with.path) === JSON.stringify(step.with.path));
        assert.equal(saves.length, 1, `${where}: restores need exactly one matching release-tag save`);
      }
    }
  }
  // The push-to-main trigger only existed to seed these caches in the default-branch scope.
  assert.deepEqual(triggers(workflows['release-tvos.yml']).sort(), ['release', 'workflow_dispatch'],
    'release-tvos.yml must not run on branch pushes, pull requests or schedules');
  // Every engine job runs in the engine-ci environment, whose branch policy admits release branches
  // and tags only. A pull request ref is always rejected there, so a pull request trigger can only
  // add checks that fail on every pull request matching its paths.
  for (const name of ENGINE_WORKFLOWS) {
    const names = triggers(workflows[name]);
    assert(!names.includes('pull_request') && !names.includes('pull_request_target'),
      `${name}: engine workflows must not run on pull requests`);
  }
  // setup-gradle saves the Gradle user home from main. That is public dependency state only while the
  // Gradle build cache, which would hold engine-built task outputs, stays disabled.
  for (const name of ANDROID_WORKFLOWS) {
    assert.doesNotMatch(workflows[name], /--build-cache\b/, `${name}: the Gradle build cache must stay off`);
  }
  assert.doesNotMatch(properties, /^\s*org\.gradle\.caching\s*=\s*true\s*$/m,
    'android/gradle.properties must not enable the Gradle build cache');
}

test('engine workflows save engine-derived caches from release tags only', () => {
  assertEngineCacheScope();
});

// The path lists of a workflow's pull_request and push triggers, quotes removed.
function triggerPaths(text) {
  const lists = {};
  let trigger = null, inPaths = false;
  for (const line of text.split('\n')) {
    if (isBlankOrComment(line)) continue;
    const lead = indentOf(line);
    if (lead === 0) { if (trigger && !/^on:\s*$/.test(line)) break; trigger = /^on:\s*$/.test(line) ? '' : null; continue; }
    if (trigger === null) continue;
    if (lead === 2) { trigger = line.trim().replace(/:.*$/, ''); inPaths = false; continue; }
    if (lead === 4) { inPaths = /^ {4}paths:\s*$/.test(line); if (inPaths) lists[trigger] = []; continue; }
    const item = inPaths && line.match(/^ {6}- ["']?([^"']+)["']?\s*$/);
    if (item) lists[trigger].push(item[1]);
  }
  return lists;
}

// GitHub path filter and git glob: `**` crosses directories, `*` stays inside one, and `/**/` also
// matches zero directories.
const pathFilterMatches = (pattern, path) => new RegExp(`^${pattern.split('/**/').map(piece => piece.split('**').map(part =>
  part.split('*').map(text => text.replace(/[.+?^${}()|[\]\\]/g, '\\$&')).join('[^/]*')).join('.*')).join('/(?:.*/)?')}$`).test(path);

// The source-contracts workflow starts on every pull request and every push to main; its changes job
// runs the suites when a file this list selects changed (scripts/source-contracts-changed.sh).
const SOURCE_CONTRACTS = '.github/workflows/source-contracts.yml';
const PATHS_LIST = '.github/source-contracts-paths.txt';
const listEntries = text => text.split('\n').map(line => line.trim()).filter(line => line && !line.startsWith('#'));
const listSelects = (entries, path) =>
  entries.some(entry => !entry.startsWith('!') && pathFilterMatches(entry, path)) &&
  !entries.some(entry => entry.startsWith('!') && pathFilterMatches(entry.slice(1), path));

// This contract runs in the source-contracts workflow. A change to any file it reads must run it,
// on the pull request and again on main, or that change could reopen a cache scope unchecked.
function assertContractRunsForItsInputs(sourceContracts = read(SOURCE_CONTRACTS), pathList = read(PATHS_LIST)) {
  const inputs = ['scripts/tests/engine-cache-scope.test.mjs', 'android/gradle.properties',
    ...ENGINE_WORKFLOWS.map(name => `.github/workflows/${name}`)];
  const names = triggers(sourceContracts);
  const filters = triggerPaths(sourceContracts);
  for (const trigger of ['pull_request', 'push']) {
    assert(names.includes(trigger), `source-contracts.yml must start on ${trigger}`);
    assert(!filters[trigger], `source-contracts.yml: ${trigger} must not carry a path filter; ${PATHS_LIST} decides`);
  }
  const entries = listEntries(pathList);
  for (const input of inputs) {
    assert(listSelects(entries, input), `${PATHS_LIST}: a change to ${input} must run the cache scope contract`);
  }
}

test('every file the cache scope contract reads re-runs it', () => {
  assert.deepEqual(triggerPaths('on:\n  pull_request:\n    paths:\n      - "a/**"\n      # note\n      - b.yml\n  push:\n'
    + '    branches: [main]\n    paths:\n      - \'c/*.kts\'\n  workflow_dispatch:\njobs:\n  x:\n    paths:\n      - "no"\n'),
    { pull_request: ['a/**', 'b.yml'], push: ['c/*.kts'] });
  assert(pathFilterMatches('.github/workflows/**', '.github/workflows/android.yml'));
  assert(pathFilterMatches('android/**/*.gradle.kts', 'android/app/build.gradle.kts'));
  assert(!pathFilterMatches('android/**/*.gradle.kts', 'android/gradle.properties'));
  assert(!pathFilterMatches('android/*.properties', 'android/app/gradle.properties'));
  assert(!pathFilterMatches('android/gradle.properties', 'android/gradle-properties'));
  // As in git and in GitHub filters, `/**/` also matches zero directories.
  assert(pathFilterMatches('android/**/*.properties', 'android/gradle.properties'));
  assert(pathFilterMatches('android/**/*.gradle.kts', 'android/build.gradle.kts'));
  assert(pathFilterMatches('a/**/b', 'a/x/y/b'));
  assert(!pathFilterMatches('a/**/b', 'ab'));
  assert.deepEqual(listEntries('# note\n\n  a/**  \n!a/b\n'), ['a/**', '!a/b']);
  assertContractRunsForItsInputs();
  const workflow = read(SOURCE_CONTRACTS);
  const list = read(PATHS_LIST);
  for (const [name, entry] of [
    ['gradle.properties dropped from the path list', 'android/gradle.properties'],
    ['the contract itself dropped from the path list', 'scripts/tests/engine-cache-scope.test.mjs'],
    ['workflows dropped from the path list', '.github/workflows/**'],
  ]) {
    const changed = list.split('\n').filter(line => line.trim() !== entry).join('\n');
    assert(changed !== list, `${name}: mutation must alter the path list`);
    assert.throws(() => assertContractRunsForItsInputs(workflow, changed), name);
  }
  assert.throws(() => assertContractRunsForItsInputs(workflow, `${list}\n!android/gradle.properties\n`), 'excluded input');
  assert.throws(() => assertContractRunsForItsInputs(workflow, `${list}\n!android/**/*.properties\n`), 'input excluded by a glob');
  // A path filter back on either trigger would stop the workflow, and so the gate, from reporting.
  for (const trigger of ['pull_request', 'push']) {
    const filtered = workflow.replace(new RegExp(`^  ${trigger}:\\n`, 'm'), `  ${trigger}:\n    paths:\n      - "app/**"\n`);
    assert(filtered !== workflow, `${trigger}: mutation must alter the workflow`);
    assert.throws(() => assertContractRunsForItsInputs(filtered, list), `${trigger} path filter`);
  }
});

test('the trigger and step parsers see the real workflow shapes', () => {
  assert.deepEqual(triggers('name: x\non:\n  # note\n  push:\n    branches: [main]\n# top comment\n  workflow_dispatch:\njobs:\n'),
    ['push', 'workflow_dispatch']);
  const parsed = steps(`jobs:
  a:
    steps:
      - name: First
        uses: actions/cache/restore@abc # v1
        id: first
        if: github.event_name == 'x' &&
          github.ref == 'y'
        with:
          # comment
          path: |
            one
            two
          key: k
      - uses: actions/cache/save@abc
        with:
          key: \${{ steps.first.outputs.cache-primary-key }}
    timeout-minutes: 5
`);
  assert.equal(parsed.length, 2);
  assert.equal(parsed[0].action, 'actions/cache/restore');
  assert.equal(parsed[0].if, "github.event_name == 'x' && github.ref == 'y'");
  assert.deepEqual(parsed[0].with.path, ['one', 'two']);
  assert.equal(parsed[1].with.key, '${{ steps.first.outputs.cache-primary-key }}');
});

test('the cache scope contract rejects every way back to a PR-readable engine cache', () => {
  const mutate = (name, before, after) => {
    const changed = { ...current };
    changed[name] = current[name].replace(before, after);
    assert(changed[name] !== current[name], `${name}: mutation must alter the workflow (${before})`);
    return changed;
  };
  const mutations = [
    ['release-tvos push seeding', mutate('release-tvos.yml', /^on:\n/m, 'on:\n  push:\n    branches: [main]\n')],
    ['release-tvos pull_request trigger', mutate('release-tvos.yml', /^on:\n/m, 'on:\n  pull_request:\n')],
    ['release-tvos combined cache action', mutate('release-tvos.yml', 'uses: actions/cache/restore@', 'uses: actions/cache@')],
    ['release-tvos ungated SDK save', mutate('release-tvos.yml',
      `if: ${TAG_ONLY} && steps.cache-ffi-xcframework.outputs.cache-hit`, 'if: steps.cache-ffi-xcframework.outputs.cache-hit')],
    ['release-tvos ungated cargo save', mutate('release-tvos.yml',
      `if: ${TAG_ONLY} && steps.cache-cargo.outputs.cache-hit`, 'if: steps.cache-cargo.outputs.cache-hit')],
    ['release-tvos || bypass', mutate('release-tvos.yml', `if: ${TAG_ONLY} &&`, `if: ${TAG_ONLY} ||`)],
    ['release-tvos branch-scoped save', mutate('release-tvos.yml', `if: ${TAG_ONLY} &&`, "if: github.ref == 'refs/heads/main' &&")],
    ['release-tvos save key drift', mutate('release-tvos.yml', 'steps.cache-cargo.outputs.cache-primary-key', 'steps.cache-cargo.outputs.cache-matched-key')],
    ['release-tvos SDK save path drift', mutate('release-tvos.yml',
      /(- name: Save verified native SDK component[^\n]*\n(?:[^\n]*\n)*?) *app\/Vendor\/engine-prelocalize\/VortxEngine\n/, '$1')],
    ['android build cache', mutate('android.yml', '--no-daemon --stacktrace', '--build-cache --no-daemon --stacktrace')],
    ['android combined cache action', mutate('android.yml', '      - uses: Swatinem/rust-cache@',
      '      - uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9\n        with:\n          path: x\n          key: y\n      - uses: Swatinem/rust-cache@')],
  ];
  for (const name of ['android.yml', 'android-release.yml', 'desktop.yml']) {
    mutations.push([`${name} pull request trigger`, mutate(name, /^on:\n/m, 'on:\n  pull_request:\n')]);
    mutations.push([`${name} rust-cache saves everywhere`, mutate(name, `save-if: \${{ ${TAG_ONLY} }}`, 'save-if: true')]);
    mutations.push([`${name} rust-cache default save`, mutate(name, `\n          save-if: \${{ ${TAG_ONLY} }}`, '')]);
  }
  for (const [name, workflows] of mutations) {
    assert.throws(() => assertEngineCacheScope(workflows), name);
  }
  assert.throws(() => assertEngineCacheScope(current, `${gradleProperties}org.gradle.caching=true\n`), 'gradle.properties build cache');
});
