import Foundation

/// Which absolute seeks must land exactly on their target. Skipping an intro, recap, credits or preview and
/// jumping to a chapter aim at a marked boundary: on AetherEngine's AV1 software route an ordinary seek lands
/// on the nearest keyframe, which can be seconds away from that boundary. Party corrections need
/// the same precision across devices. Scrubbing keeps the fast keyframe landing.
enum PlayerSeekPrecision {
    /// Apple TV logs a manual skip as "skip", iOS and Mac as "skip-<kind>"; the Mac skip editor steps between
    /// chapters with "chapter-previous" and "chapter-next".
    private static let boundaryReasons = Set(["skip", "automatic-skip", "chapter", "chapter-previous", "chapter-next",
                                              "watch-party", "watch-party-sync"])
        .union([SkipSegment.Kind.intro, .recap, .credits, .preview].map { "skip-\($0.rawValue)" })

    static func landsExactly(reason: String) -> Bool { boundaryReasons.contains(reason) }
}
