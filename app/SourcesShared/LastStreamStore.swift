import Foundation

/// Per-profile release hints and a short, process-only window for exact continuation.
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

    private static func durable(_ input: Entry) -> Entry {
        var value = input
        value.url = ""
        value.headers = nil
        value.linkSavedAt = nil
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
    private static var currentRequests: [UUID: [String: @MainActor () -> Bool]] = [:]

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

    static func entry(for libraryId: String, profileID: UUID?) -> Entry? {
        guard let profileID, let entry = load(profileID)[libraryId] else { return nil }
        guard let isCurrent = currentRequests[profileID]?[libraryId] else { return entry }
        let age = Date().timeIntervalSince(entry.linkSavedAt ?? entry.savedAt)
        if age < 0 || age >= 20 * 60 || !isCurrent() {
            currentRequests[profileID]?[libraryId] = nil
            let checked = durable(entry)
            cache[profileID]?[libraryId] = checked
            return checked
        }
        return entry
    }

    static func record(libraryId: String, entry: Entry, profileID: UUID?,
                       isCurrent: @escaping @MainActor () -> Bool = { true }) {
        guard let profileID, hint(libraryId) != nil, hint(entry.videoId) != nil else { return }
        var dict = load(profileID)
        var entry = entry
        // A resumed movie can present before the source list loads. Only the same durable file
        // in this profile and library slot can supply missing proof. Recheck both transports.
        if entry.approvedPublicFile == nil, let prior = dict[libraryId], prior.approvedPublicFile == true,
           prior.savedAt <= entry.savedAt, prior.videoId == entry.videoId, prior.type == entry.type,
           prior.title == entry.title, prior.name == entry.name, prior.season == entry.season,
           prior.episode == entry.episode, prior.url == entry.url, durable(prior).approvedPublicFile == true {
            var candidate = entry
            candidate.approvedPublicFile = true
            entry.approvedPublicFile = durable(candidate).approvedPublicFile
        }
        dict[libraryId] = entry
        if dict.count > 60 {   // cap per profile, oldest out
            dict = Dictionary(uniqueKeysWithValues:
                dict.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(50).map { ($0.key, $0.value) })
        }
        currentRequests[profileID, default: [:]][libraryId] = isCurrent
        currentRequests[profileID] = currentRequests[profileID]?.filter { dict[$0.key] != nil }
        cache[profileID] = dict
        persist(dict.mapValues(durable), profileID: profileID)
    }

    /// Account transitions and profile deletion also retire any in-memory requests.
    static func invalidateCache() {
        currentRequests.removeAll()
        cache.removeAll()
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
        let outcome = String(outcome.prefix { $0.isLetter })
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
