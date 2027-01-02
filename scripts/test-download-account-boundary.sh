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
# The production adoption, extracted byte for byte into its fixture: the download owner it names when a
# later guard returns early after the new session was saved.
node - "$boundary_dir" <<'NODE'
const fs = require('node:fs');
function extract(source, signature) {
  const begin = source.indexOf(signature);
  if (begin < 0 || source.indexOf(signature, begin + signature.length) >= 0)
    throw new Error(`Missing or ambiguous production declaration: ${signature}`);
  let depth = 0, opened = false, state = 'code', escaped = false;
  for (let i = begin; i < source.length; i++) {
    const c = source[i], next = source[i + 1];
    if (state === 'line') { if (c === '\n') state = 'code'; continue; }
    if (state === 'block') { if (c === '*' && next === '/') { state = 'code'; i++; } continue; }
    if (state === 'string') {
      if (escaped) escaped = false;
      else if (c === '\\') escaped = true;
      else if (c === '"') state = 'code';
      continue;
    }
    if (c === '/' && next === '/') { state = 'line'; i++; continue; }
    if (c === '/' && next === '*') { state = 'block'; i++; continue; }
    if (c === '"') { state = 'string'; continue; }
    if (c === '{') { depth++; opened = true; }
    if (c === '}' && opened && --depth === 0) return source.slice(begin, i + 1);
  }
  throw new Error(`Unterminated production declaration: ${signature}`);
}
const sync = fs.readFileSync('app/SourcesShared/VortXSyncManager.swift', 'utf8');
const adopt = extract(sync, 'func adopt(\n        token: String,');
const fixture = fs.readFileSync('app/Tests/AccountAdoptionDownloadBoundaryTests.swift', 'utf8');
const marker = '    /* PRODUCTION_ADOPT */';
if (fixture.split(marker).length !== 2) throw new Error('adoption fixture marker missing or repeated');
fs.writeFileSync(`${process.argv[2]}/AccountAdoptionDownloadBoundary.swift`,
  fixture.replace(marker, `    @discardableResult\n    ${adopt}`));
NODE
nice -n 15 xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesShared/DownloadAccountBoundary.swift \
  "$boundary_dir/AccountAdoptionDownloadBoundary.swift" -o "$boundary_dir/account-adoption-download-boundary-tests"
"$boundary_dir/account-adoption-download-boundary-tests"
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
const policy = read('app/SourcesShared/DownloadAccountBoundary.swift');

// The record says who queued it: an account, or the signed-out device through a mark set when it is queued.
// An older index decodes both as absent, which is how a record whose owner is unknown is told apart.
check(models.includes('    var ownerAccountID: String? = nil\n') && models.includes('    var queuedSignedOut: Bool? = nil\n'),
  'a download record carries the account that queued it, or the mark of the signed-out device');
check(models.includes('    var heldForOwner: Bool? = nil\n'),
  'a download record can say a boundary held it for the account that queued it');
check(models.includes('    var ownerUnknown: Bool? = nil\n'),
  'a download record can say nobody knows who queued it');

