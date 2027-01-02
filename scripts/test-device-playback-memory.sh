#!/usr/bin/env bash
# Device-local playback memory (last stream, prepared next-episode pick, saved subtitle hand timings, per-series
# subtitle on and off choices, remembered source list chips, Live TV favourites, recent channels and reminders,
# pending external player handoffs, remembered usenet releases, verified track facts): the one purge against
# the real stores, then
# the account and profile boundaries that call it. No app build, network, player or saved app data: the stores
# run on this test process's own defaults, which are removed again when the script ends, along with the build
# directory when this run created it empty.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
memory_dir=$(mktemp -d "$PWD/app/build/device-playback-memory.XXXXXX")
cleanup() {
  rm -rf "$memory_dir"
  rmdir app/build 2>/dev/null || true
  defaults delete device-playback-memory-tests >/dev/null 2>&1 || true
  rm -f "$HOME/Library/Preferences/device-playback-memory-tests.plist"
}
trap cleanup EXIT
nice -n 15 xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesShared/NextEpisodePreparationWork.swift \
  app/SourcesShared/PreparedEpisodeRetentionPolicy.swift \
  app/SourcesShared/PreparedEpisodePickStore.swift \
  app/SourcesShared/ReceiverURLPolicy.swift \
  app/SourcesShared/LastStreamStore.swift \
  app/SourcesShared/SavedLinkVault.swift \
  app/SourcesShared/InfuseReturn.swift \
  app/SourcesShared/RecentPlayback.swift \
  app/SourcesShared/DevicePlaybackMemory.swift \
  app/SourcesShared/UsenetReleaseMemory.swift \
  app/SourcesShared/VerifiedTrackFacts.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/Sources/Player/AudioLanguagePolicy.swift \
  app/SourcesShared/SeriesSubtitleMemory.swift \
  app/SourcesShared/SourceQuickFilterMemoryKeys.swift \
  app/SourcesShared/LiveGuide.swift \
  app/SourcesShared/LiveTVPreferences.swift \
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
check(ordered(published, ['DevicePlaybackMemory.purgeForSignOut()', 'self.token = nil', 'self.account = nil', 'self.isSignedIn = false']),
  'the signed-out publication purges device playback memory before it publishes the signed-out state');
check(count(published, 'DevicePlaybackMemory.') === 1, 'the signed-out publication purges through the one sign-out entry');
const signOut = slice(sync, '    func signOut() {', '\n    }\n');
check(ordered(signOut, ['if completeSignOut(fence: fence)', 'scheduleSignOutCredentialOwnerRetry(fence: fence, startingAt: 2)']),
  'sign-out still finishes through the published completion or its retry');
check(!signOut.includes('DevicePlaybackMemory'), 'the sign-out entry itself purges nothing');

// Account adoption: every sign-in, registration, recovery and pairing funnels through adopt. The purge is
// decided inside the step that saves the new session and ahead of that save, so no later guard, crash or
// quit can leave the new account saved next to the previous account's memory. The claim follows the save.
const adopt = slice(sync, '    private func adopt(', '\n    enum AuthResult');
const certifying = slice(adopt, 'certifying: {', '\n        ) else { return false }');
check(ordered(certifying, [
  'guard self.isSignedIn, self.account?.id == id, self.dataKey == dataKey else { return .failure }',
  'DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: candidateAccount.id)',
  'let saved = self.persist(token: token, account: candidateAccount, dataKey: dataKey)',
  'if saved == .success { DevicePlaybackMemory.claim(accountID: candidateAccount.id) }',
  'return saved',
]), 'an adoption decides the purge before the new session is saved and claims the memory once it is');
check(count(adopt, 'DevicePlaybackMemory.') === 2 && count(adopt, 'self.persist(') === 1,
  'the adoption purge and claim sit with the one durable save and nowhere after it');
check(ordered(adopt, [
  'certifying: {',
  'guard establishCredentialOwner(adoptedCapture) else { return false }',
  'self.token = token',
  'self.account = candidateAccount',
  'self.isSignedIn = true',
]), 'the adopted account is published only after the step that saved it');
check(count(sync, 'guard await adopt(token:') === 4, 'register, sign-in, recovery and pairing all adopt through the one path');

// Launch: the saved session decides, not what the last run managed to publish. An unreadable Keychain
// proves nothing; a confirmed missing or unusable session leaves no owner; a saved account keeps only the
// memory recorded as its own. This runs once, from the manager's initializer, before any owner is bound.
const restore = slice(sync, '    private func restore() {', '\n    }\n');
const unreadable = slice(restore, 'case .failure:', 'case .missing:');
check(unreadable.includes('return') && !unreadable.includes('DevicePlaybackMemory'),
  'a launch that cannot read the saved session forgets nothing');
