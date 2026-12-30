// Subtitle timing coordinator (design section 7, tasks A5 and A6): the machine's effects turned into player
// calls in order, against a fake player, including the prepared mounts of the engine corrected file and the
// frame rate fix through the mount ledger. Run by scripts/test-subtitle-timing-surface.sh with the shared timing files;
// no app build, player, engine or network. Saved timings live in a private defaults file the runner names
// (SUBTITLE_TIMING_SURFACE_DEFAULTS, an absolute path inside its temporary build folder).

import Foundation

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition { return }
    failures += 1
    print("FAIL  \(name)")
}

@MainActor func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (group)")
}

/// A player that records every call in order. Delay resets and mounts finish when the test says so, as a real
/// player's asynchronous queue does; timers fire only when the test fires them.
@MainActor final class FakePlayer {
    var calls: [String] = []
    var canCheck = true
    var externalDelayOnly = false
    var confirmsReset = true
    var finishesResetAtOnce = true
    var pendingResets: [SubtitleTimingDone] = []
    var mounts: [(key: String, attempt: Int?, done: SubtitleTimingDone)] = []
    var timers: [(seconds: Double, fire: @MainActor () -> Void)] = []
    var reselectable: Set<SubtitleMountID> = []
    /// Prepared mounts in flight: the player answers with a track id, or nil when it refuses the file.
    var prepared: [(file: URL, id: SubtitleMountID, done: SubtitleTimingTrackDone)] = []
    var preparedFiles: [URL] = []
    var adopted: [SubtitleMountID] = []
    var nextTrack = 100
    /// Off-main work the coordinator handed over; it runs when the test says so.
    var jobs: [@MainActor () -> Void] = []
    /// The steady clock the ear tool reads, in milliseconds.
    var now: Int64 = 0

    var port: SubtitleTimingPlayerPort {
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { [unowned self] done in
            calls.append("resetDelay")
            if finishesResetAtOnce { done(confirmsReset) } else { pendingResets.append(done) }
        }
        let applyDelay: @MainActor (Double) -> Void = { [unowned self] seconds in
            calls.append("applyDelay(\(String(format: "%.1f", seconds)))")
        }
        let cancelAttempt: @MainActor () -> Void = { [unowned self] in calls.append("cancelAttempt") }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { [unowned self] id in
            calls.append(id.base == .original ? "reselect(\(id.subtitleKey))" : "reselect(\(id.subtitleKey), \(id.base.token))")
            return reselectable.contains(id)
        }
        let adoptOriginal: @MainActor (String, SubtitleMountID) -> Void = { [unowned self] _, id in
            adopted.append(id)
        }
        let post: @MainActor (Double) -> Void = { [unowned self] seconds in
            calls.append("postCommunity(\(String(format: "%.1f", seconds)))")
        }
        let externalOnly = externalDelayOnly
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { kind in !externalOnly || kind.isExternal }
        return SubtitleTimingPlayerPort(canCheck: canCheck, postsCommunity: true, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, adoptOriginal: adoptOriginal, postCommunity: post)
    }

    var worker: SubtitleTimingWorker {
        let work: SubtitleTimingWorker = { [unowned self] build, done in
            jobs.append { done(build()) }
        }
        return work
    }

    /// Line reads run off the main thread, as the production worker runs them.
    var lineWorker: SubtitleTimingLineWorker {
        let work: SubtitleTimingLineWorker = { [unowned self] read, done in
            jobs.append { done(readOffMain(read)) }
        }
        return work
    }

    var clock: SubtitleTimingClock {
        let read: SubtitleTimingClock = { [unowned self] in now }
        return read
    }

    func runJobs() {
        while !jobs.isEmpty { jobs.removeFirst()() }
    }

    func prepareAction() -> SubtitleTimingPreparedMountAction {
        let prepare: SubtitleTimingPreparedMountAction = { [unowned self] file, id, done in
            calls.append("prepare(\(id.subtitleKey), \(id.base.token))")
            preparedFiles.append(file)
            prepared.append((file, id, done))
        }
        return prepare
    }

    /// Answers the oldest prepared mount: a new track the player can select again later, or a refusal.
    func finishPrepared(_ mounted: Bool = true) {
        guard !prepared.isEmpty else { return }
        let job = prepared.removeFirst()
        guard mounted else {
            job.done(nil)
            return
        }
        nextTrack += 1
        reselectable.insert(job.id)
        job.done(nextTrack)
    }

    var timer: SubtitleTimingTimer {
        let schedule: SubtitleTimingTimer = { [unowned self] seconds, fire in timers.append((seconds, fire)) }
        return schedule
    }

    func action(_ key: String) -> SubtitleTimingMountAction {
        let mount: SubtitleTimingMountAction = { [unowned self] attempt, done in
            calls.append("mount(\(key), attempt: \(attempt.map(String.init) ?? "none"))")
            mounts.append((key, attempt, done))
        }
        return mount
    }

    func fireTimers(after seconds: Double) {
        let due = timers.filter { $0.seconds == seconds }
        timers.removeAll { $0.seconds == seconds }
        for timer in due { timer.fire() }
    }

    func index(_ call: String) -> Int? { calls.firstIndex(of: call) }
}

enum Fixture {
    static let profile = "6F1D2C3B-4A59-4E7F-9A0B-1C2D3E4F5A6B"
    static let scope = SubtitleTimingScope(contentKey: "tt0000001:1:2", releaseFingerprint: "rel-a")!
    static let urlA = "https://subs.example/a.srt"
    static let urlB = "https://subs.example/b.srt"
    static let keyA = SubtitleTimingCoordinator.addonKey(url: urlA)
    static let keyB = SubtitleTimingCoordinator.addonKey(url: urlB)
    static let facts = SubtitleReferenceFacts(cueCount: 120, language: "en", forced: false)

    static func corrected(shiftMs: Int64) -> SubtitleTimingVerdict {
        .corrected(SubtitleCorrectionSummary(shiftMs: shiftMs, ratePpm: 0, spreadMs: 0, foldable: true, confidence: 900),
                   correctedSRT: Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), facts)
    }

    /// The engine's own corrected file for a correction that drifts: it cannot be folded into a delay.
    static let rateSRT = Data("1\n00:00:01,430 --> 00:00:02,512\ncorrected\n".utf8)

    static func rate(shiftMs: Int64) -> SubtitleTimingVerdict {
        .corrected(SubtitleCorrectionSummary(shiftMs: shiftMs, ratePpm: 41_700, spreadMs: 60, foldable: false,
                                             confidence: 900), correctedSRT: rateSRT, facts)
    }

    static let cueList = [SubtitleTimedCue(startMs: 1000, endMs: 2000, text: "one"),
                          SubtitleTimedCue(startMs: 61_000, endMs: 62_500, text: "two")]
    static let cues: SubtitleTimingCueSource = { cueList }

    static func record(_ hand: Double, _ base: SubtitleTimingRecord.BaseKind, ratio: SubtitleFrameRatio? = nil,
                       shiftMs: Int64 = 0, folded: Bool = false) -> SubtitleTimingRecord {
        SubtitleTimingRecord(handSeconds: hand, baseKind: base, ratioId: ratio?.rawValue, baseShiftMs: shiftMs,
                             folded: folded)
    }
}

