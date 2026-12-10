#!/usr/bin/env bash
# Mac quit while playing: the pure reply policy, then the wiring of the deferred AppKit termination.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
quit_dir=$(mktemp -d "$PWD/app/build/mac-quit-upload.XXXXXX")
trap 'rm -rf "$quit_dir"' EXIT
xcrun swiftc -swift-version 6 -parse-as-library -strict-concurrency=complete -warnings-as-errors -j 2 \
  app/SourcesShared/MacQuitUploadPolicy.swift app/Tests/MacQuitUploadPolicyTests.swift -o "$quit_dir/policy"
"$quit_dir/policy"
node - <<'NODE'
const fs = require('node:fs');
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

const app = read('app/SourcesiOS/VortXiOSApp.swift');
const delegate = slice(app, 'final class MacAppDelegate: NSObject, NSApplicationDelegate {', '\n}\n#endif');
const terminate = slice(delegate, '    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {', '\n    }\n');
check(/MacQuitUploadPolicy\.Gate\(uploadDue: VortXSyncManager\.shared\.quitUploadIsDue\)/.test(terminate),
  'the quit request asks the sync manager whether an upload is due');
check(/if gate\.awaitsUpload \{/.test(terminate), 'the upload and its bound start only when an upload is due');
const dueBlock = slice(terminate, 'if gate.awaitsUpload {', '\n        }\n');
check(/await VortXSyncManager\.shared\.uploadForQuit\(\)/.test(dueBlock), 'a due upload runs the quit upload');
check(/Task\.sleep\(nanoseconds: UInt64\(MacQuitUploadPolicy\.uploadBound \* 1_000_000_000\)\)/.test(dueBlock),
  'the wait for the upload is bounded by the policy');
check(count(dueBlock, '$0.uploadDidSettle()') === 2, 'the upload finishing and the bound passing both settle the gate');
check(/NodeServer\.stop \{/.test(terminate) && /\$0\.serverDidStop\(stopped\)/.test(terminate),
  'the streaming server result still decides the reply');
check(count(terminate, 'return .terminateLater') === 2 && !/return \.terminate(Now|Cancel)/.test(terminate),
  'termination is deferred through AppKit, never answered synchronously');
check(count(delegate, 'reply(toApplicationShouldTerminate:') === 1, 'AppKit is answered at one place');
const resolve = slice(delegate, '    private func resolveQuit(', '\n    }\n');
check(/guard var current = quit, current\.id == id else \{ return \}/.test(resolve),
  'a late callback of an earlier quit request cannot answer a newer one');
// The main thread is never blocked for the upload: no semaphore, sleep or nested run loop in the delegate.
for (const blocking of ['DispatchSemaphore', '.wait(', 'Thread.sleep', 'usleep(', 'RunLoop.', 'DispatchQueue.main.sync', 'DispatchGroup']) {
  check(!delegate.includes(blocking), `the quit path must not block the main thread (${blocking})`);
}

const sync = read('app/SourcesShared/VortXSyncManager.swift');
const due = slice(sync, '    var quitUploadIsDue: Bool {', '\n    }\n');
check(/MacQuitUploadPolicy\.uploadIsDue\(signedIn: isSignedIn, pendingPush: hasPendingPush,\s*playbackHeld: nativePushQueue\.holdsPlayback\)/.test(due),
  'an upload is due for pending work or a playing player');
const upload = slice(sync, '    func uploadForQuit() async {', '\n    }\n');
const flushAt = upload.indexOf('CoreBridge.shared.flushNativeProgress()');
const pushAt = upload.indexOf('await flushBackgroundSync(capture: capture, dataKey: dataKey)');
check(flushAt >= 0 && pushAt > flushAt, 'the quit upload writes held progress first, then runs the background flush');
check(!upload.includes('waitUpTo'), 'the quit upload never waits synchronously for the progress write');

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('MAC_QUIT_UPLOAD_CONTRACT_GREEN');
NODE
