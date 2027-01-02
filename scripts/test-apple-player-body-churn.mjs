#!/usr/bin/env node
// Source contract for the Apple player's body churn. No build, player, network or account activity.
//
// SwiftUI re-runs a view's body when an @State value that body read changes, and on EVERY
// objectWillChange of an @StateObject/@ObservedObject it holds. PlayerScreen's body is ~13k lines, so
// a value written on the 2-4 Hz engine clock (or on every pointer move) must live in a reference that
// only small leaf views observe, and the body must not run LaunchServices lookups while it renders.
import fs from 'node:fs';

const read = file => fs.readFileSync(file, 'utf8');
const player = read('app/Sources/PlayerScreen.swift');
const sync = read('app/SourcesShared/VortXSyncManager.swift');
const policy = read('app/SourcesShared/NativeForegroundSyncPolicy.swift');
const iosApp = read('app/SourcesiOS/VortXiOSApp.swift');
const tvApp = read('app/SourcesTV/VortXTVApp.swift');
const tvPlayer = read('app/SourcesTV/TVPlayerView.swift');
const failures = [];
const check = (condition, message) => { if (!condition) failures.push(message); };

// A missing marker is a contract failure, reported with the rest rather than aborting the run.
function slice(text, start, end, label = start) {
  const a = text.indexOf(start);
  const b = a < 0 ? -1 : text.indexOf(end, a + start.length);
  if (a < 0 || b < 0) { failures.push(`missing production marker: ${label.trim()}`); return ''; }
  return text.slice(a, b);
}
const escape = value => value.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

// 1. Per-tick and per-pointer values are not @State: a plain reference holds them.
const perTick = ['lastRawTimePos', 'lastRawTimePosOwner', 'lastRawTimePosMountGeneration', 'completionEvidence',
  'watchedDwell', 'bufferedTime', 'hoverPreviewTime', 'hoverPreviewRatio', 'autoSkipCountdown'];
for (const name of perTick) {
  check(!new RegExp(`@State\\s+private\\s+var\\s+${escape(name)}\\b`).test(player), `${name} is still @State`);
  const forwarder = new RegExp(`private var ${escape(name)}: [^{]+\\{\\s*\\n\\s*get \\{ (tickLedger|bufferClock|seekHoverPreview)\\.[A-Za-z]+ \\}\\s*\\n\\s*nonmutating set \\{`);
  check(forwarder.test(player), `${name} must forward to a non-observed reference (tickLedger/bufferClock/seekHoverPreview)`);
}
check(/@State private var tickLedger = PlayerTickLedger\(\)/.test(player), 'the tick ledger is stored as a plain reference');
const ledger = slice(player, '    private final class PlayerTickLedger', '\n    }\n', 'PlayerTickLedger');
check(!/ObservableObject|@Published/.test(ledger), 'the tick ledger must never publish');
for (const holder of ['bufferClock = PlaybackBufferClock()', 'seekHoverPreview = SeekHoverPreview()',
  'scrubThumbnails = ScrubThumbnailsStore()']) {
  check(player.includes(`@State private var ${holder}`), `PlayerScreen keeps ${holder.split(' ')[0]} unobserved (in @State)`);
}
check(!/@(StateObject|ObservedObject)\s+private\s+var\s+scrubThumbnails\b/.test(player), 'scrubThumbnails is observed by the whole player');
check(!/@(StateObject|ObservedObject)[^\n]*VortXSyncManager/.test(player), 'PlayerScreen must not observe VortXSyncManager');
check(player.includes('.onReceive(watchPartyAuthOwner.$account)'), 'watch party auth keeps its explicit publisher');

// 2. Only leaf views observe the buffer, hover and thumbnail references.
const leaves = slice(player, 'private final class TimePosClock:', '/// One provider refresh', 'leaf views');
check(/private final class PlaybackBufferClock: ObservableObject/.test(leaves), 'buffer clock is a leaf observable');
check(/private final class SeekHoverPreview: ObservableObject/.test(leaves), 'hover preview is a leaf observable');
check(/@ObservedObject var buffer: PlaybackBufferClock/.test(slice(leaves, 'private struct PlayerStyledSeekSlider', 'private struct PlayerBufferedBand')),
  'the styled seek slider observes the buffer clock');
check(/@ObservedObject var buffer: PlaybackBufferClock/.test(slice(leaves, 'private struct PlayerBufferedBand', '/// A concrete boundary')),
  'the buffered band observes the buffer clock');
