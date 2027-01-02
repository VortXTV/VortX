#!/usr/bin/env node
import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { join, resolve } from 'node:path';

process.chdir(resolve(import.meta.dirname, '..'));
const manager = readFileSync('app/SourcesShared/VortXSyncManager.swift', 'utf8');
const policy = readFileSync('app/SourcesShared/NativeForegroundSyncPolicy.swift', 'utf8');
const tvBackup = readFileSync('app/SourcesTV/BackupExportView.swift', 'utf8');
function method(source, marker) {
  const start = source.indexOf(`\n    ${marker}`);
  const end = source.indexOf('\n    }', start + 1);
  assert(start >= 0 && start === source.lastIndexOf(`\n    ${marker}`) && end > start, marker);
  return source.slice(start, end + 6);
}
// Settings > Sync now and the slot bookkeeping it shares with the upload worker.
const manualMarkers = [
  'private func rememberAcceptedUpload(', 'private func acceptJoinedUpload(',
  'func pushThisDeviceForSyncNow(', 'private func activeSyncOperation(',
  'private func awaitSyncCompletion(_ operationID: UUID, upTo ',
  'nonisolated private static func value<Value: Sendable>(of task: Task<Value, Never>, upTo ',
];
// One-line declarations Sync now's own bounded upload uses.
const manualDeclarations = ['private var acceptedSyncUp:', 'private struct ManualUploadResult:', '@MainActor private final class ManualUploadCoverage {'].map(marker => {
  const declaration = manager.split('\n').find(line => line.startsWith(`    ${marker}`));
  assert(declaration, marker);
  return declaration;
});
const slotMarkers = [
  'private func finishSyncUp(', 'private func finishSyncDown(', 'private func finishSyncWaiters(',
  'private func awaitSyncCompletion(_ operationID: UUID) async {',
];
const methods = [
  ...slotMarkers, 'private func recoverInitialBackupWinner(',
  'func reconcileAfterSignIn(', '@discardableResult func useAccountData(',
  'private func syncConflictPull(', '@discardableResult func mergeBoth(', ...manualMarkers,
].map(marker => method(manager, marker)).concat(manualDeclarations);
for (const marker of ['enum ConflictResolutionOutcome:', 'enum SignInReconcile:', 'enum AccountDataProbe:']) {
  const declaration = manager.split('\n').find(line => line.startsWith(`    ${marker}`));
  assert(declaration, marker);
  methods.push(declaration);
}
// The real upload worker; only its clock is replaced so the checks decide when it wakes.
const worker = method(manager, 'func requestSyncSoon(progressOnly: Bool = false, alreadyQueued: Bool = false) {')
  .replaceAll('Task.sleep(nanoseconds:', 'FixtureSleep.sleep(nanoseconds:');
assert.equal(worker.split('FixtureSleep.sleep(nanoseconds:').length, 2, 'the worker has one clock dependency');
const workerMethods = [
  ...slotMarkers, ...manualMarkers, 'private func preserveUnreportedWrites(', 'private func flushBackgroundSync(',
  'func confirmOwnerAddonUpload(',
  'private func bindNativePushQueue(to capture: CredentialScopeRegistry.Capture) {',
  'private func drainNativeMutationPush() {',
  'func nativeMutationDidCommit(credentialCapture capture: CredentialScopeRegistry.Capture, progressOnly: Bool = false) {',
].map(marker => method(manager, marker)).concat(manualDeclarations, worker);
const pushQueue = method(policy, 'struct PushQueue: Equatable {');
const receiveStart = manager.indexOf('        guard activeSyncDown?.capture != capture, activeSyncUp?.capture != capture else {');
const receiveEnd = manager.indexOf('        // PENDING-EDIT GUARD.', receiveStart);
assert(receiveStart > 0 && receiveEnd > receiveStart);
const uploadStart = manager.indexOf('        if activeSyncUp?.capture == capture || activeSyncDown?.capture == capture {');
const uploadEnd = manager.indexOf('        let operationID = UUID()', uploadStart);
assert(uploadStart > 0 && uploadEnd > uploadStart);
const uploadQueue = manager.slice(uploadStart, uploadEnd);
assert(manager.includes('await recoverInitialBackupWinner(operationID: operationID, capture: capture)'));
const tvMethods = ['private func isCurrent(', 'private func finishPairing(', 'private func retry()', 'private func resolve(']
  .map(marker => method(tvBackup, marker));
for (const marker of ['private enum Status:', 'private enum BackupDecision']) {
  const declaration = tvBackup.split('\n').find(line => line.startsWith(`    ${marker}`));
  assert(declaration, marker);
  tvMethods.push(declaration.replace('private enum', 'enum'));
}
const accepted = 'rememberAcceptedUpload(operationID, generation: coveredGeneration)';
const seed = manager.indexOf(accepted);
const pushed = manager.indexOf('let pushed = await pushDerivedDoc(initial');
const normal = manager.indexOf(accepted, seed + 1);
const initial = manager.indexOf('guard let initial = await mergeLocalIntoDoc(');
const start = manager.indexOf('let coveredGeneration = nativePushQueue.generation');
assert(start >= 0 && start < initial && initial < seed && seed < pushed && pushed < normal);
assert(manager.lastIndexOf('guard isCurrent(capture), frozen.sourceIsCurrent()', seed) > initial);
assert(manager.lastIndexOf('guard self.isCurrent(capture), sent.sourceIsCurrent()', normal) > pushed);
const fixture = readFileSync('app/Tests/AppleSyncRecoveryTests.swift', 'utf8')
  .replaceAll('        /* PRODUCTION_ACCEPTED_UPLOAD */', '        ' + accepted)
  .replace('    /* PRODUCTION_PUSH_QUEUE */', pushQueue)
  .replace('    /* PRODUCTION_METHODS */', methods.join('\n'))
  .replace('    /* PRODUCTION_WORKER_METHODS */', workerMethods.join('\n'))
  .replace('    /* PRODUCTION_TV_METHODS */', tvMethods.join('\n'))
  .replace('        /* PRODUCTION_RECEIVE_SLOT */', manager.slice(receiveStart, receiveEnd))
  .replaceAll('        /* PRODUCTION_UPLOAD_QUEUE */', uploadQueue);
