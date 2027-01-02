import CryptoKit
import Foundation

/// A device-local preference, never playback authority. Compare only fresh,
/// eligible rows from the same installation and the exact requested video.
struct CWPlayedRelease: Codable, Equatable, Sendable {
    enum Kind: String, Codable { case direct, torrent, usenet }

    let installation: Data
    private let kind: Kind
    private let address: Data?
    private let content: Data?
    private let member: Data?
    private let fileIndex: Int?
    private let selector: Data?
    private let release: Data?
    private let size: Int64?
    /// The words in front of the episode number of the file, as a digest. Files often name a series
    /// differently from its catalogue, so the last file is the witness for the next one.
    private(set) var series: Data?
    /// Some installations assign a different release token per file. Retain
    /// only the comparison evidence for one verified, fully identified edition.
    struct EpisodeWitness: Codable, Equatable, Sendable {
        let edition: Data
        let path: Data
        let videoHash: Data?

        init?(scope: Data, fields: [String], url: URL, hash: String?) {
            guard let encoded = try? JSONEncoder().encode(fields), encoded.count < 4096 else { return nil }
            edition = Data(SHA256.hash(data: scope + encoded))
            let location = (url.host?.lowercased() ?? "") + url.standardized.path
            path = Data(SHA256.hash(data: scope + Data(location.utf8)))
            videoHash = hash.flatMap { $0.isEmpty ? nil : Data(SHA256.hash(data: scope + Data($0.lowercased().utf8))) }
        }

        func admits(_ candidate: Self?) -> Bool {
            guard let candidate, edition == candidate.edition, path != candidate.path else { return false }
            return videoHash == nil || videoHash != candidate.videoHash
        }
    }
    var nextEpisode: EpisodeWitness?

    init?(installation token: String?, kind: Kind, address: String?, content: String?,
          fileIndex: Int?, filename: String?, group: String?, size: Int64?, selector: String? = nil) {
        guard let token, let installation = Data(base64Encoded: token), installation.count == 32 else { return nil }
        self.installation = installation
        self.kind = kind
        self.size = size.flatMap { $0 > 0 ? $0 : nil }
        func digest(_ value: String?) -> Data? {
            guard let value, !value.isEmpty, value.utf8.count <= 16_384 else { return nil }
            return Data(SHA256.hash(data: installation + Data(value.utf8)))
        }
        self.address = digest(address)
        self.fileIndex = fileIndex
        self.selector = digest(selector)
        if let selector, !selector.isEmpty, self.selector == nil { return nil }
        self.content = digest(content?.lowercased())
        let name = filename?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // A generic endpoint such as /stream/video.mp4 is not file identity.
        self.member = (name?.count ?? 0) >= 12 ? digest(name) : nil
        self.series = digest(Self.seriesWords(in: filename)?.joined(separator: " "))
        self.release = digest(group?.trimmingCharacters(in: .whitespacesAndNewlines))
        guard self.address != nil || self.content != nil || member != nil ||
              (release != nil && self.size != nil) else { return nil }
    }

    static func seriesWords(in filename: String?) -> [String]? {
        guard let leaf = filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last,
              let number = leaf.range(of: #"(?i)(?<![a-z0-9])s[0-9]{1,4}[ ._-]{0,3}e[0-9]{1,4}(?![0-9])"#,
                                      options: .regularExpression) else { return nil }
        let words = leaf[..<number.lowerBound].lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        return words.joined().count >= 3 ? words : nil
    }

    private func score(_ other: Self) -> Int {
        guard installation == other.installation, kind == other.kind,
              fileIndex == other.fileIndex, selector == other.selector else { return 0 }
        if let size, let bytes = other.size, bytes != size { return 0 }
        if let content, let id = other.content, id != content { return 0 }
        if let member, let file = other.member, file != member { return 0 }
        if let release, let group = other.release, group != release { return 0 }
        if let address, address == other.address { return 4 }
        if let content, content == other.content { return 3 }
        if let member, member == other.member { return 2 }
        if let release, release == other.release, let size, size == other.size { return 1 }
        return 0
    }

