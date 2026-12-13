#!/usr/bin/env bash
# Notification observers on main-actor code, reached from a background thread: the hazard behind the 0.5.8 build
# 303 Mac crash (the source list's usenet memory observer, checked in scripts/test-usenet-release-memory.sh).
# NotificationCenter calls an observer synchronously on the posting thread. A closure or selector that Swift 6
# isolates to the main actor checks its executor first and traps when that thread is not main.
#
#  1. Selector declarations: AVPlayerEngineController's item observers (AVPlayerItem may post on another thread)
#     and MPVMetalViewController's route-change observer (posted on a secondary thread), as declared in the
#     production source, each with a probe body in a @MainActor class. One process per selector.
#  2. Selector entries: the same production entries verbatim, against stand-in handlers; the handling runs on
#     the main actor however the note arrives.
#  3. SwiftUI observers: onReceive actions are main-actor isolated. These confirmed observers of notifications
#     posted off main receive on the main queue first. A source contract: no unit runner can host those views.
#
# No app build, player, network, account or saved app data. The build directory goes when the script ends,
# along with app/build when this run created it.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p app/build
isolation_dir=$(mktemp -d "$PWD/app/build/offmain-notification-isolation.XXXXXX")
cleanup() {
  rm -rf "$isolation_dir"
  rmdir app/build 2>/dev/null || true
}
trap cleanup EXIT
host_arch="$(uname -m)"
case "$host_arch" in arm64|x86_64) ;; *) echo 'Unsupported host architecture' >&2; exit 2 ;; esac
host_sdk="$(xcrun --sdk macosx --show-sdk-path)"
swift_flags=(-parse-as-library -swift-version 6 -strict-concurrency=complete -warnings-as-errors
  -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk"
  -module-cache-path "$isolation_dir/module-cache")
selectors=(didPlayToEnd failedToEnd mediaSelectionDidChange audioRouteChanged)
failed=0

# Each production selector: its declaration with a probe body, and its whole entry verbatim.
node - "$isolation_dir" "${selectors[@]}" <<'JS'
const fs = require("fs");
const [out, ...names] = process.argv.slice(2);
const files = {
  didPlayToEnd: "app/Sources/Player/AVPlayerEngine.swift",
  failedToEnd: "app/Sources/Player/AVPlayerEngine.swift",
  mediaSelectionDidChange: "app/Sources/Player/AVPlayerEngine.swift",
  audioRouteChanged: "app/Sources/Player/MPVMetalViewController.swift",
};
function fail(message) { console.error(message); process.exit(1); }
function entry(file, name) {
  const source = fs.readFileSync(file, "utf8");
  const pattern = new RegExp(`^ *@objc\\b[^\\n{]*\\bfunc ${name}\\(_ note: Notification\\) *\\{ *$`, "gm");
  const found = [...source.matchAll(pattern)];
  if (found.length !== 1) fail(`${file}: expected one @objc ${name}(_ note: Notification), found ${found.length}`);
  const begin = found[0].index, open = source.indexOf("{", begin);
  let depth = 0, quoted = false, escaped = false, lineComment = false;
  for (let i = open; i < source.length; i++) {
    const c = source[i], n = source[i + 1];
    if (lineComment) { if (c === "\n") lineComment = false; continue; }
    if (quoted) { if (escaped) escaped = false; else if (c === "\\") escaped = true; else if (c === '"') quoted = false; continue; }
    if (c === "/" && n === "/") { lineComment = true; i++; continue; }
    if (c === '"') { quoted = true; continue; }
    if (c === "{") depth++;
    if (c === "}" && --depth === 0) return { header: source.slice(begin, open).trimEnd(), whole: source.slice(begin, i + 1) };
  }
  fail(`${file}: ${name} is unbalanced`);
}
const entries = names.map(name => ({ name, ...entry(files[name], name) }));
function splice(fixture, marker, text) {
  const source = fs.readFileSync(fixture, "utf8");
  if (!source.includes(`    // ${marker}\n`)) fail(`${fixture}: ${marker} marker missing`);
  return source.replace(`    // ${marker}\n`, text + "\n");
}
fs.writeFileSync(`${out}/declarations.swift`, splice("app/Tests/SelectorObserverIsolationTests.swift",
  "PRODUCTION_DECLARATIONS", entries.map(e => `${e.header} { SelectorProbe.calls.record("${e.name}") }`).join("\n")));
