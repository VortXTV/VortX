import Foundation

/// The exact chip the viewer saw. The normal Resume button and Continue Watching
/// offsets never produce this value. Uses cached progress and existing local account checks.
@MainActor
struct AcceptedTrackerResume {
    private let offer: AccountBoundResumeSuggestion<TraktSessionID>
    private let owner: PlaybackMutationTarget
    private let media: PlaybackMeta
    private let local: Double
    private let offeredDuration: Double

    var seconds: Double { offer.seconds }
    var proposal: AccountBoundResumeProposal<TraktSessionID> { offer.proposal }

    static func offer(for media: PlaybackMeta, localSeconds: Double?, durationSeconds: Double?) -> Self? {
        let owner = PlaybackMutationTarget.capture(core: .shared)
        guard !ProfileStore.shared.needsPicker, ProfileStore.shared.active?.isKids == false,
              media.type == "movie" || media.usesSeriesLifecycle,
              let durationSeconds, let offer = TraktPlaybackShadow.shared.suggestion(
                for: media, localSeconds: localSeconds, durationSeconds: durationSeconds),
              owner.stillOwnsCurrentContext(core: .shared) else { return nil }
        return Self(offer: offer, owner: owner, media: media, local: localSeconds ?? 0, offeredDuration: durationSeconds)
    }

    /// Local progress belongs to the viewer even when the tracker is now disabled or signed out.
    func currentLocal(for item: PlaybackMeta?) -> Double? {
        guard let item, item.libraryId == media.libraryId, item.videoId == media.videoId,
              item.type == media.type, item.season == media.season, item.episode == media.episode,
              owner.stillOwnsCurrentContext(core: .shared),
              !ProfileStore.shared.needsPicker, ProfileStore.shared.active?.isKids == false else { return nil }
        let current = CoreBridge.shared.engineResumeSeconds(for: media) ?? ProfileStore.shared.resumeOffset(for: media)
        guard current.isFinite, current >= 0 else { return nil }
        return current >= 1 ? current : 0
    }

    /// Recheck the exact offer, not a replacement fetched while choosing the source.
    func isCurrent(for item: PlaybackMeta?) -> Bool {
        guard currentLocal(for: item) == local, let cached = TraktPlaybackShadow.shared.suggestion(
            for: media, localSeconds: local, durationSeconds: offeredDuration) else { return false }
        return cached.sessionID == offer.sessionID && cached.seconds == offer.seconds
    }

    fileprivate func target(for item: PlaybackMeta?, duration: Double) -> Double? {
        guard duration.isFinite, duration > 0, let current = currentLocal(for: item) else { return nil }
        // A newer local seek, including a rewind, takes priority. Reapply the
        // existing minimum, end and local-lead thresholds to the selected cut.
        let fallback = current > 5 && current < duration - 10 ? current : nil
        guard current == local,
              let adjusted = TraktPlaybackShadow.shared.suggestion(
                for: media, localSeconds: current, durationSeconds: duration),
              adjusted.sessionID == offer.sessionID,
              abs(adjusted.seconds - duration * (seconds / offeredDuration)) < 0.000001,
              adjusted.seconds < duration - 10 else { return fallback }
        return adjusted.seconds
    }
}

/// One launch, one admitted file. User input or a replacement consumes the intent
/// even if the retired file later reports a duration.
struct TrackerResumeAttempt<Owner: Equatable> {
    private var first: Owner?
    private var generation: UInt64 = 0
    private var retired = false
    private(set) var protectsLocal = true
    private(set) var applied: Double?

    mutating func bind(_ owner: Owner, generation: UInt64 = 0) {
        if let first {
            if first != owner || self.generation != generation {
                retired = true
                applied = nil
            }
        } else if !retired {
            first = owner
            self.generation = generation
        }
    }

    mutating func cancel() {
        retired = true
        protectsLocal = false
        applied = nil
    }

    @MainActor mutating func consume(_ accepted: AcceptedTrackerResume, owner: Owner,
                                    generation: UInt64 = 0, meta: PlaybackMeta?, duration: Double) -> Double? {
        guard !retired, first == owner, self.generation == generation else { return nil }
        cancel()
        applied = accepted.target(for: meta, duration: duration)
        return applied
    }
}