// A request captures the account owner of the device when it is made, and allows nothing once that owner
// is replaced. Every caller already checks `allows` before and after it resolves a source. The same owner
// bound again (a delayed restore bind, or the same account signing in again) is still that owner.
const requestOwner = slice(manager, 'struct NativeDownloadOwner {', '\n}\n');
check(requestOwner.includes('    let deviceOwner = CredentialScopeRegistry.shared.ownerMark()\n')
  && ordered(requestOwner, ['var ownsDevice: Bool {', 'CredentialScopeRegistry.shared.isSameOwner(deviceOwner)'])
  && !requestOwner.includes('isCurrent(deviceOwner)') && !requestOwner.includes('.capture()')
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
const apply = slice(manager, '    func applyAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(ordered(apply, [
  'launchBoundarySettled = true',
  'let plan = boundaryPlan(for: owner)',
  'boundaryOwner = owner',
  'disown(plan.disown)',
  'store.update(ids: (plan.retire + plan.hold).filter { store.record(id: $0)?.state == .queued }) {',
  '$0.state = .paused',
  'store.update(ids: plan.hold) { $0.heldForOwner = true }',
  'for id in plan.hold {',
  'pause(id: id)',
  'for id in plan.retire { cancel(id: id) }',
  'forgetAddress(ids: plan.retire + plan.forgetAddress)',
  'if case .account(let account) = owner {',
  'store.update(ids: plan.claim) {', '$0.ownerAccountID = account', '$0.queuedSignedOut = nil',
  '$0.originProfileID = nil', '$0.originViewerStamp = nil',
  'store.update(ids: plan.keepUnknown) { $0.ownerUnknown = true }',
  'if DownloadAccountBoundary.isCredentialOwner(owner, credentialAccountID: credentialOwnerAccountID) {',
  'resumeHeld(plan.resumeHeld)',
]) && count(apply, 'store.update(id:') === 1,
  'the download manager names the new owner first, takes every ending or held transfer out of the queue, then holds, retires, forgets, claims and restarts exactly what the policy planned, writing the index once for each kind of change');
// The process can stop after any write. What a boundary ends of the records nobody named is recorded as owned
// by nobody known, with no address, in its first write, and the step before an adopting account's save does
// the same, so a later launch ends those records instead of giving them to the account it reads.
const boundaryPlan = slice(manager, '    private func boundaryPlan(for owner: DownloadAccountBoundary.Owner) -> DownloadAccountBoundary.Plan {', '\n    }\n');
check(ordered(boundaryPlan, [
  'let firstOwner = DownloadAccountBoundary.isFirstOwner(',
  'owner, previous: boundaryOwner, launchOwner: VortXSyncManager.shared.launchDownloadOwner)',
  'return DownloadAccountBoundary.plan(for: owner, items: store.records.map { boundaryItem($0) }, firstOwner: firstOwner)',
]), 'a boundary plans for every record, the first owner decided from the launch owner and the last boundary');
const disown = slice(manager, '    private func disown(_ ids: [UUID]) {', '\n    }\n');
check(ordered(disown, ['store.update(ids: ids) {', '$0.ownerUnknown = true', '$0.headers = nil', 'if $0.remoteURL != Self.nativeSourceMarker { $0.remoteURL = "" }'])
  && count(disown, 'store.') === 1,
  'disowning records a transfer as owned by nobody known and forgets its address and headers in one write');
const firstWrite = apply.indexOf('disown(plan.disown)');
check(firstWrite >= 0 && ['store.update(', 'pause(id: id)', 'cancel(id: id)', 'forgetAddress(', 'resumeHeld(']
    .every(later => apply.indexOf(later) > firstWrite),
  'a boundary disowns what it ends of the records nobody named before any other write, pause, removal or restart');
const prepare = slice(manager, '    func prepareAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(prepare.includes('disown(boundaryPlan(for: owner).disown)')
  && prepare.split('\n').filter(line => line.trim() && !line.trim().startsWith('//')).length === 2,
  "the step before an adopting account's save only disowns what its boundary will end, and names no owner");
const batched = slice(read('app/SourcesShared/DownloadStore.swift'), '    func update(ids: [UUID], _ mutate: (inout DownloadRecord) -> Void) {', '\n    }\n');
check(ordered(batched, ['var next = records', 'for id in ids {', 'mutate(&copy)', 'guard changed else { return }', 'records = next', 'persist()'])
  && count(batched, 'persist()') === 1,
  'a batched store update writes the index once, after every record changed');
const item = slice(manager, '    private func boundaryItem(_ record: DownloadRecord) -> DownloadAccountBoundary.Item {', '\n    }\n');
check(ordered(item, [
  'ownerAccountID: record.ownerAccountID, queuedSignedOut: record.queuedSignedOut == true,',
  'ownerUnknown: record.ownerUnknown == true, isFinished: record.state == .completed',
  'isActive: record.state == .queued || record.state == .downloading',
  'isHeld: record.heldForOwner == true',
]), 'the policy sees who queued each record, whether it runs or waits, and whether a boundary held it');
// A held transfer the system still runs outside this process is left paused for the reconnection pass,
// which keeps a task only for a record that is still downloading and cancels any other.
const hold = slice(apply, 'for id in plan.hold {', '\n        }\n');
check(ordered(hold, ['pause(id: id)', 'if store.record(id: id)?.state == .downloading {', '$0.state = .paused', 'leavesSystemTask = true']),
  'holding a transfer the system runs outside this process pauses its record and asks the reconnection pass to stop it');
