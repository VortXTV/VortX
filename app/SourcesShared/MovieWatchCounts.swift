import Combine
import CryptoKit
import Foundation

/// One projection shared by the window. A watched mark can hide a count after a
/// reset, but neither a mark nor an imported counter can create a completed play.
struct MovieWatchProjection: Sendable {
    fileprivate let watched: Set<String>
    fileprivate let salt: UUID
    fileprivate let counts: [String: Int]
    fileprivate let current: @MainActor @Sendable () -> Bool
    static let empty = Self(watched: [], salt: UUID(), counts: [:], current: { false })

    fileprivate static func key(_ id: String, salt: UUID) -> String {
        Data(SHA256.hash(data: Data((salt.uuidString + id).utf8))).base64EncodedString()
    }

    @MainActor func count(type: String, id: String, privateArtwork: Bool = false) -> Int? {
        guard !privateArtwork, type == "movie", !counts.isEmpty, watched.contains(id), current(),
              let count = counts[Self.key(id, salt: salt)], count > 1 else { return nil }
        return count
    }
}

/// A document exists only after consent. Turning off forgets both the numbers
/// and their random salt. No titles, play identifiers, dates or progress persist.
@MainActor final class MovieWatchCounts: ObservableObject {
    static let shared = MovieWatchCounts()
    private static let prefix = "vortx.local.movieWatchCounts.v1."
    private static let limit = 4096
    typealias Viewer = RecommendationFeedback.Viewer
    private struct Document: Codable {
        let stamp: String
        let salt: UUID
        var counts: [String: Int]
    }
    fileprivate struct Consent {
        let viewer: Viewer
        let salt: UUID
    }
    private let defaults: UserDefaults
    private var cached: (data: Data, document: Document)?
    private var completed = Set<UUID>()
    @Published private(set) var revision: UInt64 = 0

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    private func key(for viewer: Viewer) -> String? {
        guard RecommendationFeedback.shared.viewer == viewer, case .native(let binding?) = viewer.target,
              CoreBridge.shared.isUnrestrictedActiveAdult(viewer.target) else { return nil }
        return Self.prefix + binding.profileID.uuidString
    }

    private func read(_ data: Data) -> Document? {
        if cached?.data == data { return cached?.document }
        guard data.count <= 320 * 1024, let document = try? JSONDecoder().decode(Document.self, from: data),
              document.counts.count <= Self.limit,
              document.counts.allSatisfy({ Data(base64Encoded: $0.key)?.count == 32 && $0.value > 0 })
        else { return nil }
        cached = (data, document)
        return document
    }

    private func document(for viewer: Viewer) -> Document? {
        guard case .native(let binding?) = viewer.target,
              let data = defaults.data(forKey: Self.prefix + binding.profileID.uuidString),
              let document = read(data), document.stamp == viewer.stamp, key(for: viewer) != nil else { return nil }
        return document
    }

    func enabled(for viewer: Viewer) -> Bool { document(for: viewer) != nil }

    func setEnabled(_ enabled: Bool, for viewer: Viewer) -> Bool {
        guard let key = key(for: viewer) else { return false }
        if enabled {
            if document(for: viewer) != nil { return true }
            return save(Document(stamp: viewer.stamp, salt: UUID(), counts: [:]), for: viewer)
        }
        erase([key])
        return defaults.data(forKey: key) == nil
    }

    private func save(_ document: Document, for viewer: Viewer) -> Bool {
        guard let key = key(for: viewer), let data = try? JSONEncoder().encode(document),
              data.count <= 320 * 1024 else { return false }
        VortXSyncManager.suppressHousekeeping { [defaults] in defaults.set(data, forKey: key) }
        guard defaults.data(forKey: key) == data, RecommendationFeedback.shared.viewer == viewer else { return false }
        cached = (data, document)
        revision &+= 1
        return true
    }

    private func erase(_ keys: [String]) {
        guard !keys.isEmpty else { return }
        cached = nil
        VortXSyncManager.suppressHousekeeping { [defaults] in
            for key in keys { defaults.removeObject(forKey: key) }
        }
        revision &+= 1
    }

    /// A new binding can take the same roster slot without deleting the profile.
    func install(profileID: UUID, stamp: String) {
        let key = Self.prefix + profileID.uuidString
        guard let data = defaults.data(forKey: key), read(data)?.stamp != stamp else { return }
        erase([key])
    }

