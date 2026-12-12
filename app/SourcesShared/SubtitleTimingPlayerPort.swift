import Foundation

// What the subtitle timing coordinator asks of a player surface, and the shapes it hands back (design section
// 7, tasks A5 to A7): the effect handler a surface builds for its current player, the mount and prepared mount
// actions of one pick, and the injected timer, clock and off-main workers the tests replace.

/// A player's answer to one effect that takes time: true once done as asked.
typealias SubtitleTimingDone = @MainActor @Sendable (Bool) -> Void

/// Puts one subtitle's original file on screen. With an attempt number the player also starts the automatic
/// attempt for it (libmpv mounts the raw file, reports it mounted, then aligns); with nil it never aligns. The
/// action calls `done` with false when the file could not be mounted, and may call it with true when it was.
typealias SubtitleTimingMountAction = @MainActor (_ attempt: Int?, _ done: @escaping SubtitleTimingDone) -> Void

/// Runs `fire` once after `seconds`. Injected so tests decide when time passes.
typealias SubtitleTimingTimer = @MainActor (_ seconds: Double, _ fire: @escaping @MainActor @Sendable () -> Void) -> Void

/// The player's answer to a prepared mount: the mounted track id, or nil when it refused the file.
typealias SubtitleTimingTrackDone = @MainActor @Sendable (Int?) -> Void

/// Mounts and selects a prepared timing file of the current pick (its engine corrected file or a frame rate
/// fix) as `id`, never aligning it. The surface keeps the pick's own fences; a refusal answers nil.
typealias SubtitleTimingPreparedMountAction = @MainActor (_ file: URL, _ id: SubtitleMountID,
                                                          _ done: @escaping SubtitleTimingTrackDone) -> Void

/// The current pick's cues, read from its own file, for the frame rate fix. Runs off the main actor; nil when
/// the file cannot be read or the pick no longer owns its bytes.
typealias SubtitleTimingCueSource = @Sendable () -> [SubtitleTimedCue]?

/// A prepared timing file written for the current load.
struct SubtitleTimingPreparedFile: Sendable {
    let url: URL
    let bytes: Int
}

/// Runs `work` off the main actor and hands its result back on it. Injected so tests decide when work runs.
typealias SubtitleTimingWorker = @MainActor (_ work: @escaping @Sendable () -> SubtitleTimingPreparedFile?,
                                             _ done: @escaping @MainActor @Sendable (SubtitleTimingPreparedFile?) -> Void) -> Void

/// One row of the frame rate list under R_RATIO: Off or one ratio.
struct SubtitleTimingRatioChoice: Hashable, Sendable {
    let ratio: SubtitleFrameRatio?
    let label: String
    let selected: Bool

    /// A stable row id: R_RATIO_OFF, or R_RATIO and the ratio.
    var id: String {
        guard let ratio else { return SubtitleTimingContract.R_RATIO_OFF.id }
        return SubtitleTimingContract.R_RATIO.id + "." + ratio.rawValue
    }
}

/// The player calls the coordinator makes. A surface builds one for its current player; it is the only place
/// that surface writes the player's subtitle delay.
struct SubtitleTimingPlayerPort {
    /// The player runs the automatic attempt and reports its mounted and verdict events.
    var canCheck: Bool
    /// The player may post a plain hand value to the community pool (still behind the pool's own gates).
    var postsCommunity: Bool
    /// Whether the player has a subtitle delay for a subtitle of this kind.
    var delayAvailable: @MainActor (SubtitleMountKind) -> Bool
    var cancelAttempt: @MainActor () -> Void
    /// Writes the delay to exactly 0 and reports whether the player confirmed it.
    var resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void
    var applyDelay: @MainActor (Double) -> Void
    /// Selects again a file already mounted for this subtitle in this load; false when the player has none.
    var reselect: @MainActor (SubtitleMountID) -> Bool
    /// The automatic path's raw file of `url` is on screen: the player keeps its track as `id` (the pick's
    /// original) so a later return from a prepared file selects it again.
    var adoptOriginal: @MainActor (_ url: String, _ id: SubtitleMountID) -> Void
    var postCommunity: @MainActor (Double) -> Void
    /// The reference the player's last automatic attempt in this load was measured against (design S4); nil
    /// when it kept none.
    var retainedReference: @MainActor () -> PlayerSubtitleReferenceSnapshot? = SubtitleTimingPlayerPort.noReference

    nonisolated static func noReference() -> PlayerSubtitleReferenceSnapshot? { nil }

    /// No player: nothing can be shown, so nothing is written, every reset fails and nothing is posted.
    static var detached: SubtitleTimingPlayerPort {
        let delayAvailable: @MainActor (SubtitleMountKind) -> Bool = { _ in false }
        let cancelAttempt: @MainActor () -> Void = {}
        let resetDelay: @MainActor (@escaping SubtitleTimingDone) -> Void = { done in done(false) }
        let applyDelay: @MainActor (Double) -> Void = { _ in }
        let reselect: @MainActor (SubtitleMountID) -> Bool = { _ in false }
        let adoptOriginal: @MainActor (String, SubtitleMountID) -> Void = { _, _ in }
        let postCommunity: @MainActor (Double) -> Void = { _ in }
        return SubtitleTimingPlayerPort(canCheck: false, postsCommunity: false, delayAvailable: delayAvailable,
                                        cancelAttempt: cancelAttempt, resetDelay: resetDelay, applyDelay: applyDelay,
                                        reselect: reselect, adoptOriginal: adoptOriginal, postCommunity: postCommunity)
    }
}

/// Holds a player completion so a `@Sendable` main-actor callback can finish it.
@MainActor
final class SubtitleTimingCompletion<Value> {
    private let body: (Value) -> Void

    init(_ body: @escaping (Value) -> Void) {
        self.body = body
    }

    func run(_ value: Value) {
        body(value)
    }
}

/// Runs the line tool's read of the active subtitle's cues off the main actor and hands its result back on it
/// (design S3). Injected so tests decide when work runs.
typealias SubtitleTimingLineWorker = @MainActor (_ work: @escaping SubtitleTimingCueSource,
                                                 _ done: @escaping @MainActor @Sendable ([SubtitleTimedCue]?) -> Void) -> Void

/// A steady clock in milliseconds for the ear tool's two presses. Injected so tests decide the moments.
typealias SubtitleTimingClock = @MainActor () -> Int64
