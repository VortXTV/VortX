#!/usr/bin/env bash
# Typed subtitle reference outcome and player timing seam (design 5.5, task A4).
#
# Compiles the real adapter (app/SourcesShared/SubtitleReferenceNativeQuery.swift, verbatim) against an engine
# double that cannot answer, with the timing contract, math, machine and seam, and runs
# app/Tests/SubtitleTimingEngineSeamContractTests.swift under a network-denying sandbox. Scripted replies reach
# the adapter only through its `resolve` parameter. Source checks then pin the player side of the seam in the
# actual PlayerEngine protocol and libmpv controller. No app build, simulator, device, engine or network.
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

fail() { echo "FAIL $*" >&2; exit 1; }
host_arch=$(uname -m)
host_sdk=$(xcrun --sdk macosx --show-sdk-path)
mkdir -p app/build
out=$(mktemp -d app/build/subtitle-timing-engine-seam.XXXXXX)
trap 'rm -rf "$out"' EXIT

# The only stand-in: the ephemeral native runtime the adapter's default resolver opens. It refuses to open,
# so a test that forgot to pass a scripted reply sees engineUnavailable instead of reaching a real engine.
cat > "$out/engine-double.swift" <<'SWIFT'
import Foundation

struct VortxCABI {}
struct SeamEngineDoubleCannotAnswer: Error {}

final class VortxNativeRuntime {
    init(abi: VortxCABI, ownerID: String, ownerName: String) throws { throw SeamEngineDoubleCannotAnswer() }
    func close() -> Bool { true }
    func resolve(_ request: String) throws -> String { throw SeamEngineDoubleCannotAnswer() }
}
SWIFT
printf '(version 1)\n(allow default)\n(deny network*)\n' > "$out/deny-network.sb"

nice -n 15 xcrun swiftc -parse-as-library -swift-version 6 -strict-concurrency=complete \
  -warnings-as-errors -j 1 -num-threads 1 -target "$host_arch-apple-macosx14.0" -sdk "$host_sdk" \
  -module-cache-path "$out/module-cache" \
  "$out/engine-double.swift" \
  app/SourcesShared/SubtitleReferenceNativeQuery.swift \
  app/SourcesShared/SubtitleTimingContract.swift \
  app/SourcesShared/SubtitleTimingMath.swift \
  app/SourcesShared/SubtitleTimingState.swift \
  app/SourcesShared/SubtitleTimingSeam.swift \
  app/Tests/SubtitleTimingEngineSeamContractTests.swift -o "$out/seam-tests"
/usr/bin/sandbox-exec -f "$out/deny-network.sb" "$out/seam-tests"

node - <<'NODE'
const fs = require('node:fs');
const read = path => fs.readFileSync(path, 'utf8');

function once(text, marker) {
  const at = text.indexOf(marker);
  if (at < 0 || text.indexOf(marker, at + marker.length) >= 0) throw new Error(`Nonunique/missing source boundary: ${marker}`);
  return at;
}

// Balances code braces only; strings and comments in the selected bodies hold no braces that matter here.
function body(text, marker) {
  const start = once(text, marker);
  const open = text.indexOf('{', start + marker.length);
  if (open < 0) throw new Error(`Missing declaration body: ${marker}`);
  let depth = 0;
  for (let i = open; i < text.length; i++) {
    if (text[i] === '{') depth++;
    else if (text[i] === '}' && --depth === 0) return text.slice(start, i + 1);
  }
  throw new Error(`Unclosed declaration: ${marker}`);
}

let passed = 0;
function expect(name, condition) {
  if (!condition) throw new Error(`Seam source contract: ${name}`);
  passed++;
}

