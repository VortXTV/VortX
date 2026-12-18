import Foundation

// "Automatic subtitle timing" (design S1 and 5.9, task A10), against the fake player of
// SubtitleTimingCoordinatorTests.swift. The stored setting is read by the real `TrackPreferences` (its struct,
// copied unchanged out of app/Sources/Player/TrackPreferences.swift by the runner) from a private defaults
// file. Setting off: no reference attempt, no community shift and no candidate check, while a saved hand timing
// is still restored. Setting on with the remote gate off: attempts run and the community shift never shows.
// Run by scripts/test-subtitle-timing-surface.sh; no app build, player, engine or network.

private typealias C = SubtitleTimingContract

/// The stored setting as the players read it: through `TrackPreferences`, from the defaults the test owns.
@MainActor private final class StoredSetting {
    let defaults: UserDefaults

    init(_ defaults: UserDefaults) {
        self.defaults = defaults
    }

    func set(_ on: Bool?) {
        if let on { defaults.set(on, forKey: TrackPreferences.Key.autoSubtitleTiming) }
        else { defaults.removeObject(forKey: TrackPreferences.Key.autoSubtitleTiming) }
    }

    var read: @MainActor () -> Bool {
        let defaults = defaults
        let read: @MainActor () -> Bool = { TrackPreferences.autoSubtitleTiming(in: defaults) }
        return read
    }
}

/// A coordinator whose setting is the stored value and whose remote gate is `gate`, bound to `player`.
@MainActor private func storedCoordinator(_ player: FakePlayer, _ setting: StoredSetting, gate: Bool = true,
                                          defaults: UserDefaults) -> SubtitleTimingCoordinator {
    let communityGate: @MainActor () -> Bool = { gate }
    let coordinator = SubtitleTimingCoordinator(settingOn: setting.read, communityGate: communityGate,
                                                defaults: defaults, timer: player.timer, worker: player.worker,
                                                lineWorker: player.lineWorker, clock: player.clock)
    coordinator.bind(player.port, player: player)
    coordinator.didLoad(scope: Fixture.scope, profile: Fixture.profile, resetsDelay: false)
    player.calls = []
    return coordinator
}

@MainActor private func attempts(_ player: FakePlayer) -> [Int] {
    player.mounts.compactMap(\.attempt)
}

@MainActor private func delayWrites(_ player: FakePlayer) -> [String] {
    player.calls.filter { $0.hasPrefix("applyDelay") }
}

// MARK: - The stored setting

@MainActor private func settingKeyAndDefault() {
    check(TrackPreferences.Key.autoSubtitleTiming == C.SETTING_NATIVE_KEY,
          "the setting key is the contract key")
    check(TrackPreferences.Key.autoSubtitleTiming.hasPrefix("stremiox.tracks."),
          "the setting sits beside its track siblings, so the settings blob carries it")
    let setting = StoredSetting(freshDefaults())
    let profile = UUID(), other = UUID()
    let key = TrackPreferences.Key.preferAddonSDH(profile)
    check(!TrackPreferences.prefersAddonSDH(for: profile, in: setting.defaults), "add-on SDH starts off")
    for value in ["true" as Any, 1, false] {
        setting.defaults.set(value, forKey: key)
        check(!TrackPreferences.prefersAddonSDH(for: profile, in: setting.defaults), "only an explicit switch enables SDH")
    }
    setting.defaults.set(true, forKey: key)
    check(TrackPreferences.prefersAddonSDH(for: profile, in: setting.defaults) &&
          !TrackPreferences.prefersAddonSDH(for: other, in: setting.defaults), "the SDH preference is profile-local")
    setting.defaults.removeObject(forKey: key)
    setting.set(nil)
    check(TrackPreferences.autoSubtitleTiming(in: setting.defaults) == C.AUTO_TIMING_DEFAULT,
          "a device that never chose reads the contract default")
    check(C.AUTO_TIMING_DEFAULT, "the default is on")
    setting.set(false)
    check(!TrackPreferences.autoSubtitleTiming(in: setting.defaults), "a stored off reads off")
    setting.set(true)
    check(TrackPreferences.autoSubtitleTiming(in: setting.defaults), "a stored on reads on")
    setting.defaults.set("not a switch", forKey: TrackPreferences.Key.autoSubtitleTiming)
    check(TrackPreferences.autoSubtitleTiming(in: setting.defaults) == C.AUTO_TIMING_DEFAULT,
          "a value that is not a switch reads the default")
    setting.set(nil)
}

