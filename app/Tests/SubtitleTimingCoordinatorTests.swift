// Subtitle timing coordinator (design section 7, task A5): the machine's effects turned into player calls in
// order, against a fake player. Run by scripts/test-subtitle-timing-surface.sh with the shared timing files;
// no app build, player, engine or network. Saved timings live in a private defaults file the runner names
// (SUBTITLE_TIMING_SURFACE_DEFAULTS, an absolute path inside its temporary build folder).

import Foundation

@MainActor private var checks = 0
@MainActor private var failures = 0

@MainActor private func check(_ condition: Bool, _ name: String) {
    checks += 1
    if condition { return }
    failures += 1
    print("FAIL  \(name)")
}

@MainActor private func group(_ name: String, _ body: () -> Void) {
    let before = failures
    body()
    print(failures == before ? "PASS  \(name)" : "FAIL  \(name) (group)")
}

/// A player that records every call in order. Delay resets and mounts finish when the test says so, as a real
/// player's asynchronous queue does; timers fire only when the test fires them.
@MainActor private final class FakePlayer {
    var calls: [String] = []
    var canCheck = true
    var externalDelayOnly = false
    var confirmsReset = true
    var finishesResetAtOnce = true
    var pendingResets: [SubtitleTimingDone] = []
    var mounts: [(key: String, attempt: Int?, done: SubtitleTimingDone)] = []
    var timers: [(seconds: Double, fire: @MainActor () -> Void)] = []
    var reselectable: Set<SubtitleMountID> = []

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
            calls.append("reselect(\(id.subtitleKey))")
            return reselectable.contains(id)
        }
        let post: @MainActor (Double) -> Void = { [unowned self] seconds in
            calls.append("postCommunity(\(String(format: "%.1f", seconds)))")
        }
        let externalOnly = externalDelayOnly
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { kind in !externalOnly || kind.isExternal }
        return SubtitleTimingPlayerPort(canCheck: canCheck, postsCommunity: true, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, postCommunity: post)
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

private enum Fixture {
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
}

@MainActor private var defaultsPath = ""

@MainActor private func freshDefaults() -> UserDefaults {
    let defaults = UserDefaults(suiteName: defaultsPath)!
    defaults.removePersistentDomain(forName: defaultsPath)
    return defaults
}

@MainActor private func makeCoordinator(_ player: FakePlayer, settingOn: Bool = true, gate: Bool = true,
                                        defaults: UserDefaults? = nil) -> SubtitleTimingCoordinator {
    let setting: @MainActor () -> Bool = { settingOn }
    let communityGate: @MainActor () -> Bool = { gate }
    let coordinator = SubtitleTimingCoordinator(settingOn: setting, communityGate: communityGate,
                                                defaults: defaults ?? freshDefaults(), timer: player.timer)
    coordinator.bind(player.port, player: player)
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    player.calls = []
    return coordinator
}

/// Mounts `key` from `url` and lets the player report the raw file on screen.
@MainActor private func mountAndShow(_ coordinator: SubtitleTimingCoordinator, _ player: FakePlayer,
                                     key: String, url: String) {
    coordinator.didMount(subtitleKey: key, kind: .addon, url: url, mount: player.action(key))
    coordinator.didReceive(.mounted(url: url))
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
    check(coordinator.state == .original(.noReference), "an expired budget ends in original(noReference)")
    check(player.calls.contains("cancelAttempt"), "an expired budget cancels the player's attempt")
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    check(coordinator.state == .original(.noReference), "a verdict after the budget changes nothing")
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
    check(Array(rows.dropFirst()) == SubtitleTimingRow.steps, "the step rows follow")
    check(!rows.contains(.line) && !rows.contains(.tap) && !rows.contains(.ratio), "no row without an action here")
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
        UserDefaults(suiteName: defaultsPath)?.removePersistentDomain(forName: defaultsPath)
        print("subtitle timing coordinator: \(checks - failures)/\(checks) checks passed")
        exit(failures == 0 ? 0 : 1)
    }
}
