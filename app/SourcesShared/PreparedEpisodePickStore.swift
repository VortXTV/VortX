import Foundation

/// The next episode a player prepared, kept per profile and series after the player exits, so Continue
/// Watching "Up next" can start that exact source directly instead of opening the detail page and resolving
/// the episode cold. Same privacy class as `LastStreamStore.Entry`: a device-local, per-profile playback
/// hint that settings sync never carries (`SettingsBackup.deviceLocalKeyPrefixes`).
struct PreparedEpisodePick: Codable, Equatable, Sendable {
    /// The series' library id.
    var seriesID: String
    /// The episode that was playing when this pick was prepared. Up next must name it as the finished one.
    var originVideoID: String
    var videoID: String
    var url: String
    var title: String
    var name: String
    var type: String
    var season: Int?
    var episode: Int?
    var poster: String?
    var qualityText: String?
    var bingeGroup: String?
    var headers: [String: String]?
    var torrent: Bool
    var infoHash: String?
    var fileIdx: Int?
    var debridService: String?
    var debridFileId: Int?
    var debridTorrentId: Int?
    var preparedAt: Date
    /// The series' manual source choice the pick was ranked under. A later manual change retires the pick.
    var stickyAddon: String?
    var stickyBingeGroup: String?
    var stickyAudioLanguage: String?
    var stickyResolution: Int?
    /// Optional for decoding older device-local picks. A constrained start requires proof.
    var supplyingAddon: String? = nil
    var watchedClass: String? = nil

    /// Whether the pick still fits the watched source. The caller checks the anchor it was ranked under; the
    /// watched add-on and release are an order, not a filter, so a pick from another add-on or release is the
    /// binge's own fallback. A legacy pick with no recorded supplier proves nothing, and the class must hold.
    func matchesSource(sourceClass: String?) -> Bool {
        guard watchedClass == sourceClass, supplyingAddon?.isEmpty == false else { return false }
        if sourceClass == "instant" && torrent { return false }
        return true
    }
}

enum PreparedEpisodePickPolicy {
    enum Decision: Equatable {
        case startDirectly
        /// Today's path (detail page) with the reason, for the Continue Watching diagnostics line.
        case fallback(String)
    }

    /// A pick with debrid provenance can have its link re-minted for the same file by the Continue Watching
    /// resume path, so it outlives the thirty-minute prepared-value limit, up to this bound.
    static let regenerableMaxAge: TimeInterval = 7 * 24 * 60 * 60

    static func upNextDecision(
        pick: PreparedEpisodePick?,
        seriesID: String,
        finishedVideoID: String?,
        stickyMatches: Bool,
        torrentsDisabled: Bool,
        now: Date
    ) -> Decision {
        guard let pick else { return .fallback("noPick") }
        guard pick.seriesID == seriesID else { return .fallback("series") }
        guard let finishedVideoID, pick.originVideoID == finishedVideoID,
              pick.videoID != pick.originVideoID else { return .fallback("episodeMoved") }
        guard let url = URL(string: pick.url), let scheme = url.scheme, !url.isFileURL,
              scheme == "http" || scheme == "https" else { return .fallback("badURL") }
        if pick.torrent && torrentsDisabled { return .fallback("torrentDisabled") }
        guard stickyMatches else { return .fallback("stickyChanged") }
        if PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: pick.preparedAt, now: now) {
            return .startDirectly
        }
        let age = now.timeIntervalSince(pick.preparedAt)
        let regenerable = pick.debridService != nil && pick.infoHash?.isEmpty == false
        if regenerable, age >= 0, age <= regenerableMaxAge { return .startDirectly }
        return .fallback("stale")
    }
}

/// One pick per series, per profile, capped. A blob that does not decode reads empty: this is a cache whose
/// loss only costs the ordinary detail-page path, so it is not quarantined like the user-authored stores.
@MainActor
enum PreparedEpisodePickStore {
    static let keyPrefix = "stremiox.preparedEpisodePick."
    static let maxSeries = 40

    static func key(_ profileID: UUID) -> String { keyPrefix + profileID.uuidString }

    static func pick(
        for seriesID: String,
        profileID: UUID?,
        defaults: UserDefaults = .standard
    ) -> PreparedEpisodePick? {
        guard let profileID else { return nil }
        return load(profileID, defaults: defaults)[seriesID]
    }

    static func record(
        _ pick: PreparedEpisodePick,
        profileID: UUID?,
        defaults: UserDefaults = .standard
    ) {
        guard let profileID else { return }
        var picks = load(profileID, defaults: defaults)
        picks[pick.seriesID] = pick
        if picks.count > maxSeries {
            picks = Dictionary(uniqueKeysWithValues: picks
                .sorted { $0.value.preparedAt > $1.value.preparedAt }
                .prefix(maxSeries)
                .map { ($0.key, $0.value) })
        }
        save(picks, profileID: profileID, defaults: defaults)
    }

    static func remove(seriesID: String, profileID: UUID?, defaults: UserDefaults = .standard) {
        guard let profileID else { return }
        var picks = load(profileID, defaults: defaults)
        guard picks.removeValue(forKey: seriesID) != nil else { return }
        save(picks, profileID: profileID, defaults: defaults)
    }

    private static func load(_ profileID: UUID, defaults: UserDefaults) -> [String: PreparedEpisodePick] {
        guard let data = defaults.data(forKey: key(profileID)) else { return [:] }
        return (try? JSONDecoder().decode([String: PreparedEpisodePick].self, from: data)) ?? [:]
    }

    private static func save(_ picks: [String: PreparedEpisodePick], profileID: UUID, defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(picks) else { return }
        defaults.set(data, forKey: key(profileID))
    }
}