@MainActor private func settingCopyIsTheContractCopy() {
    check(C.S_NAME.text == "Automatic subtitle timing", "the setting name is the contract name")
    check(C.S_DESCRIPTION.text.hasSuffix("Timing you set yourself is always kept."),
          "the setting description says hand timing is kept")
    let dashes: Set<Unicode.Scalar> = ["\u{2012}", "\u{2013}", "\u{2014}", "\u{2015}"]
    check(!(C.S_NAME.text + C.S_DESCRIPTION.text).unicodeScalars.contains { dashes.contains($0) },
          "the setting copy has no long dash")
}

// MARK: - Setting off

@MainActor private func settingOffStartsNoAttempt() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(false)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(attempts(player).isEmpty, "setting off mounts the file with no attempt")
    check(player.mounts.count == 1, "the file is still mounted once")
    check(player.index("resetDelay").map { $0 < (player.index("mount(\(Fixture.keyA), attempt: none)") ?? -1) } == true,
          "the delay is still reset before a mount with no hand record (H6)")
    check(coordinator.state == .original(.settingOff), "setting off settles on original(settingOff)")
    check(coordinator.status == C.ST_ORIGINAL_OFF.text, "the status says automatic timing is off")
    check(coordinator.notice == nil, "setting off shows no notice")
    // A late verdict for this file cannot land: no attempt is live, so nothing reaches noFit, the only trigger
    // of a candidate check.
    coordinator.didReceive(.verdict(url: Fixture.urlA, .rejected(Fixture.facts)))
    check(coordinator.state == .original(.settingOff), "a stray rejection changes nothing and never reaches noFit")
    coordinator.didReceive(.verdict(url: Fixture.urlA, Fixture.corrected(shiftMs: 2000)))
    check(coordinator.state == .original(.settingOff), "a stray correction changes nothing")
    check(delayWrites(player).isEmpty, "no stray verdict writes a delay")
    check(!C.allowance(settingOn: false, gateOn: true).candidateCheck, "the contract allows no candidate check")
}

@MainActor private func settingOffShowsNoCommunityShift() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(false)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, gate: true, defaults: defaults)
    coordinator.communityShiftArrived(ms: 1500)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(delayWrites(player).isEmpty, "a community shift that came before the mount is not shown")
    coordinator.communityShiftArrived(ms: 1500)
    check(delayWrites(player).isEmpty, "a community shift after the mount is not shown")
    check(coordinator.state == .original(.settingOff), "the state stays original(settingOff)")
    check(coordinator.notice == nil, "no community notice")
    let gated = FakePlayer()
    gated.canCheck = false
    let off = storedCoordinator(gated, setting, gate: true, defaults: defaults)
    mountAndShow(off, gated, key: Fixture.keyB, url: Fixture.urlB)
    off.communityShiftArrived(ms: -700)
    check(delayWrites(gated).isEmpty, "a player that cannot check shows no community shift with the setting off")
    check(off.state == .original(.settingOff), "the setting is the reason given before the player's")
}

@MainActor private func settingOffStillRestoresHandTiming() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(true)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.nudge(0.5)
    coordinator.nudge(0.1)
    coordinator.flush()
    setting.set(false)
    let next = FakePlayer()
    let later = storedCoordinator(next, setting, defaults: defaults)
    later.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: next.action(Fixture.keyA))
    check(next.mounts.count == 1 && next.mounts[0].attempt == nil, "a saved hand timing mounts with no attempt")
    next.mounts[0].done(true)
    check(next.calls.contains("applyDelay(0.6)"), "setting off still restores the saved hand timing")
    check(later.status == C.ST_HAND.filled(d: "+0.6"), "the status shows the restored hand timing")
    let rows = later.page().rows
    check(rows.first == .removeHand && !rows.contains(.backToAutomatic),
          "setting off offers Remove my timing instead of Back to automatic timing")
    check(rows.contains(.stepLaterFine) && rows.contains(.tap), "the hand tools stay available")
    next.calls = []
    later.perform(.removeHand)
    check(next.calls.contains("resetDelay"), "Remove my timing resets the delay")
    check(!next.calls.contains { $0.hasPrefix("applyDelay") }, "Remove my timing writes no other delay")
    check(next.mounts.allSatisfy { $0.attempt == nil }, "Remove my timing starts no attempt with the setting off")
    check(later.state == .original(.settingOff), "Remove my timing ends in original(settingOff)")
    check(later.notice == nil, "Remove my timing with the setting off shows no notice")
    later.flush()
    let third = FakePlayer()
    let after = storedCoordinator(third, setting, defaults: defaults)
    after.didMount(subtitleKey: Fixture.keyA, kind: .addon, url: Fixture.urlA, mount: third.action(Fixture.keyA))
    third.mounts.first?.done(true)
    check(after.state == .original(.settingOff), "the removed hand timing is gone on the next load")
}

