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

    static func main() {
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
