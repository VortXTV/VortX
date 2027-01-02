import Foundation

// The player seam for subtitle timing (design 5.5 and the seam note, task A4). A player reports what happened
// to an automatic subtitle as events; everything above it (state machine, notices, saved records) consumes a
// reference snapshot and a verdict and never learns where a snapshot came from or how a correction was found.
// Pure Foundation. The libmpv controller and the AVPlayer engine both conform through `PlayerEngine`.

/// The reference an automatic attempt was measured against: what kind of track it came from, the window it
/// covered, its timings and the facts the rules read. Held in app memory for the current load only.
struct PlayerSubtitleReferenceSnapshot: Equatable, Sendable {
    enum Kind: String, Hashable, Sendable {
        /// An embedded text track read from a local file.
        case embedded
        /// An embedded text track read through the player's remote receipt.
        case remote
    }

    let kind: Kind
    let windowEndMs: UInt64
    let timings: [SubtitleReferenceNativeQuery.Timing]
    let facts: SubtitleReferenceFacts
}

// A decoder can publish the primary track before its reference is ready. Only poll
// the read-only capability, never repeat an extraction or a subtitle mount.
enum SubtitleReferenceProbeFailure: String, Error, Sendable {
    case notReady, primaryPending, unsupported, invalidResponse, noEmbeddedTrack
    case readRejected, readUnconfirmed, readTerminated, extractionFailed

    func waitMilliseconds(after attempt: Int) -> Int? {
        guard self == .notReady || self == .primaryPending else { return nil }
        let waits = [120, 360, 800]
        return waits.indices.contains(attempt) ? waits[attempt] : nil
    }

    var verdict: SubtitleTimingVerdict {
        switch self {
        case .unsupported: .playerCannot
        case .noEmbeddedTrack: .noReference
        default: .engineUnavailable
        }
    }
}

/// What one automatic attempt found.
enum SubtitleTimingVerdict: Hashable, Sendable {
    case corrected(SubtitleCorrectionSummary, correctedSRT: Data, SubtitleReferenceFacts)
    case rejected(SubtitleReferenceFacts)
    case noReference
    case playerCannot
    case engineUnavailable
    case notEligible

    /// The verdict for an adapter outcome. `sent` are the cues of the subtitle as it was sent; the shift is
    /// measured from them and the returned cues, never taken from the engine's own offset and rate (design 5.5).
    /// When the two lists cannot be paired the summary is unmeasured: no number, never folds, shown only as the
    /// no-number notice, and the thin-reference bar treats it as large (the same rule Android keeps).
    init(_ outcome: SubtitleReferenceNativeQuery.Outcome, sent: [SubtitleTimedCue]) {
        switch outcome {
        case .aligned(let file, let facts):
            let summary = SubtitleTimingMath.observedCorrection(sent: sent, returned: file.cues,
                                                                confidence: file.confidence,
                                                                correctedCueCount: file.correctedCueCount)
            self = .corrected(summary, correctedSRT: file.srt, facts)
        case .rejected(let facts): self = .rejected(facts)
        case .invalidInput: self = .notEligible
        case .engineUnavailable: self = .engineUnavailable
        }
    }

    /// The state machine's input for this verdict (`SubtitleTimingEvent.verdict`).
    var attemptResult: SubtitleAttemptResult {
        switch self {
        case .corrected(let summary, _, let facts): .corrected(summary, referenceCues: facts.cueCount)
        case .rejected(let facts): .rejected(referenceCues: facts.cueCount)
        case .noReference: .noReference
        case .playerCannot: .playerCannot
        case .engineUnavailable: .engineUnavailable
        case .notEligible: .notEligible
        }
    }
}

/// How a player's automatic attempt ended, for the verdict it reports.
enum SubtitleAttemptEnd: Hashable, Sendable {
    /// The correction the attempt recorded is drawn.
    case applied
    /// The attempt ended without drawing a correction.
    case ended
    /// A newer request, an Off or a new load replaced it.
    case superseded
    /// The player stopped drawing subtitles to stay safe.
    case stopped
}