/// Holds cues read on another thread; the semaphore orders the write before the read.
private final class CueBox: @unchecked Sendable {
    var cues: [SubtitleTimedCue]?
}

/// Runs a cue read on a thread that is not the main thread and waits for it.
func readOffMain(_ read: @escaping SubtitleTimingCueSource) -> [SubtitleTimedCue]? {
    let box = CueBox()
    let done = DispatchSemaphore(value: 0)
    DispatchQueue.global(qos: .userInitiated).async {
        box.cues = read()
        done.signal()
    }
    done.wait()
    return box.cues
}

@MainActor private var defaultsPath = ""
/// Every coordinator a test made; the run ends their loads so their prepared files are removed.
@MainActor private var made: [SubtitleTimingCoordinator] = []

@MainActor func freshDefaults() -> UserDefaults {
    let defaults = UserDefaults(suiteName: defaultsPath)!
    defaults.removePersistentDomain(forName: defaultsPath)
    return defaults
}

@MainActor func makeCoordinator(_ player: FakePlayer, settingOn: Bool = true, gate: Bool = true,
                                defaults: UserDefaults? = nil, ledger: SubtitleMountLedger = SubtitleMountLedger(),
                                lineWorker: SubtitleTimingLineWorker? = nil) -> SubtitleTimingCoordinator {
    let setting: @MainActor () -> Bool = { settingOn }
    let communityGate: @MainActor () -> Bool = { gate }
    let reader: SubtitleTimingLineWorker
    if let lineWorker { reader = lineWorker } else { reader = player.lineWorker }
    let coordinator = SubtitleTimingCoordinator(settingOn: setting, communityGate: communityGate,
                                                defaults: defaults ?? freshDefaults(), timer: player.timer,
                                                worker: player.worker, lineWorker: reader,
                                                clock: player.clock, ledger: ledger)
    coordinator.bind(player.port, player: player)
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    player.calls = []
    made.append(coordinator)
    return coordinator
}

/// Mounts `key` from `url` and lets the player report the raw file on screen. `prepares` adds the player's
/// prepared mount and the subtitle's cues, as libmpv has them.
@MainActor func mountAndShow(_ coordinator: SubtitleTimingCoordinator, _ player: FakePlayer,
                                     key: String, url: String, prepares: Bool = false) {
    if prepares {
        coordinator.didMount(subtitleKey: key, kind: .addon, url: url, mount: player.action(key),
                             prepare: player.prepareAction(), cues: Fixture.cues)
    } else {
        coordinator.didMount(subtitleKey: key, kind: .addon, url: url, mount: player.action(key))
    }
    coordinator.didReceive(.mounted(url: url))
}

@MainActor func contents(_ file: URL?) -> Data? {
    file.flatMap { try? Data(contentsOf: $0) }
}

// MARK: - The four required properties (design section 7, A5)

@MainActor private func communityHeldWhileChecking() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(coordinator.state == .checking, "a mount with no record and a player that can check starts checking")
    check(player.mounts.last?.attempt != nil, "the raw mount carries the attempt")
    player.calls = []
    coordinator.communityShiftArrived(ms: 1500)
    check(!player.calls.contains { $0.hasPrefix("applyDelay") }, "a community shift during checking writes no delay")
    check(coordinator.state == .checking, "a community shift during checking leaves checking")
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    check(coordinator.state == .corrected(source: .community, shiftMs: 1500, foldable: true),
          "the held community shift applies once the attempt found no reference")
    check(player.calls.contains("applyDelay(1.5)"), "the held community shift is written after the verdict")
    check(coordinator.notice?.id == SubtitleTimingContract.N_COMMUNITY.id, "the community notice shows")
}

@MainActor private func communityIgnoredAfterReferenceCorrection() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2300)))
    check(coordinator.state == .corrected(source: .reference, shiftMs: 2300, foldable: true),
          "an accepted correction is corrected(reference)")
    player.calls = []
    coordinator.communityShiftArrived(ms: 1500)
    check(player.calls.isEmpty, "a community shift after corrected(reference) makes no player call")
    check(coordinator.state == .corrected(source: .reference, shiftMs: 2300, foldable: true),
          "a community shift after corrected(reference) changes nothing")
}

@MainActor private func secondPickSupersedesTheFirstAttempt() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    let first = player.mounts.last?.attempt
    player.calls = []
    coordinator.didMount(subtitleKey: Fixture.keyB, kind: .addon, url: Fixture.urlB, mount: player.action(Fixture.keyB))
    let second = player.mounts.last?.attempt
    check(player.calls.first == "cancelAttempt", "the second pick cancels the first attempt first")
    check(player.calls.contains("mount(\(Fixture.keyB), attempt: \(second.map(String.init) ?? "none"))"),
          "the second pick is admitted while the first is checking")
    check(first != nil && second != nil && first != second, "the second pick runs its own attempt")
    coordinator.didReceive(.mounted(url: Fixture.urlB))
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 4000)))
    check(coordinator.state == .checking, "a late verdict of the superseded attempt changes nothing")
    check(coordinator.notice == nil, "a late verdict of the superseded attempt shows no notice")
    coordinator.didReceive(.verdict(url: Fixture.urlB, Fixture.corrected(shiftMs: 1200)))
    check(coordinator.state == .corrected(source: .reference, shiftMs: 1200, foldable: true),
          "the second pick's own verdict applies")
}

@MainActor private func handOnAThenBResetsBeforeBsAttempt() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.nudge(2.0)
    check(coordinator.state == .hand(SubtitleTimingRecord(handSeconds: 2.0, baseKind: .none, ratioId: nil,
                                                          baseShiftMs: 0, folded: false)),
          "a step on A enters hand +2.0")
    player.calls = []
    coordinator.didMount(subtitleKey: Fixture.keyB, kind: .addon, url: Fixture.urlB, mount: player.action(Fixture.keyB))
    let reset = player.index("resetDelay")
    let mount = player.calls.firstIndex { $0.hasPrefix("mount(\(Fixture.keyB), attempt: ") && !$0.hasSuffix("none)") }
    check(reset != nil && mount != nil && reset! < mount!, "B with no record: resetDelay comes before B's attempt")
    check(player.calls.first == "cancelAttempt", "B with no record: the first effect is cancelAttempt")
    check(coordinator.state == .checking, "B with no record is checking")
    check(coordinator.status != SubtitleTimingContract.ST_HAND.filled(d: "+2.0"), "B's status is not A's hand")
}