    func confirmsDirectEpisode(url: String, group: String) -> Bool {
        guard kind == .direct, let address, let release, !url.isEmpty, !group.isEmpty,
              url.utf8.count <= 16_384, group.utf8.count <= 16_384 else { return false }
        return address == Data(SHA256.hash(data: installation + Data(url.utf8)))
            && release == Data(SHA256.hash(data: installation + Data(group.utf8)))
    }

    /// A reconstructed URL-only row on a hot resume adds no new evidence.
    var canMatchNewDirectAddress: Bool {
        kind == .direct && (content != nil || member != nil || (release != nil && size != nil))
    }

    func confirms(_ other: Self) -> Bool { score(other) > 0 }

    /// A changed label or size cannot make a completed episode's concrete file
    /// a successor. A pack may reuse its hash only for a different member.
    func repeatsFile(_ other: Self) -> Bool {
        guard installation == other.installation, kind == other.kind else { return false }
        if kind == .direct, let address, address == other.address { return true }
        if let member, member == other.member { return true }
        guard fileIndex == other.fileIndex, selector == other.selector else { return false }
        return (content != nil && content == other.content) || (address != nil && address == other.address)
    }

    /// Ties have no proven winner. Never resolve them by response order.
    func uniqueMatch<Row>(in rows: [Row], identity: (Row) -> Self?) -> Row? {
        var best = 0
        var selected: Row?
        for row in rows {
            guard let candidate = identity(row) else { continue }
            let rank = score(candidate)
            if rank > best {
                best = rank
                selected = row
            } else if rank == best {
                selected = nil
            }
        }
        return selected
    }
}

/// Per-profile release hints, plus the exact link each episode last played. The readable record never
/// holds an address: a recent one stays in memory and `SavedLinkVault` seals it for later launches.
/// Playback offsets belong to watch history and survive a lost or expired request.
@MainActor
enum LastStreamStore {
    struct Entry: Codable, Equatable {
        var videoId: String
        var url: String
        var title: String
        var season: Int?
        var episode: Int?
        var name: String
        var poster: String?
        var type: String
        var qualityText: String?
        /// The playing stream's release group (behaviorHints.bingeGroup), so a Continue Watching resume's
        /// prev/next keeps the SAME release across episodes (the binge continuity the detail page already
        /// applies in-session). Optional, so old entries decode.
        var bingeGroup: String? = nil
        var torrent: Bool? = nil
        var savedAt: Date
        /// Live only. A native renewal uses the current account and the same file reference.
        var headers: [String: String]? = nil
        var debridService: String? = nil
        var debridOrigin: String? = nil
        var infoHash: String? = nil
        var debridFileId: Int? = nil
        var debridTorrentId: Int? = nil
        var fileIdx: Int? = nil
        var linkSavedAt: Date? = nil
        /// True is verified direct media. A present, rejected row records false in memory.
        /// A missing row (nil) can only retain an exact approval at presentation time.
        var approvedPublicFile: Bool? = nil
        var playedRelease: CWPlayedRelease? = nil
        /// Which add-ons were hidden when this played, as a digest. A link whose add-on is not known
        /// replays only while that is unchanged.
        var hiddenAddons: String? = nil

        /// What the add-on wrote about the file that played. Next Episode, the saved subtitle timing and the
        /// subtitle search all compare this text, so a reopened file needs the same one.
        struct SourceRow: Codable, Equatable {
            var name: String?
            var description: String?
            var filename: String?
            var bingeGroup: String?
            var videoHash: String?
            var videoSize: Int64?
        }
        /// In memory and in `SavedLinkVault` only. The readable record never holds an add-on's free text.
        var sourceRow: SourceRow? = nil

        var releaseInstallation: String? { playedRelease?.installation.base64EncodedString() }

        var canRenew: Bool { debridService?.isEmpty == false && infoHash?.isEmpty == false }
    }

    /// A malformed entry must not discard the other episodes in an otherwise readable dictionary.
    private struct SavedEntry: Decodable {
        let value: Entry?
        init(from decoder: Decoder) { value = try? Entry(from: decoder) }
    }

    /// Keep human release/language hints, never an embedded request or a header value.
    private static func hint(_ raw: String?) -> String? {
        guard let raw, raw.utf8.count <= 2048,
              raw.range(of: #"(?i)://|%3a%2f|(?:bearer|basic)\s+|(?:token|auth(?:orization)?|key|cookie|signature|password|credential)\s*[:=]"#,
                        options: .regularExpression) == nil else { return nil }
        return raw
    }

