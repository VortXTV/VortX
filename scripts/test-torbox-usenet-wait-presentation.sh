#!/usr/bin/env bash
# TorBox usenet wait rows: the Apple presentation (what a source row shows and says while a viewer waits for an
# uncached NZB on TorBox) replayed against the shared vectors, plus the ticket a detail screen holds for one
# explicit play. Then the presentation and the wait are type checked for tvOS, tvOS Lite, iOS and macOS, and the
# screens are checked for the wiring every platform needs. No app build, device, account or network.
# Usage: scripts/test-torbox-usenet-wait-presentation.sh [path/to/torbox-wait-row-vectors.json]
set -euo pipefail
cd "$(dirname "$0")/.."
fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

vectors="${1:-scripts/tests/fixtures/torbox-wait-row-vectors.json}"
[[ -f "$vectors" ]] || fail "vectors file not found: $vectors"

mkdir -p app/build
dir=$(mktemp -d app/build/torbox-wait-presentation.XXXXXX)
trap 'rm -rf "$dir"' EXIT
export CLANG_MODULE_CACHE_PATH="$dir/mc"
export SWIFT_MODULE_CACHE_PATH="$dir/mc"

sources=(app/SourcesShared/TorBoxUsenetWait.swift app/SourcesShared/TorBoxUsenetWaitPresentation.swift)
nice -n 15 xcrun swiftc -j 1 -num-threads 1 -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -module-cache-path "$dir/mc" \
  "${sources[@]}" app/Tests/TorBoxUsenetWaitPresentationTests.swift -o "$dir/presentation"
"$dir/presentation" "$vectors"

check() {
  local sdk=$1 target=$2
  shift 2
  nice -n 15 xcrun --sdk "$sdk" swiftc -typecheck -parse-as-library -swift-version 6 -strict-concurrency=complete \
    -warnings-as-errors -module-cache-path "$dir/mc" -target "$target" "$@" "${sources[@]}"
  printf 'type-checked: %s %s\n' "$target" "$*"
}
check appletvos arm64-apple-tvos18.0
check appletvos arm64-apple-tvos18.0 -D VORTX_NO_EMBEDDED_SERVER
check iphoneos arm64-apple-ios16.0
check macosx arm64-apple-macos14.0

# The screens: each explicit NZB tap hands its wait to the resolver, each usenet row shows the wait under it, and
# leaving the page stops waiting without touching the TorBox job. A plain-text check of the exact lines each screen
# needs, counted, so a removed or loosened line fails here rather than on a device. The rules themselves (which
# answers play, which say nothing, when Ready is said) are the tested TorBoxUsenetWaitPage and presentation above.
wired() {
  local file=$1 count=$2 needle=$3 label=$4 found
  found=$(grep -Fc -- "$needle" "$file" || true)
  [[ "$found" == "$count" ]] || fail "$label ($file has $found of $count: $needle)"
  printf 'wired: %s\n' "$label"
}
tv=app/SourcesTV/DetailView.swift
ios=app/SourcesiOS/iOSDetailView.swift
stopped='guard torBoxWaits.permitsPlayback(torBoxWait) else { resolved.nativeUsenetLease?.close(); return }'
quiet='if !TorBoxUsenetWaitPresentation.rowCarries(message, waited: torBoxWait != nil) {'
held='defer { torBoxWaits.finished(torBoxWait) }'

if grep -Fq 'case .ended: forget(key)' app/SourcesShared/TorBoxUsenetWait.swift; then
  fail "a resolver ending normally must not cancel the successful own-provider answer"
fi
awk '
  /defer { torBoxWaits.finished\(torBoxWait\) }/ { waiting = 1; checked = 0; resumed = 0 }
  waiting && !resumed && /core.loadEnginePlayer/ && !/if torBoxWait == nil, let currentOrigin/ { exit 1 }
  waiting && /let resumeProposal = await proposedResume/ { resumed = 1 }
  resumed && /guard torBoxWaits.permitsPlayback\(torBoxWait\) else { return }/ { checked = 1 }
  resumed && /initial(Resume|Start)Gate.admit|admitQueuedSource|admitRandomPickPlayback|core.loadEnginePlayer/ && !checked { exit 1 }
  waiting && /torBoxWait\?.played\(\)/ {
    if (!resumed || !checked) exit 1
    waiting = resumed = 0
    count++
  }
  END { if (count != 2) exit 1 }
' "$ios" || fail "movie and episode must recheck this page's ticket after resume lookup before consuming launch state"

wired app/SourcesShared/TorBoxUsenetWaitStrip.swift 1 'permitsPlayback(ticket, owner: TorBoxUsenetWaitBoard.currentOwner())' \
  'all screens recheck the signed-in owner at handoff'