// MARK: - Order, fences and persistence

@MainActor private func effectsWaitForTheDelayReset() {
    let player = FakePlayer()
    player.finishesResetAtOnce = false
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    check(player.calls == ["cancelAttempt", "resetDelay"], "nothing is mounted before the delay reset is confirmed")
    player.pendingResets.removeFirst()(true)
    check(player.calls.last?.hasPrefix("mount(\(Fixture.keyA), attempt: ") == true, "the mount starts after the reset")
}

@MainActor private func unconfirmedResetStartsNoAttempt() {
    let player = FakePlayer()
    player.confirmsReset = false
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    check(player.mounts.count == 1 && player.mounts[0].attempt == nil, "an unconfirmed reset mounts without an attempt")
    player.mounts[0].done(true)
    check(player.mounts.count == 1, "the raw file is mounted once")
    check(coordinator.state == .original(.playerCannot), "an unconfirmed reset ends in original(playerCannot)")
}

@MainActor private func savedHandRecordRestoresWithoutAttempt() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.nudge(0.5)
    coordinator.nudge(0.5)
    coordinator.flush()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA))
    check(next.mounts.count == 1 && next.mounts[0].attempt == nil, "a saved hand record mounts without an attempt")
    next.mounts[0].done(true)
    check(next.calls.contains("applyDelay(1.0)"), "the saved hand record is written after the mount")
    check(!next.calls.contains("resetDelay"), "a hand record mount is not reset first")
    check(later.status == SubtitleTimingContract.ST_HAND.filled(d: "+1.0"), "the status shows the saved hand value")
}

@MainActor private func localTimingDistinguishesReleases() {
    let first = "Show.S01E01.1080p.WEB-DL.x264-AAA"
    let other = "Show.S01E01.EXTENDED.1080p.WEB-DL.x264-BBB"
    let poolID = SubtitleReleaseFingerprint.releaseFingerprint(releaseName: first)
    check(poolID == SubtitleReleaseFingerprint.releaseFingerprint(releaseName: other),
          "the community identity deliberately groups matching quality words")
    func scope(_ name: String) -> SubtitleTimingScope? {
        SubtitleTimingScope(contentKey: "imdb:tt0000001:1:1",
            releaseFingerprint: SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: name))
    }
    guard let original = scope(first), let alternative = scope(other) else {
        check(false, "a complete release name gives a device-local scope")
        return
    }
    check(original.releaseFingerprint != poolID, "old quality-only preferences cannot silently become local release IDs")
    check(original != alternative, "different cuts with the same quality tags have different local scopes")
    check(original != scope(first.replacingOccurrences(of: "AAA", with: "BBB")), "the release group alone matters")
    let long = String(repeating: "Show.", count: 20) + first
    check(scope(long) != scope(long + "-REPACK"), "keep release information after a long title")
    check(original == scope("  " + first.lowercased() + "  "), "harmless case and whitespace are stable")
    check(scope("1080p.WEB-DL.x264") == nil, "quality tags alone cannot identify a release")
    check(scope("unknown") == nil && scope("https://example.invalid/movie") == nil,
          "a placeholder or a locator cannot scope a hand preference")
    let torrent = String(repeating: "a", count: 40)
    let byFile = SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: first, infoHash: torrent, fileIndex: 1)
    check(byFile != SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: first, infoHash: torrent, fileIndex: 2),
          "two files in the same pack can have different timing")
    check(SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: first, videoSize: 1000) !=
          SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: first, videoSize: 2000),
          "a different file size disambiguates identical labels")
    check(SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "1080p", videoHash: "abcd1234abcd1234") != nil,
          "a known video hash can disambiguate a quality-only label")
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    func select(_ release: SubtitleTimingScope) {
        coordinator.didLoad(scope: release, profile: Fixture.profile, resetsDelay: false)
        player.calls = []
        mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    }
    select(original)
    coordinator.nudge(-3.0)
    coordinator.flush()
    select(alternative)
    check(coordinator.state == .checking && player.mounts.last?.attempt != nil &&
          !player.calls.contains("applyDelay(-3.0)"), "a different cut starts its own automatic check")
    select(original)
    check(coordinator.handSeconds == -3 && player.mounts.last?.attempt == nil,
          "the original cut still restores its saved delay")
}

@MainActor private func stableLocalReleaseIdentity() {
    let file = "Show.S01E01.1080p.WEB-DL.x264-AAA.mkv"
    let old = "[RD+] Torrentio\n\(file)\n👤 120 💾 1.5 GB ⚙️ Tracker A"
    let refreshed = "[TB+] Torrentio\n\(file)\n👤 97 💾 1.50 GB ⚙️ Tracker B"
    let torrent = String(repeating: "a", count: 40)
    let video = "0123456789abcdef"
    func identity(_ name: String, _ hash: String? = nil, _ index: Int? = nil, videoHash: String? = nil,
                  size: Int64? = nil) -> String? {
        SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: name, videoHash: videoHash,
            videoSize: size, infoHash: hash, fileIndex: index)
    }
    guard let original = identity(old, torrent, 0), let later = identity(refreshed, torrent.uppercased(), 0),
          let byVideo = identity(old, videoHash: video) else {
        check(false, "a complete file identity needs no display metadata")
        return
    }
    check(original == later, "a service, tracker or seeder change cannot lose an indexed torrent preference")
    check(original == identity("", torrent, 0, size: 1000), "an indexed torrent needs no label or optional size")
    check(original != identity(old, torrent, 1), "the file index still distinguishes pack members")
    check(original != identity(old, String(repeating: "b", count: 40), 0), "different torrents stay distinct")
    check(byVideo == identity(refreshed, torrent, 1, videoHash: video.uppercased(), size: 1000),
          "the same video hash survives missing or changed transport metadata")
    check(byVideo == identity("unknown", videoHash: video), "the video hash needs no display name")
    check(byVideo != identity(old, videoHash: "fedcba9876543210"), "different video hashes stay distinct")
    check(identity("1080p", torrent) == nil && identity("1080p", torrent, -1) == nil,
          "an unindexed pack and quality label cannot identify a member")
    check(identity("1080p", videoHash: String(repeating: "0", count: 16)) == nil,
          "a placeholder video hash cannot authorize a quality-only restore")
    check(identity(old, size: 1234) == identity(refreshed, size: 1234),
          "a filename line excludes the remaining add-on description")
    check(identity("Show.S01E01.1080p-AAA 👤 120 💾 1.5 GB") == identity("Show.S01E01.1080p-AAA 👤 97 💾 1.50 GB"),
          "an extensionless release fallback ignores displayed seeders and size")
    check(identity("Show.S01E01.1080p-AAA Seeders: 120") == identity("Show.S01E01.1080p-AAA Seeders: 97"),
          "a text seeder label is volatile too")
    let hinted = SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "Provider A", videoSize: 1234,
        filename: "season/" + file, linkFilename: "Another.File.S01E01.mkv")
    let linked = SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "Provider B", videoSize: 1234,
        linkFilename: file)
    check(hinted != nil && hinted == linked && linked == identity(old, size: 1234),
          "a hint, a listing filename and a file leaf identify the same release")
    check(hinted != identity(old, size: 5678), "file size still disambiguates the same weak filename")
    check(SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "", linkFilename: "play.mkv") == nil &&
          SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "", linkFilename: "secret?key=example.mkv") == nil &&
          SubtitleReleaseFingerprint.localReleaseFingerprint(releaseName: "", linkFilename: "Show.S01E01") == nil,
          "an opaque link, a query and an extensionless transport leaf are not filenames")
    check(identity("1080p WEB-DL x264 👤 120 💾 1.5 GB") == nil,
          "listing counters do not turn a quality-only label into a release")
    check(identity("Show.S01E01.Part.1.1080p 👤 120") != identity("Show.S01E01.Part.2.1080p 👤 97"),
          "cleaning a listing preserves meaningful release numbers")
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    func select(_ fingerprint: String) {
        let scope = SubtitleTimingScope(contentKey: "imdb:tt0000001:1:1", releaseFingerprint: fingerprint)
        coordinator.didLoad(scope: scope, profile: Fixture.profile, resetsDelay: false)
        mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    }
    select(original)
    coordinator.nudge(-3.0)
    coordinator.flush()
    select(later)
    check(coordinator.handSeconds == -3 && player.mounts.last?.attempt == nil,
          "reopening the same indexed file after the source list refreshes restores its saved delay")
}

