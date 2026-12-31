import Foundation

/// Keep the press bound to the history row, independent of any locally remembered transport.
struct AppleCWCard: Hashable {
    let id: String
    let type: String
    let videoID: String?
    let seconds: Double?
    let upNext: Bool

    struct Target: Equatable {
        let id: String
        let seconds: Double?
        let episode: AppleCWSeriesEpisode?
    }

    /// Both remembered labels use the ranking scale. A measured height is already in lines.
    static func minimumHeight(savedRank: Int?, chosenRank: Int?, measuredHeight: Int?) -> Int {
        func lines(_ rank: Int?) -> Int { rank == 4000 ? 2160 : (rank ?? 0) }
        return max(lines(savedRank), lines(chosenRank), measuredHeight ?? 0)
    }

    /// Check a known expiry again at presentation. A provider may issue a short-lived
    /// link even while the local request is still in its retention window.
    static func permitsPlaybackURL(_ url: URL, now: Date = Date()) -> Bool {
        EpisodePlaybackIdentity.DeliveryQuery.permitsPlaybackURL(url, now: now)
    }

    static func isMovieVideo(_ video: String, season: Int?, episode: Int?) -> Bool {
        season == nil && episode == nil && !video.isEmpty
            && !EpisodePlaybackIdentity.isEpisodicContext(type: "movie", season: nil, episode: nil, videoID: video)
    }

    static func isMovieLabel(_ text: String?) -> Bool {
        text?.range(of: #"(?i)(?<![a-z0-9])(?:s[0-9]{1,4}[ ._-]*e[0-9]{1,4}|[0-9]{1,2}x[0-9]{2,3})(?![0-9])"#,
                    options: .regularExpression) == nil
    }

    /// Inspect only declared coordinates and member names. Never use provider tokens as file evidence.
    static func permitsMediaLocation(_ url: URL?, season: Int?, episode: Int?, filename: String? = nil) -> Bool {
        guard let url else { return true }
        guard let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              EpisodePlaybackIdentity.DeliveryQuery(parts.queryItems ?? []).matches(season: season, episode: episode),
              permitsMedia(withoutCodes(parts.percentEncodedPath), season: season, episode: episode, filename: filename)
        else { return false }
        for field in parts.queryItems ?? [] where ["filename", "file", "path", "name"].contains(field.name.lowercased()) {
            let value = (field.value?.replacingOccurrences(of: "+", with: " ")).map(withoutCodes)
            guard permitsMedia(value, season: season, episode: episode, filename: filename) else { return false }
        }
        return true
    }

    /// An encrypted or signed part of an address spells "2x04" or "S1E7" by chance, more often the longer it is.
    /// Its letters and digits keep changing kind, which those of a readable name rarely do. Blank such a part, but
    /// leave every episode label that stands on its own, or is a complete S02E04, with the separators around it.
    /// A season without an episode, such as "_S3_", names nothing there.
    static func withoutCodes(_ path: String) -> String {
        func kind(_ byte: UInt8) -> Int {
            switch byte {
            case 65...90: 1
            case 97...122: 2
            case 48...57: 3
            default: 0
            }
        }
        func isCode(_ run: Substring) -> Bool {
            let kinds = run.utf8.map(kind)
            let changes = zip(kinds, kinds.dropFirst()).filter { before, after in
                before != after && before != 0 && after != 0 && !(before == 1 && after == 2)
            }.count
            return kinds.count >= 20 && changes * 100 >= (kinds.count - 1) * 28
        }
        func replacing(_ text: Substring, _ pattern: String, with change: (Substring) -> String) -> String {
            var result = "", rest = text
            while let match = rest.range(of: pattern, options: .regularExpression) {
                result += rest[..<match.lowerBound] + change(rest[match])
                rest = rest[match.upperBound...]
            }
            return result + rest
        }
        let label = "(?i)^(?:(?:s[0-9]{1,4})?(?:e[0-9]{1,4})*|[0-9]{1,4}(?:x[0-9]{1,4})?|(?:season|episode|ep)[0-9]{0,4})$"
        let episodeNext = "(?i)^[_+/=-]+e(?:p(?:isode)?)?[_+/=-]*[0-9]{1,4}(?![a-z0-9])"
        // Decode each part on its own. An escaped slash belongs to the code, not to the address.
        return path.split(separator: "/", omittingEmptySubsequences: false).map { part -> String in
            let text = part.removingPercentEncoding ?? String(part)
            guard text.utf8.count >= 20 else { return text }
            return replacing(text[...], "[A-Za-z0-9_+/=-]{20,}") { run in
                guard isCode(run) else { return String(run) }
                return replacing(run, "[A-Za-z0-9]+") { piece in
                    if piece.range(of: "(?i)^s[0-9]{1,4}$", options: .regularExpression) != nil,
                       run[piece.endIndex...].range(of: episodeNext, options: .regularExpression) == nil { return "q" }
                    if piece.range(of: label, options: .regularExpression) != nil { return String(piece) }
                    // "q" stands for the unreadable rest. It cannot complete a label or join two numbers.
                    var kept = "q"
                    _ = replacing(piece, "(?i)s[0-9]{2}(?:e[0-9]{2,3})+") { kept += " \($0) q"; return "" }
                    return kept
                }
            }
        }.joined(separator: "/")
    }

