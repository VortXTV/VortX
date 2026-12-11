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

@MainActor func runLifecycleCoordinatorTests() {
    group("an unconfirmed Use original timing changes nothing", unconfirmedUseOriginalChangesNothing)
    group("an unconfirmed reset with the setting off says this player cannot check", unconfirmedResetWithTheSettingOff)
    group("an unconfirmed Back to automatic reselects the original and starts nothing", unconfirmedBackToAutomatic)
    group("a reset failure after a later event keeps the pick's mount", staleResetFailureKeepsTheMount)
}