    /// The caller must also prove a public direct file from the actual source row.
    /// Reject opaque paths, query authentication and expiring redirects even with that proof.
    private static func plainMediaFile(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              let host = url.host?.lowercased(), host.contains("."), !host.hasSuffix(".lan"),
              !host.hasSuffix(".home.arpa"), host != "home.arpa", ReceiverURLPolicy.permits(url),
              url.query == nil, !url.absoluteString.contains("%") else { return false }
        return url.path.range(
            of: #"(?i)^/(?:videos?/|media/|movies?/|public/)?[a-z0-9][a-z0-9_.-]{0,95}\.(mp4|m4v|mov|mkv|webm)$"#,
            options: .regularExpression) != nil &&
            url.path.range(of: #"(?i)token|sign(?:ed|ature)|secret|credential|[a-z0-9]{24,}"#,
                           options: .regularExpression) == nil
    }

    static func hiddenAddonsMark(_ hidden: Set<String>) -> String? {
        guard !hidden.isEmpty else { return nil }
        let text = Data(hidden.sorted().joined(separator: "\n").utf8)
        return SHA256.hash(data: text).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    private static func durable(_ input: Entry) -> Entry {
        var value = input
        value.url = ""
        value.headers = nil
        value.linkSavedAt = nil
        value.sourceRow = nil
        value.approvedPublicFile = nil
        if input.headers?.isEmpty != false, input.debridService == nil, input.debridOrigin == nil,
           input.torrent != true, input.infoHash == nil, let url = URL(string: input.url) {
            if url.isFileURL, (url.host ?? "").isEmpty, url.user == nil, url.password == nil,
               url.query == nil, url.fragment == nil {
                // The downloads index still checks the exact managed copy and its owner on every play.
                value.url = input.url
            } else if input.approvedPublicFile == true, input.debridFileId == nil, input.debridTorrentId == nil,
                      input.fileIdx == nil, input.linkSavedAt == nil, plainMediaFile(url) {
                value.url = input.url
                value.approvedPublicFile = true
            }
        }
        value.title = hint(input.title) ?? hint(input.name) ?? ""
        value.name = hint(input.name) ?? ""
        value.poster = hint(input.poster)
        value.qualityText = hint(input.qualityText)
        value.bingeGroup = hint(input.bingeGroup)
        value.type = hint(input.type) ?? ""
        value.debridService = hint(input.debridService)
        // Never promote an invalid installed-service slot to the standalone, unrestricted nil case.
        if let slot = input.debridOrigin, slot.range(of: #"^vortx\.addonServices\.[a-f0-9]{64}$"#,
                                                  options: .regularExpression) == nil { value.debridOrigin = "" }
        if let hash = input.infoHash, hash.range(of: #"(?i)^[a-f0-9]{40}$"#, options: .regularExpression) == nil {
            value.infoHash = nil
        }
        return value
    }

    /// The profile blob and its one-time, request-free failure marker share this deletion boundary.
    static let keyPrefix = "stremiox.lastStream."
    private static func key(_ profileID: UUID) -> String { keyPrefix + profileID.uuidString }

    /// Decoded once per profile and kept in memory: entry() runs in the Continue
    /// Watching cards' render path, and decoding the JSON dict per card per render
    /// was measurable jank on device.
    private static var cache: [UUID: [String: Entry]] = [:]
    private struct Slot: Hashable {
        let title: String
        let video: String
    }
    private struct CurrentRequest {
        var entry: Entry
        var lastPlayed: Date
        let isCurrent: @MainActor () -> Bool
    }
    private static var currentRequests: [UUID: [Slot: CurrentRequest]] = [:]

    // Leave the latest-per-title format intact for existing readers. Older episodes
    // share that title's purge boundary but never compete for its live request.
    private static var earlier: [UUID: [String: [String: Entry]]] = [:]

    private static func episodeKey(_ title: String, _ profile: UUID) -> String {
        key(profile) + ".episodes." + Data(SHA256.hash(data: Data(title.utf8))).base64EncodedString()
    }

    private static func episodes(_ title: String, _ profile: UUID) -> [String: Entry] {
        if let history = earlier[profile]?[title] { return history }
        var history: [String: Entry] = [:]
        if let data = UserDefaults.standard.data(forKey: episodeKey(title, profile)),
           let entries = try? JSONDecoder().decode([String: SavedEntry].self, from: data) {
            for (id, saved) in entries {
                guard let row = saved.value, row.type == "series", row.videoId == id, hint(id) != nil else { continue }
                history[id] = durable(row)
            }
        }
        earlier[profile, default: [:]][title] = history
        return history
    }

    private static func persist(_ entries: [String: Entry], profileID: UUID) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let clean = try? encoder.encode(entries) else { return }
        let defaults = UserDefaults.standard
        if clean != defaults.data(forKey: key(profileID)) {
            defaults.set(clean, forKey: key(profileID))
        }
    }