const overlay = slice(leaves, 'private struct PlayerSeekPreviewOverlay', '\n}\n', 'PlayerSeekPreviewOverlay');
check(/@ObservedObject var hover: SeekHoverPreview/.test(overlay) && /@ObservedObject var thumbnails: ScrubThumbnailsStore/.test(overlay),
  'the preview overlay leaf observes hover and thumbnails');
const bufferClock = slice(leaves, 'private final class PlaybackBufferClock', '\n}\n', 'PlaybackBufferClock');
check(/guard [^\n]*!= bufferedTime[^\n]*else \{ return \}/.test(bufferClock), 'an unchanged buffered edge does not publish');

// 3. The per-tick handler paths write no @State except a deduplicated visible value.
const stateNames = [...player.matchAll(/@State\s+(?:private\s+)?var\s+([A-Za-z_][A-Za-z0-9_]*)/g)].map(m => m[1]);
const timePos = slice(player, '        case MPVProperty.timePos:\n', '        case MPVProperty.duration:\n', 'timePos case');
const steady = timePos.slice(timePos.indexOf('                if !scrubbing {\n'));
const demuxer = slice(player, '        case MPVProperty.demuxerCacheTime:', '        case MPVProperty.pause:', 'demuxerCacheTime case');
const allowedTickWrites = new Set([
  // Written by explicit dedup or once-per-playback guards; a repeated tick writes the same value.
  'lastReported', 'pendingAetherSeekProgressOwner', 'autoAddedThisPlayback',
  'historyStartEffectsToken', 'suppressedResumeFloor', 'skipDBPreviewing', 'skipDBPreviewReturnPosition', 'skipDBPreviewOwner',
]);
for (const [label, text] of [['steady timePos', steady], ['demuxerCacheTime', demuxer]]) {
  for (const name of stateNames) {
    if (allowedTickWrites.has(name)) continue;
    const write = new RegExp(`(^|[^.\\w])${escape(name)}\\s*(=(?!=)|\\+=|-=)`, 'm');
    check(!write.test(text), `${label} writes @State ${name} on every tick`);
  }
}
const clockForwarder = slice(player, '    private var currentTime: Double {', '\n    }\n');
check(/timePosClock\.position = newValue\s+refreshUpNextRemaining\(\)/.test(clockForwarder),
  'every position write refreshes the Up Next countdown');
const refresh = slice(player, '    private func refreshUpNextRemaining() {', '\n    }\n');
check(/if upNextRemainingSeconds != stretch \{ upNextRemainingSeconds = stretch \}/.test(refresh),
  'the Up Next countdown only changes state when the visible second changes');
check(/\.onValueChange\(of: duration\) \{ _ in refreshUpNextRemaining\(\) \}/.test(player),
  'a new duration refreshes the Up Next countdown');
const upNext = slice(player, '    private var upNextRemaining: Int? {', '\n    }\n');
check(!upNext.includes('currentTime') && upNext.includes('upNextRemainingSeconds'),
  'upNextRemaining must not depend on the unobserved clock');
