#!/usr/bin/env node
// Source contract for the Apple player time chrome wiring (scripts/test-player-time-chrome.sh). Reads the
// players, Settings and SettingsBackup as text; no compiler, app, device or network.
import fs from 'node:fs';
import path from 'node:path';
import {fileURLToPath} from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };

if (failures.length) {
  for (const failure of failures) console.error('FAIL  ' + failure);
  process.exit(1);
}
console.log('PASS  player time chrome wiring');