check(ordered(apply, [
  'let ownerChanged = boundaryOwner != owner',
  'boundaryOwner = owner',
  'guard !plan.isEmpty else {',
  'if ownerChanged { admitAfterBoundary(leavesSystemTask: false, admissionAsked: true) }',
  'boundaryHoldsAdmission = true',
  'store.update(ids: (plan.retire + plan.hold).filter { store.record(id: $0)?.state == .queued }) {',
  'resumeHeld(plan.resumeHeld)',
  'boundaryHoldsAdmission = false',
  'let admissionAsked = boundaryDeferredAdmission || ownerChanged',
  'admitAfterBoundary(leavesSystemTask: leavesSystemTask, admissionAsked: admissionAsked)',
]), 'a boundary starts nothing while it applies; it admits once afterwards, also when only the owner changed');
const admit = slice(manager, '    private func admitAfterBoundary(leavesSystemTask: Bool, admissionAsked: Bool) {', '\n    }\n');
check(ordered(admit, [
  'if schedulerCoordinator.pendingReconciliationCallbacks > 0 {',
  '} else if leavesSystemTask || (admissionAsked && store.records.contains(where: awaitsReconnection)) {',
  'reconnectInFlightDownloads(for: nil, hasInFlightRecords: true)',
  '} else if admissionAsked {',
  'fillAvailableSlots()',
]), 'the admission after a boundary waits for the reconnection pass to adopt what the system kept running');
check(manager.includes('    private func fillAvailableSlots() {\n        settleLaunchBoundary()\n        guard !boundaryHoldsAdmission else {\n            boundaryDeferredAdmission = true\n            return\n        }\n        guard schedulerCoordinator.beginDrain() else { return }\n'),
  'while a boundary applies, a freed slot starts nothing and the boundary admits once when it is done');
check(count(manager, 'boundaryHoldsAdmission = ') === 5 && count(manager, 'boundaryDeferredAdmission = ') === 4,
  'only a boundary, and the credential owner agreeing with it again, hold admission, and each releases it');
const awaits = slice(manager, '    private func awaitsReconnection(_ record: DownloadRecord) -> Bool {', '\n    }\n');
check(ordered(awaits, ['guard record.state == .downloading, taskForRecord[record.id] == nil else { return false }', 'return true']),
  'a record the system still runs with no task in this process waits for the reconnection pass');
check(manager.includes('        guard candidate.downloading, !candidate.isTorrent else { return false }\n')
  && slice(manager, '    private func recoveryCandidate(for record: DownloadRecord)', '\n    }\n').includes('downloading: record.state == .downloading)'),
  'the reconnection pass never takes up a task for a paused record, so a held transfer is never reconnected');
const finished = slice(manager, '                                didFinishDownloadingTo location: URL) {', '\n    /// Error path');
check(ordered(finished, [
  'guard let self else { return }',
  'guard let id = self.recoverRecordID(for: downloadTask, on: session, filename: taskFilename) else {',
  'if let dest, nativeStaging == nil { self.discardUnrecordedFile(dest) }',
  'return',
  'if let record = self.store.record(id: id) {',
  'switch DownloadAccountBoundary.finish(self.boundaryItem(record), under: self.boundaryOwner) {',
  'case .complete:',
  'case .retire:',
  'self.cancel(id: id)',
  'if let dest, nativeStaging == nil { self.discardUnrecordedFile(dest) }',
  'return',
  'case .hold:',
  'if let dest, nativeStaging == nil { try? FileManager.default.removeItem(at: dest) }',
  'self.store.update(id: id) { $0.state = .paused; $0.heldForOwner = true }',
  'self.clearTask(id: id)',
  'return',
  'case .pause:',
  'if let dest, nativeStaging == nil { try? FileManager.default.removeItem(at: dest) }',
  'self.store.update(id: id) { $0.state = .paused }',
  'self.clearTask(id: id)',
  'return',
  'if let record = self.store.record(id: id), self.sourceExpired(for: record)',
]) && count(finished, 'case .') === 4,
  'bytes the system finishes for a removed record, another account\'s record, one whose account is away, or one nobody named during a launch that could not read the owner are deleted before anything else reads them');