wired "$tv" 1 'torBoxWait = torBoxWaits.begin(for: stream)' 'Apple TV and Lite: one place begins a wait'
grep -A4 -F 'if explicit, stream.isUsenet {' "$tv" | grep -Fq 'torBoxWait = torBoxWaits.begin(for: stream)' \
  || fail "Apple TV and Lite: only the viewer's own tap on an NZB row waits for TorBox ($tv)"
printf 'wired: %s\n' "Apple TV and Lite: only the viewer's own tap waits"
wired "$tv" 1 'wait: torBoxWait?.wait' 'Apple TV and Lite: the explicit NZB play hands its wait to the resolver'
wired "$tv" 1 'guard !usenetResolutionInFlight, !torBoxWaits.isWaiting(for: stream) else { return }' \
  'Apple TV and Lite: a second press on a waiting row adds nothing'
wired "$tv" 1 "$held" 'Apple TV and Lite: the page holds the play until it has started or given up'
wired "$tv" 1 "$stopped" 'Apple TV and Lite: nothing plays after Stop waiting'
wired "$tv" 1 'defer { if !randomHandedOff { ref.nativeUsenetLease?.close() } }' \
  'Apple TV and Lite: every rejected handoff releases its native lease'
wired "$tv" 1 'guard torBoxWait == nil || presenter.request == nil else { return }' \
  'Apple TV and Lite: a delayed wait never replaces an active player'
wired "$tv" 1 "$quiet" 'Apple TV and Lite: no alert on top of what the row already says'
wired "$tv" 1 'torBoxWait?.played()' 'Apple TV and Lite: a play that starts clears the row'
wired "$tv" 1 'TorBoxUsenetWaitStrip(key: stream.torBoxWaitKey)' 'Apple TV and Lite: the usenet row shows the wait'
wired "$tv" 1 'torBoxWaits.leave()' 'Apple TV and Lite: leaving stops the waits this page began'
wired "$tv" 2 'leaveTorBoxWaits()' 'Apple TV and Lite: leaving the page stops waiting'
wired "$tv" 1 '.background(TorBoxUsenetWaitAnnouncer())' 'Apple TV and Lite: VoiceOver hears each new stage'

wired "$ios" 2 'torBoxWaits.begin(for: stream)' 'iPhone, iPad and Mac: two places begin a wait'
wired "$ios" 1 'let torBoxWait = stream.isUsenet ? torBoxWaits.begin(for: stream) : nil' \
  'iPhone, iPad and Mac: a tapped movie NZB row waits'
wired "$ios" 1 'let torBoxWait = explicit && stream.isUsenet && quickWatchScope == nil ? torBoxWaits.begin(for: stream) : nil' \
  'iPhone, iPad and Mac: only a tapped episode NZB row waits, never an automatic pick'
wired "$ios" 2 'wait: torBoxWait?.wait' 'iPhone, iPad and Mac: the movie row and the episode row hand their wait on'
wired "$ios" 2 'guard !preparing, !torBoxWaits.isWaiting(for: stream)' \
  'iPhone, iPad and Mac: a second tap on a waiting row adds nothing'
wired "$ios" 2 "$held" 'iPhone, iPad and Mac: each page holds the play until it has started or given up'
wired "$ios" 2 "$stopped" 'iPhone, iPad and Mac: nothing plays after Stop waiting'
wired "$ios" 2 "$quiet" 'iPhone, iPad and Mac: no alert on top of what the row already says'
wired "$ios" 1 'guard torBoxWait == nil || presentation == nil else { return }' \
  'iPhone, iPad and Mac: a wait that finishes while something else plays keeps Play now'
wired "$ios" 2 'torBoxWait?.played()' 'iPhone, iPad and Mac: a play that starts clears the row'
wired "$ios" 1 'TorBoxUsenetWaitStrip(key: stream.torBoxWaitKey)' 'iPhone, iPad and Mac: the usenet row shows the wait'
wired "$ios" 2 'torBoxWaits.leave()' 'iPhone, iPad and Mac: leaving stops the waits each page began'
wired "$ios" 4 'leaveTorBoxWaits()' 'iPhone, iPad and Mac: leaving the movie page or the episode page stops waiting'
wired "$ios" 2 '.background(TorBoxUsenetWaitAnnouncer())' 'iPhone, iPad and Mac: VoiceOver hears each new stage'
echo "TorBox wait rows: vectors replayed, ticket checked, type-checked on tvOS, tvOS Lite, iOS and macOS, screens wired"