extension SubtitleTimingVerdict {
    /// The verdict a player reports when its attempt ends. `recorded` is what its worker found, if anything.
    /// A correction counts only once it is drawn; one found but not drawn is reported as `playerCannot`. A
    /// replaced attempt reports nothing.
    static func reported(recorded: SubtitleTimingVerdict?, end: SubtitleAttemptEnd) -> SubtitleTimingVerdict? {
        switch end {
        case .superseded:
            return nil
        case .stopped:
            return .playerCannot
        case .applied:
            if case .corrected = recorded { return recorded }
            return nil
        case .ended:
            if case .corrected = recorded { return .playerCannot }
            return recorded ?? .engineUnavailable
        }
    }
}

enum PlayerSubtitleTimingEvent: Hashable, Sendable {
    /// The raw subtitle at `url` is mounted and drawn; its automatic attempt starts after this.
    case mounted(url: String)
    case verdict(url: String, SubtitleTimingVerdict)
}

typealias PlayerSubtitleTimingSink = @MainActor @Sendable (PlayerSubtitleTimingEvent) -> Void

/// Orders a player's timing events: a verdict is sent only after the mount of the same request and url, at
/// most once per request generation, and never for a request a newer one replaced. A new load resets it.
struct SubtitleTimingEventGate: Sendable {
    private var request: UInt64?
    private var url: String?
    private var verdictSent = false

    mutating func mounted(url: String, request: UInt64) -> PlayerSubtitleTimingEvent? {
        if let current = self.request, request < current { return nil }
        self.request = request
        self.url = url
        verdictSent = false
        return .mounted(url: url)
    }

    mutating func verdict(url: String, request: UInt64, _ verdict: SubtitleTimingVerdict) -> PlayerSubtitleTimingEvent? {
        guard self.request == request, self.url == url, !verdictSent else { return nil }
        verdictSent = true
        return .verdict(url: url, verdict)
    }

    mutating func reset() {
        request = nil
        url = nil
        verdictSent = false
    }
}

/// Keeps the last reference snapshot for one load. A snapshot is served only to the load it was read for and
/// is dropped as soon as another load (or none) becomes current; a late snapshot of an older load is ignored.
struct SubtitleReferenceRetention<Load: Hashable & Sendable>: Sendable {
    private var current: Load?
    private var retained: PlayerSubtitleReferenceSnapshot?

    mutating func load(_ load: Load?) {
        guard load != current else { return }
        current = load
        retained = nil
    }

    mutating func retain(_ snapshot: PlayerSubtitleReferenceSnapshot, for load: Load) {
        guard current == load else { return }
        retained = snapshot
    }

    func snapshot(for load: Load?) -> PlayerSubtitleReferenceSnapshot? {
        guard let load, load == current else { return nil }
        return retained
    }
}

/// The raw files automatic attempts mounted in the current load, by identity URL. A later attempt on the same
/// file in the same load (Back to automatic timing) selects the kept track again instead of adding the file once
/// more (design 5.7), so repeated attempts grow neither the track list nor the player's file budget. Generic over
/// the player's load token and its own mount receipt; a mount of a new load forgets the old load's mounts.
struct SubtitleOriginalMounts<Load: Hashable & Sendable, Receipt: Sendable>: Sendable {
    private var current: Load?
    private var receipts: [String: Receipt] = [:]

    init() {}

    mutating func keep(_ receipt: Receipt, url: String, load: Load) {
        if current != load {
            current = load
            receipts = [:]
        }
        receipts[url] = receipt
    }

    func reusable(url: String, load: Load) -> Receipt? {
        current == load ? receipts[url] : nil
    }

    mutating func reset() {
        current = nil
        receipts = [:]
    }
}

extension SubtitleMountLedger {
    /// The libmpv subtitle list hides every app-mounted track: the viewer sees one row per subtitle, never the
    /// original, corrected and frame rate files mounted behind it.
    func hidingMountedTracks<Row>(_ rows: [Row], trackID: (Row) -> Int) -> [Row] {
        rows.filter { !isVariant(trackID: trackID($0)) }
    }
}