@MainActor private func privateFileTimingStaysLocal() {
    for early in [false, true] {
        let player = FakePlayer()
        let coordinator = makeCoordinator(player)
        let key = "file:personal", url = "https://personal.file.invalid/"
        if early { coordinator.communityShiftArrived(ms: 1500) }
        coordinator.didMount(subtitleKey: key, kind: .file, url: url, mount: player.action(key))
        coordinator.didReceive(.mounted(url: url))
        coordinator.didReceive(.verdict(url: url, .noReference))
        if !early { coordinator.communityShiftArrived(ms: 1500) }
        check(coordinator.state == .original(.noReference) && !player.calls.contains("applyDelay(1.5)"),
              "a community offset never affects a personal file, regardless of arrival order")
        coordinator.nudge(-0.3)
        coordinator.subtitleEnded()
        coordinator.didMount(subtitleKey: key, kind: .file, url: url, eligible: false, mount: nil)
        check(coordinator.handSeconds == -0.3, "the re-picked personal track restores its own delay")
        check(coordinator.communityTimingKey == nil, "re-picking a local file revokes pending post authority")
        coordinator.nudge(0.1)
        check(!player.calls.contains { $0.hasPrefix("postCommunity") }, "re-picking and adjusting a file never posts")
        mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
        coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
        check(coordinator.communityTimingKey == Fixture.keyA, "only the next add-on can authorize its timing")
        check(coordinator.state == .corrected(source: .community, shiftMs: 1500, foldable: true),
              "the community shift remains available to an eligible add-on")
    }
}

@MainActor private func plainHandIsPostedFoldedIsNot() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.nudge(0.1)
    check(player.calls.contains("postCommunity(0.1)"), "a plain hand value on the original file is posted")
    let folded = FakePlayer()
    let other = makeCoordinator(folded)
    mountAndShow(other, folded, key: Fixture.keyA, url: Fixture.urlA)
    other.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    other.nudge(0.1)
    check(!folded.calls.contains { $0.hasPrefix("postCommunity") }, "a value folded from a correction is never posted")
}

@MainActor private func budgetExpiryEndsChecking() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(player.timers.contains { $0.seconds == SubtitleTimingContract.ATTEMPT_BUDGET_S }, "the attempt has a budget")
    player.calls = []
    player.fireTimers(after: SubtitleTimingContract.ATTEMPT_BUDGET_S)
    check(coordinator.state == .original(.engineUnavailable),
          "an expired budget ends in original(engineUnavailable), the could-not-check status")
    check(coordinator.status == SubtitleTimingContract.ST_ORIGINAL_UNCHECKED.text,
          "an expired budget says the subtitle could not be checked")
    check(player.calls.contains("cancelAttempt"), "an expired budget cancels the player's attempt")
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    check(coordinator.state == .original(.engineUnavailable), "a verdict after the budget changes nothing")
}

@MainActor private func noticeClearsAfterItsTime() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2300)))
    check(coordinator.notice?.text == SubtitleTimingContract.N_CORRECTED.filled(d: "+2.3"), "the corrected notice shows")
    player.fireTimers(after: SubtitleTimingContract.NOTICE_SECONDS)
    check(coordinator.notice == nil, "the notice clears after NOTICE_SECONDS")
}

@MainActor private func loadingReleasesAtTheMountedEvent() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    var released = 0
    let onMounted: @MainActor () -> Void = { released += 1 }
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA),
                         onMounted: onMounted)
    check(released == 0, "the loading row is held until the file is on screen")
    coordinator.didReceive(.mounted(url: Fixture.urlB))
    check(released == 0, "another file's mounted event does not release the row")
    coordinator.didReceive(.mounted(url: Fixture.urlA))
    check(released == 1, "the loading row is released at the mounted event")
    check(coordinator.state == .checking, "the attempt keeps checking after the release")
}

@MainActor private func mountFailureLeavesNoTiming() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    player.mounts[0].done(false)
    check(coordinator.state == .original(.none), "a mount that failed leaves original timing")
    player.calls = []
    coordinator.nudge(0.5)
    check(player.calls.isEmpty, "with no subtitle on screen a step writes nothing")
}

@MainActor private func newLoadDropsLateWork() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: true)
    player.calls = []
    player.mounts[0].done(true)
    coordinator.didReceive(.mounted(url: Fixture.urlA))
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    check(coordinator.state == .original(.none), "work of the previous load never lands on the new one")
    check(player.calls.isEmpty, "late events of the previous load make no player call")
}

@MainActor private func embeddedTrackOnAPlayerWithoutDelay() {
    let player = FakePlayer()
    player.canCheck = false
    player.externalDelayOnly = true
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: SubtitleTimingCoordinator.embeddedKey(language: "en", title: "English"),
                         kind: .embedded, url: nil, mount: nil)
    let page = coordinator.page()
    check(page.lines.map(\.id) == [SubtitleTimingContract.ST_FIXED.id, SubtitleTimingContract.ST_FIXED_HINT.id],
          "an embedded track with no delay says its timing is fixed")
    check(page.rows.isEmpty, "an embedded track with no delay has no timing rows")
}