fs.writeFileSync(`${out}/entries.swift`, splice("app/Tests/SelectorObserverDeliveryTests.swift",
  "PRODUCTION_ENTRIES", entries.map(e => e.whole).join("\n\n")));
JS

printf '%s\n' 'Selector declarations taking a post from a background thread (one process each)'
nice -n 15 xcrun swiftc "${swift_flags[@]}" "$isolation_dir/declarations.swift" -o "$isolation_dir/declarations"
for selector in "${selectors[@]}"; do
  status=0
  perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' 60 "$isolation_dir/declarations" "$selector" || status=$?
  if [ "$status" -ne 0 ]; then
    printf 'FAIL: the %s declaration ended with status %s on a post from a background thread\n' "$selector" "$status"
    failed=1
  fi
done

printf '%s\n' 'Selector entries handing the note to the main actor'
status=0
nice -n 15 xcrun swiftc "${swift_flags[@]}" app/Sources/Player/MainActorNotificationDelivery.swift \
  "$isolation_dir/entries.swift" -o "$isolation_dir/entries" || status=$?
if [ "$status" -eq 0 ]; then
  perl -e 'alarm shift; exec @ARGV or die "$ARGV[0]: $!\n"' 120 "$isolation_dir/entries" || status=$?
fi
if [ "$status" -ne 0 ]; then
  printf 'FAIL: the selector entries did not hand every note to the main actor (status %s)\n' "$status"
  failed=1
fi

printf '%s\n' 'SwiftUI observers of notifications posted off main receive on the main queue first'
status=0
node - <<'JS' || status=$?
const fs = require("fs");
// [file, notification, why it can arrive off main]
const sites = [
  ["app/SourcesShared/SettingsChangeRecorder.swift", "UserDefaults.didChangeNotification",
    "defaults written on the usenet memory's save queue, RemoteConfig's actor, trickplay lookups"],
  ["app/Sources/PlayerScreen.swift", "UserDefaults.didChangeNotification",
    "the usenet memory saves on its own queue after the first frame records a played release"],
  ["app/SourcesTV/TVPlayerView.swift", "UserDefaults.didChangeNotification",
    "the usenet memory saves on its own queue after the first frame records a played release"],
  ["app/SourcesiOS/iOSRootView.swift", "SIMKLContinueWatchingShadow.changedNote",
    "SIMKL sign-out clears the shadow on the SIMKLAuth actor"],
  ["app/SourcesTV/HomeView.swift", "SIMKLContinueWatchingShadow.changedNote",
    "SIMKL sign-out clears the shadow on the SIMKLAuth actor"],
];
let failed = 0;
for (const [file, name, why] of sites) {
  const source = fs.readFileSync(file, "utf8");
  const escaped = name.replace(/\./g, "\\.");
  const observers = source.match(new RegExp(`\\.onReceive\\(NotificationCenter\\.default\\.publisher\\(for: ${escaped}\\)`, "g")) || [];
  const hopped = source.match(new RegExp(
    `\\.onReceive\\(NotificationCenter\\.default\\.publisher\\(for: ${escaped}\\)\\s*\\.receive\\(on: DispatchQueue\\.main\\)\\)`, "g")) || [];
  if (observers.length === 0) { console.log(`FAIL: ${file} no longer observes ${name}`); failed++; continue; }
  if (hopped.length !== observers.length) {
    console.log(`FAIL: ${file}: ${observers.length - hopped.length} onReceive of ${name} without receive(on: DispatchQueue.main) (${why})`);
    failed++;
    continue;
  }
  console.log(`PASS: ${file} receives ${name} on the main queue`);
}
process.exit(failed ? 1 : 0);
JS
if [ "$status" -ne 0 ]; then failed=1; fi

if [ "$failed" -ne 0 ]; then
  printf '%s\n' 'Off-main notification isolation checks failed' >&2
  exit 1
fi
printf '%s\n' 'Off-main notification isolation checks passed'