// PlayerEngine: the seam members exist on the protocol and fail closed by default.
const engine = read('app/Sources/Player/PlayerEngine.swift');
const protocol = body(engine, '@MainActor\nprotocol PlayerEngine: AnyObject');
for (const member of [
  'var subtitleTimingSink: PlayerSubtitleTimingSink? { get set }',
  'var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot? { get }',
  'func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void)',
  'func mountPreparedLocalSubtitle(',
  'func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool',
  'func adoptMountedSubtitle(url: String, as id: SubtitleMountID)',
]) expect(`protocol declares ${member}`, protocol.includes(member));
const defaults = engine.slice(engine.indexOf('extension PlayerEngine {'));
for (const fallback of [
  'var subtitleTimingSink: PlayerSubtitleTimingSink? { get { nil } set { } }',
  'var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot? { nil }',
  'func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool { false }',
  'func adoptMountedSubtitle(url: String, as id: SubtitleMountID) {}',
]) expect(`failing default ${fallback}`, defaults.includes(fallback));
const resetDefault = body(defaults, '    func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void)');
expect('default delay reset reports failure', resetDefault.includes('completion(false)') && !resetDefault.includes('completion(true)'));
const mountDefault = body(defaults, '    func mountPreparedLocalSubtitle(');
expect('default prepared mount returns nil', /return nil|\{ nil \}/.test(mountDefault));

// libmpv controller.
const mpv = read('app/Sources/Player/MPVMetalViewController.swift');
const automatic = body(mpv, '    private func selectAutomaticExternalSubtitle(');
const mountedAt = automatic.indexOf('.mounted(url:');
const alignmentAt = automatic.indexOf('self.prepareOriginalSubtitleAlignment(');
expect('the automatic path announces the mount', mountedAt >= 0);
expect('mounted precedes alignment', mountedAt >= 0 && alignmentAt > mountedAt);
expect('the automatic path reports its verdict when its attempt ends',
  automatic.includes('self.reportSubtitleTimingVerdict(') && automatic.includes('verdict: verdictSlot'));
const report = body(mpv, '    private func reportSubtitleTimingVerdict(');
expect('the verdict goes through the request gate', report.includes('subtitleTimingGate.verdict('));
expect('a replaced attempt reports nothing', report.includes('end != .superseded'));
expect('the reference is kept for its own load only', report.includes('activeLoadToken == load'));
const local = body(mpv, '    private func prepareOriginalSubtitleAlignment(');
expect('retry reuses the mounted subtitle and the original request',
  local.includes('reason.waitMilliseconds(after: probeAttempt)') && local.includes('self.permitsOriginalSubtitleSelection(original)') &&
  local.includes('Self.selectedExternalSubtitle(handle, localFile: normalMount.localFile) == normalMount.trackID') &&
  local.includes('original: original, normalMount: normalMount, localSnapshot: localSnapshot') &&
  local.includes('probeAttempt: probeAttempt + 1') && !local.includes('Thread.sleep'));
expect('player support and a primary still settling have distinct outcomes',
  local.includes('.primaryPending') && local.includes('hasEmbeddedSubtitle(handle) == false') &&
  local.includes('verdict?.record(reason.verdict)'));
expect('the local path records the typed refusal', local.includes('case .failure(.nativeRefused(let outcome, reference: let reference)):'));
expect('the local path passes the reference facts',
  local.includes('referenceLanguage: capture.language, referenceForced: capture.forced'));
const remote = body(mpv, '    private nonisolated func prepareAndMountRemoteSubtitle(');
expect('a failed reference read cannot claim that a file has no subtitles',
  remote.includes('case .rejected: .readRejected') && remote.includes('case .unconfirmed: .readUnconfirmed') &&
  remote.includes('case .terminated: .readTerminated') && !remote.includes('record(.noReference)'));
expect('the remote path records the typed refusal', remote.includes('case .failure(.nativeRefused(let outcome, reference: let kept)):'));
expect('the remote facts ride on a copy, the commands keep the receipt as read',
  remote.includes('reference: factual,') && remote.includes('.prepare(reference)') && remote.includes('.commit(reference, ticket: ticket)'));

