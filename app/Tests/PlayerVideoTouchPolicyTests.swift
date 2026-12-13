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

        let interrupted = policy.began([11])
        policy.invalidate()
        check(!policy.consumeTap(interrupted), "dismantled view must reject held event")
        let remounted = policy.began([12])
        policy.finished([12])
        check(policy.consumeTap(remounted), "fresh cycle after invalidate remains usable")
        print("PASS exact touch ownership policy: first tap, duplicates, pinch completion/cancellation, failed multi-touch, press and hold, held stale callbacks")
    }
}