@MainActor private func settingIsReadAtEveryMount() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(nil)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(attempts(player).count == 1 && coordinator.state == .checking,
          "the default (on) starts an attempt")
    setting.set(false)
    mountAndShow(coordinator, player, key: Fixture.keyB, url: Fixture.urlB)
    check(attempts(player).count == 1 && coordinator.state == .original(.settingOff),
          "turning the setting off stops the next mount's attempt")
    setting.set(true)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(attempts(player).count == 2 && coordinator.state == .checking,
          "turning it back on checks the next mount again")
    setting.set(nil)
}

// MARK: - Setting on, remote gate off

@MainActor private func gateOffStillAttemptsButShowsNoCommunityShift() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(true)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, gate: false, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    check(attempts(player).count == 1 && coordinator.state == .checking, "the remote gate off still runs attempts")
    coordinator.communityShiftArrived(ms: 1500)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    check(coordinator.state == .original(.noReference), "a held community shift is not shown with the gate off")
    check(delayWrites(player).isEmpty, "the gate off writes no community delay")
    check(coordinator.notice == nil, "the gate off shows no community notice")
    coordinator.communityShiftArrived(ms: 1500)
    check(delayWrites(player).isEmpty && coordinator.state == .original(.noReference),
          "a later community shift is not shown either")
    let corrected = FakePlayer()
    let other = storedCoordinator(corrected, setting, gate: false, defaults: defaults)
    mountAndShow(other, corrected, key: Fixture.keyB, url: Fixture.urlB)
    other.didReceive(.verdict(url: Fixture.urlB, Fixture.corrected(shiftMs: 1200)))
    check(other.state == .corrected(source: .reference, shiftMs: 1200, foldable: true),
          "the gate off never stops a reference correction")
    check(C.allowance(settingOn: true, gateOn: false).candidateCheck, "the gate never stops a candidate check")
    check(!C.allowance(settingOn: true, gateOn: false).communityShift, "the gate stops the community shift only")
    coordinator.nudge(0.1)
    check(delayWrites(player) == ["applyDelay(0.1)"], "the hand steps work with the gate off")
}

@MainActor private func bothOnShowsTheCommunityShift() {
    let defaults = freshDefaults()
    let setting = StoredSetting(defaults)
    setting.set(true)
    let player = FakePlayer()
    let coordinator = storedCoordinator(player, setting, gate: true, defaults: defaults)
    mountAndShow(coordinator, player, key: Fixture.keyA, url: Fixture.urlA)
    coordinator.didReceive(.verdict(url: Fixture.urlA, .noReference))
    coordinator.communityShiftArrived(ms: 1500)
    check(delayWrites(player) == ["applyDelay(1.5)"], "setting and gate on show the community shift once")
    check(coordinator.state == .corrected(source: .community, shiftMs: 1500, foldable: true),
          "the state is corrected(community)")
}

@MainActor func runSettingCoordinatorTests() {
    group("the setting key and its default", settingKeyAndDefault)
    group("the setting copy comes from the contract", settingCopyIsTheContractCopy)
    group("setting off starts no attempt and reaches no noFit", settingOffStartsNoAttempt)
    group("setting off shows no community shift", settingOffShowsNoCommunityShift)
    group("setting off still restores a saved hand timing", settingOffStillRestoresHandTiming)
    group("the setting is read at every mount", settingIsReadAtEveryMount)
    group("the remote gate off still attempts but shows no community shift",
          gateOffStillAttemptsButShowsNoCommunityShift)
    group("setting and gate on show the community shift", bothOnShowsTheCommunityShift)
}