const editor = slice(player, '    private func skipDBEditBar(', '    /// Submit the edited segment.', 'skip editor');
check(/PlayerChapterStepButtons\(clock: timePosClock/.test(editor) && !/boundaries\.(?:last|first)\(where: \{ \$0 [<>] currentTime/.test(editor),
  'chapter step buttons follow the clock in a leaf');

// 4. Auto-skip: body reads the rendered copy; per-tick lastPosition never reaches state.
const autoSkip = slice(player, '    private var autoSkipCountdown: AutoSkipCountdownState {', '\n    }\n');
check(/let shown = newValue\.renderedState/.test(autoSkip) && /if shown != autoSkipCountdownShown \{ autoSkipCountdownShown = shown \}/.test(autoSkip),
  'auto-skip setter only publishes a rendered change');
const body = slice(player, '    private var mpvBody: some View {', '    private var mpvSurface', 'mpvBody');
check(!/autoSkipCountdown\./.test(body) && /autoSkipCountdownShown\.isSuppressed/.test(body), 'the skip pill reads the rendered countdown');
const remaining = slice(player, '    private func autoSkipRemaining(for segment: SkipSegment) -> Double? {', '\n    }\n');
check(!remaining.includes('autoSkipCountdown.') && remaining.includes('autoSkipCountdownShown.'), 'auto-skip remaining reads the rendered countdown');

// 5. The external-player chooser does no LaunchServices work while closed, and once per opening.
const dialog = slice(player, '.confirmationDialog("Play in another app"', '.alert("Stream unavailable"');
check(!dialog.includes('ExternalPlayer.installed'), 'confirmationDialog builder calls ExternalPlayer.installed');
const message = slice(player, '    private var externalChooserMessage: String {', '\n    }\n');
check(!message.includes('ExternalPlayer.installed'), 'chooser message calls ExternalPlayer.installed');
const installedUses = player.split('ExternalPlayer.installed').length - 1;
check(installedUses === 1, `ExternalPlayer.installed must appear once (the chooser cache), found ${installedUses}`);
const cache = slice(player, '    private var externalChooserTargets: [ExternalPlayer.Target] {', '\n    }\n');
check(/guard showExternalChooser else \{/.test(cache) && /if let cached = externalPlayerTargets\.targets \{ return cached \}/.test(cache),
  'the installed-player lookup is cached per opening and skipped while closed');

// 6. Main-thread hang watchdog: installed at launch on iOS/Mac and tvOS, logs to the always-on log.
check(/MainThreadHangWatchdog\.install\(\)/.test(slice(iosApp, '    init() {', '\n    }\n')), 'iOS/Mac app installs the hang watchdog');
check(/MainThreadHangWatchdog\.install\(\)/.test(slice(tvApp, '    init() {', '\n    }\n')), 'tvOS app installs the hang watchdog');
const optional = path => fs.existsSync(path) ? read(path) : '';
const watchdog = optional('app/SourcesShared/MainThreadHangWatchdog.swift');
const hangPolicy = optional('app/SourcesShared/MainThreadHangPolicy.swift');
check(watchdog !== '' && hangPolicy !== '', 'the hang watchdog sources exist');
check(/DiagnosticsLog\.log\("hang"/.test(watchdog), 'stalls go to the always-on diagnostics log');
check(/static let threshold: TimeInterval = 0\.1\b/.test(hangPolicy), 'stall threshold is 100 ms');
check(/static let minimumLogInterval: TimeInterval = \d/.test(hangPolicy), 'stall lines are rate-limited');

// 7. Playback holds progress-only uploads; pause and close release (flush) them.
const pushQueue = slice(policy, '    struct PushQueue: Equatable {', '\n    }\n\n');
check(/func waitsForPlayback\(at now: Date, foreground: Bool\) -> Bool/.test(pushQueue),
  'PushQueue exposes the playback hold, for a foreground app only');
const worker = slice(sync, '    func requestSyncSoon(progressOnly: Bool = false, alreadyQueued: Bool = false) {', '\n    }\n');
// Backgrounded playback (audio, Picture in Picture) keeps the ordinary progress windows: realtimeActive is
// false between the scene's background and its next activation.
const waits = worker.split('self.nativePushQueue.waitsForPlayback(at: Date(), foreground: self.realtimeActive)').length - 1;
check(waits === 2 && worker.split('waitsForPlayback(').length - 1 === 2,
  `the upload worker must check the playback hold before and after sleeping, as the app's foreground state (found ${waits})`);
// A pause or close in the background uploads at once under a background task: the process can be suspended
// before a settle worker wakes.
const release = slice(sync, '    func releasePlaybackProgressUploads(owner: UUID, settle: TimeInterval) {', '\n    }\n');
check(/#if canImport\(UIKit\) && !os\(macOS\)\n(?:\s*\/\/[^\n]*\n)*\s*if UIApplication\.shared\.applicationState == \.background \{\s*syncUpOnBackground\(\)\s*return\s*\}\s*#endif\s*requestSyncSoon\(progressOnly: true\)/.test(release),
  'a background pause or close uploads under a background task instead of a settle worker');
check(/func holdPlaybackProgressUploads\(owner: UUID\)/.test(sync)
  && /func releasePlaybackProgressUploads\(owner: UUID, settle: TimeInterval\)/.test(sync),
  'sync manager exposes hold/release, and every release states its settle');
check(/static let playbackPauseSettle: TimeInterval = 30\b/.test(pushQueue), 'a pause settles for 30 s before it uploads');
check(/static let playbackReleaseSettle: TimeInterval = urgentDelay\b/.test(pushQueue), 'a close keeps the short settle');
// The pause handler releases with the pause settle; the disappear teardown with the close settle.
const teardown = {
  PlayerScreen: slice(player, '            let disappearingOwner = coordinator.player?.activeLoadToken', '\n        }\n', 'PlayerScreen onDisappear'),
  TVPlayerView: slice(tvPlayer, '    private func handlePlayerDisappear() {', '\n    }\n'),
};
const expectedSettles = {
  PlayerScreen: ['playbackPauseSettle', 'playbackPauseSettle', 'playbackReleaseSettle'],
  TVPlayerView: ['playbackPauseSettle', 'playbackReleaseSettle'],
};
// A Cast takeover pauses the local engine behind the pause handler's change gate (it writes isPaused first),
// so it makes the position durable and releases the hold itself: the receiver's progress must not wait for
// the player to close.
const castTakeOver = slice(player, '            takeOver: {', '            }, progress: {', 'Cast takeOver');
check(/coordinator\.player\?\.pause\(\)[\s\S]*core\.flushNativeProgress\(\)[\s\S]*releasePlaybackProgressUploads\(\s*owner: playbackGateToken, settle: NativeForegroundSyncPolicy\.PushQueue\.playbackPauseSettle\)/.test(castTakeOver),
  'a Cast takeover flushes the local position and releases the progress-upload hold');
for (const [label, source] of [['PlayerScreen', player], ['TVPlayerView', tvPlayer]]) {
  const owners = [...source.matchAll(/holdPlaybackProgressUploads\(owner: (\w+)\)/g)].map(m => m[1]);
  check(owners.length >= 2 && new Set(owners).size === 1,
    `${label} holds progress uploads at appear and on play, with one owner (found ${owners.join(', ') || 'none'})`);
  const releases = [...source.matchAll(/releasePlaybackProgressUploads\(\s*owner: (\w+), settle: NativeForegroundSyncPolicy\.PushQueue\.(\w+)\)/g)];
  const settles = releases.filter(m => m[1] === owners[0]).map(m => m[2]).sort();
  check(settles.join(',') === expectedSettles[label].join(','),
    `${label} releases once on pause${label === 'PlayerScreen' ? ', once on a Cast takeover' : ''} and once on close (found ${settles.join(', ') || 'none'})`);
  check(source.split('releasePlaybackProgressUploads(').length - 1 === expectedSettles[label].length,
    `${label} has an unrecognised release`);
  const closes = [...teardown[label].matchAll(/settle: NativeForegroundSyncPolicy\.PushQueue\.(\w+)\)/g)].map(m => m[1]);
  check(closes.join(',') === 'playbackReleaseSettle', `${label} closes with the short settle (found ${closes.join(', ') || 'none'})`);
}

// 8. The next-episode gate calls warmNextIfNeeded on every accepted tick past it. The attempt policy decides
// on a copy first; the source owner (a snapshot of every installed add-on manifest, encoded under the facade
// lock and decoded on the main actor) is built only when the policy would launch an attempt or change state.
const warm = slice(player, '    private func warmNextIfNeeded() {', '        nextEpisodePreparationTask = Task { @MainActor in',
  'warmNextIfNeeded');
const evaluateAt = warm.indexOf('evaluated.evaluate(');
const skipAt = warm.indexOf('guard attempt != nil || evaluated != nextEpisodeAttemptPolicy else { return }');
const ownerAt = warm.indexOf('EpisodeSourceOwner(core: core, account: account)');
const adoptAt = warm.indexOf('nextEpisodeAttemptPolicy = evaluated');
check(warm.includes('var evaluated = nextEpisodeAttemptPolicy')
  && evaluateAt >= 0 && evaluateAt < skipAt && skipAt < ownerAt && ownerAt < adoptAt,
  'warmNextIfNeeded asks the attempt policy before it builds the source owner');
check(warm.split('EpisodeSourceOwner(').length - 1 === 1 && !/nextEpisodeAttemptPolicy\.(evaluate|preparedValueExpired)\(/.test(warm),
  'warmNextIfNeeded builds one source owner and changes the attempt policy only under a current owner');
check(/guard sourceOwner\.isCurrent else \{ reportPreparationHold\(\.registry\); return \}\s*nextEpisodeAttemptPolicy = evaluated\s*guard let attempt else \{ return \}/.test(warm),
  'a retired source owner leaves the attempt policy untouched');

if (failures.length) {
  for (const failure of failures) console.error('FAIL ' + failure);
  process.exit(1);
}
console.log('APPLE_PLAYER_BODY_CHURN_CONTRACT_GREEN');