@MainActor private func pageRowsOfThisBuild() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.nudge(0.5)
    let rows = coordinator.page().rows
    check(rows.first == .backToAutomatic, "hand offers Back to automatic timing first")
    check(Array(rows.dropFirst()) == SubtitleTimingRow.steps + [.tap], "the step rows follow, then the ear tool")
    check(!rows.contains(.line) && !rows.contains(.ratio), "no row without an action here")
    player.calls = []
    coordinator.perform(.backToAutomatic)
    check(player.calls.first == "resetDelay" || player.calls.contains("resetDelay"), "Back to automatic resets the delay")
    check(coordinator.state == .checking, "Back to automatic starts a new attempt")
}

@MainActor private func localFilesEndWithTheLoad() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    let file = coordinator.makeLocalFile(Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), format: "srt")
    check(file.map { FileManager.default.fileExists(atPath: $0.path) } == true, "a prepared subtitle is written locally")
    check(file?.pathExtension == "srt", "the file keeps its subtitle format")
    let odd = coordinator.makeLocalFile(Data("x".utf8), format: "../exe")
    check(odd?.pathExtension == "srt" && odd?.lastPathComponent.contains("..") == false,
          "an unknown format never shapes the file name")
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    check(file.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "the next load removes the file")
    check(odd.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "the next load removes every file")
}

@MainActor private func keysNeverHoldTheRawURL() {
    let secret = "https://user:token@subs.example/a.srt?key=abc"
    let addon = SubtitleTimingCoordinator.addonKey(url: secret)
    check(addon.hasPrefix(SubtitleTimingContract.SUBTITLE_KEY_ADDON_PREFIX) && !addon.contains("token")
          && !addon.contains("subs.example"), "an add-on key is a hash of its URL")
    check(SubtitleTimingKey(scope: Fixture.scope, subtitleKey: addon) != nil, "an add-on key is a valid timing key")
    check(addon == SubtitleTimingCoordinator.addonKey(url: secret), "an add-on key is stable")
    let pool = SubtitleTimingCoordinator.poolKey(id: "abc/def?x")
    check(SubtitleTimingKey(scope: Fixture.scope, subtitleKey: pool) != nil, "a pool key is a valid timing key")
    check(SubtitleTimingCoordinator.poolKey(id: "a1b2") == SubtitleTimingContract.SUBTITLE_KEY_POOL_PREFIX + "a1b2",
          "a plain pool id is kept")
    let embedded = SubtitleTimingCoordinator.embeddedKey(language: "pt-BR", title: "Brazilian (SDH) / forced")
    check(SubtitleTimingKey(scope: Fixture.scope, subtitleKey: embedded) != nil, "an embedded key is a valid timing key")
}

// MARK: - Prepared mounts and the frame rate fix (design section 7, A6)

/// A step after a correction that drifts mounts the verdict's own corrected file, then writes the step; nothing
/// is written before the player reports the file on screen. A later attempt's step reselects that file.
@MainActor private func stepAfterRateCorrectionMountsTheCorrectedFileFirst() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    check(player.adopted == [SubtitleMountID(subtitleKey: Fixture.keyA, base: .original)],
          "the attempt's raw file is adopted as the subtitle's original")
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    check(coordinator.state == .correctedRate(shiftMs: 430), "a drifting correction is correctedRate")
    player.calls = []
    coordinator.nudge(-0.1)
    check(player.calls.isEmpty, "nothing reaches the player while the corrected file is written")
    player.runJobs()
    check(player.calls == ["prepare(\(Fixture.keyA), engineCorrected)"], "the corrected file is mounted first")
    check(contents(player.preparedFiles.last) == Fixture.rateSRT, "the mounted file is the verdict's corrected file")
    check(!player.calls.contains { $0.hasPrefix("applyDelay") }, "no delay write before the mount completes")
    player.finishPrepared()
    check(player.calls == ["prepare(\(Fixture.keyA), engineCorrected)", "applyDelay(-0.1)"],
          "the step is written once the corrected file is on screen")
    check(coordinator.state == .hand(Fixture.record(-0.1, .automatic, shiftMs: 430)),
          "the hand value sits on the engine correction")
    player.calls = []
    coordinator.nudge(-0.1)
    check(player.calls == ["applyDelay(-0.2)"], "a second step only writes the delay")
    coordinator.perform(.backToAutomatic)
    coordinator.didReceive(.mounted(url: Fixture.urlA))
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    check(coordinator.state == .correctedRate(shiftMs: 430), "back to automatic finds the same correction")
    player.calls = []
    coordinator.nudge(0.5)
    player.runJobs()
    check(player.calls == ["reselect(\(Fixture.keyA), engineCorrected)", "applyDelay(0.5)"],
          "the corrected file mounted earlier in this load is reselected, never added again")
    check(player.prepared.isEmpty && player.preparedFiles.count == 1, "one corrected file per subtitle per load")
}

/// The libmpv engine's raw mounts, kept per load and URL as `SubtitleOriginalMounts` keeps them.
@MainActor private final class EngineRawMounts {
    var kept = SubtitleOriginalMounts<Int, Int>()
    var adds = 0
    var attempts: [Int?] = []
    var load = 1

    func action(url: String) -> SubtitleTimingMountAction {
        let mount: SubtitleTimingMountAction = { [unowned self] attempt, _ in
            attempts.append(attempt)
            guard kept.reusable(url: url, load: load) == nil else { return }
            adds += 1
            kept.keep(adds, url: url, load: load)
        }
        return mount
    }
}

/// Back to automatic runs the pick's mount again for its new attempt, on the same URL in the same load, so the
/// engine selects the raw file it already mounted: pressing it twice adds the raw file once in all.
@MainActor private func backToAutomaticTwiceAddsTheRawFileOnce() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    let engine = EngineRawMounts()
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: engine.action(url: Fixture.urlA))
    coordinator.didReceive(.mounted(url: Fixture.urlA))
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    for press in 1...2 {
        coordinator.nudge(0.5)
        check(coordinator.state != .checking, "press \(press): a step leaves the correction for the hand value")
        coordinator.perform(.backToAutomatic)
        check(coordinator.state == .checking, "press \(press): Back to automatic starts a new attempt")
        coordinator.didReceive(.mounted(url: Fixture.urlA))
        coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    }
    check(engine.attempts == [1, 2, 3], "every attempt runs the pick's mount: \(engine.attempts)")
    check(engine.adds == 1, "the raw file is added once for three attempts: \(engine.adds)")
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    engine.load = 2
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: engine.action(url: Fixture.urlA))
    check(engine.adds == 2, "a new load mounts the raw file afresh")
}