    /// Direct rows can carry explicit contradictions in a parent folder or a file
    /// name. Reuse the provider member checks without requiring a labelled path.
    static func permitsMedia(_ value: String?, season: Int?, episode: Int?, filename: String? = nil) -> Bool {
        guard let value else { return true }
        let path = value.removingPercentEncoding ?? value
        let file = DebridFile(id: 0, name: path, shortName: "", size: 0, mimetype: nil)
        guard !file.isSample,
              path.range(of: #"(?i)\.(?:torrent|nzb|rar|zip|7z|tar|tgz)\s*$"#, options: .regularExpression) == nil,
              path.range(of: #"(?i)(?:^|[\\/._ -])trailers?(?:[ ._-]*(?:[0-9]+p?|official))?(?:\.[a-z0-9]{2,5})?(?=$|[\\/])"#,
                         options: .regularExpression) == nil else { return false }
        guard let season, let episode else { return isMovieLabel(path) }
        // "Example S01 EP01-08/Example.S01E02.mkv" holds the episode. Its folder names the pack, so the file decides.
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let labels = (parts.dropLast().map {
            DebridFile.packCovers(String($0), season: season, episode: episode) ? "" : $0
        } + parts.suffix(1)).joined(separator: "/")
        // The number after "The.Last.Episode" can be a picture height.
        // A bare "Episode 1080" still identifies the episode.
        let resolution = #"(?:(?:144|240|360|480|540|576|720|768|1080|1440|2160|4320)[pi]|[48]k)(?![a-z0-9])"#
        if let field = labels.range(of: #"(?i)(?:^|[\\/._ -])ep(?:isode)?[ ._-]*(?!\#(resolution))[0-9]{1,4}(?![0-9])"#,
                                    options: .regularExpression),
           Int(labels[field].filter(\.isNumber)) != episode { return false }
        // "Example.S01.E03" and "S01/E03.mkv" name one episode too. A range is judged with the other labels.
        let split = #"(?i)(?:^|[^a-z0-9])s(?:eason)?[ ._-]*[0-9]{1,4}(?:[ ._-]{1,3}|[\\/](?=[^\\/]*$))e(?:p(?:isode)?)?[ ._-]*[0-9]{1,4}(?:v[0-9])?(?![a-z0-9])(?![ ._]*[-\u2013&+][ ._]*e?[0-9]{1,3}(?![a-z0-9]))"#
        var rest = labels[...]
        while let label = rest.range(of: split, options: .regularExpression) {
            let numbers = rest[label].split { !$0.isNumber }.compactMap { Int($0) }
            guard numbers.starts(with: [season, episode]) else { return false }
            rest = rest[label.upperBound...]
        }
        let expected = DebridEpisode(season: season, episode: episode, sourceFilename: filename)
        return DebridResolve.episodeMatches(file, episode: expected, directRow: true)
    }

    private func agrees(_ video: String, season: Int?, episode: Int?) -> Bool {
        guard !id.isEmpty, !video.isEmpty, video != id,
              let season, season >= 0, let episode, episode > 0 else { return false }
        // Inventory can supply opaque episode keys. A structured key cannot contradict its owner.
        let parts = video.split(separator: ":", omittingEmptySubsequences: false)
        if parts.count >= 3, let s = Int(parts[parts.count - 2]), let e = Int(parts[parts.count - 1]),
           !(video.hasPrefix("kitsu:") && parts.count == 3) {
            let head = parts.dropLast(2).joined(separator: ":")
            guard s == season, e == episode else { return false }
            if head == id { return true }
            // Different catalogue namespaces can only be joined by the selected metadata.
            let sameProvider = parts.first == id.split(separator: ":").first
                || (video.hasPrefix("tt") && id.hasPrefix("tt"))
            if sameProvider || !id.contains(":") && !video.hasPrefix("tt") { return false }
        }
        if video.hasPrefix("tt") || video.hasPrefix("tmdb:") || video.hasPrefix("kitsu:") {
            let prefix = video.hasPrefix("tt") ? 1 : 2
            let head = parts.prefix(prefix).joined(separator: ":")
            if id.split(separator: ":").first == parts.first || (video.hasPrefix("tt") && id.hasPrefix("tt")) {
                guard head == id else { return false }
            }
            if video.hasPrefix("kitsu:"), parts.count == 3 { return Int(parts[2]) == episode }
            return parts.count == prefix + 2 && Int(parts[prefix]) == season && Int(parts[prefix + 1]) == episode
        }
        return true
    }

    func matches(type storedType: String, videoID storedID: String, season: Int?, episode: Int?) -> Bool {
        guard !upNext, !id.isEmpty, storedType == type, let seconds, seconds.isFinite, seconds >= 0 else { return false }
        if type == "series" {
            return videoID == storedID && agrees(storedID, season: season, episode: episode)
        }
        guard type == "movie", storedID == (videoID ?? id),
              Self.isMovieVideo(storedID, season: season, episode: episode) else { return false }
        return storedID == id || (!storedID.hasPrefix("tt") && !storedID.hasPrefix("tmdb:"))
    }

    /// For Up next, walk the ordered inventory one verified step at a time. A gap, an
    /// unreleased episode or a missing successor cannot authorize replaying the finished one.
    func target(in rows: [AppleCWSeriesEpisode], unavailable: Set<String> = [], watched: Set<String> = []) -> Target? {
        guard !id.isEmpty, let seconds, seconds.isFinite, seconds >= 0 else { return nil }
        if type == "movie" {
            guard !upNext, videoID == nil || videoID == id,
                  Self.isMovieVideo(id, season: nil, episode: nil) else { return nil }
            return Target(id: id, seconds: seconds, episode: nil)
        }
        guard type == "series", let videoID,
              let inventory = AppleCWSeriesInventory(raw: rows, authority: .launch),
              let index = inventory.index(of: videoID) else { return nil }
        let previous = inventory.ordered[index]
        guard agrees(previous.id, season: previous.season, episode: previous.episode),
              !unavailable.contains(previous.id) else { return nil }
        if !upNext && !(seconds == 0 && watched.contains(videoID)) {
            guard rows.filter({ $0.season == previous.season && $0.episode == previous.episode }).count == 1 else { return nil }
            return Target(id: previous.id, seconds: seconds, episode: previous)
        }
        let ordered = inventory.ordered.map { (id: $0.id, season: Optional($0.season), episode: Optional($0.episode)) }
        for i in inventory.ordered.indices.dropFirst(index + 1) {
            let next = inventory.ordered[i]
            guard agrees(next.id, season: next.season, episode: next.episode),
                  !unavailable.contains(next.id),
                  WatchedRelease.isSuccessor(next.id, after: ordered[i - 1].id, in: ordered) else { return nil }
            if !watched.contains(next.id) { return Target(id: next.id, seconds: nil, episode: next) }
        }
        return nil
    }
}

/// Coalesce a repeated Play press only while that same owner and row still own
/// the live request. A cancelled request or a newer progress value can retry.
struct AppleCWPendingPlay<Owner: Equatable> {
    let requestID: UUID
    let card: AppleCWCard
    let owner: Owner

    func matches(_ active: UUID?, card: AppleCWCard, owner: Owner) -> Bool {
        active == requestID && self.card == card && self.owner == owner
    }
}