check(ordered(slice(restore, 'case .missing:', 'case let .value(value):'),
  ['DevicePlaybackMemory.reconcile(savedAccountID: nil)', 'return']),
  'a launch with no saved session reconciles the memory against no owner');
check(ordered(slice(restore, '!p.token.isEmpty else {', '\n        }'),
  ['Keychain.set(nil, for: kcAccount)', 'DevicePlaybackMemory.reconcile(savedAccountID: nil)', 'return']),
  'a launch that drops an unusable saved session reconciles the memory against no owner');
check(ordered(restore, [
  '!p.token.isEmpty else {',
  'DevicePlaybackMemory.reconcile(savedAccountID: p.account.id)',
  'bindCredentialOwner(scope)',
  'completeRestoredSession(intent, capture: boundCapture, fence: fence)',
]), 'a launch reconciles the memory against the saved account before that account is bound or published');
check(count(restore, 'DevicePlaybackMemory.') === 3, 'the launch reconciles on exactly its three saved-session outcomes');
// The downloads on this device are reconciled against the same saved-session outcome as the memory, and
// their owner is recorded in the same turn: nothing about the launch waits for a later main turn, in which
// a transfer could already start or be reconnected under the owner the device had before.
for (const [from, to] of [['case .missing:', 'case let .value(value):'], ['!p.token.isEmpty else {', '\n        }']]) {
  check(ordered(slice(restore, from, to), ['DevicePlaybackMemory.reconcile(savedAccountID: nil)', 'reconcileDownloadsAtLaunch(.noAccount)', 'return']),
    `the launch settles the memory and the downloads against no owner together (${from.trim()})`);
}
check(ordered(restore, ['DevicePlaybackMemory.reconcile(savedAccountID: p.account.id)', 'reconcileDownloadsAtLaunch(.account(p.account.id))', 'bindCredentialOwner(scope)']),
  'the launch settles the memory and the downloads against the saved account together, before that account is bound');
const launchDownloads = slice(sync, '    private func reconcileDownloadsAtLaunch(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(ordered(launchDownloads, ['launchDownloadOwner = owner', 'Task { @MainActor in']),
  'the downloads\' launch owner is recorded in the turn that reconciles the memory, not on a later one');
check(ordered(slice(sync, '    private init() {\n        restore()', '\n    }\n'), ['restore()'])
  && count(sync, ' restore()\n') === 1, 'the launch reconcile runs once, from the initializer');

// Nothing else in the session lifecycle purges: the retried restore completion, a session renewal, a sync
// retry and a reconnect of the same account keep the profile-keyed memory.
check(count(sync, 'DevicePlaybackMemory.') === 6,
  'the sync manager touches the memory at sign-out publication, adoption and launch only');
const restored = slice(sync, '    private func completeRestoredSession(', '\n    }\n');
check(restored.includes('isSignedIn = true') && !restored.includes('DevicePlaybackMemory'),
  'publishing the restored session decides nothing: the launch already reconciled from the saved session');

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

// Only the three boundaries above can mutate this memory. Reading the owner stamp is safe.
const callers = [];
const walk = dir => {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) walk(file);
    else if (entry.name.endsWith('.swift') && entry.name !== 'DevicePlaybackMemory.swift'
      && /\bDevicePlaybackMemory\.(?!(?:ownerKey|signedOutOwner)\b)/.test(read(file))) callers.push(file);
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
  ['app/SourcesShared/SubtitleTimingContract.swift', 'static let MEMORY_KEY_PREFIX'],
  ['app/SourcesShared/SeriesSubtitleMemory.swift', 'static let keyPrefix'],
  ['app/SourcesShared/SourceQuickFilterMemoryKeys.swift', 'static let savedPrefix'],
  ['app/SourcesShared/DevicePlaybackMemory.swift', 'static let audioPresetPrefix'],
  ['app/Sources/Player/TrackPreferences.swift', 'static let addonSDHPrefix'],
]) {
  const prefix = literal(file, declaration);
  check(prefix !== '' && localPrefixes.includes(`"${prefix}"`), `settings sync keeps ${prefix} on the device`);
}
// The Live TV favourites, recent channels and reminders: per profile, kept on this device, one prefix for all three.
for (const declaration of ['static let favouritesKey', 'static let recentsKey', 'static let remindersKey']) {
  const base = literal('app/SourcesShared/LiveTVPreferences.swift', declaration);
  check(base.startsWith('vortx.live.') && localPrefixes.includes('"vortx.live."'), `settings sync keeps ${base} on the device`);
}
const liveStore = slice(read('app/SourcesShared/LiveTVPreferences.swift'), 'final class LiveTVDeviceStorage', '\n}\n');
check(!liveStore.includes('suiteName'), 'the Live TV memory is kept where the account boundary purges, not in a suite of its own');
const handoffKey = literal('app/SourcesShared/InfuseReturn.swift', 'static let storeKey');
check(handoffKey !== '' && localKeys.includes(`"${handoffKey}"`), 'settings sync keeps the pending handoffs on the device');
const ownerKey = literal('app/SourcesShared/DevicePlaybackMemory.swift', 'static let ownerKey');
check(ownerKey !== '' && localKeys.includes(`"${ownerKey}"`), 'settings sync keeps the memory owner record on the device');
const releaseKey = literal('app/SourcesShared/UsenetReleaseMemory.swift', 'static let storeKey');
check(releaseKey !== '' && localKeys.includes(`"${releaseKey}"`),
  'settings sync keeps the remembered usenet releases on the device');