    private static func load(_ profileID: UUID) -> [String: Entry] {
        if let cached = cache[profileID] { return cached }
        let defaults = UserDefaults.standard
        let markerKey = key(profileID) + ".undecodable"
        let marker = Data("decode-failure".utf8)
        if let previous = defaults.data(forKey: markerKey), previous != marker {
            defaults.set(marker, forKey: markerKey)
        }
        var dict: [String: Entry] = [:]
        if let data = defaults.data(forKey: key(profileID)) {
            let decoded = try? JSONDecoder().decode([String: SavedEntry].self, from: data)
            for (id, saved) in decoded ?? [:] {
                guard let entry = saved.value, hint(id) != nil, hint(entry.videoId) != nil else { continue }
                dict[id] = durable(entry)
            }
            if decoded?.count != dict.count, defaults.data(forKey: markerKey) == nil {
                defaults.set(marker, forKey: markerKey)
                DiagnosticsLog.log("app", "last stream store did not decode completely")
            }
            // Rewrite legacy fields and raw quarantine data before any subsequent playback or write.
            persist(dict, profileID: profileID)
        }
        cache[profileID] = dict
        return dict
    }

    static func entry(for libraryId: String, videoID: String? = nil, profileID: UUID?, at now: Date = Date()) -> Entry? {
        guard let profileID, let latest = load(profileID)[libraryId] else { return nil }
        let video = videoID ?? latest.videoId
        let slot = Slot(title: libraryId, video: video)
        let saved = video == latest.videoId ? latest : episodes(libraryId, profileID)[video]
        guard let request = currentRequests[profileID]?[slot] else {
            return saved.map { reopened($0, title: libraryId, profileID: profileID, at: now) }
        }
        guard request.isCurrent() else {
            currentRequests[profileID]?[slot] = nil
            SavedLinkVault.save(nil, headers: nil, row: nil, title: libraryId, video: video,
                                presentedAt: request.entry.savedAt, profile: profileID)
            return saved
        }
        let age = now.timeIntervalSince(request.lastPlayed)
        if age < 0 || age >= 20 * 60 {
            currentRequests[profileID]?[slot] = nil
            return saved.map { reopened($0, title: libraryId, profileID: profileID, at: now) }
        }
        return request.entry
    }

    /// The saved record with the row and the address it played, when this device still holds them for that play.
    private static func reopened(_ saved: Entry, title: String, profileID: UUID, at now: Date) -> Entry {
        guard let link = SavedLinkVault.link(title: title, video: saved.videoId, presentedAt: saved.savedAt,
                                             profile: profileID, at: now) else { return saved }
        var entry = saved
        entry.sourceRow = link.row
        if !link.url.isEmpty, saved.url.isEmpty, saved.debridService == nil, saved.torrent != true {
            entry.url = link.url
            entry.headers = link.headers
        }
        return entry
    }

    /// A service link is renewed from its file, a torrent is mounted again and a public file is already in
    /// the readable record. Everything else needs the address itself.
    private static func lastingLink(_ entry: Entry) -> String? {
        guard entry.debridService == nil, entry.debridOrigin == nil, entry.infoHash == nil,
              entry.torrent != true, durable(entry).url.isEmpty, !entry.url.isEmpty else { return nil }
        return entry.url
    }