/// A plain correction folds into the delay: the original file stays and the step adds to the shift.
@MainActor private func foldableCorrectionOnlyWritesTheSum() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 430)))
    player.calls = []
    coordinator.nudge(0.1)
    player.runJobs()
    check(!player.calls.contains { $0.hasPrefix("prepare") }, "a foldable correction mounts no prepared file")
    check(player.calls.filter { $0.hasPrefix("applyDelay") } == ["applyDelay(0.5)"],
          "a foldable correction writes only shift plus step")
    check(coordinator.state == .hand(Fixture.record(0.5, .none, shiftMs: 430, folded: true)),
          "the folded value is marked folded")
}

/// The frame rate list: the first choice of a ratio mounts its retimed file, Off reselects the original, and
/// the same ratio again reselects the file it mounted.
@MainActor private func ratioChosenTwiceMountsOnceReselectsOnce() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    player.calls = []
    coordinator.chooseRatio(.r25_23976)
    check(!player.calls.contains { $0.hasPrefix("applyDelay") }, "no delay write before the retimed file is written")
    player.runJobs()
    let retimed = SubtitleTimingMath.retimed(Fixture.cueList, by: .r25_23976).flatMap(SubtitleTimingMath.srt)
    check(retimed != nil && contents(player.preparedFiles.last) == retimed, "the mounted file is the retimed original")
    player.finishPrepared()
    check(coordinator.state == .hand(Fixture.record(0, .ratio, ratio: .r25_23976)), "the ratio is the hand base")
    coordinator.chooseRatio(nil)
    check(coordinator.state == .hand(Fixture.record(0, .none)), "Off returns to the original file")
    coordinator.chooseRatio(.r25_23976)
    coordinator.chooseRatio(.r25_23976)
    player.runJobs()
    let ratioID = "\(Fixture.keyA), \(SubtitleMountBase.ratio(.r25_23976).token)"
    check(player.calls.filter { $0 == "prepare(\(ratioID))" }.count == 1, "the ratio file is mounted once")
    check(player.calls.filter { $0 == "reselect(\(ratioID))" }.count == 1, "the ratio file is reselected once")
    check(player.calls.contains("reselect(\(Fixture.keyA))"), "Off reselects the original file")
    check(player.calls.last == "applyDelay(0.0)", "the hand value is written after every switch")
}

/// H3: an engine correction is never rebuilt on a later load.
@MainActor private func savedAutomaticRecordFailsToRestore() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    coordinator.nudge(0.3)
    player.runJobs()
    player.finishPrepared()
    coordinator.flush()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA),
                   prepare: next.prepareAction(), cues: Fixture.cues)
    next.mounts.first?.done(true)
    next.runJobs()
    check(later.state == .original(.restoreFailed), "a saved base automatic record on a new load is restoreFailed")
    check(later.notice?.id == SubtitleTimingContract.N_RESTORE_FAILED.id, "the restore failure is said")
    check(next.calls.contains("resetDelay") && next.calls.contains("mount(\(Fixture.keyA), attempt: none)"),
          "the original file is shown at zero, without an attempt")
    check(!next.calls.contains { $0.hasPrefix("prepare") || $0.hasPrefix("applyDelay") },
          "nothing of the old correction is mounted or written")
}

/// A saved frame rate fix comes back through its prepared mount; a player that cannot mount prepared files
/// cannot show it, which is a restore failure like any record the load cannot rebuild.
@MainActor private func savedRatioRestoresThroughThePreparedMount() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.chooseRatio(.r24_25)
    player.runJobs()
    player.finishPrepared()
    coordinator.nudge(0.2)
    coordinator.flush()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA),
                   prepare: next.prepareAction(), cues: Fixture.cues)
    check(next.calls == ["cancelAttempt", "mount(\(Fixture.keyA), attempt: none)"],
          "the pick's own file is mounted first, without an attempt, and no delay is written yet")
    next.runJobs()
    check(next.prepared.isEmpty, "the retimed file waits for the pick's own file")
    next.mounts.first?.done(true)
    next.runJobs()
    next.finishPrepared()
    let ratioID = "\(Fixture.keyA), \(SubtitleMountBase.ratio(.r24_25).token)"
    check(next.calls == ["cancelAttempt", "mount(\(Fixture.keyA), attempt: none)", "prepare(\(ratioID))", "applyDelay(0.2)"],
          "a saved ratio mounts its retimed file, then writes the hand value")
    check(later.state == .hand(Fixture.record(0.2, .ratio, ratio: .r24_25)), "the saved ratio is restored")
    let plain = FakePlayer()
    plain.canCheck = false
    let elsewhere = makeCoordinator(plain, defaults: defaults)
    elsewhere.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: plain.action(Fixture.keyA))
    check(elsewhere.state == .original(.restoreFailed), "a player without prepared mounts cannot restore a ratio")
    check(plain.calls.contains("mount(\(Fixture.keyA), attempt: none)") && !plain.calls.contains { $0.hasPrefix("applyDelay") },
          "it shows the original file at zero")
    let refused = FakePlayer()
    let refusing = makeCoordinator(refused, defaults: defaults)
    refusing.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: refused.action(Fixture.keyA),
                      prepare: refused.prepareAction(), cues: Fixture.cues)
    refused.mounts.first?.done(true)
    refused.runJobs()
    refused.finishPrepared(false)
    check(refusing.state == .original(.restoreFailed), "a refused ratio file on mount is a restore failure")
    check(refused.calls.filter { $0.hasPrefix("mount(") } == ["mount(\(Fixture.keyA), attempt: none)"]
          && refused.calls.last == "resetDelay" && !refused.calls.contains { $0.hasPrefix("applyDelay") },
          "the original file stays on screen, at zero")
}

/// 5.7: a full ledger keeps the subtitle and its timing exactly as they are and says so once per load.
@MainActor private func fullLedgerChangesNothing() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, ledger: SubtitleMountLedger(maxFiles: 1, maxBytes: 1024 * 1024))
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.chooseRatio(.r25_23976)
    player.runJobs()
    player.finishPrepared()
    let before = coordinator.state
    player.calls = []
    coordinator.chooseRatio(.r24_25)
    player.runJobs()
    check(coordinator.state == before, "a full ledger leaves the timing as it was")
    check(player.calls.isEmpty, "a full ledger mounts and writes nothing")
    check(coordinator.notice?.id == SubtitleTimingContract.N_SUB_LIMIT.id, "a full ledger says so")
    player.fireTimers(after: SubtitleTimingContract.NOTICE_SECONDS)
    coordinator.chooseRatio(.r23976_25)
    player.runJobs()
    check(coordinator.notice == nil, "the limit is said once per load")
    check(coordinator.state == before, "a second refused change leaves the timing as it was")
}