const prepared = body(mpv, '    func mountPreparedLocalSubtitle(');
for (const forbidden of ['prepareOriginalSubtitleAlignment', 'alignExternalSubtitle', 'SubtitleReferencePreparation',
  'SubtitleReferenceNativeQuery', 'setSubtitleTrack(', 'MPVProperty.sid', '"sid"']) {
  expect(`prepared mount never reaches ${forbidden}`, !prepared.includes(forbidden));
}
expect('prepared mount adds one local file', prepared.includes('mountLocalExternalSubtitle('));
expect('prepared mount refuses anything but a local file', prepared.includes('isFileURL'));
expect('prepared mount hides its track from the list', prepared.includes('preparedSubtitleTrackIDs'));
expect('prepared mount supersedes older automatic work',
  prepared.includes('retireSubtitleAlignment()') && prepared.includes('externalSubtitleRequestGeneration &+= 1'));
expect('prepared mount counts against the player file limits', prepared.includes('reserveAutomaticSubtitleFile('));
// Review focus 1: the old presentation goes only once the new file is on screen, and a refused mount changes nothing.
const preparedMountAt = prepared.indexOf('self.mountLocalExternalSubtitle(');
const preparedRetireAt = prepared.indexOf('self.retireSubtitleAlignment()');
expect('the old presentation is retired only after the new file is mounted',
  preparedMountAt >= 0 && preparedRetireAt > preparedMountAt
  && prepared.indexOf('retireSubtitleAlignment()') === preparedRetireAt + 'self.'.length);
expect('a refused mount retires nothing', /if added \{ self\.retireSubtitleAlignment\(\) \}/.test(prepared));
expect('a newer pick wins over a queued prepared mount',
  prepared.includes('self.externalSubtitleRequestGeneration == mountGeneration'));

const reselect = body(mpv, '    func reselectMountedSubtitle(_ id: SubtitleMountID) -> Bool');
expect('reselect selects only a track the controller mounted', reselect.includes('mountedSubtitleTracks[id]'));
expect('reselect never starts alignment', !reselect.includes('prepareOriginalSubtitleAlignment')
  && !reselect.includes('alignExternalSubtitle'));

// Task A6: the automatic path's raw track is kept by URL before the mounted announcement, so the coordinator can
// adopt it as the pick's original; adoption only records a known track and never selects or mounts anything.
const keptAt = automatic.indexOf('self.automaticSubtitleTracks[url] = Int(exactly: receipt.trackID)');
expect('the automatic raw track is kept before its mounted announcement', keptAt >= 0 && keptAt < mountedAt);
const adopt = body(mpv, '    func adoptMountedSubtitle(url: String, as id: SubtitleMountID)');
expect('adoption records only a track the automatic path mounted',
  adopt.includes('automaticSubtitleTracks[url]') && adopt.includes('mountedSubtitleTracks[id] = track'));
for (const forbidden of ['setSubtitleTrack(', 'MPVProperty.sid', '"sid"', 'mountLocalExternalSubtitle(', 'setSubDelay(']) {
  expect(`adoption never reaches ${forbidden}`, !adopt.includes(forbidden));
}
expect('a new load forgets the automatic raw tracks',
  body(mpv, '    private func resetSubtitleTimingSeam()').includes('automaticSubtitleTracks = [:]'));

// Off can retire preparation after the raw track appeared, before alignment finishes.
const mountedIdentity = body(mpv, '    func isMountedAddonSubtitle(');
const adoptedAt = mountedIdentity.indexOf('mountedSubtitleTracks[SubtitleMountID(subtitleKey: key, base: .original)]');
expect('the current load and its adopted original take priority over a saved receipt',
  mountedIdentity.includes('activeLoadToken == load') && adoptedAt >= 0 &&
  adoptedAt < mountedIdentity.indexOf('originalSubtitleMounts.reusable('));
expect('identifying an existing track never consults the cancelled preparation or opens its bytes',
  !/snapshot|permitsUse|externalBytes|localFile/.test(mountedIdentity));

