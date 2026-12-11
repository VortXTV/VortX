// Subtitle timing coordinator, rule 1b and the end of playback: a delay reset the player does not confirm is
// answered by the machine in place of everything queued behind it, and the prepared files of a load leave the
// device when the player closes. Run by scripts/test-subtitle-timing-surface.sh with the coordinator tests and
// the same fake player; no app build, player, engine or network.

import Foundation

private typealias C = SubtitleTimingContract

/// Mounts A with no record, lets the attempt correct it by +1.5 s (a foldable shift), then makes every later
/// delay reset fail.
@MainActor private func correctedThenResetsFail(_ player: FakePlayer, defaults: UserDefaults) -> SubtitleTimingCoordinator {
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 1500)))
    player.confirmsReset = false
    player.calls = []
    return coordinator
}

@MainActor private func unconfirmedUseOriginalChangesNothing() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = correctedThenResetsFail(player, defaults: defaults)
    let corrected = SubtitleTimingState.corrected(source: .reference, shiftMs: 1500, foldable: true)
    check(coordinator.state == corrected, "the attempt corrected the subtitle by +1.5 s")
    let noticeBefore = coordinator.notice
    coordinator.useOriginal()
    check(player.calls == ["resetDelay"], "an unconfirmed Use original timing makes no call after the reset: \(player.calls)")
    check(coordinator.state == corrected, "an unconfirmed Use original timing keeps the correction")
    check(coordinator.status == C.ST_CORRECTED.filled(d: "+1.5"), "the status still says corrected automatically")
    check(coordinator.notice == noticeBefore, "an unconfirmed Use original timing shows no notice")
    check(coordinator.page().rows.first == .useOriginal, "Use original timing is offered again")
    coordinator.flush()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA))
    check(later.state == .checking, "nothing was saved: the next load checks the subtitle again")
}

@MainActor private func unconfirmedResetWithTheSettingOff() {
    let player = FakePlayer()
    player.confirmsReset = false
    let coordinator = makeCoordinator(player, settingOn: false)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    check(player.mounts.count == 1 && player.mounts[0].attempt == nil, "the subtitle is still mounted, with no attempt")
    player.mounts[0].done(true)
    check(player.mounts.count == 1, "the raw file is mounted once")
    check(coordinator.state == .original(.playerCannot), "an unconfirmed reset with the setting off is original(playerCannot)")
    check(coordinator.status == C.ST_ORIGINAL_PLAYER.text, "the status says this player cannot check")
}

@MainActor private func unconfirmedBackToAutomatic() {
    let defaults = freshDefaults()
    let first = FakePlayer()
    let saving = makeCoordinator(first, defaults: defaults)
    mountAndShow(saving, first, key: Fixture.keyA, url: Fixture.urlA)
    saving.nudge(0.8)
    saving.flush()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(coordinator.status == C.ST_HAND.filled(d: "+0.8"), "the saved hand timing is restored")
    player.confirmsReset = false
    player.calls = []
    coordinator.useAutomatic()
    check(player.calls == ["resetDelay", "reselect(\(Fixture.keyA))"],
          "an unconfirmed Back to automatic only reselects the original file: \(player.calls)")
    check(coordinator.state == .original(.playerCannot), "an unconfirmed Back to automatic is original(playerCannot)")
    check(coordinator.notice?.id == C.N_NO_AUTO.id, "an unconfirmed Back to automatic says automatic timing is not here")
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 900)))
    check(coordinator.state == .original(.playerCannot), "no attempt ran, so no verdict applies")
}

@MainActor private func staleResetFailureKeepsTheMount() {
    let player = FakePlayer()
    player.finishesResetAtOnce = false
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    coordinator.nudge(0.5)
    check(player.calls == ["cancelAttempt", "resetDelay"], "the step waits behind the pick's delay reset")
    player.pendingResets.removeFirst()(false)
    check(player.mounts.count == 1 && player.mounts[0].attempt == nil,
          "a reset failure after a later step still mounts the pick, with no attempt")
    player.mounts[0].done(true)
    check(player.calls.last == "postCommunity(0.5)" && player.calls.contains("applyDelay(0.5)"),
          "the later step then writes and posts its own value")
    check(coordinator.state == .hand(Fixture.record(0.5, .none)), "the later step decides the timing")
}

