import Foundation

/// Which absolute seeks must land exactly on their target. Skipping an intro, recap, credits or preview and
/// jumping to a chapter aim at a marked boundary: on AetherEngine's AV1 software route an ordinary seek lands
/// on the nearest keyframe, which can be seconds away from that boundary. Party corrections need
/// the same precision across devices. Scrubbing keeps the fast keyframe landing.
enum PlayerSeekPrecision {
    /// Apple TV logs a manual skip as "skip", iOS and Mac as "skip-<kind>"; the Mac skip editor steps between
    /// chapters with "chapter-previous" and "chapter-next".
    private static let boundaryReasons = Set(["skip", "automatic-skip", "chapter", "chapter-previous", "chapter-next",
                                              "watch-party", "watch-party-sync", "replay", "personal-scene"])
        .union([SkipSegment.Kind.intro, .recap, .credits, .preview].map { "skip-\($0.rawValue)" })

    static func landsExactly(reason: String) -> Bool { boundaryReasons.contains(reason) }
}

/// An input cursor for rapid direction presses. It can supply the next destination, never a playback clock.
struct PlayerSeekStep<Owner: Equatable> {
    private let owner: Owner
    private var generation: UInt64
    private let issuedAt: TimeInterval
    let target: Double
    let replacesPending: Bool

    init?(owner: Owner?, generation: UInt64, position: Double, delta: Double,
          limit: Double, now: TimeInterval, previous: Self?) {
        guard let owner, position.isFinite, position >= 0, delta.isFinite, delta != 0,
              now.isFinite, limit.isFinite, limit > 0 else { return nil }
        self.owner = owner
        self.generation = generation
        issuedAt = now
        let prior = previous.flatMap { $0.current(owner: owner, generation: generation, now: now) ? $0.target : nil }
        replacesPending = prior != nil
        target = min(limit, max(0, (prior ?? position) + delta))
    }

    /// Scrubs and remote party controls move the thumb immediately. Until mpv supplies
    /// a physical sample the thumb is an input destination, including during pause or exit.
    init?(mpvOwner: Owner?, destination: Double, now: TimeInterval) {
        guard let mpvOwner, destination.isFinite, destination >= 0, now.isFinite else { return nil }
        owner = mpvOwner
        generation = 0
        issuedAt = now
        target = destination
        replacesPending = false
    }

    func holdsProgress(for owner: Owner?) -> Bool { self.owner == owner }

    private func current(owner: Owner, generation: UInt64, now: TimeInterval) -> Bool {
        self.owner == owner && self.generation == generation && (0..<2).contains(now - issuedAt)
    }

    /// AVPlayer can synchronously replace the item to seek outside its local window.
    /// Follow only this request across that replacement, never a new load or a recovery.
    func afterDispatch(owner: Owner?, generation: UInt64, requestedSource: @autoclosure () -> Double?) -> Self? {
        guard self.owner == owner else { return nil }
        guard self.generation != generation else { return self }
        guard requestedSource() == target else { return nil }
        var rebound = self
        rebound.generation = generation
        return rebound
    }

    enum Receipt { case retired, waiting, observed, landed }

    func receipt(owner: Owner, generation: UInt64, position: Double, physical: Bool,
                 attributed: Bool, now: TimeInterval) -> Receipt {
        guard self.owner == owner, self.generation == generation else { return .retired }
        // Only accumulating taps has a deadline. A slow paused seek still owes its one real landing.
        guard physical, position.isFinite, position >= 0 else { return .waiting }
        // Trust the decoder's revision fence. A paused seek may publish only one actual
        // keyframe, several seconds away. An ambiguous restart can update the ordinary
        // clock but cannot confirm this request or force a history write.
        if attributed { return .landed }
        return current(owner: owner, generation: generation, now: now) ? .observed : .retired
    }
}

/// A new command can supersede the destination while the previous preview is still
/// on screen. Only adopting an actual sample in the host replaces that clock.
struct PlayerSeekPreview<Owner: Equatable> {
    private var owner: Owner?
    mutating func begin(owner: Owner?) { self.owner = owner }
    func holds(_ owner: Owner?) -> Bool { owner != nil && self.owner == owner }
    mutating func adopted(owner: Owner) {
        if holds(owner) { self.owner = nil }
    }
}

struct PlayerScrubOwner<Owner: Equatable> {
    private let owner: Owner
    private let generation: UInt64

    init?(owner: Owner?, generation: UInt64) {
        guard let owner else { return nil }
        self.owner = owner
        self.generation = generation
    }

    func accepts(_ owner: Owner?, generation: UInt64) -> Bool {
        self.owner == owner && self.generation == generation
    }
}
