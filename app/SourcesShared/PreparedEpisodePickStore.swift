import CryptoKit
import Foundation

/// The next episode a player prepared, kept per profile and series after the player exits, so Continue
/// Watching "Up next" can start that exact source directly instead of opening the detail page and resolving
/// the episode cold. Same privacy class as `LastStreamStore.Entry`: a device-local, per-profile playback
/// hint that settings sync never carries (`SettingsBackup.deviceLocalKeyPrefixes`).
///
/// It is metadata only: no transport, torrent engine or remux session outlives the player that prepared it,
/// so keeping a pick never holds memory, and starting one costs exactly one ordinary start.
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
    var debridOrigin: String? = nil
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
    var installation: String? = nil
    var measuredResolution: Int? = nil
    var displayedHeight: Int? = nil
    /// Whether the profile was a Kids profile when the pick was ranked. The Kids content guard runs inside the
    /// ranking (`StreamRanking.passesUserFilters`), so this says which guard the pick already passed. Optional
    /// for decoding older picks, which read as ranked for an ordinary profile.
    var preparedForKids: Bool? = nil
    /// File tags are distinct from the add-on's combined quality label. Old
    /// records have no file proof and cannot bypass a newer watched anchor.
    struct FileEvidence: Codable, Equatable, Sendable {
        let height: Int?
        let sourceGrade: String?
        let releaseTeamKey: String?
        var numberedFileKey: String? = nil
        /// The chosen language only when explicitly declared by the prepared episode's own row.
        var declaredAudioLanguage: String? = nil
    }
    var fileEvidence: FileEvidence? = nil

    /// Retain only a comparison with a newly authorised provider reply across launches.
    /// This can prefer an exact address but can never recreate one.
    private(set) var addressDigest: Data? = nil

    private func digest(_ address: String) -> Data? {
        guard let installation, let scope = Data(base64Encoded: installation), scope.count == 32,
              !address.isEmpty, address.utf8.count <= 16_384 else { return nil }
        return Data(SHA256.hash(data: scope + Data(address.utf8)))
    }

    func matchesAddress(_ address: String) -> Bool {
        guard let expected = addressDigest ?? digest(url) else { return false }
        return digest(address) == expected
    }

    fileprivate var durable: Self? {
        func valid(_ id: String) -> Bool {
            !id.isEmpty && id.utf8.count <= 2048 &&
                id.range(of: #"(?i)://|%3a%2f|(?:bearer|basic)\s+|(?:token|auth(?:orization)?|key|cookie|signature|password|credential)\s*[:=]"#,
                         options: .regularExpression) == nil
        }
        guard valid(seriesID), valid(originVideoID), valid(videoID), type == "series" else { return nil }
        var saved = self
        if !url.isEmpty { saved.addressDigest = digest(url) }
        if let installation, Data(base64Encoded: installation)?.count != 32 { saved.installation = nil }
        // A cold pick is a hint for the exact successor. Only a fresh reply supplies
        // its transport, artwork, labels, service permissions and release proof.
        saved.url = ""
        saved.headers = nil
        saved.name = ""
        saved.title = ""
        saved.poster = nil
        saved.qualityText = nil
        saved.bingeGroup = nil
        saved.infoHash = nil
        saved.debridService = nil
        saved.debridOrigin = nil
        saved.stickyAddon = nil
        saved.stickyBingeGroup = nil
        saved.stickyAudioLanguage = nil
        saved.supplyingAddon = nil
        saved.watchedClass = nil
        saved.fileEvidence = nil
        return saved
    }

    /// Whether the pick still fits the watched source. The caller checks the anchor it was ranked under; the
    /// watched add-on and release are an order, not a filter, so a pick from another add-on or release is the
    /// binge's own fallback. A legacy pick with no recorded supplier proves nothing, and the class must hold.
    func matchesSource(sourceClass: String?) -> Bool {
        guard let sourceClass, watchedClass == sourceClass, let supplyingAddon, !supplyingAddon.isEmpty,
              let stickyAddon, stickyAddon.caseInsensitiveCompare(supplyingAddon) == .orderedSame,
              let bingeGroup, !bingeGroup.isEmpty, stickyBingeGroup == bingeGroup else { return false }
        if sourceClass == "instant" && torrent { return false }
        return true
    }

    /// Whether the pick was ranked under exactly this manual source choice: the add-on, release, language and
    /// resolution floor the binge keeps, and the watched class (`matchesSource`). A pick ranked under any older
    /// choice is retired, so Up next never starts a torrent after an instant source or a lower resolution.
    func matchesChoice(addon: String?, bingeGroup: String?, audioLanguage: String?, resolution: Int?,
                       watchedClass: String?) -> Bool {
        stickyAddon == addon && stickyBingeGroup == bingeGroup && stickyAudioLanguage == audioLanguage
            && stickyResolution == resolution && matchesSource(sourceClass: watchedClass)
    }

    func matchesChoice(_ choice: PreparedEpisodePickPolicy.KeepSourceChoice) -> Bool {
        installation == choice.installation && measuredResolution == choice.measuredResolution
            && displayedHeight == choice.displayedHeight
            && matchesChoice(addon: choice.addon, bingeGroup: choice.bingeGroup, audioLanguage: choice.audioLanguage,
                      resolution: choice.resolution, watchedClass: choice.watchedClass)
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

    /// The series' manual source choice as it reads now (`SeriesSourceSticky.currentSnapshot`): the add-on,
    /// release, language and resolution floor the binge keeps, and the watched class by its raw value.
    struct KeepSourceChoice: Equatable, Sendable {
        let addon: String?
        let bingeGroup: String?
        let audioLanguage: String?
        let resolution: Int?
        let watchedClass: String?
        var installation: String? = nil
        var measuredResolution: Int? = nil
        var displayedHeight: Int? = nil
    }

    /// An Up next press. The pick must have been ranked under exactly `choice` (`matchesChoice`) and under the
    /// active profile's Kids setting. Both checks run here and neither argument is optional, so a caller can
    /// leave neither out.
    static func upNextDecision(
        pick: PreparedEpisodePick?,
        seriesID: String,
        finishedVideoID: String?,
        choice: KeepSourceChoice,
        torrentsDisabled: Bool,
        now: Date,
        activeIsKids: Bool
    ) -> Decision {
        upNextDecision(pick: pick, seriesID: seriesID, finishedVideoID: finishedVideoID,
                       stickyMatches: pick?.matchesChoice(choice) ?? false, torrentsDisabled: torrentsDisabled,
                       now: now, activeIsKids: activeIsKids)
    }

    /// `activeIsKids` is the active profile's Kids setting. A pick ranked under another setting passed the
    /// other content guard, so it is retired. Every caller must supply the current setting.
    static func upNextDecision(
        pick: PreparedEpisodePick?,
        seriesID: String,
        finishedVideoID: String?,
        stickyMatches: Bool,
        torrentsDisabled: Bool,
        now: Date,
        activeIsKids: Bool
    ) -> Decision {
        guard let pick else { return .fallback("noPick") }
        guard pick.seriesID == seriesID else { return .fallback("series") }
        guard let finishedVideoID, pick.originVideoID == finishedVideoID,
              pick.videoID != pick.originVideoID else { return .fallback("episodeMoved") }
        if pick.url.isEmpty, pick.addressDigest != nil { return .fallback("refresh") }
        guard let url = URL(string: pick.url), let scheme = url.scheme, !url.isFileURL,
              scheme == "http" || scheme == "https" else { return .fallback("badURL") }
        if pick.torrent && torrentsDisabled { return .fallback("torrentDisabled") }
        guard stickyMatches else { return .fallback("stickyChanged") }
        if (pick.preparedForKids ?? false) != activeIsKids { return .fallback("kids") }
        if PreparedEpisodeAttemptPolicy.preparedValueIsFresh(preparedAt: pick.preparedAt, now: now) {
            return .startDirectly
        }
        let age = now.timeIntervalSince(pick.preparedAt)
        let regenerable = pick.debridService != nil && pick.infoHash?.isEmpty == false
        if regenerable, age >= 0, age <= regenerableMaxAge { return .startDirectly }
        return .fallback("stale")
    }

    /// Whether a prepared value may be kept for Up next once its player exits: a web link (the local engine's
    /// torrent link included, as Continue Watching keeps it) that outlives the player. A link owned by the
    /// player's own lease, such as a native usenet node session, closes with the player and is never kept.
    static func isPersistable(url: URL, processOwnedLink: Bool) -> Bool {
        guard !processOwnedLink, !url.isFileURL, let scheme = url.scheme?.lowercased() else { return false }
        return scheme == "http" || scheme == "https"
    }

    /// The lock only needs to detect a PIN change during this process. Keep a keyed digest
    /// in the captured value so a pending start never retains the profile PIN.
    struct ProfileLock: Equatable, Sendable {
        private static let key = SymmetricKey(size: .bits256)
        let profileID: UUID
        private let pinDigest: Data?
        let isKids: Bool

        init(profileID: UUID, pin: String?, isKids: Bool) {
            self.profileID = profileID
            pinDigest = pin.map { Data(HMAC<SHA256>.authenticationCode(for: Data($0.utf8), using: Self.key)) }
            self.isKids = isKids
        }
    }

    /// Up next starts one player at a time.
    ///
    /// Memory budget, Apple TV: `demuxer-max-bytes` is a hard in-RAM cap that must stay well under about 400 MiB
    /// for 4K (`VortXCacheShedPolicy`), and field logs put the smallest free headroom during playback near
    /// 712 MiB on the 3 GB Apple TV 4K. Two concurrent 4K starts can each reach that cap and cross the jetsam
    /// line, so a direct start is admitted only while no player is up, the pick it starts holds no transport,
    /// engine or remux of its own, the started player prepares its own next episode only from the forty percent
    /// gate, and the libmpv prefetch handoff stays off on Apple TV (`BingePrefetchConfig`). A second start (a
    /// hedged race) needs a measured budget on the 2 GB Apple TV HD first.
    static let maxConcurrentStarts = 1

    /// Whether an Up next start may still present its player: the profile it was pressed under is still the
    /// active one with the same PIN and Kids setting, no profile picker or PIN is owed, and no player is up.
    /// Checked at the press and again after every wait before the player shows.
    static func admitsUpNextStart(captured: ProfileLock?, current: ProfileLock?, pickerOwed: Bool,
                                  playerPresented: Bool) -> Bool {
        guard let captured, let current, captured == current, !pickerOwed else { return false }
        let playersUp = playerPresented ? 1 : 0
        return playersUp < maxConcurrentStarts
    }
}