/// A prepared file the player refuses undoes the viewer's change: the correction, and its status, stay.
@MainActor private func refusedPreparedMountUndoesTheChange() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 430)))
    player.calls = []
    coordinator.nudge(0.5)
    coordinator.nudge(0.5)
    player.runJobs()
    player.finishPrepared(false)
    check(coordinator.state == .correctedRate(shiftMs: 430), "a refused corrected file keeps the correction")
    check(!player.calls.contains { $0.hasPrefix("applyDelay") || $0.hasPrefix("postCommunity") },
          "a refused corrected file writes and posts nothing")
    check(coordinator.notice?.id == SubtitleTimingContract.N_SUB_LIMIT.id, "the refusal is said as the file limit")
    coordinator.flush()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA))
    check(later.state == .checking, "a refused change saves nothing")
    let checking = FakePlayer()
    let early = makeCoordinator(checking)
    mountAndShow(early, checking, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    early.chooseRatio(.r25_24)
    checking.runJobs()
    checking.finishPrepared(false)
    check(early.state == .original(.engineUnavailable), "a refused ratio during checking ends the cancelled attempt")
    early.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 900)))
    check(early.state == .original(.engineUnavailable), "the cancelled attempt's verdict changes nothing")
}

/// The R_RATIO row opens the frame rate list: Off and the six ratios, the active one selected.
@MainActor private func ratioListOffersOffAndTheSixRatios() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    check(coordinator.page().rows.contains(.ratio), "a player with prepared mounts offers the frame rate fix")
    check(coordinator.detail(for: .ratio) == SubtitleTimingContract.R_RATIO.detail, "the row keeps its contract detail")
    check(coordinator.ratioChoices().isEmpty, "the list is closed until the row is chosen")
    coordinator.perform(.ratio)
    let choices = coordinator.ratioChoices()
    check(choices.map(\.ratio) == [nil] + SubtitleFrameRatio.allCases.map(Optional.some), "Off, then the six ratios")
    check(choices.first?.label == SubtitleTimingContract.R_RATIO_OFF.text, "Off reads Off")
    check(choices.dropFirst().map(\.label) == SubtitleFrameRatio.allCases.map(\.label), "each ratio reads its label")
    check(choices.filter(\.selected).map(\.ratio) == [nil], "Off is selected with no ratio")
    check(Set(choices.map(\.id)).count == choices.count, "every choice has its own id")
    coordinator.chooseRatio(.r23976_24)
    player.runJobs()
    player.finishPrepared()
    check(coordinator.ratioChoices().isEmpty, "a choice closes the list")
    coordinator.perform(.ratio)
    check(coordinator.ratioChoices().filter(\.selected).map(\.ratio) == [.r23976_24], "the active ratio is selected")
    check(coordinator.status == SubtitleTimingContract.ST_HAND_RATIO.filled(d: "+0.0", label: SubtitleFrameRatio.r23976_24.label),
          "the status names the ratio")
    coordinator.subtitleEnded()
    check(coordinator.ratioChoices().isEmpty, "the list closes with its subtitle")
    let plain = FakePlayer()
    let other = makeCoordinator(plain)
    mountAndShow(other, plain, key: Fixture.keyA, url: Fixture.urlA)
    other.didReceive(.verdict(url: Fixture.urlA, .noReference))
    check(!other.page().rows.contains(.ratio), "without prepared mounts the frame rate fix is not offered")
    plain.calls = []
    other.chooseRatio(.r25_24)
    check(other.state == .original(.noReference) && plain.calls.isEmpty,
          "without prepared mounts a ratio choice changes nothing")
}

/// Work of an older load never lands: a prepared file finished after the next load is removed, not mounted.
@MainActor private func preparedWorkOfAnOlderLoadNeverLands() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.chooseRatio(.r25_24)
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    player.calls = []
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("vortx-subtitle-timing", isDirectory: true)
    let before = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.count ?? 0
    player.runJobs()
    check(player.calls.isEmpty, "a file written for the older load is never mounted")
    let after = (try? FileManager.default.contentsOfDirectory(atPath: directory.path))?.count ?? 0
    check(after == before, "the file written for the older load is removed")
}

/// Parsed cues reach the frame rate fix on the millisecond grid of the prepared native file.
@MainActor private func parsedCuesLandOnTheMillisecondGrid() {
    let cue = SubtitleTimedCue(startSeconds: 1.0004, endSeconds: 2.0001, text: "x")
    check(cue?.startMs == 1000 && cue?.endMs == 2001, "start rounds down, end rounds up")
    check(SubtitleTimedCue(startSeconds: .nan, endSeconds: 2, text: "x") == nil, "a cue off the clock is refused")
    check(SubtitleTimedCue(startSeconds: 2, endSeconds: 2, text: "x") == nil, "an empty cue is refused")
    check(SubtitleTimedCue(startSeconds: -1, endSeconds: 2, text: "x") == nil, "a cue before zero is refused")
}