const discard = slice(manager, '    private func discardUnrecordedFile(_ file: URL) {', '\n    }\n');
check(ordered(discard, ['guard !store.records.contains(where: {', '$0.localFilename == file.lastPathComponent', 'try? FileManager.default.removeItem(at: file)']),
  'a finished file is deleted only when no record holds it');
const forget = slice(manager, '    private func forgetAddress(ids: [UUID]) {', '\n    }\n');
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
  'guard let owner = VortXSyncManager.shared.launchDownloadOwner else {',
  'launchBoundarySettled = true',
  'retireDetachedPeers()',
  'return',
  'applyAccountBoundary(owner)',
]), 'the launch boundary applies the owner the saved session names, once');
check(count(manager, 'DownloadAccountBoundary.isFirstOwner(') === 1 && count(manager, 'firstOwner: firstOwner') === 1
  && !sync.includes('firstOwner') && !sync.includes('isFirstOwner'),
  'only the first owner this process learns, decided by the download manager from the launch owner and the last boundary, settles a record that names nobody');

// Only the owner the last boundary named may start, resume or reconnect a transfer.
check(manager.includes('    private var boundaryOwner: DownloadAccountBoundary.Owner?\n') && count(manager, 'boundaryOwner = ') === 1,
  'the download manager keeps the owner the last boundary named, set by the boundary alone');
const may = slice(manager, '    private func mayTransfer(_ record: DownloadRecord) -> Bool {', '\n    }\n');
// An account binds its credentials before the boundary for it applies, and an adoption can stop in between.
// Every start path asks the policy with the owner the last boundary named and the credential owner now.
check(may.includes('DownloadAccountBoundary.mayTransfer(boundaryItem(record), under: boundaryOwner, credentialAccountID: credentialOwnerAccountID)')
  && may.split('\n').filter(line => line.trim() && !line.trim().startsWith('//')).length === 2,
  'whether a transfer may run is the policy\'s answer for that owner and the credentials bound now, and nothing else');
const mayNow = slice(policy, '    static func mayTransfer(_ item: Item, under owner: Owner?, credentialAccountID: String?) -> Bool {', '\n    }\n');
check(ordered(mayNow, [
  'guard mayTransfer(item, under: owner) else { return false }',
  'if isCredentialOwner(owner, credentialAccountID: credentialAccountID) { return true }',
  'return credentialAccountID == nil && item.ownerAccountID == nil && item.queuedSignedOut && !item.isHeld',
]), 'nothing starts, resumes or retries while the owner the last boundary named is not the credential owner, except the signed-out device\'s own transfer on its own credentials');
const credentialAccount = slice(manager, '    private var credentialOwnerAccountID: String? {', '\n    }\n');
check(ordered(credentialAccount, [
  'switch CredentialScopeRegistry.shared.capture().scope {',
  'case .signedOutDevice: return nil',
  'case .account(let id): return id.uuidString.lowercased()',
]), 'the credential owner is compared as a boundary names it: no account for the signed-out device, else its lower-case id');
const managerInit = slice(manager, '    override init() {', '\n    }\n');
const ownerObserver = 'NotificationCenter.default.addObserver(forName: VortXSyncManager.credentialScopeDidChangeNote,';
check(managerInit.includes(ownerObserver)
  && managerInit.indexOf(ownerObserver) < managerInit.indexOf('#if canImport(UIKit)')
  && ordered(managerInit.slice(managerInit.indexOf(ownerObserver)), ['queue: .main) { [weak self] _ in', 'Task { @MainActor in self?.credentialOwnerDidChange() }'])
  && count(manager, 'credentialOwnerDidChange()') === 2,
  'every change of credential owner reaches the download manager on every platform, on a later main turn');