// Review fix: an attempt on the raw file this load already mounted (Back to automatic timing) selects that track
// again and never adds the file a second time; the kept mount is recorded before the mounted announcement and a
// new load forgets it.
const offeredAt = automatic.indexOf('let kept = originalSubtitleMounts.reusable(url: url, load: load)');
expect('the kept raw mount is read on the main actor before any work leaves it',
  offeredAt >= 0 && offeredAt < automatic.indexOf('DispatchQueue.global('));
const reuseAt = automatic.indexOf('if let kept, kept.externalBytes == snapshot.bytes,');
const reuseSelectedAt = automatic.indexOf('Self.selectedExternalSubtitle(handle, localFile: kept.localFile) == kept.trackID');
const reuseReturnAt = automatic.indexOf('return .selected(kept)');
const reserveAt = automatic.indexOf('context.reserveAutomaticSubtitleFile(bytes: snapshot.bytes.count)');
const addAt = automatic.indexOf('self.mountLocalExternalSubtitle(snapshot.url, title: title, lang: lang, handle: handle)');
expect('the same bytes on the selected kept track are reused before anything is reserved or added',
  reuseAt >= 0 && reuseSelectedAt > reuseAt && reuseReturnAt > reuseSelectedAt
  && reserveAt > reuseReturnAt && addAt > reserveAt);
const reuseBranch = automatic.slice(reuseAt, reuseReturnAt);
expect('the reuse branch adds nothing and writes no sid',
  !reuseBranch.includes('mountLocalExternalSubtitle(') && !reuseBranch.includes('reserveAutomaticSubtitleFile(')
  && !reuseBranch.includes('MPVProperty.sid') && !reuseBranch.includes('"sid"'));
expect('the reuse branch keeps the request fence', reuseBranch.includes('self.permitsOriginalSubtitleSelection(original)'));
const keepAt = automatic.indexOf('self.originalSubtitleMounts.keep(receipt, url: url, load: load)');
expect('the raw mount is kept before its mounted announcement', keepAt >= 0 && keepAt < mountedAt);
expect('a new load forgets the kept raw mounts',
  body(mpv, '    private func resetSubtitleTimingSeam()').includes('originalSubtitleMounts.reset()'));

const reset = body(mpv, '    func resetSubtitleDelay(completion: @escaping @MainActor @Sendable (Bool) -> Void)');
const writeAt = reset.indexOf('setString("sub-delay", "0", handle: handle)');
const readAt = reset.indexOf('mpv_get_property(handle, "sub-delay", MPV_FORMAT_DOUBLE');
const completeAt = reset.indexOf('completion(confirmed)');
expect('delay reset writes zero', writeAt >= 0);
expect('delay reset confirms by reading the value back', readAt > writeAt && reset.includes('delay == 0'));
expect('delay reset completes only after the read back', completeAt > readAt);
expect('delay reset completes on the main actor', reset.includes('MainActor'));
expect('delay reset retires the corrected cues first, as a nudge does',
  reset.indexOf('retireSubtitleAlignment()') >= 0 && reset.indexOf('retireSubtitleAlignment()') < writeAt);

for (const marker of ['    func tracks(ofType type: String) -> [MPVTrack]', '    func audioAndSubtitleTracks()']) {
  expect(`${marker.trim()} hides mounted variants`, body(mpv, marker).includes('hidingPreparedSubtitleTracks('));
}
const retained = body(mpv, '    var retainedSubtitleReference: PlayerSubtitleReferenceSnapshot?');
expect('the retained reference is read for the active load only', retained.includes('activeLoadToken'));
for (const marker of ['    func invalidateLoadToken()', '    private func loadFile(\n']) {
  expect(`${marker.trim()} clears the seam`, body(mpv, marker).includes('resetSubtitleTimingSeam()'));
}
console.log(`Seam source contract: ${passed} checks passed`);
NODE
echo "PASS subtitle timing engine seam"
