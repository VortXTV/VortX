#!/bin/sh
# Build in a new empty directory. No application resource is overwritten.
set -eu
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: sh rebuild.sh NEW_DIRECTORY [runtime-preamble.js]" >&2
    exit 2
fi
src=$(CDPATH= cd "$(dirname "$0")" && pwd)
out=$1
preamble=${2:-"$src/../../../app/Resources/jsproviders/runtime-preamble.js"}
case $preamble in /*) ;; *) preamble=$PWD/$preamble ;; esac
test -f "$preamble"
test "$(node --version)" = "v22.24.0"
test "$(npm --ignore-scripts --version)" = "12.2.3"
mkdir "$out"
cp "$src"/package.json "$src"/package-lock.json "$src"/entry.cjs "$src"/domutils-adapter.mjs \
   "$src"/bundle.mjs "$src"/smoke.mjs "$src"/boolbase-ISC.txt "$out/"
cd "$out"
node - <<'JS'
const assert = require('node:assert/strict');
const lock = require('./package-lock.json');
assert.equal(lock.lockfileVersion, 3);
for (const [path, spec] of Object.entries(lock.packages)) {
  if (!path) continue;
  const name = path.split('node_modules/').at(-1);
  assert.match(name, /^(?:@esbuild\/)?[a-z0-9][a-z0-9.-]*$/);
  assert.match(spec.version, /^\d+\.\d+\.\d+$/);
  assert.match(spec.integrity, /^sha512-[A-Za-z0-9+/]{86}==$/);
  assert.equal(spec.resolved, 'https://registry.npmjs.org/' + name + '/-/' +
    name.split('/').at(-1) + '-' + spec.version + '.tgz');
}
JS
npm --ignore-scripts --registry=https://registry.npmjs.org/ --maxsockets=1 \
    --no-audit --no-fund --include=dev --include=optional ci
node bundle.mjs
node smoke.mjs "$preamble"
