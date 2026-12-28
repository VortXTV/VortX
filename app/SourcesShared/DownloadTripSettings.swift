import Combine
import Foundation

/// The credential and playback publication must still agree, including after a picker round trip.
@MainActor struct DownloadTripViewer: Equatable {
    let publication: RecommendationFeedback.Viewer
    let owner: DownloadTrip.Owner

    static var current: Self? {
        let core = CoreBridge.shared
        guard !core.playerActive, let viewer = RecommendationFeedback.shared.viewer,
              case .native(let binding?) = viewer.target,
              PlayerAutomaticCaptionChoice.preferenceProfile(viewer.target, core: core) == binding.profileID
        else { return nil }
        let account: String?
        switch binding.credential.scope {
        case .account(let id):
            guard core.isUnrestrictedActiveAdult(viewer.target) else { return nil }
            account = id.uuidString.lowercased()
        case .signedOutDevice: account = nil
        }
        return Self(publication: viewer, owner: .init(profile: binding.profileID, account: account, stamp: viewer.stamp))
    }

    var isCurrent: Bool { self == Self.current }

    func snapshot() -> (history: DownloadTrip.History, time: WatchTimePlan)? {
        let core = CoreBridge.shared
        guard isCurrent, let reader = core.captureNativePlaybackReadCapability(publication.target),
              let read = core.historyFileSnapshot(for: reader),
              let history = DownloadTrip.History(playback: read.playback, library: read.library),
              isCurrent else { return nil }
        return (history, WatchTimePlan(playback: read.playback, library: read.library,
                                      previews: core.boardRows.flatMap(\.items), detail: core.metaDetails?.meta))
    }
}

/// Nothing travels through a settings export. Only a digest of a series ID and the chosen count
/// survive closing its review. The viewer must reopen that series to refresh the actual catalogue.
@MainActor final class DownloadTripSettings: ObservableObject {
    static let shared = DownloadTripSettings()
    @Published private(set) var revision = UUID()
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    struct Snapshot {
        let viewer: DownloadTripViewer
        let revision: UUID
        let key: String
        let data: Data?
        let preferences: DownloadTrip.Preferences
    }

    func read(_ viewer: DownloadTripViewer) -> Snapshot? {
        guard viewer.isCurrent else { return nil }
        let key = "vortx.local.downloadTrips.v1." + viewer.owner.profile.uuidString + "." + viewer.owner.stamp
        let data = defaults.data(forKey: key)
        return Snapshot(viewer: viewer, revision: revision, key: key, data: data,
                        preferences: DownloadTrip.Preferences.restore(data) ?? .init())
    }

    func save(_ preferences: DownloadTrip.Preferences, from prior: Snapshot) -> Bool {
        guard prior.revision == revision, prior.viewer.isCurrent, defaults.data(forKey: prior.key) == prior.data,
              let data = try? JSONEncoder().encode(preferences), DownloadTrip.Preferences.restore(data) == preferences
        else { return false }
        VortXSyncManager.suppressHousekeeping { [defaults] in defaults.set(data, forKey: prior.key) }
        guard defaults.data(forKey: prior.key) == data, prior.viewer.isCurrent else { return false }
        revision = UUID()
        return true
    }

    var quality: DownloadTrip.Quality {
        guard let viewer = DownloadTripViewer.current else { return .all }
        return read(viewer)?.preferences.quality ?? .all
    }

    func minimum(for meta: PlaybackMeta) -> Int {
        let choice = meta.usesSeriesLifecycle ? SeriesSourceSticky.currentSnapshot(for: meta.libraryId) : nil
        return DownloadSourcePolicy.floor(preference: quality.rawValue,
                                          label: choice?.resolution, decoded: choice?.measuredResolution)
    }

    func candidates(_ groups: [CoreStreamSourceGroup], meta: PlaybackMeta, continuity: String?,
                    pin: ResolvedPin?, cached: Set<String>) -> [CoreStream] {
        let choice = meta.usesSeriesLifecycle ? SeriesSourceSticky.currentSnapshot(for: meta.libraryId) : nil
        let floor = minimum(for: meta)
        let episode = meta.season.flatMap { season in
            meta.episode.map { DebridEpisode(season: season, episode: $0) }
        }
        return DownloadSourcePolicy.ranked(groups, continuity: continuity, pin: pin, sticky: choice?.source,
            language: choice?.audioLanguage, minimum: floor, instant: choice?.keepsInstantSource == true, cached: cached)
            .filter { DownloadSourcePolicy.permits($0, episode: episode, minimum: floor) }
    }
}