    func reconcile(retaining profiles: Set<UUID>) {
        let live = Set(profiles.map { Self.prefix + $0.uuidString })
        erase(defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(Self.prefix) && !live.contains($0) })
        if profiles.isEmpty { completed.removeAll(); cached = nil }
    }

    func projection(watched: Set<String>, hidden: Bool) -> MovieWatchProjection {
        guard !hidden, !watched.isEmpty, let viewer = RecommendationFeedback.shared.viewer,
              let document = document(for: viewer), !document.counts.isEmpty else { return .empty }
        // A retained cell must lose access synchronously, even before SwiftUI
        // delivers the window's replacement value. Only compare two counters.
        let epoch = RecommendationFeedback.shared.revision
        return .init(watched: watched, salt: document.salt, counts: document.counts) { [weak self, revision] in
            self?.revision == revision && RecommendationFeedback.shared.revision == epoch
        }
    }

    fileprivate func consent(for target: PlaybackMutationTarget) -> Consent? {
        guard let viewer = RecommendationFeedback.shared.viewer, viewer.target == target,
              let document = document(for: viewer) else { return nil }
        return Consent(viewer: viewer, salt: document.salt)
    }

    fileprivate func record(_ id: String, token: UUID, consent: Consent) {
        guard !completed.contains(token), var document = document(for: consent.viewer),
              document.salt == consent.salt else { return }
        let key = MovieWatchProjection.key(id, salt: document.salt)
        let previous = document.counts[key, default: 0]
        guard previous < Int.max, previous > 0 || document.counts.count < Self.limit else { return }
        document.counts[key] = previous + 1
        completed.insert(token)
        if !save(document, for: consent.viewer) { completed.remove(token) }
    }
}

/// A single mounted player's existing automatic watched callback is the only
/// completion signal. Veto a seek to credits or resumed tail, even at real EOF.
/// Count physical forward motion once, without publishing per-tick state.
@MainActor final class MovieWatchSession<Owner: Equatable> {
    private struct Sample {
        let owner: Owner
        let seek: UInt64?
        let time, position, duration, rate: Double
    }
    private var started = false
    private var consent: MovieWatchCounts.Consent?
    private var token: UUID?
    private var title: String?
    private var previous: Sample?
    private var runtime: Double?
    private var highWater = 0.0
    private var covered = 0.0
    private var flowing = 0.0
    private var continuous = 0.0

    private func movie(_ meta: PlaybackMeta) -> Bool {
        meta.type == "movie" && meta.season == nil && meta.episode == nil && meta.libraryId == meta.videoId
    }

    func observe(_ meta: PlaybackMeta, target: PlaybackMutationTarget, token: String,
                 owner: Owner, seek: UInt64?, time: Double, position: Double, duration: Double,
                 rate: Double, eligible: Bool, store: MovieWatchCounts) {
        if !started {
            started = true
            guard movie(meta), let id = UUID(uuidString: token), PortableWatchHistory.validID(meta.libraryId),
                  let consent = store.consent(for: target) else { return }
            self.consent = consent
            self.token = id
            title = meta.libraryId
        }
        guard let consent else { return }
        guard movie(meta), title == meta.libraryId, consent.viewer.target == target,
              self.token?.uuidString == token else { self.consent = nil; return }
        guard eligible, time.isFinite, duration.isFinite, duration > 0, rate.isFinite, rate > 0,
              position.isFinite, position >= 0, position <= duration else {
            previous = nil
            continuous = 0
            return
        }
        // A shorter replacement cut must not inherit the long cut’s coverage.
        // Keep this baseline even across a pause or unsettled seek.
        if let runtime, abs(runtime - duration) > min(2, duration * 0.01) {
            previous = nil
            highWater = 0
            covered = 0
            flowing = 0
            self.runtime = nil
        }
        if runtime == nil { runtime = duration }
        let sample = Sample(owner: owner, seek: seek, time: time, position: position, duration: duration, rate: rate)
        defer { previous = sample; highWater = max(highWater, position) }
        guard let previous, previous.owner == owner, previous.seek == seek,
              previous.duration == duration, previous.rate == rate else { continuous = 0; return }
        let elapsed = time - previous.time
        let advanced = position - previous.position
        guard elapsed > 0, elapsed <= 1.5, advanced > 0,
              advanced <= elapsed * rate * 1.5 + 0.5 else { continuous = 0; return }
        // Bound cumulative movement by the advancing playback clock too.
        // Many tiny jumps can otherwise each fall below the seek tolerance.
        if position > highWater {
            covered += position - highWater
            flowing += elapsed * rate
        }
        continuous += min(advanced, elapsed * rate)
    }

    func complete(_ meta: PlaybackMeta, target: PlaybackMutationTarget, token: String, owner: Owner?,
                  duration: Double, time: Double, store: MovieWatchCounts) {
        defer { consent = nil }
        guard let consent, consent.viewer.target == target, movie(meta), title == meta.libraryId,
              let session = self.token, session.uuidString == token,
              let previous, previous.owner == owner, previous.duration == duration,
              time >= previous.time, time - previous.time <= 2, previous.position >= duration * 0.9,
              min(covered, flowing) >= duration * 0.8, continuous >= min(5, duration * 0.1) else { return }
        store.record(meta.libraryId, token: session, consent: consent)
    }
}