/// A viewer's own file (design S6): its three notices show through the coordinator and other copy is ignored;
/// an own file mounts like any external file, its tools work, and its hand value is never posted.
@MainActor private func viewerFileNoticesAndNoPost() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    coordinator.viewerFileNotice(SubtitleTimingContract.N_FILE_UNREADABLE)
    check(coordinator.notice?.id == SubtitleTimingContract.N_FILE_UNREADABLE.id, "an unreadable file says so")
    coordinator.viewerFileNotice(SubtitleTimingContract.N_FILE_TOO_BIG)
    check(coordinator.notice?.text == SubtitleTimingContract.N_FILE_TOO_BIG.text, "a file over the bound says so")
    coordinator.viewerFileNotice(SubtitleTimingContract.N_CORRECTED)
    check(coordinator.notice?.id == SubtitleTimingContract.N_FILE_TOO_BIG.id, "other copy is not a file notice")
    coordinator.viewerFileNotice(SubtitleTimingContract.N_FILE_ADDED)
    check(coordinator.notice?.text == "Subtitle file added", "an added file says so")
    player.fireTimers(after: SubtitleTimingContract.NOTICE_SECONDS)
    check(coordinator.notice == nil, "a file notice clears after its time")
    let key = SubtitleTimingContract.SUBTITLE_KEY_FILE_PREFIX + "0123456789abcdef01234567"
    let url = "https://0123456789abcdef01234567.file.invalid/"
    let ownBytes = Data("only my own subtitle".utf8)
    let speechCues = [SubtitleTimedCue(startMs: 1500, endMs: 2150, text: "Sample.")]
    coordinator.didMount(subtitleKey: key, kind: .file, url: url, mount: player.action(key),
                         cues: { speechCues }, viewerData: { ownBytes })
    coordinator.didReceive(.mounted(url: url))
    check(coordinator.state == .checking, "an own file is checked like any external file")
    coordinator.didReceive(.verdict(url: url, .noReference))
    player.calls = []
    coordinator.nudge(0.1)
    check(player.calls.contains("applyDelay(0.1)"), "the hand steps move an own file")
    check(!player.calls.contains { $0.hasPrefix("postCommunity") }, "an own file's hand value is never posted")
    check(coordinator.voiceSource?.read() == speechCues && coordinator.voiceSource?.offsetMs == 100,
          "reading a selected local file follows the active subtitle clock")
    check(coordinator.viewerCueFile?.data == ownBytes && coordinator.viewerCueFile?.key == key,
          "only the approved own file is available for inspection")
    check(coordinator.viewerCueOffset(key) == 1 && coordinator.viewerCueOffset("file:old") == nil,
          "preview can adjust only the current viewer file")
    player.calls = []
    check(!coordinator.applyViewerCueOffset(key, from: 0, to: 2) && player.calls.isEmpty,
          "a stale preview cannot replace a newer hand adjustment")
    check(coordinator.applyViewerCueOffset(key, from: 1, to: -2) && player.calls.contains("applyDelay(-0.2)") &&
          !player.calls.contains { $0.hasPrefix("postCommunity") }, "applying the viewer draft uses only the normal local delay")
    coordinator.subtitleEnded()
    check(coordinator.voiceSource == nil, "turning subtitles off revokes speech")
    check(coordinator.viewerCueFile == nil && coordinator.viewerCueOffset(key) == nil &&
          !coordinator.applyViewerCueOffset(key, from: -2, to: 2),
          "Off revokes the preview")
    coordinator.didMount(subtitleKey: key, kind: .addon, url: url, mount: nil,
                         cues: { speechCues }, viewerData: { ownBytes })
    check(coordinator.voiceSource == nil, "an add-on cannot impersonate a local speech source")
    check(coordinator.viewerCueFile == nil && coordinator.viewerCueOffset(key) == nil,
          "matching keys never grant access to an external file")
    for text in ["Sample.", "corrected"] {
        let local = [SubtitleTimedCue(startMs: 1000, endMs: 2000, text: text)]
        let voiceKey = "file:voice"
        coordinator.didMount(subtitleKey: voiceKey, kind: .file, url: url, mount: player.action(voiceKey),
                             cues: { local }, viewerData: { ownBytes })
        coordinator.didReceive(.mounted(url: url))
        coordinator.didReceive(.verdict(url: url, Fixture.rate(shiftMs: 430)))
        let source = coordinator.voiceSource
        check(source?.base == .engineCorrected, "speech follows the corrected clock")
        let corrected = source.flatMap { readOffMain($0.read) }
        check(text == "corrected" ? corrected?.first?.startMs == 1430 : corrected == nil,
              "a correction may move the viewer's words but cannot replace them")
        coordinator.subtitleEnded()
    }
    coordinator.didMount(subtitleKey: "file:tv", kind: .file, url: url, eligible: false, mount: nil)
    check(coordinator.viewerCueOffset("file:tv") == 0 && coordinator.applyViewerCueOffset("file:tv", from: 0, to: 2),
          "an approved TV transfer supports direct timing without automatic alignment")
}

@main
enum SubtitleTimingCoordinatorTests {
    @MainActor static func main() {
        let path = ProcessInfo.processInfo.environment["SUBTITLE_TIMING_SURFACE_DEFAULTS"] ?? ""
        let preferences = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Preferences").path
        guard path.hasPrefix("/"), !path.hasPrefix(preferences) else {
            print("FAIL  the runner names a private defaults file (SUBTITLE_TIMING_SURFACE_DEFAULTS)")
            exit(1)
        }
        defaultsPath = path
        group("a community shift during checking is held", communityHeldWhileChecking)
        group("a community shift after corrected(reference) is ignored", communityIgnoredAfterReferenceCorrection)
        group("a second pick during checking supersedes the first attempt", secondPickSupersedesTheFirstAttempt)
        group("hand on A then B with no record resets before B's attempt", handOnAThenBResetsBeforeBsAttempt)
        group("effects wait for the confirmed delay reset", effectsWaitForTheDelayReset)
        group("an unconfirmed reset starts no attempt", unconfirmedResetStartsNoAttempt)
        group("a saved hand record restores without an attempt", savedHandRecordRestoresWithoutAttempt)
        group("hand preferences distinguish complete releases", localTimingDistinguishesReleases)
        group("stable local timing survives source refresh", stableLocalReleaseIdentity)
        group("private files neither consume nor post community timing", privateFileTimingStaysLocal)
        group("a plain hand value is posted, a folded one is not", plainHandIsPostedFoldedIsNot)
        group("the attempt budget ends checking", budgetExpiryEndsChecking)
        group("a notice clears after its time", noticeClearsAfterItsTime)
        group("the loading row is released at the mounted event", loadingReleasesAtTheMountedEvent)
        group("a failed mount leaves no timing", mountFailureLeavesNoTiming)
        group("a new load drops late work", newLoadDropsLateWork)
        group("an embedded track on a player with no delay", embeddedTrackOnAPlayerWithoutDelay)
        group("the Timing page offers only rows with an action", pageRowsOfThisBuild)
        group("subtitle keys never hold the raw URL", keysNeverHoldTheRawURL)
        group("prepared files last only as long as their load", localFilesEndWithTheLoad)
        group("a step after a drifting correction mounts the corrected file first",
              stepAfterRateCorrectionMountsTheCorrectedFileFirst)
        group("a foldable correction writes only shift plus step", foldableCorrectionOnlyWritesTheSum)
        group("Back to automatic pressed twice adds the raw file once", backToAutomaticTwiceAddsTheRawFileOnce)
        group("a ratio chosen twice in one load mounts once and reselects once", ratioChosenTwiceMountsOnceReselectsOnce)
        group("a saved base automatic record on a new load fails to restore", savedAutomaticRecordFailsToRestore)
        group("a saved ratio restores through the prepared mount", savedRatioRestoresThroughThePreparedMount)
        group("a full ledger changes nothing and says so once", fullLedgerChangesNothing)
        group("a refused prepared mount undoes the change", refusedPreparedMountUndoesTheChange)
        group("the frame rate list offers Off and the six ratios", ratioListOffersOffAndTheSixRatios)
        group("prepared work of an older load never lands", preparedWorkOfAnOlderLoadNeverLands)
        group("parsed cues land on the millisecond grid", parsedCuesLandOnTheMillisecondGrid)
        group("an own file's notices show and its hand value is never posted", viewerFileNoticesAndNoPost)
        runToolCoordinatorTests()
        runLifecycleCoordinatorTests()
        runSettingCoordinatorTests()
        runCandidateFallbackTests()
        for coordinator in made {
            coordinator.bind(.detached, player: nil)
            coordinator.didLoad(scope: nil, profile: nil, resetsDelay: false)
        }
        UserDefaults(suiteName: defaultsPath)?.removePersistentDomain(forName: defaultsPath)
        print("subtitle timing coordinator: \(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