@MainActor private func staleResetFailureNeverLeavesChecking() {
    let player = FakePlayer()
    player.finishesResetAtOnce = false
    let coordinator = makeCoordinator(player)
    coordinator.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: player.action(Fixture.keyA))
    coordinator.useOriginal()
    check(coordinator.state == .checking, "Use original timing while checking changes nothing")
    player.pendingResets.removeFirst()(false)
    check(player.mounts.count == 1 && player.mounts[0].attempt == nil, "the pick is mounted with no attempt")
    player.mounts[0].done(true)
    check(coordinator.state == .original(.playerCannot),
          "an attempt that can never run does not leave the subtitle checking: \(coordinator.state)")
    check(coordinator.status == C.ST_ORIGINAL_PLAYER.text, "the status says this player cannot check")
}

@MainActor private func endPlaybackRemovesPreparedFiles() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    let file = coordinator.makeLocalFile(Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), format: "srt")
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 1430)))
    coordinator.nudge(0.3)
    player.runJobs()
    let prepared = player.preparedFiles
    check(file.map { FileManager.default.fileExists(atPath: $0.path) } == true, "the viewer's own file is on the device")
    check(prepared.count == 1 && prepared.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
          "the engine's corrected file is on the device")
    coordinator.endPlayback()
    check(file.map { !FileManager.default.fileExists(atPath: $0.path) } == true, "closing the player removes the own file")
    check(prepared.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) },
          "closing the player removes the prepared timing files")
}

@MainActor private func endPlaybackDropsALateFile() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA, prepares: true)
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.rate(shiftMs: 1430)))
    coordinator.nudge(0.3)
    let folder = SubtitleTimingCoordinator.localFileFolder.path
    let before = Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? [])
    coordinator.endPlayback()
    player.runJobs()
    check(player.prepared.isEmpty, "a file written after the player closed is never mounted")
    let added = Set((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).subtracting(before)
    check(added.isEmpty, "a file written after the player closed does not stay on the device: \(added.sorted())")
}

@MainActor private func endPlaybackKeepsTheHandTiming() {
    let defaults = freshDefaults()
    let player = FakePlayer()
    let coordinator = makeCoordinator(player, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.nudge(0.3)
    coordinator.endPlayback()
    let next = FakePlayer()
    let later = makeCoordinator(next, defaults: defaults)
    mountAndShow(later, next, key: Fixture.keyA, url: Fixture.urlA)
    check(later.status == C.ST_HAND.filled(d: "+0.3"), "the debounced hand timing is written when the player closes")
}

@MainActor private func leftoverFilesAreSweptOnCreation() {
    let folder = SubtitleTimingCoordinator.localFileFolder
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let leftover = folder.appendingPathComponent("leftover-\(UUID().uuidString).srt")
    check(FileManager.default.createFile(atPath: leftover.path, contents: Data("x".utf8)),
          "a file an earlier run left behind exists")
    try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: leftover.path)
    let player = FakePlayer()
    let live = makeCoordinator(player)
    let current = live.makeLocalFile(Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), format: "srt")
    _ = makeCoordinator(FakePlayer())
    check(!FileManager.default.fileExists(atPath: leftover.path), "a new coordinator removes files an earlier run left behind")
    check(current.map { FileManager.default.fileExists(atPath: $0.path) } == true,
          "a new coordinator keeps the files of a player still open in this run")
    live.endPlayback()
}

@MainActor private func preparedFilesAreOwnerOnly() {
    let player = FakePlayer()
    let coordinator = makeCoordinator(player)
    guard let file = coordinator.makeLocalFile(Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), format: "srt") else {
        check(false, "a prepared file is written")
        return
    }
    let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
    let mode = (attributes?[.posixPermissions] as? NSNumber)?.intValue ?? 0
    check(mode == 0o600, "a prepared file is readable by this app only (mode \(String(mode, radix: 8)))")
    check(contents(file) == Data("1\n00:00:01,000 --> 00:00:02,000\nx\n".utf8), "a prepared file holds exactly its bytes")
    coordinator.endPlayback()
}

@MainActor func runLifecycleCoordinatorTests() {
    group("an unconfirmed Use original timing changes nothing", unconfirmedUseOriginalChangesNothing)
    group("an unconfirmed reset with the setting off says this player cannot check", unconfirmedResetWithTheSettingOff)
    group("an unconfirmed Back to automatic reselects the original and starts nothing", unconfirmedBackToAutomatic)
    group("a reset failure after a later event keeps the pick's mount", staleResetFailureKeepsTheMount)
    group("a reset failure after an event that changed nothing ends the attempt", staleResetFailureNeverLeavesChecking)
    group("closing the player removes its subtitle files", endPlaybackRemovesPreparedFiles)
    group("a file written after the player closed is removed", endPlaybackDropsALateFile)
    group("closing the player writes the debounced hand timing", endPlaybackKeepsTheHandTiming)
    group("files an earlier run left behind are removed", leftoverFilesAreSweptOnCreation)
    group("prepared files are readable by this app only", preparedFilesAreOwnerOnly)
}