    /// A long episode can outlast the short resume window. Update only the live,
    /// still-authorized request during settled playback, at most once per minute.
    /// Never change its issue time, persist the address, or revive a discarded request.
    static func notePlayback(libraryId: String, videoId: String, url: URL, profileID: UUID?,
                             at now: Date = Date(), ownsPlayback: () -> Bool) {
        let slot = Slot(title: libraryId, video: videoId)
        guard let profileID, let request = currentRequests[profileID]?[slot],
              now.timeIntervalSince(request.lastPlayed) >= 60,
              !request.entry.canRenew, !request.entry.url.isEmpty,
              request.entry.url == url.absoluteString, ownsPlayback(),
              entry(for: libraryId, videoID: videoId, profileID: profileID, at: now) == request.entry else { return }
        currentRequests[profileID]?[slot]?.lastPlayed = now
    }

    /// First frame can precede the exact installed row. Complete that one receipt
    /// without extending its authority, adding a play or reviving a forgotten URL.
    @discardableResult
    static func completeRelease(_ release: CWPlayedRelease, libraryId: String, videoId: String,
                                profileID: UUID?, url: URL, presentedAt: Date) -> Bool {
        let slot = Slot(title: libraryId, video: videoId)
        guard let profileID, var request = currentRequests[profileID]?[slot],
              request.entry.type == "series", request.entry.savedAt == presentedAt,
              request.entry.url == url.absoluteString, request.entry.playedRelease == nil,
              self.entry(for: libraryId, videoID: videoId, profileID: profileID) == request.entry,
              load(profileID)[libraryId] == durable(request.entry) else { return false }
        request.entry.playedRelease = release
        currentRequests[profileID]?[slot] = request
        var entries = load(profileID)
        entries[libraryId] = durable(request.entry)
        cache[profileID] = entries
        persist(entries, profileID: profileID)
        return true
    }

    static func record(libraryId: String, entry: Entry, profileID: UUID?,
                       resumingInstallation: String? = nil,
                       isCurrent: @escaping @MainActor () -> Bool = { true }) {
        guard let profileID, hint(libraryId) != nil, hint(entry.videoId) != nil else { return }
        var dict = load(profileID)
        var entry = entry
        let prior = self.entry(for: libraryId, videoID: entry.videoId, profileID: profileID)
        // A resumed movie can present before the source list loads. Only the same durable file
        // in this profile and library slot can supply missing proof. Recheck both transports.
        if entry.approvedPublicFile == nil, let prior, prior.approvedPublicFile == true,
           prior.savedAt <= entry.savedAt, prior.videoId == entry.videoId, prior.type == entry.type,
           prior.title == entry.title, prior.name == entry.name, prior.season == entry.season,
           prior.episode == entry.episode, prior.url == entry.url, durable(prior).approvedPublicFile == true {
            var candidate = entry
            candidate.approvedPublicFile = true
            entry.approvedPublicFile = durable(candidate).approvedPublicFile
        }
        // A link-only resume can reach first frame before its source list reloads.
        // Preserve the last verified identity only for that exact file and episode.
        if let resumingInstallation, let prior, let previous = prior.playedRelease,
           prior.releaseInstallation == resumingInstallation,
           entry.videoId == prior.videoId, entry.type == prior.type, entry.season == prior.season,
           entry.episode == prior.episode, entry.savedAt >= prior.savedAt {
            let sameLink = !entry.url.isEmpty && entry.url == prior.url &&
                (entry.playedRelease.map(previous.confirms) ?? true)
            let sameRenewal = entry.canRenew && entry.infoHash == prior.infoHash && entry.fileIdx == prior.fileIdx
                && entry.debridService == prior.debridService && entry.debridOrigin == prior.debridOrigin
                && entry.debridFileId != nil && entry.debridFileId == prior.debridFileId
            if sameLink || sameRenewal {
                entry.playedRelease = previous
                entry.sourceRow = entry.sourceRow ?? prior.sourceRow
            }
        }
        if let previous = dict[libraryId], previous.type == "series", previous.videoId != entry.videoId {
            var history = episodes(libraryId, profileID)
            history[previous.videoId] = previous
            history[entry.videoId] = nil
            earlier[profileID, default: [:]][libraryId] = history
            if let data = try? JSONEncoder().encode(history) {
                UserDefaults.standard.set(data, forKey: episodeKey(libraryId, profileID))
            }
        }
        dict[libraryId] = durable(entry)
        let slot = Slot(title: libraryId, video: entry.videoId)
        currentRequests[profileID, default: [:]][slot] = CurrentRequest(
            entry: entry, lastPlayed: entry.linkSavedAt ?? entry.savedAt, isCurrent: isCurrent)
        // Bound live requests, never evict the release of an older CW title.
        if let requests = currentRequests[profileID], requests.count > 60 {
            for (id, _) in requests.sorted(by: { $0.value.lastPlayed > $1.value.lastPlayed }).dropFirst(50) {
                currentRequests[profileID]?[id] = nil
            }
        }
        cache[profileID] = dict
        persist(dict, profileID: profileID)
        SavedLinkVault.save(lastingLink(entry), headers: entry.headers, row: entry.sourceRow, title: libraryId,
                            video: entry.videoId, presentedAt: entry.savedAt, profile: profileID)
    }

