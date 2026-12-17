import Foundation

// Compiles the maintained seek-precision policy with the real segment model. Skipping an intro, recap,
// credits or preview and jumping to a chapter aim at a marked boundary, so they must land on it exactly.
// Party seeks must also match across engines. Ordinary scrubbing still lands on the nearest keyframe.
@main @MainActor enum PlayerSeekPrecisionTests {
    static var checks = 0
    static func check(_ condition: Bool, _ message: String) {
        guard condition else { print("FAIL \(message)"); exit(1) }
        checks += 1; print("PASS \(message)")
    }

    static func checkRemoteSteps() {
        typealias Step = PlayerSeekStep<String>
        func step(_ delta: Double, after previous: Step? = nil, at now: Double = 10,
                  id: String? = "episode", generation: UInt64 = 1, position: Double = 40) -> Step? {
            Step(owner: id, generation: generation, position: position, delta: delta,
                 limit: 120, now: now, previous: previous)
        }
        let first = step(10)
        let second = step(10, after: first, at: 10.1)
        check(first?.target == 50 && first?.replacesPending == false, "first input uses the native relative command")
        check(second?.target == 60 && second?.replacesPending == true, "second input replaces the first destination")
        check(step(-10, after: second, at: 10.3)?.target == 50, "reverse before the picture settles")
        check(step(10, after: first, id: "next")?.target == 50, "another episode cannot inherit input")
        check(step(10, after: first, generation: 2)?.target == 50, "the next surface has a fresh cursor")
        check(step(10, after: first, at: 13, position: 68)?.target == 78, "an unacknowledged jump expires")
        check(step(10, after: first, at: 9)?.target == 50, "a discontinuous clock drops the cursor")
        check(step(1000)?.target == 120 && step(-1000)?.target == 0, "bound both ends of the episode")
        check(step(10, id: nil) == nil && step(.nan) == nil && step(1, position: .infinity) == nil,
              "unowned or invalid input cannot enter a sequence")
        func receipt(_ seconds: Double, owner: String = "episode", generation: UInt64 = 1,
                     physical: Bool = true, attributed: Bool = true, now: Double = 10.3) -> Step.Receipt? {
            second?.receipt(owner: owner, generation: generation, position: seconds, physical: physical,
                            attributed: attributed, now: now)
        }
        check(receipt(50, physical: false, attributed: false) == .waiting, "a superseded sample cannot settle another jump")
        check(receipt(60, physical: false, attributed: false) == .waiting, "an estimate cannot land even at the target")
        check(receipt(60.2) == .landed, "a real landing releases the cursor")
        check(receipt(57) == .landed, "accept the single paused keyframe receipt even three seconds early")
        check(receipt(60, owner: "next") == .retired, "another episode cannot commit an older input")
        check(receipt(60, generation: 2) == .retired, "another mount cannot commit an older input")
        check(receipt(60, physical: false, attributed: false, now: 12.2) == .waiting
              && receipt(60, physical: false, attributed: false, now: 12.4) == .waiting,
              "successive estimates after the input window cannot consume a landing receipt")
        check(receipt(57, now: 13.2) == .landed, "a slow paused landing still confirms the seek")
        let rewind = step(-10, position: 100)
        check(rewind?.receipt(owner: "episode", generation: 1, position: 90, physical: true,
                              attributed: true, now: 13) == .landed,
              "the first real paused rewind after a network stall still triggers a save")
        check(receipt(61, attributed: false) == .observed, "a physical clock can advance independently of seek attribution")
        check(receipt(61, attributed: false, now: 14) == .retired, "an ambiguous landing cannot pin later input")
        check(receipt(.nan) == .waiting, "a nonfinite clock never lands")
        let mounted = first?.afterDispatch(owner: "episode", generation: 2, requestedSource: 50)
        check(step(10, after: mounted, at: 10.1, generation: 2)?.target == 60,
              "AV may remount for the first destination while the old clock is still at 40")
        check(first?.afterDispatch(owner: "episode", generation: 2, requestedSource: 45) == nil,
              "an unrelated remount cannot inherit the cursor")
        check(first?.afterDispatch(owner: "episode", generation: 2, requestedSource: nil) == nil,
              "a remount must still own that source destination")
        check(first?.afterDispatch(owner: "next", generation: 2, requestedSource: 50) == nil,
              "a remount cannot cross loads with the same destination")
        check(first?.afterDispatch(owner: "episode", generation: 1, requestedSource: nil)?.target == 50,
              "no AV witness is required for an unchanged item")
    }

    static func main() {
        checkRemoteSteps()
        // Apple TV names a manual skip "skip"; iOS and Mac name the skipped segment kind.
        check(PlayerSeekPrecision.landsExactly(reason: "skip"), "Apple TV Skip Intro and Skip Credits land exactly")
        for kind in [SkipSegment.Kind.intro, .recap, .credits, .preview] {
            check(PlayerSeekPrecision.landsExactly(reason: "skip-\(kind.rawValue)"),
                  "iOS and Mac skip-\(kind.rawValue) lands exactly")
        }
        check(PlayerSeekPrecision.landsExactly(reason: "automatic-skip"), "an automatic skip lands exactly")
        for reason in ["chapter", "chapter-previous", "chapter-next"] {
            check(PlayerSeekPrecision.landsExactly(reason: reason), "a \(reason) jump lands on the chapter mark")
        }
        for reason in ["watch-party", "watch-party-sync"] {
            check(PlayerSeekPrecision.landsExactly(reason: reason), "a \(reason) correction lands at the shared time")
        }
        for reason in ["scrub", "relative", "restart", "system-seek", "watch-party-extra",
                       "cast-disconnect", "preview-start", "preview-end", "preview-exit", "editor-start",
                       "editor-end", "", "skipper", "chapters"] {
            check(!PlayerSeekPrecision.landsExactly(reason: reason),
                  "\"\(reason)\" keeps the fast keyframe seek")
        }
        print("\(checks) seek precision checks passed")
    }
}
