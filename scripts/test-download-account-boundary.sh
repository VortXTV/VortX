#!/usr/bin/env bash
# Downloads at the account boundary: the policy that decides which transfers end, which wait for their
# account and which finished downloads lose their address, then the places that apply it. No app build,
# network, transfer or saved app data.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
boundary_dir=$(mktemp -d "$PWD/app/build/download-account-boundary.XXXXXX")
cleanup() {
  rm -rf "$boundary_dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
nice -n 15 xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesShared/DownloadAccountBoundary.swift \
  app/Tests/DownloadAccountBoundaryTests.swift -o "$boundary_dir/download-account-boundary-tests"
"$boundary_dir/download-account-boundary-tests"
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

const models = read('app/SourcesShared/DownloadModels.swift');
const manager = read('app/SourcesShared/DownloadManager.swift');
const sync = read('app/SourcesShared/VortXSyncManager.swift');

// The record says who queued it: an account, or the signed-out device through a mark set when it is queued.
// An older index decodes both as absent, which is how a record whose owner is unknown is told apart.
check(models.includes('    var ownerAccountID: String? = nil\n') && models.includes('    var queuedSignedOut: Bool? = nil\n'),
  'a download record carries the account that queued it, or the mark of the signed-out device');
check(models.includes('    var heldForOwner: Bool? = nil\n'),
  'a download record can say a boundary held it for the account that queued it');

// A request captures the account owner of the device when it is made, and allows nothing once that owner
// is replaced. Every caller already checks `allows` before and after it resolves a source.
const requestOwner = slice(manager, 'struct NativeDownloadOwner {', '\n}\n');
check(requestOwner.includes('    let deviceOwner = CredentialScopeRegistry.shared.capture()\n')
  && ordered(requestOwner, ['var ownsDevice: Bool {', 'CredentialScopeRegistry.shared.isCurrent(deviceOwner)'])
  && ordered(requestOwner, ['var accountID: String? {', 'guard case .account(let id) = deviceOwner.scope else { return nil }', 'id.uuidString.lowercased()'])
  && ordered(requestOwner, ['func allows(_ stream: CoreStream) -> Bool {', 'ownsDevice && (!stream.isUsenet || isCurrent)']),
  'a request carries the account owner it was made for and allows nothing once another owner took the device');

// The record is made for that owner only while it still owns the device, after the one wait in download.
const enqueue = slice(manager, '    func download(stream: CoreStream, meta: PlaybackMeta, resolvedURL: URL,', '\n        store.upsert(record)');
check(enqueue.includes('nativeOwner: NativeDownloadOwner,') && !enqueue.includes('NativeDownloadOwner?'),
  'every download names the request that made it');
check(count(enqueue, 'await ') === 1 && ordered(enqueue, [
  'try await nativeUsenetLease.validateOwner()',
  'guard nativeOwner.ownsDevice else {',
  'settleLaunchBoundary()',
  'if let existing = store.records.first(',
  'var record = DownloadRecord(',
  'if let account = nativeOwner.accountID { record.ownerAccountID = account } else { record.queuedSignedOut = true }',
]), 'after its one wait a download is refused unless the requesting owner still owns the device, and the record names that owner or carries the signed-out mark');
const refusal = slice(enqueue, 'guard nativeOwner.ownsDevice else {', '\n        }\n');
check(ordered(refusal, ['nativeUsenetLease.close()', 'return DownloadRecord(', 'headers: nil, remoteURL: ""', 'state: .failed'])
  && !refusal.includes('store.') && !refusal.includes('fillAvailableSlots') && !refusal.includes('resume('),
  'a refused request closes the operation it resolved and saves, starts or resumes nothing');
check(!manager.includes('queueingAccountID') && !manager.includes('VortXSyncManager.shared.isSignedIn'),
  'the owner of a record is never read from the session at the moment the record is made');
// So this build never stores a record that names nobody: one that does was written by a build that
// recorded no owners, which is what lets a launch keep it for the owner it reads.
check(count(manager, 'store.upsert(') === 1,
  'a download record is stored in one place only, after it names who queued it');

// Applying the boundary: unfinished transfers go through the one removal path the remove control uses,
// one that cannot be removed yet still loses its address, and finished downloads only lose the address.
const apply = slice(manager, '    func applyAccountBoundary(_ owner: DownloadAccountBoundary.Owner, atLaunch: Bool = false) {', '\n    }\n');
check(ordered(apply, [
  'launchBoundarySettled = true',
  'boundaryOwner = owner',
  'let items = store.records.map { boundaryItem($0) }',
  'DownloadAccountBoundary.plan(for: owner, items: items, atLaunch: atLaunch)',
  'for id in plan.retire + plan.hold where store.record(id: id)?.state == .queued {',
  '$0.state = .paused',
  'for id in plan.hold {',
  '$0.heldForOwner = true',
  'pause(id: id)',
  'for id in plan.retire {',
  'cancel(id: id)',
  'forgetAddress(id: id)',
  'for id in plan.forgetAddress { forgetAddress(id: id) }',
  'if case .account(let account) = owner {',
  'for id in plan.claim { store.update(id: id) { $0.ownerAccountID = account; $0.queuedSignedOut = nil } }',
  'for id in plan.keepForDevice { store.update(id: id) { $0.queuedSignedOut = true } }',
  'for id in plan.resumeHeld {',
  '$0.heldForOwner = nil',
  'resume(id: id)',
]), 'the download manager names the new owner first, takes every ending or held transfer out of the queue, then holds, retires, forgets, claims and restarts exactly what the policy planned');
const item = slice(manager, '    private func boundaryItem(_ record: DownloadRecord) -> DownloadAccountBoundary.Item {', '\n    }\n');
check(ordered(item, [
  'ownerAccountID: record.ownerAccountID, queuedSignedOut: record.queuedSignedOut == true,',
  'isFinished: record.state == .completed',
  'isActive: record.state == .queued || record.state == .downloading',
  'isHeld: record.heldForOwner == true',
]), 'the policy sees who queued each record, whether it runs or waits, and whether a boundary held it');
// A held transfer the system still runs outside this process is left paused for the reconnection pass,
// which keeps a task only for a record that is still downloading and cancels any other.
const hold = slice(apply, 'for id in plan.hold {', '\n        }\n');
check(ordered(hold, ['pause(id: id)', 'if store.record(id: id)?.state == .downloading {', '$0.state = .paused', 'leavesSystemTask = true']),
  'holding a transfer the system runs outside this process pauses its record and asks the reconnection pass to stop it');
check(ordered(apply, ['if leavesSystemTask { reconnectInFlightDownloads(for: nil, hasInFlightRecords: true) }']),
  'a boundary that leaves a system task behind runs the reconnection pass');
check(manager.includes('        guard candidate.downloading, !candidate.isTorrent else { return false }\n')
  && slice(manager, '    private func recoveryCandidate(for record: DownloadRecord)', '\n    }\n').includes('downloading: record.state == .downloading)'),
  'the reconnection pass never takes up a task for a paused record, so a held transfer is never reconnected');
const forget = slice(manager, '    private func forgetAddress(id: UUID) {', '\n    }\n');
check(ordered(forget, ['$0.headers = nil', 'if $0.remoteURL != Self.nativeSourceMarker { $0.remoteURL = "" }']),
  'forgetting an address drops the request headers and the resolved address, and keeps the marker that holds none');
const hls = slice(manager, '    private func isHLSRecord(_ record: DownloadRecord) -> Bool {', '\n    }\n');
check(ordered(hls, ['if record.isHLSOffline || record.localFilename.hasSuffix(".movpkg") { return true }', 'URL(string: record.remoteURL)']),
  'a finished segmented download is still recognised once its address is forgotten');

// The launch boundary: the owner the saved session names is applied before this process starts, resumes or
// reconnects anything, once, unless a boundary applied since then already replaced it.
const settle = slice(manager, '    func settleLaunchBoundary() {', '\n    }\n');
check(ordered(settle, [
  'guard !launchBoundarySettled else { return }',
  'launchBoundarySettled = true',
  'guard let owner = VortXSyncManager.shared.launchDownloadOwner else { return }',
  'applyAccountBoundary(owner, atLaunch: true)',
]), 'the launch boundary applies the owner the saved session names, once, as a launch');
check(count(manager, 'atLaunch: true') === 1 && !sync.includes('atLaunch'),
  'only the launch keeps a record that names nobody for the owner it reads; a sign-out or a sign-in never does');

// Only the owner the last boundary named may start, resume or reconnect a transfer.
check(manager.includes('    private var boundaryOwner: DownloadAccountBoundary.Owner?\n') && count(manager, 'boundaryOwner = ') === 1,
  'the download manager keeps the owner the last boundary named, set by the boundary alone');
const may = slice(manager, '    private func mayTransfer(_ record: DownloadRecord) -> Bool {', '\n    }\n');
check(may.includes('DownloadAccountBoundary.mayTransfer(boundaryItem(record), under: boundaryOwner)'),
  'whether a transfer may run is the policy\'s answer for that owner');
const start = slice(manager, '    private func startQueued(_ record: DownloadRecord) -> DownloadStartDisposition {', '\n    }\n');
check(ordered(start, ['guard record.state == .queued else { return .deferred }', 'guard mayTransfer(record) else { return .deferred }', 'URL(string: record.remoteURL)']),
  'the one task starter starts nothing the owner of the device may not run, before it reads an address');
const resume = slice(manager, '    func resume(id: UUID) {', '\n    }\n');
check(ordered(resume, ['settleLaunchBoundary()', 'guard let record = store.record(id: id), mayTransfer(record) else { return }', '$0.state = .queued']),
  'resuming applies the launch owner, then changes nothing for a transfer the owner of the device may not run');
check(manager.includes('    private func fillAvailableSlots() {\n        settleLaunchBoundary()\n'),
  'the one task starter applies the launch boundary before it starts anything');
check(manager.includes('        barrier: HLSBackgroundEventBarrier? = nil\n    ) {\n        settleLaunchBoundary()\n'),
  'reconnecting the transfers the system kept running applies the launch boundary first');
check(count(manager, 'settleLaunchBoundary()') === 5 && count(manager, 'applyAccountBoundary(') === 2,
  'the download manager applies no boundary of its own beyond the launch owner the session manager read');

// The three boundaries, each from the durable or published fact that decides it.
const completeSignOut = slice(sync, '    private func completeSignOut(fence: AuthOperationCapture) -> Bool {', '\n    }\n');
const published = slice(completeSignOut, 'publishSignedOutState: {', '\n            })');
check(ordered(published, ['DownloadManager.shared.applyAccountBoundary(.signedOut)', 'self.token = nil', 'self.isSignedIn = false']),
  'the signed-out publication holds the account\'s unfinished transfers before it publishes the signed-out state');
const adopt = slice(sync, '    private func adopt(', '\n    enum AuthResult');
check(ordered(adopt, [
  'guard establishCredentialOwner(adoptedCapture) else { return false }',
  'DownloadManager.shared.applyAccountBoundary(.account(candidateAccount.id))',
  'self.token = token',
  'self.isSignedIn = true',
]), 'an adopting account ends another account\'s unfinished transfers and restarts its own held ones before it is published');
const restore = slice(sync, '    private func restore() {', '\n    }\n');
check(ordered(slice(restore, 'case .failure:', 'case .missing:'), ['return'])
  && !slice(restore, 'case .failure:', 'case .missing:').includes('Download'),
  'a launch that cannot read the saved session touches no download');
check(ordered(slice(restore, 'case .missing:', 'case let .value(value):'), ['reconcileDownloadsAtLaunch(.noAccount)', 'return']),
  'a launch with no saved session holds the unfinished transfers an account started');
check(ordered(slice(restore, '!p.token.isEmpty else {', '\n        }'), ['Keychain.set(nil, for: kcAccount)', 'reconcileDownloadsAtLaunch(.noAccount)', 'return']),
  'a launch that drops an unusable saved session holds the unfinished transfers an account started');
check(ordered(restore, ['!p.token.isEmpty else {', 'reconcileDownloadsAtLaunch(.account(p.account.id))', 'bindCredentialOwner(scope)']),
  'a launch reconciles the downloads against the saved account');
check(sync.includes('    private(set) var launchDownloadOwner: DownloadAccountBoundary.Owner?\n'),
  'the session manager keeps the owner its launch read from the saved session');
const launch = slice(sync, '    private func reconcileDownloadsAtLaunch(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(ordered(launch, ['launchDownloadOwner = owner', 'Task { @MainActor in', 'DownloadManager.shared.settleLaunchBoundary()'])
  && !launch.includes('applyAccountBoundary'),
  'the launch records the saved owner in the turn that reads it; the next main turn only settles what nothing settled yet');
check(count(sync, 'applyAccountBoundary(') === 2 && count(sync, 'reconcileDownloadsAtLaunch(') === 4
  && count(sync, 'launchDownloadOwner = ') === 1,
  'sign-out publication, adoption and launch are the only download boundaries in the session manager');

// The callers that read the result treat a refused request as not queued.
for (const file of ['app/SourcesiOS/DownloadQualityPickerView.swift', 'app/SourcesiOS/iOSBatchDownloadCoordinator.swift']) {
  check(count(read(file), 'if record.state == .failed || DownloadStore.shared.record(id: record.id)?.state == .failed {') === 1,
    `${file} counts a refused request as not queued`);
}

// Nothing else applies a boundary.
const callers = [];
const walk = dir => {
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const file = path.join(dir, entry.name);
    if (entry.isDirectory()) walk(file);
    else if (entry.name.endsWith('.swift') && read(file).includes('.applyAccountBoundary(')) callers.push(file);
  }
};
for (const dir of ['app/Sources', 'app/SourcesShared', 'app/SourcesTV', 'app/SourcesiOS']) walk(dir);
check(callers.sort().join(',') === 'app/SourcesShared/VortXSyncManager.swift',
  `only the session manager applies a download boundary (found: ${callers.join(', ') || 'none'})`);

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('DOWNLOAD_ACCOUNT_BOUNDARY_CONTRACT_GREEN');
NODE