const ownerChange = slice(manager, '    private func credentialOwnerDidChange() {', '\n    }\n');
check(ordered(ownerChange, [
  'guard DownloadAccountBoundary.isCredentialOwner(boundaryOwner, credentialAccountID: credentialOwnerAccountID) else { return }',
  'if let boundaryOwner {',
  'boundaryHoldsAdmission = true',
  'resumeHeld(boundaryPlan(for: boundaryOwner).resumeHeld)',
  'boundaryHoldsAdmission = false',
  'boundaryDeferredAdmission = false',
  'retryDownloadsAwaitingUnlock()',
  'admitAfterBoundary(leavesSystemTask: false, admissionAsked: true)',
]), 'once the credential owner is the owner the last boundary named again, what waited for it starts, held transfers included');
// A boundary clears the held mark only when the transfer can start again: with its account's credentials bound.
const resumeHeld = slice(manager, '    private func resumeHeld(_ ids: [UUID]) {', '\n    }\n');
check(ordered(resumeHeld, ['store.update(ids: ids) { $0.heldForOwner = nil }', 'for id in ids where store.record(id: id)?.state == .paused { resume(id: id) }'])
  && count(manager, 'resumeHeld(') === 3 && count(manager, '$0.heldForOwner = nil') === 1,
  'a held transfer loses its mark only where it starts again, at a boundary or a bind that names its account with its credentials bound');
const start = slice(manager, '    private func startQueued(_ record: DownloadRecord) -> DownloadStartDisposition {', '\n    }\n');
check(ordered(start, ['guard record.state == .queued else { return .deferred }', 'guard mayTransfer(record) else { return .deferred }', 'URL(string: record.remoteURL)']),
  'the one task starter starts nothing the owner of the device may not run, before it reads an address');
const resume = slice(manager, '    func resume(id: UUID) {', '\n    }\n');
check(ordered(resume, ['settleLaunchBoundary()', 'guard let record = store.record(id: id), mayTransfer(record) else { return }', '$0.state = .queued']),
  'resuming applies the launch owner, then changes nothing for a transfer the owner of the device may not run');
const unlockRetry = slice(manager, '    private func retryDownloadsAwaitingUnlock() {', '\n    }\n');
check(ordered(unlockRetry, [
  'guard let record = store.record(id: id), record.state == .paused else { continue }',
  'guard mayTransfer(record) else {',
  'awaitingUnlockRetry.insert(id)',
  '$0.errorText = nil',
  'resume(id: id)',
]), 'a retry after an unlock keeps waiting, line included, for a transfer the owner of the device may not run');
check(manager.includes('    private func fillAvailableSlots() {\n        settleLaunchBoundary()\n'),
  'the one task starter applies the launch boundary before it starts anything');
const reconnectPass = slice(manager, '        barrier: HLSBackgroundEventBarrier? = nil\n    ) {\n', '\n    }\n');
check(ordered(reconnectPass, [
  'guard !sessions.isEmpty else {',
  'fillAvailableSlots()',
  'schedulerCoordinator.beginReconciliation(callbackCount: sessions.count)',
  'settleLaunchBoundary()',
  'for session in sessions { reconnect(session: session, barrier: barrier) }',
]) && !reconnectPass.slice(0, reconnectPass.indexOf('schedulerCoordinator.beginReconciliation')).includes('settleLaunchBoundary()'),
  'reconnecting closes admission before it applies the launch boundary, so the boundary admits only after adoption');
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
  'self.token = token',
  'self.isSignedIn = true',
]) && adopt.indexOf('DownloadManager.shared.applyAccountBoundary(.account(candidateAccount.id))') < adopt.indexOf('self.token = token'),
  'an adopting account ends another account\'s unfinished transfers and restarts its own held ones before it is published');
