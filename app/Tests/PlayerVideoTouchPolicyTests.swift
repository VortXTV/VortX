// Exact extracted production touch-cycle policy. This does not synthesize UIKit touches.
@main enum PlayerVideoTouchPolicyFixture {
    static func check(_ value: Bool, _ message: String) { precondition(value, message) }
    static func main() {
        var policy = PlayerVideoTouchPolicy<Int>()
        let first = policy.began([1])
        policy.finished([1])
        check(policy.consumeTap(first), "first ordinary tap must be delivered")
        check(!policy.consumeTap(first), "duplicate delivery must not toggle twice")

        let two = policy.began([2])
        _ = policy.began([3])
        let heldPinch = policy.claimPinch()!
        check(!policy.consumeTap(two), "multi-touch cycle cannot toggle controls")
        policy.finished([2, 3])
        check(policy.consumePinch(heldPinch), "completed pinch may deliver once")
        check(!policy.consumePinch(heldPinch), "duplicate pinch end cannot repeat action")
        check(!policy.consumeTap(two), "tap after pinch end remains suppressed in same cycle")

        let tooMany = policy.began([100, 101])
        check(policy.claimPinch() == tooMany, "two fingers start a picture zoom")
        _ = policy.began([102])
        policy.finished([100, 101, 102])
        check(!policy.consumePinch(tooMany), "a third contact invalidates the pinch")
        check(!policy.consumeTap(tooMany), "cancelled zoom cannot become a tap")

        let afterPinch = policy.began([4])
        policy.finished([4])
        check(policy.consumeTap(afterPinch), "first new tap after pinch must work")
        check(!policy.consumePinch(heldPinch), "held old pinch cannot consume new cycle")
        check(!policy.consumeTap(first), "held old tap cannot consume new cycle")

        let cancelled = policy.began([5, 6])
        _ = policy.claimPinch()
        policy.finished([5, 6]) // Cancellation clears active touches but not ownership.
        check(!policy.consumeTap(cancelled), "cancelled pinch must not become a tap")
        let afterCancel = policy.began([7])
        policy.finished([7])
        check(policy.consumeTap(afterCancel), "cancellation must not strand next tap")

        let failedMulti = policy.began([8, 9])
        policy.finished([8, 9]) // No pinch callback: a two-finger gesture still owns its cycle.
        check(!policy.consumeTap(failedMulti), "two touches cannot toggle even if pinch never begins")
        let afterFailed = policy.began([10])
        policy.finished([10])
        check(policy.consumeTap(afterFailed), "failed recognizer must not strand next tap")

        // Press and hold for speed: a held finger owns its cycle, so letting go never also toggles the controls.
        let held = policy.began([13])
        let heldCycle = policy.claimHold()
        check(heldCycle == held, "a one-finger press may hold")
        policy.finished([13])
        check(!policy.consumeTap(held), "letting go of a hold is not a tap")
        let afterHold = policy.began([14])
        policy.finished([14])
        check(policy.consumeTap(afterHold), "the next tap after a hold still toggles")
        _ = policy.began([15])
        _ = policy.began([16])
        check(policy.claimHold() == nil, "two fingers never hold")
        policy.finished([15, 16])
        _ = policy.began([17])
        policy.finished([17])
        check(policy.claimHold() == nil, "a lifted finger cannot start a hold late")

        // A hold the player turned down (already at the hold speed, say) gives the cycle back: letting go is
        // still the tap that toggles the controls, as a long click is on a Mac.
        let declined = policy.began([18])
        let declinedHold = policy.claimHold()
        check(declinedHold == declined, "a one-finger press may ask to hold")
        policy.releaseHold(declined)
        policy.finished([18])
        check(policy.consumeTap(declined), "a turned-down hold is still a tap")
        check(!policy.consumeTap(declined), "and toggles only once")
        let later = policy.began([19])
        _ = policy.claimHold()
        policy.releaseHold(declined)
        policy.finished([19])
        check(!policy.consumeTap(later), "an old cycle's release never frees a later hold")
        let pinchHold = policy.began([20])
        _ = policy.began([21])
        _ = policy.claimPinch()
        policy.releaseHold(pinchHold)
        policy.finished([20, 21])
        check(!policy.consumeTap(pinchHold), "releasing a hold never frees a pinch's cycle")

        let swipe = policy.began([25])
        check(policy.claimSwipe() == swipe, "one finger can claim a swipe")
        policy.finished([25])
        check(!policy.consumeTap(swipe), "a completed swipe cannot also toggle the controls")
        let afterSwipe = policy.began([26])
        policy.finished([26])
        check(policy.consumeTap(afterSwipe), "the next independent tap still works")

        let vertical = policy.began([22])
        check(policy.claimSwipe() == vertical && policy.claimHold() == nil, "a vertical drag excludes a hold")
        _ = policy.began([23])
        check(!policy.ownsSwipe(vertical), "a second finger cancels the adjustment")
        check(policy.claimPinch() == nil, "a cancelled adjustment cannot change aspect")
        policy.finished([22, 23])
        check(!policy.consumeTap(vertical), "a cancelled drag does not toggle controls")
        let fresh = policy.began([24])
        check(!policy.ownsSwipe(vertical), "a late drag cannot own another press")
        _ = policy.claimHold()
        check(policy.claimSwipe() == nil, "a speed hold cannot also adjust volume")
        policy.finished([24])
        check(!policy.consumeTap(fresh), "a held drag stays owned")

        typealias Adjust = PlayerPictureAdjustment
        check(Adjust.side(x: 70, width: 400, dx: 1, dy: -25) == .brightness, "left changes brightness")
        check(Adjust.side(x: 300, width: 400, dx: -1, dy: 25) == .volume, "right changes player volume")
        for x in [0.0, 10, 200, 395, .nan] {
            check(Adjust.side(x: x, width: 400, dx: 0, dy: 80) == nil, "screen edges and centre stay free")
        }
        check(Adjust.side(x: 300, width: 400, dx: 20, dy: 21) == nil, "diagonal swipe ignored")
        check(Adjust.side(x: 300, width: 400, dx: 1, dy: 6) == nil, "jitter ignored")
        check(Adjust.level(.brightness, from: 0.5, dy: 1000, height: 500) == 0.05, "avoid a black screen")
        check(Adjust.level(.volume, from: 0.3, dy: -999, height: 100) == 1, "volume never boosts by swipe")
        check(Adjust.level(.volume, from: 0.2, dy: 999, height: 100) == 0, "volume can reach zero")
        check(Adjust.level(.volume, from: 0.2, dy: .nan, height: 100) == nil, "invalid movement")
        check(Adjust.pointerStep(dx: 2, dy: -44) == 1 && Adjust.pointerStep(dx: 1, dy: 43) == -1, "wheel direction")
        check(Adjust.pointerStep(dx: 12, dy: 6) == nil && Adjust.pointerStep(dx: 1, dy: 0) == nil, "no sideways seek")

        var brightness = PlayerBrightnessLease()
        brightness.record(previous: 0.3, applied: 0.6)
        brightness.record(previous: 0.6, applied: 0.8)
        check(brightness.takeRestore(current: 0.8) == 0.3, "restore the original brightness once")
        check(brightness.takeRestore(current: 0.8) == nil, "retired brightness is never replayed")
        brightness.record(previous: 0.3, applied: 0.6)
        check(brightness.takeRestore(current: 0.4) == nil, "a system adjustment wins")
        brightness.record(previous: 0.2, applied: 0.6)
        brightness.record(previous: 0.4, applied: 0.8)
        check(brightness.takeRestore(current: 0.8) == 0.4, "a fresh swipe respects an intervening adjustment")

        var key = PlayerMomentaryKey()
        var starts = 0
        check(!key.press(4, repeating: true) { starts += 1; return true }, "late repeats cannot start a hold")
        check(!key.press(4, repeating: false) { false }, "a refused hold does not own release")
        check(key.press(4, repeating: false) { starts += 1; return true }, "key starts hold once")
        check(key.press(4, repeating: true) { starts += 1; return false } && starts == 1, "swallow owned repeats")
        check(!key.release(9) && key.release(4) && !key.release(), "only matching release ends a hold")
        _ = key.press(4, repeating: false) { true }
        check(key.release() && !key.release(4), "window departure cancels once")

        func levels(max: Double = 130, format: String? = "float", spdif: String? = "",
                    volume: Double = 100, audible: Bool = true) -> [Int] {
            MacVolumeHeadroom.levels(maximum: max, format: format, spdif: spdif, volume: volume, audible: audible)
        }
        check(levels() == [110, 120] && levels(max: 110) == [110], "only supported explicit levels")
        check(levels(max: 100).isEmpty && levels(max: .nan).isEmpty, "no unproven headroom")
        check(levels(format: "spdif-ac3").isEmpty && levels(format: nil).isEmpty, "PCM proof required")
        check(levels(spdif: "ac3").isEmpty && levels(spdif: nil).isEmpty, "no passthrough or unknown route")
        check(levels(volume: 70).isEmpty && levels(audible: false).isEmpty, "quiet and muted levels are never raised")

        let capped = FakeVolumeEngine()
        capped.exclusiveSoundOutput = true
        check(!capped.setMacVolumeLevel(110, owner: 8), "exclusive output does not offer software boost")
        capped.exclusiveSoundOutput = false
        capped.soundCeiling = 100
        check(capped.macVolumeLevels.isEmpty && !capped.setMacVolumeLevel(110, owner: 8) && capped.writes.isEmpty,
              "unity ceiling blocks even a stale explicit boost")
        capped.soundCeiling = 110
        check(capped.macVolumeLevels == [110] && !capped.setMacVolumeLevel(120, owner: 8), "only authorized boost levels appear")
        check(capped.setMacVolumeLevel(110, owner: 8), "explicitly permitted headroom")
        capped.soundCeiling = 45
        check(capped.setMacVolumeLevel(100, owner: 8) && capped.volume == 45, "revocation respects a lowered ceiling")
        let engine = FakeVolumeEngine()
        check(!engine.setMacVolumeLevel(110, owner: 7), "stale menu cannot boost a replacement")
        engine.bitstream = "ac3"
        check(!engine.setMacVolumeLevel(110, owner: 8) && engine.writes.isEmpty, "route rechecked on tap")
        engine.bitstream = ""
        check(!engine.setMacVolumeLevel(130, owner: 8) && engine.writes.isEmpty, "no arbitrary native gain")
        check(engine.setMacVolumeLevel(110, owner: 8) && engine.writes == ["110"], "only explicit boost writes")
        check(engine.macVolumeChoices(playerVolume: 60, muted: false) == [100], "Off remains after a default level change")
        check(engine.macVolumeChoices(playerVolume: 100, muted: true) == [100], "Off remains after mute changes")
        engine.volume = 45
        check(engine.macVolumeChoices(playerVolume: 100, muted: false) == [100], "Off remains after physical volume drift")
        check(engine.setMacVolumeLevel(100, owner: 8) && engine.volume == 45, "never raise an independently reduced level on reset")
        engine.volume = 100
        check(engine.setMacVolumeLevel(120, owner: 8), "highest offered level")
        engine.accepted = false
        check(!engine.setMacVolumeLevel(100, owner: 8) && engine.muted, "failed reset mutes only the fake player")
        engine.accepted = true
        check(engine.setMacVolumeLevel(100, owner: 8) && engine.volume == 100 && engine.macVolumeBoost == nil,
              "retirement can recover without changing mute")

        for reading: String? in [nil, "NaN", "inf", "unavailable", "-1"] {
            let drift = FakeVolumeEngine()
            check(drift.setMacVolumeLevel(110, owner: 8), "start a fresh fake boost")
            drift.volume = 35
            drift.simulateBadRead = true
            drift.badRead = reading
            check(!drift.setMacVolumeLevel(100, owner: 8) && drift.muted && drift.macVolumeBoost == 110,
                  "unreadable volume stays muted with revocation pending")
            check(drift.writes == ["110"] && drift.volume == 35, "reset never writes an unverified higher level")
            drift.simulateBadRead = false
            check(drift.setMacVolumeLevel(100, owner: 8) && drift.writes == ["110"] && drift.muted,
                  "a good read clears pending revocation without unmuting or raising volume")
        }

        let interrupted = policy.began([11])
        policy.invalidate()
        check(!policy.consumeTap(interrupted), "dismantled view must reject held event")
        let remounted = policy.began([12])
        policy.finished([12])
        check(policy.consumeTap(remounted), "fresh cycle after invalidate remains usable")
        print("PASS exact touch ownership policy: first tap, duplicates, pinch completion/cancellation, failed multi-touch, press and hold, held stale callbacks")
    }
}

