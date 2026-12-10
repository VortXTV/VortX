#!/usr/bin/env bash
# Device-local playback memory (last stream, prepared next-episode pick, pending external player handoffs):
# the one purge against the real stores, then the account and profile boundaries that call it. No app
# build, network, player or saved app data: the stores run on this test process's own defaults.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
memory_dir=$(mktemp -d "$PWD/app/build/device-playback-memory.XXXXXX")
trap 'rm -rf "$memory_dir"' EXIT
nice -n 15 xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/SourcesShared/LastStreamStore.swift \
  app/SourcesShared/InfuseReturn.swift \
  app/SourcesShared/DevicePlaybackMemory.swift \
  app/Tests/DevicePlaybackMemoryTests.swift -o "$memory_dir/device-playback-memory-tests"
"$memory_dir/device-playback-memory-tests"
node - <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const read = file => fs.readFileSync(file, 'utf8');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };
function slice(text, start, end) {
  const a = text.indexOf(start);
  const b = a < 0 ? -1 : text.indexOf(end, a + start.length);
  if (a < 0 || b < 0) { failures.push(`missing production marker: ${start.trim()}`); return ''; }
  return text.slice(a, b);
}
const count = (text, needle) => text.split(needle).length - 1;
const ordered = (text, needles) => {
  let from = 0;
  for (const needle of needles) {
    const at = text.indexOf(needle, from);
    if (at < 0) return false;
    from = at + needle.length;
  }
  return true;
};

const sync = read('app/SourcesShared/VortXSyncManager.swift');

// VortX sign-out: the purge runs where the signed-out state is published, so a completion that was first
// denied and finishes through the retry purges too, and a sign-out that never completes purges nothing.
const completeSignOut = slice(sync, '    private func completeSignOut(fence: AuthOperationCapture) -> Bool {', '\n    }\n');
const published = slice(completeSignOut, 'publishSignedOutState: {', '\n            })');
check(ordered(published, ['DevicePlaybackMemory.purge()', 'self.token = nil', 'self.account = nil', 'self.isSignedIn = false']),
  'the signed-out publication purges device playback memory before it publishes the signed-out state');
const signOut = slice(sync, '    func signOut() {', '\n    }\n');
check(ordered(signOut, ['if completeSignOut(fence: fence)', 'scheduleSignOutCredentialOwnerRetry(fence: fence, startingAt: 2)']),
  'sign-out still finishes through the published completion or its retry');
check(!signOut.includes('DevicePlaybackMemory'), 'the sign-out entry itself purges nothing');

// Account adoption: every sign-in, registration, recovery and pairing funnels through adopt. The purge sits
// after the adopted owner is established and before the new account is published.
const adopt = slice(sync, '    private func adopt(', '\n    enum AuthResult');
check(ordered(adopt, [
  'guard establishCredentialOwner(adoptedCapture) else { return false }',
  'DevicePlaybackMemory.purgeForAdoption(',
  'signedInAccountID: isSignedIn ? account?.id : nil',
  'adoptingAccountID: candidateAccount.id)',
  'self.token = token',
  'self.account = candidateAccount',
  'self.isSignedIn = true',
]), 'an adopting account purges device playback memory unless the same account is still signed in');
check(count(sync, 'guard await adopt(token:') === 4, 'register, sign-in, recovery and pairing all adopt through the one path');

// Nothing else in the session lifecycle purges: a relaunch restore, a session renewal, a sync retry and a
// reconnect of the same account keep the profile-keyed memory.
check(count(sync, 'DevicePlaybackMemory.') === 2, 'the sync manager purges at sign-out publication and adoption only');
const restored = slice(sync, '    private func completeRestoredSession(', '\n    }\n');
check(restored.includes('isSignedIn = true') && !restored.includes('DevicePlaybackMemory'),
  'restoring the saved session on relaunch purges nothing');

// Profile deletion: only that profile's entries, only after the deletion was acknowledged.
const profiles = read('app/SourcesShared/Profiles.swift');
const removeNative = slice(profiles,
  '    func removeNative(_ profile: UserProfile, target: PlaybackMutationTarget? = nil) async -> Bool {', '\n    }\n');
check(ordered(removeNative, [
  'try await CoreBridge.shared.deleteNativeProfile(profile.id, target: captured)',
  'DevicePlaybackMemory.purge(profileID: profile.id)',
  'return true',
  'catch',
]), 'an acknowledged profile deletion purges that profile\'s device playback memory');
check(count(profiles, 'DevicePlaybackMemory.') === 1, 'switching profile or receiving a roster purges nothing');

// The three boundaries above are the only callers in the apps.
const callers = [];
const walk = dir => {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) walk(file);
    else if (entry.name.endsWith('.swift') && entry.name !== 'DevicePlaybackMemory.swift'
      && read(file).includes('DevicePlaybackMemory.')) callers.push(file);
  }
};
for (const dir of ['app/Sources', 'app/SourcesShared', 'app/SourcesTV', 'app/SourcesiOS']) walk(dir);
check(callers.sort().join(',') === 'app/SourcesShared/Profiles.swift,app/SourcesShared/VortXSyncManager.swift',
  `only the account and profile boundaries purge (found: ${callers.join(', ') || 'none'})`);

// The purged class is exactly what settings sync already keeps on the device: a purged value must not come
// back from the account, and removing it must not travel to another device.
const backup = read('app/SourcesShared/SettingsBackup.swift');
const localKeys = slice(backup, 'static let deviceLocalKeys: Set<String> = [', '\n    ]');
const localPrefixes = slice(backup, 'static let deviceLocalKeyPrefixes: [String] = [', '\n    ]');
const literal = (file, declaration) => {
  const match = read(file).match(new RegExp(declaration.replace(/[.*+?^${}()|[\]\\]/g, '\\$&') + ' = "([^"]+)"'));
  if (!match) failures.push(`missing key declaration: ${declaration}`);
  return match ? match[1] : '';
};
for (const [file, declaration] of [
  ['app/SourcesShared/LastStreamStore.swift', 'static let keyPrefix'],
  ['app/SourcesShared/PreparedEpisodePickStore.swift', 'static let keyPrefix'],
]) {
  const prefix = literal(file, declaration);
  check(prefix !== '' && localPrefixes.includes(`"${prefix}"`), `settings sync keeps ${prefix} on the device`);
}
const handoffKey = literal('app/SourcesShared/InfuseReturn.swift', 'static let storeKey');
check(handoffKey !== '' && localKeys.includes(`"${handoffKey}"`), 'settings sync keeps the pending handoffs on the device');
const coordinator = read('app/SourcesShared/InfuseReturnCoordinator.swift');
check(coordinator.includes('InfuseReturnPolicy.storeKey') && !coordinator.includes(`"${handoffKey}"`),
  'the handoff coordinator saves under the one key the purge removes');

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('DEVICE_PLAYBACK_MEMORY_CONTRACT_GREEN');
NODE