const acquired = '        ) else { return false }\n';
const savedToBoundary = slice(adopt, acquired, 'DownloadManager.shared.applyAccountBoundary(.account(candidateAccount.id))')
  .slice(acquired.length).split('\n').filter(line => !line.trim().startsWith('//')).join('\n');
check(savedToBoundary !== '' && !savedToBoundary.includes('return') && !savedToBoundary.includes('guard')
  && count(adopt, 'applyAccountBoundary(') === 1,
  'the adoption names its account as the owner of the downloads in the step after its session is saved, before any guard can return');
check(ordered(adopt, [
  'certifying: {',
  'DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: candidateAccount.id)',
  'DownloadManager.shared.prepareAccountBoundary(.account(candidateAccount.id))',
  'let saved = self.persist(token: token, account: candidateAccount, dataKey: dataKey)',
  '        ) else { return false }',
  'DownloadManager.shared.applyAccountBoundary(.account(candidateAccount.id))',
]) && count(sync, 'prepareAccountBoundary(') === 1,
  'ahead of its save, the adoption disowns what the boundary for its account will end of the downloads from before the update');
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

// The picker and batch both require a genuine queued transfer. A failed or missing
// replacement can never consume a failed original.
const batch = read('app/SourcesiOS/iOSBatchDownloadCoordinator.swift');
check(batch.includes('if record.state == .failed || DownloadStore.shared.record(id: record.id)?.state == .failed { return .noSource }'),
  'batch refuses a failed request even if no record was saved');
const swap = slice(batch, '    private func performRetrySwap(failedRecordID id: UUID, plan: RetryPlan) {', '\n    private func finish(');
check(ordered(swap, [
  'plan.owner.isCurrent, plan.owner.allows(plan.alternate)',
  'row.state == .failed, row.matchesPlayback(plan.pm)',
  'guard BadSourceAutoRetrySetting.isEnabled(), stillFailed()',
  'let record = await DownloadManager.shared.download(',
  'nativeOwner: plan.owner',
  'guard stillFailed(), record.id != id, record.state != .failed',
  'let saved = store.record(id: record.id), saved.state != .failed',
  'saved.matchesPlayback(plan.pm), saved.remoteURL == fallback.absoluteString else { return }',
  'DownloadManager.shared.cancel(id: id)',
]), 'a batch retry never drops the original for a refused, missing, superseded or unrelated replacement');

// A download from a listed source belongs to the owner the list was requested for. The owner is captured
// when the sources are requested and checked at the tap, never captured fresh at the tap.
const picker = read('app/SourcesiOS/DownloadQualityPickerView.swift');
const pickerRequest = slice(picker, 'struct DownloadPickerRequest: Identifiable {', '\n}\n');
check(pickerRequest.includes('    let owner: NativeDownloadOwner\n') && pickerRequest.includes('self.owner = owner'),
  'a picker request carries the owner its sources were listed for');
check(count(picker.replace(/\s+/g, ' '), 'DownloadPickCoordinator.startDownload( chosen: chosen, providers: request.providers, '
  + 'meta: request.meta, episode: request.episode, owner: request.owner, episodeReleaseDate: request.episodeReleaseDate, minimum: settings.minimum(for: request.meta))') === 1,
  'the picker starts a download for the owner its request was built for');
const pickStart = slice(picker, '    static func startDownload(chosen: CoreStream,', '\n    }\n');
check(ordered(pickStart, ['owner: NativeDownloadOwner', 'owner.isCurrent && owner.allows(chosen)',
  'guard current(), DownloadSourcePolicy.permits(chosen, episode: episode, minimum: minimum) else { return false }',
  'await DebridCoordinator.shared.resolvedPlaybackRef(', 'guard current()',
  'DownloadSourcePolicy.permits(chosen, episode: episode, minimum: minimum, resolved: url)',
  'await DownloadManager.shared.download(',
  'stream: chosen', 'nativeOwner: owner', 'guard record.state != .failed, let saved = DownloadStore.shared.record(id: record.id)',
  'saved.state != .failed && saved.matchesPlayback(meta)']) && !pickStart.includes('NativeDownloadOwner()'),
  'the picker checks the original owner before and after resolution and confirms a saved transfer of the chosen video');