    static func forget(_ ids: [String], profileID: UUID?) {
        guard let profileID, !ids.isEmpty else { return }
        var dict = load(profileID)
        let prior = dict.count
        let titles = Set(ids)
        currentRequests[profileID] = currentRequests[profileID]?.filter { !titles.contains($0.key.title) }
        for id in titles {
            earlier[profileID]?[id] = nil
            UserDefaults.standard.removeObject(forKey: episodeKey(id, profileID))
            dict[id] = nil
        }
        SavedLinkVault.forget(titles: titles, profile: profileID)
        guard dict.count != prior else { return }
        cache[profileID] = dict
        persist(dict, profileID: profileID)
    }

    /// Account transitions and profile deletion also retire any in-memory requests.
    static func invalidateCache() {
        currentRequests.removeAll()
        earlier.removeAll()
        cache.removeAll()
        SavedLinkVault.invalidateCache()
    }

    private static var loggedResume: Set<String> = []
    /// Trace one Continue-Watching direct-resume decision per (title, outcome) per launch into the
    /// on-device diagnostics file. CW falling back to the slow re-resolve path (the user-visible
    /// "source failed, retry" sequence) is any non-"hit" outcome here; the line names which link in the
    /// record -> persist -> relaunch -> read chain broke. A "noEntry" miss also dumps the store
    /// inventory (count + first keys) so an item.id / profileID key mismatch is visible at a glance.
    /// Deduped because tvOS computes directResume in the card render path (per card, per render),
    /// which would otherwise flood the 512KB log and rotate the useful lines away.
    static func logResume(_ outcome: String, libraryId: String, profileID: UUID?) {
        // The other diagnostics can contain raw episode IDs after the colon.
        let reasons: Set<String> = ["upNext:noPick", "upNext:series", "upNext:episodeMoved", "upNext:badURL",
                                    "upNext:torrentDisabled", "upNext:stickyChanged", "upNext:kids",
                                    "upNext:stale", "upNext:unverified", "upNext:refresh"]
        let outcome = reasons.contains(outcome) ? outcome : String(outcome.prefix { $0.isLetter })
        guard loggedResume.insert("\(outcome):\(libraryId)").inserted else { return }
        var detail = ""
        if outcome == "noEntry", let profileID {
            let dict = load(profileID)
            // Membership probe, not a fixed lexicographic head (which never contained the MISSED id, so it
            // could not show a key mismatch). `present` says whether the exact missed key is in the store at
            // all (a true here with a "noEntry" outcome means the caller's lookup key differs from this one).
            // When absent, `variant` says whether a case-only or same-base-id (the part before the first ':')
            // key IS present, which is the id-format / legacy-key mismatch this miss is usually caused by.
            let present = dict[libraryId] != nil
            var variant = "none"
            if !present {
                let lower = libraryId.lowercased()
                let base = libraryId.split(separator: ":").first.map(String.init) ?? libraryId
                if dict.keys.contains(where: { $0.lowercased() == lower }) {
                    variant = "case"
                } else if dict.keys.contains(where: { ($0.split(separator: ":").first.map(String.init) ?? $0) == base }) {
                    variant = "base"
                }
            }
            detail = " present=\(present) variant=\(variant) count=\(dict.count)"
        }
        let pid = profileID.map { String($0.uuidString.prefix(8)) } ?? "nil"
        DiagnosticsLog.log("cw-resume", "\(outcome) id=\(VXProbeRedaction.identityToken(libraryId)) profile=\(pid)\(detail)")
    }
}