assert(!fixture.includes('/* PRODUCTION_'), 'every production marker is filled');
mkdirSync('app/build', { recursive: true });
const directory = mkdtempSync('app/build/apple-sync-recovery.');
const source = join(directory, 'Combined.swift');
const binary = join(directory, 'checks');
writeFileSync(source, fixture);
execFileSync('/usr/bin/nice', ['-n', '15', 'xcrun', 'swiftc', '-j', '1', '-num-threads', '1', '-parse-as-library',
  '-swift-version', '6', '-strict-concurrency=complete', '-warnings-as-errors', source, '-o', binary], { stdio: 'inherit' });
execFileSync(binary, [], { stdio: 'inherit' });

// Both login entry points share this bridge. Never take a history lease before the
// add-on upload, nor refresh a failed lease from whatever state happens to be current.
const bridge = readFileSync('app/SourcesShared/CoreBridge.swift', 'utf8');
const owner = method(bridge, '@MainActor private func authenticateNativeOwnerAccount(');
let pos = -1;
for (const step of ['let ownAddonACK = try await facade.importOwnerAddons(',
  'let postOwnACK = VortxNativeOwnAccountProducer.Authority(generations: [importGeneration]',
  'if !facade.hasOwnerHistorySession {', 'try postOwnACK.withActive {}',
  'ProfileStore.shared.activeKeychainAccount == selectedSlot', 'try refreshNativeProfiles(reloadCredentials: false)',
  'try postOwnACK.withActive {}', 'await VortXSyncManager.shared.confirmOwnerAddonUpload(credentialCapture: capture)',
  'try postOwnACK.withActive {}', 'nativePlaybackBinding(.native(target.binding))?.0 === facade',
  'guard backup == .completed else', 'throw OwnerHistoryLoginPreparation.Incomplete(reason: .backupUnconfirmed)',
  'facade.captureOwnerHistoryLoginRead(receipt: ownAddonACK,', 'verifiedUID: uid, sourceAuthority: postOwnACK)',
  'prepareOwnerHistoryAccountExport(', 'facade.importOwnerHistory(prepared)']) {
  const next = owner.indexOf(step, pos + 1);
  assert(next > pos, 'owner import order: ' + step);
  pos = next;
}
assert.equal(owner.split('captureOwnerHistoryLoginRead(').length, 2, 'only the original post-ACK lease');
assert(!owner.includes('afterUserChoseThisDevice') && !owner.includes('Task.sleep('));
console.log('PASS owner import confirms the add-on revision before its single history read');

// Source contracts for callers and log lines the executable checks cannot reach.
assert(manager.includes('    @discardableResult func pushThisDevice() async -> Bool { await syncUp() }'),
  'automatic callers keep the Bool push');
assert(uploadQueue.includes('} else { requestSyncSoon() }'), 'an automatic in-flight refusal still queues its own upload');
const settings = readFileSync('app/SourcesShared/SyncSettingsView.swift', 'utf8');
assert(settings.includes('let outcome = await sync.pushThisDeviceForSyncNow()') && !settings.includes('pushThisDevice()'),
  'Settings Sync now reports the manual outcome, not the automatic Bool');
const nag = readFileSync('app/SourcesiOS/MoveSeedingNagView.swift', 'utf8');
assert(nag.includes('let outcome = await sync.pushThisDeviceForSyncNow()') && nag.includes('setupFailed = outcome == .failed')
  && nag.includes('setupPending = outcome == .pending') && !nag.includes('pushThisDevice()'),
  'the move backup prompt treats only a failed manual push as a failure and shows a queued one as waiting');
// The inline seeding Sync now buttons have no status text, but they still take the manual path.
for (const file of ['app/SourcesiOS/iOSSettingsView.swift', 'app/SourcesTV/SettingsView.swift']) {
  const view = readFileSync(file, 'utf8');
  const section = method(view, 'private var backupSection: some View {');
  const status = method(view, '@ViewBuilder private var backupStatus: some View {');
  assert.equal(section.split('backupStatus').length, 2, file + ' embeds one backup status');
  const signedIn = status.indexOf('else if vortxSync.isSignedIn {');
  const label = status.indexOf('Label("Sync now"');
  assert(signedIn >= 0 && label > signedIn && label === status.lastIndexOf('Label("Sync now"'),
    file + ' has one signed-in Sync now button');
  const button = status.slice(signedIn, label);
  assert(button.includes('Task { @MainActor () async -> Void in _ = await vortxSync.pushThisDeviceForSyncNow() }')
    && !button.includes('pushThisDevice()'), `${file} inline seeding Sync now uses the manual push`);
}
const syncUp = method(manager, 'func syncUp(');
assert(!syncUp.includes('NSLog('), 'upload refusals go to the diagnostics log');
for (const reason of ['restore_busy', 'provider_journal', 'pending_apply', 'restore_gate', 'checkpoint_unavailable',
  'export_policy', 'merge_unavailable', 'seed_refused']) {
  assert(syncUp.includes(`reason=${reason}")`), `syncUp logs reason=${reason}`);
}
assert(method(manager, 'private func pushSyncDocAt(').includes('"upload result=skipped reason=stale_after_response")'),
  'a response for a replaced credential logs its reason');
console.log('Apple account recovery: Sync now callers and upload reason lines checked');
