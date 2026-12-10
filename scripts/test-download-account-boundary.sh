#!/usr/bin/env bash
# Downloads at the account boundary: the policy that decides which transfers end and which finished
# downloads lose their address, then the places that apply it. No app build, network, transfer or saved
# app data.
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

// The record says which account queued it. Older indexes decode the field as absent.
check(models.includes('    var ownerAccountID: String? = nil\n'), 'a download record carries the account that queued it');
const enqueue = slice(manager, '    func download(stream: CoreStream, meta: PlaybackMeta, resolvedURL: URL,', '\n        store.upsert(record)');
check(ordered(enqueue, ['var record = DownloadRecord(', 'record.ownerAccountID = Self.queueingAccountID()']),
  'a queued download is recorded for the account that queued it before it is saved');
const queueing = slice(manager, '    private static func queueingAccountID() -> String? {', '\n    }\n');
check(queueing.includes('VortXSyncManager.shared') && queueing.includes('isSignedIn') && queueing.includes('account?.id'),
  'the queueing account is the signed-in account, or none');

// Applying the boundary: unfinished transfers go through the one removal path the remove control uses,
// one that cannot be removed yet still loses its address, and finished downloads only lose the address.
const apply = slice(manager, '    func applyAccountBoundary(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(ordered(apply, [
  'DownloadAccountBoundary.plan(for: owner, items:',
  'isFinished: record.state == .completed',
  'for id in plan.retire where store.record(id: id)?.state == .queued {',
  '$0.state = .paused',
  'for id in plan.retire {',
  'cancel(id: id)',
  'forgetAddress(id: id)',
  'for id in plan.forgetAddress { forgetAddress(id: id) }',
  'if case .account(let account) = owner {',
  'for id in plan.claim { store.update(id: id) { $0.ownerAccountID = account } }',
]), 'the download manager takes every retiring transfer out of the queue, then retires, forgets and claims exactly what the policy planned');
const forget = slice(manager, '    private func forgetAddress(id: UUID) {', '\n    }\n');
check(ordered(forget, ['$0.headers = nil', 'if $0.remoteURL != Self.nativeSourceMarker { $0.remoteURL = "" }']),
  'forgetting an address drops the request headers and the resolved address, and keeps the marker that holds none');
check(count(manager, 'applyAccountBoundary(') === 1, 'the download manager never applies a boundary on its own');
const hls = slice(manager, '    private func isHLSRecord(_ record: DownloadRecord) -> Bool {', '\n    }\n');
check(ordered(hls, ['if record.isHLSOffline || record.localFilename.hasSuffix(".movpkg") { return true }', 'URL(string: record.remoteURL)']),
  'a finished segmented download is still recognised once its address is forgotten');

// The three boundaries, each from the durable or published fact that decides it.
const completeSignOut = slice(sync, '    private func completeSignOut(fence: AuthOperationCapture) -> Bool {', '\n    }\n');
const published = slice(completeSignOut, 'publishSignedOutState: {', '\n            })');
check(ordered(published, ['DownloadManager.shared.applyAccountBoundary(.signedOut)', 'self.token = nil', 'self.isSignedIn = false']),
  'the signed-out publication ends the unfinished transfers before it publishes the signed-out state');
const adopt = slice(sync, '    private func adopt(', '\n    enum AuthResult');
check(ordered(adopt, [
  'guard establishCredentialOwner(adoptedCapture) else { return false }',
  'DownloadManager.shared.applyAccountBoundary(.account(candidateAccount.id))',
  'self.token = token',
  'self.isSignedIn = true',
]), 'an adopting account ends another account\'s unfinished transfers before it is published');
const restore = slice(sync, '    private func restore() {', '\n    }\n');
check(ordered(slice(restore, 'case .failure:', 'case .missing:'), ['return'])
  && !slice(restore, 'case .failure:', 'case .missing:').includes('Download'),
  'a launch that cannot read the saved session touches no download');
check(ordered(slice(restore, 'case .missing:', 'case let .value(value):'), ['reconcileDownloadsAtLaunch(.noAccount)', 'return']),
  'a launch with no saved session ends the unfinished transfers an account started');
check(ordered(slice(restore, '!p.token.isEmpty else {', '\n        }'), ['Keychain.set(nil, for: kcAccount)', 'reconcileDownloadsAtLaunch(.noAccount)', 'return']),
  'a launch that drops an unusable saved session ends the unfinished transfers an account started');
check(ordered(restore, ['!p.token.isEmpty else {', 'reconcileDownloadsAtLaunch(.account(p.account.id))', 'bindCredentialOwner(scope)']),
  'a launch reconciles the downloads against the saved account');
const launch = slice(sync, '    private func reconcileDownloadsAtLaunch(_ owner: DownloadAccountBoundary.Owner) {', '\n    }\n');
check(ordered(launch, ['Task { @MainActor in', 'DownloadManager.shared.applyAccountBoundary(owner)']),
  'the launch reconcile runs after the session manager finished initializing');
check(count(sync, 'applyAccountBoundary(') === 3 && count(sync, 'reconcileDownloadsAtLaunch(') === 4,
  'sign-out publication, adoption and launch are the only download boundaries in the session manager');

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