/// One pick per series, per profile, capped. A blob that does not decode reads empty: this is a cache whose
/// loss only costs the ordinary detail-page path, so it is not quarantined like the user-authored stores.
@MainActor
enum PreparedEpisodePickStore {
    static let keyPrefix = "stremiox.preparedEpisodePick."
    static let maxSeries = 40

    static func key(_ profileID: UUID) -> String { keyPrefix + profileID.uuidString }

    private static var live: [UUID: [String: PreparedEpisodePick]] = [:]

    static func invalidateCache(where isOwned: (String) -> Bool) {
        live = live.filter { !isOwned(key($0.key)) }
    }

    static func pick(
        for seriesID: String,
        profileID: UUID?,
        defaults: UserDefaults = .standard
    ) -> PreparedEpisodePick? {
        guard let profileID, let saved = load(profileID, defaults: defaults)[seriesID] else { return nil }
        if let request = live[profileID]?[seriesID], request.durable == saved { return request }
        return saved
    }

    static func record(
        _ pick: PreparedEpisodePick,
        profileID: UUID?,
        defaults: UserDefaults = .standard
    ) {
        guard let profileID, let durable = pick.durable else { return }
        var picks = load(profileID, defaults: defaults)
        picks[pick.seriesID] = durable
        if picks.count > maxSeries {
            picks = Dictionary(uniqueKeysWithValues: picks
                .sorted { $0.value.preparedAt > $1.value.preparedAt }
                .prefix(maxSeries)
                .map { ($0.key, $0.value) })
        }
        live[profileID, default: [:]][pick.seriesID] = pick
        live[profileID] = live[profileID]?.filter { picks[$0.key] != nil }
        save(picks, profileID: profileID, defaults: defaults)
    }

    static func remove(seriesID: String, profileID: UUID?, defaults: UserDefaults = .standard) {
        guard let profileID else { return }
        live[profileID]?[seriesID] = nil
        var picks = load(profileID, defaults: defaults)
        guard picks.removeValue(forKey: seriesID) != nil else { return }
        save(picks, profileID: profileID, defaults: defaults)
    }

    private static func load(_ profileID: UUID, defaults: UserDefaults) -> [String: PreparedEpisodePick] {
        guard let data = defaults.data(forKey: key(profileID)) else { return [:] }
        guard let decoded = try? JSONDecoder().decode([String: PreparedEpisodePick].self, from: data) else {
            defaults.removeObject(forKey: key(profileID))
            live[profileID] = nil
            return [:]
        }
        let clean = decoded.filter { $0.key == $0.value.seriesID }.compactMapValues(\.durable)
        if decoded != clean {
            save(clean, profileID: profileID, defaults: defaults)
        }
        return clean
    }

    private static func save(_ picks: [String: PreparedEpisodePick], profileID: UUID, defaults: UserDefaults) {
        guard let data = try? JSONEncoder().encode(picks) else { return }
        defaults.set(data, forKey: key(profileID))
    }
}