// The verified track facts are what this account's plays found on this device, forgotten at its account boundary:
// an account copy would bring a purged memory back, and a peer's copy is not what this device played.
const factsKey = literal('app/SourcesShared/VerifiedTrackFacts.swift', 'static let storeKey');
check(factsKey !== '' && localKeys.includes(`"${factsKey}"`), 'settings sync keeps the verified track facts on the device');
const factsStore = read('app/SourcesShared/VerifiedTrackFacts.swift');
check(!factsStore.includes('suiteName') && factsStore.includes('static let shared = VerifiedTrackFactsStore(defaults: .standard)'),
  'the verified track facts are kept where the account boundary purges, not in a suite of their own');
const purge = read('app/SourcesShared/DevicePlaybackMemory.swift');
check(ordered(slice(purge, '    private static func remove(from defaults: UserDefaults', '\n    }\n}'),
  ['defaults.removeObject(forKey: key)', 'if defaults === UserDefaults.standard, isOwned(VerifiedTrackFactsStore.storeKey) {',
    'VerifiedTrackFactsStore.shared.forgetAll()']),
  'the account purge drops the verified track facts\' in-memory view after their saved value, through the store\'s own save order');
// The engine forget owed since this device's last account boundary is a statement about this device's engine:
// a copy from another device could pay or bring back a debt that is not its own.
for (const declaration of ['static let engineForgetOwedKey', 'static let engineForgetPaidKey']) {
  const debtKey = literal('app/SourcesShared/UsenetReleaseMemory.swift', declaration);
  check(debtKey !== '' && localKeys.includes(`"${debtKey}"`), `settings sync keeps ${debtKey} on the device`);
}
const coordinator = read('app/SourcesShared/InfuseReturnCoordinator.swift');
check(coordinator.includes('\n    private static let storeKey = InfuseReturnPolicy.storeKey\n')
  && !coordinator.includes(`"${handoffKey}"`)
  && count(coordinator, 'forKey:') === 3 && count(coordinator, 'forKey: storeKey') === 3,
  'the handoff coordinator reads and saves under exactly the one key the purge removes');

// A handoff holds the resolved address, so it is saved only for the owner that started it: the credential
// owner is captured before the one wait (for the resume point) and must still be current when the handoff
// is saved. A sign-out or another account taking the device replaces that owner. The capture does not
// depend on the playback engine being mounted, so a launch made while it mounts still gets its handoff.
const launch = slice(coordinator, '    static func launchURL(', '\n    }\n');
check(ordered(launch, [
  'let owner = CredentialScopeRegistry.shared.ownerMark()',
  'await CoreBridge.shared.nativeResumeSeconds(',
  'guard CredentialScopeRegistry.shared.isSameOwner(owner)',
  'save(InfuseReturnPolicy.pruned(load() + [handoff], now: Date()))',
]) && count(launch, 'CredentialScopeRegistry.shared.ownerMark()') === 1 && count(launch, 'await ') === 1
  && count(launch, 'save(') === 1 && !launch.includes('.capture()') && !launch.includes('isCurrent(owner)'),
  'a handoff is saved only while the owner that started the launch is still on the device, through a rebind of that owner');
// The owner mark moves only when the bound scope changes, so a rebind of one owner keeps it and the owner
// leaving and coming back does not.
const registry = slice(read('app/SourcesShared/CredentialScope.swift'), 'final class CredentialScopeRegistry: @unchecked Sendable {', '\n    /// Compatibility surface');
check(ordered(registry, ['guard certifying() == .success else { return nil }', 'lock.lock()',
    'if newScope != scope { ownerEpoch &+= 1 }', 'scope = newScope', 'generation &+= 1'])
  && count(registry, 'ownerEpoch &+= 1') === 1
  && ordered(registry, ['func isSameOwner(_ mark: OwnerMark) -> Bool {', 'scope == mark.scope && ownerEpoch == mark.epoch']),
  'the owner epoch moves in the one bind, and only when the bound scope changes');

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('DEVICE_PLAYBACK_MEMORY_CONTRACT_GREEN');
NODE