const ios = read('app/SourcesiOS/iOSDetailView.swift');
check(count(ios, '@State private var sourcesOwner = NativeDownloadOwner()') === 2 && count(ios, 'sourcesOwner = NativeDownloadOwner()') === 9,
  'the movie page and the episode page each keep the owner their sources were requested for');
const recoveredMovie = slice(ios, '    private func adoptRecoveredIMDbID(', '\n    }\n');
check(ordered(recoveredMovie, ['requestType == "movie"', 'sourcesOwner = NativeDownloadOwner()',
  'core.loadMeta(type: requestType, id: imdb, streamType: requestType, streamId: imdb)']),
  'a recovered movie captures the owner before requesting its sources');
check(ordered(slice(ios, '    private func loadMovieStreamsIfNeeded() {', '\n    }\n'),
  ['sourcesOwner = NativeDownloadOwner()', 'core.loadMeta(type: effectiveType, id: metaRequestID, streamType: effectiveType, streamId: streamId)'])
  && ordered(slice(ios, '    private func refindMovieSources() {', '\n    }\n'), ['sourcesOwner = NativeDownloadOwner()', 'core.refindSources(']),
  'the movie page captures the owner as it requests its sources');
const episodeStreams = slice(ios, 'struct iOSEpisodeStreams: View {', '\n}\n\n');
const episodeLoads = episodeStreams.split('core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId:').length - 1;
const episodeRefinds = episodeStreams.split('core.refindSources(type: "series"').length - 1;
const episodeCaptured = episodeStreams.split(/sourcesOwner = NativeDownloadOwner\(\)\n\s+(?:currentVideo = moved\n\s+)?core\.(?:loadMeta\(type: "series", id: meta\.id, streamType: "series", streamId:|refindSources\(type: "series")/).length - 1;
// The manual handoff must acquire its own owner even when the refind feature is off.
const manualHandoff = slice(episodeStreams, 'if manualEpisodeSourceID == shownVideo.id, !requestedManualSources {', '} else if core.metaDetails');
check(ordered(manualHandoff, ['requestedManualSources = true', 'if refindEnabled {', 'refindEpisodeSources()', '} else {',
  'sourcesOwner = NativeDownloadOwner()', 'core.loadMeta(type: "series", id: meta.id, streamType: "series", streamId: shownVideo.id)']),
  'manual episode recovery refinds sources or requests the shown episode under its current owner');
check(episodeLoads === 3 && episodeRefinds === 1 && episodeCaptured === episodeLoads + episodeRefinds,
  `the episode page captures the owner right before each request for its sources (loads ${episodeLoads}, refinds ${episodeRefinds}, captured ${episodeCaptured})`);
for (const handler of ['movieDownloadHandler', 'episodeDownloadHandler', 'episodeDownloadWithAddonHandler']) {
  const body = slice(ios, `    private var ${handler}:`, '\n    }\n');
  check(ordered(body, ['let owner = sourcesOwner', 'guard owner.ownsDevice else { return }', 'owner: owner)']) && !body.includes('NativeDownloadOwner()'),
    `${handler} downloads for the owner its source list was requested for and refuses once that owner left`);
}
check(slice(ios, '    private func presentMovieDownloadPicker() {', '\n    }\n').includes('owner: sourcesOwner'),
  'the movie picker carries the owner the movie sources were requested for');
check(ordered(slice(ios, '    private func presentSeriesDownloadPicker(_ video: CoreVideo) async {', '\n    }\n'),
  ['let owner = NativeDownloadOwner()', 'core.loadMeta(type: "series", id: m.id, streamType: "series", streamId: video.id)',
   'guard downloads.permitsLibrary, owner.isCurrent, owner.ownsDevice, !groups.isEmpty else { return }',
   'downloadPicker = DownloadPickerRequest(', 'owner: owner, episodeReleaseDate: ReleaseAgenda.automaticEpisodeDate(video.released))']),
  'the series picker captures the owner before it requests the episode sources');
const tv = read('app/SourcesTV/DetailView.swift');
check(count(tv, '@State private var sourcesOwner = NativeDownloadOwner()') === 1 && !tv.includes('let owner = NativeDownloadOwner()'),
  'the Apple TV source list keeps the owner its sources were requested for and never captures one at the tap');
const tvChip = slice(tv, 'if actionRows.showsDownload, best != nil, let meta {', 'WatchlistChip()');
check(tvChip.indexOf('downloadChip(ready: watchReady) {') >= 0 &&
  tvChip.indexOf('downloadSettings.candidates(') > tvChip.indexOf('downloadChip(ready: watchReady) {'),
  'Apple TV drawing a Download button must not rank the entire list');
check(ordered(tvChip, ['downloadChip(ready: watchReady) {', 'let owner = sourcesOwner', 'guard owner.ownsDevice, owner.isCurrent else { return }',
  'let candidate = downloadSettings.candidates(', 'requestDownload {', 'guard owner.ownsDevice, owner.isCurrent, self.meta == meta',
  'downloadSettings.candidates(sourceList.groups, meta: meta, continuity: remembered,',
  'pin: sourcePin, cached: debridCache.cachedHashes).first == candidate', 'else { return }',
  'Task { await downloadBest(candidate, owner: owner) }']),
  'Apple TV Download best refuses once the owner its list was requested for left');
check(tv.includes('        .onAppear {\n            sourceHandoff.appear()\n            sourcesOwner = NativeDownloadOwner()\n            sourceList.bind(core: core, torbox: torboxSearch, singularity: sourceIndex,')
  && tv.includes('        .onChange(of: SourceRefreshKey(publication: auxiliaryTarget, server: mediaServerTarget), initial: false) { _, _ in\n            sourcesOwner = NativeDownloadOwner()\n')
  && ordered(slice(tv, '    private func refindSources() {', '\n    }\n'), ['sourcesOwner = NativeDownloadOwner()', 'performRefindLoad?()']),
  'the Apple TV source list captures the owner as it requests its sources');
const tvDownload = slice(tv, 'private func downloadBest(_ best: CoreStream, owner: NativeDownloadOwner) async {', '\n    }\n');
check(ordered(tvDownload, ['owner.allows(best)', 'guard let pm = meta', 'await DebridCoordinator.shared.resolvedPlaybackRef(',
  'for: best, episode: hint', 'guard targetIsCurrent(', 'owner.isCurrent, owner.allows(best)',
  'targetIsCurrent(videoID: targetVideoID, generation: targetGeneration)',
  'DownloadSourcePolicy.permits(best, episode: hint, minimum: downloadSettings.minimum(for: pm), resolved: url)',
  'await DownloadManager.shared.download(stream: best, meta: pm, resolvedURL: url,',
  'nativeUsenetLease: ref?.nativeUsenetLease, nativeOwner: owner,']) && !tvDownload.includes('NativeDownloadOwner()'),
  'Apple TV keeps the chosen stream, episode and captured owner through resolution and download');

// A transfer held for its account says why it waits, on every row that shows it.
const heldLine = 'Paused until the account that started it signs in again.';
check(manager.includes(`    static let heldForAccountNote = String(localized: "${heldLine}")\n`) && !/[\u2013\u2014]/.test(heldLine),
  'the held line is one plain sentence kept with the download manager\'s other row strings');
for (const [file, line] of [
  ['app/SourcesiOS/DownloadQueueView.swift', 'record.heldForOwner == true ? DownloadManager.heldForAccountNote : (record.errorText ?? String(localized: "Paused at \\(pct)%"))'],
  ['app/SourcesiOS/iOSRootView.swift', 'record.heldForOwner == true ? DownloadManager.heldForAccountNote : (record.errorText ?? String(localized: "Paused"))'],
  ['app/SourcesTV/TVDownloadsView.swift', 'record.heldForOwner == true ? DownloadManager.heldForAccountNote : String(localized: "Paused")'],
]) {
  const body = read(file);
  check(ordered(body, ['case .paused:', line]), `${file} shows the held line on a paused row held for its account`);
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
