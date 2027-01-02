import Foundation

/// A ranked link can be retained for the playback decision. A URL, provider label
/// or positive hash lookup does not prove the destination is safe to contact.
struct EpisodePreparationSelection: Sendable {
    let url: URL
    let speculativeURL: URL?

    init?(_ stream: CoreStream) {
        // Check raw hints. isTorrent and isUsenet both hide mixed URL rows.
        guard stream.infoHash == nil, stream.fileIdx == nil, stream.sources == nil,
              stream.nzbUrl == nil, stream.nzbUrls == nil, stream.servers == nil,
              stream.fileMustInclude == nil, stream.ytId == nil, stream.externalUrl == nil,
              !stream.isCommunityJavaScriptProvider,
              let raw = stream.url, let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return nil }
        self.url = url
        // Every field in CoreStream can come from add-on JSON. No current
        // producer supplies an independent owner-bound, redirect-free grant.
        // Downloaded playback has a separate verified local-file path.
        speculativeURL = nil
    }
}

// MARK: - Watched release

/// Resolve a legacy display name against the complete installation inventory, never just the rows
/// which happened to answer. A known installation can survive a rename, never a configuration change.
struct WatchedRelease: Sendable {
    let profile: String
    let installation: String
    let addon: String
    let release: String
    let language: String
    private let seriesTitle: String?
    private let episodeTitle: String?

    private func audioText(_ row: CoreStream) -> StreamRanking.EpisodeAudioText? {
        .init(row, series: seriesTitle, episode: episodeTitle)
    }

    var confirmedLanguage: String? { language == "und" ? nil : language }
    fileprivate var observedAudio: String { TrackLanguage(language)?.base ?? "und" }
    let floor: Int
    private let grade: StreamRanking.SourceGrade?
    private let teamKey: String?
    private let numberedFileKey: String?
    private let installedInstant: Bool
    private let installedPeer: Bool
    private let sameAddonName: Bool
    private let groupAudioMismatch: Bool
    /// The mounted link has no group and no file name that tells its release. Nothing about the release can be compared, so only the watched
    /// add-on's own answer for the wanted episode can go on from it.
    let knowsOnlyAnswers: Bool

    init?(installed: [(base: String, name: String)], profile: String, installation: String?, addon: String?,
          release: String?, language: String?, resolution: Int?, measured: Int?, instant: Bool?,
          sourceGrade: String? = nil, releaseTeamKey: String? = nil, numberedFileKey: String? = nil,
          allowMissingAudio: Bool = false, watching current: CoreStream? = nil, mounted: CoreStream? = nil,
          seriesTitle: String? = nil, episodeTitle: String? = nil) {
        let known = language.flatMap { TrackLanguage($0) == nil ? nil : $0 }
        let release = Self.group(release)
        let identified = !release.isEmpty || (releaseTeamKey?.isEmpty == false
            && sourceGrade.flatMap(StreamRanking.SourceGrade.init(rawValue:)) != nil)
        guard identified || (current ?? mounted).map(Self.givesNoRelease) == true,
              !release.isEmpty || (allowMissingAudio && instant == true && installation != nil),
              let addon, !addon.isEmpty, instant != nil,
              let measured, measured > 0 else { return nil }
        if known == nil {
            guard allowMissingAudio, installation != nil else { return nil }
            if instant == false {
                guard let current, current.behaviorHints?.bingeGroup == release,
                      Self.peerMediaURL(current) != nil else { return nil }
            }
        }
        let matches = installed.compactMap { source -> (String, String)? in
            guard let token = PlaybackInstallation.token(for: source.base, profile: profile) else { return nil }
            if let installation {
                guard token == installation else { return nil }
            } else if source.name.caseInsensitiveCompare(addon) != .orderedSame { return nil }
            return (token, source.name)
        }
        guard matches.count == 1, let match = matches.first else { return nil }
        let label = resolution == 4000 ? 2160 : resolution ?? 0
        let floor = max(label, measured)
        self.profile = profile
        self.installation = match.0
        self.addon = match.1
        self.release = release
        self.language = known ?? "und"
        knowsOnlyAnswers = !identified
        groupAudioMismatch = Self.groupNamesOtherAudio(release, language: known)
        self.seriesTitle = seriesTitle
        self.episodeTitle = episodeTitle
        self.floor = floor
        self.grade = sourceGrade.flatMap(StreamRanking.SourceGrade.init(rawValue:))
        self.teamKey = releaseTeamKey
        self.numberedFileKey = numberedFileKey
        installedInstant = instant == true && installation != nil
        installedPeer = instant == false && installation != nil
        sameAddonName = match.1.caseInsensitiveCompare(addon) == .orderedSame
    }

    // A missing group is never an identity. Only the player with the watched
    // file can ask the same installation to prove the next numbered member.
    private static func group(_ raw: String?) -> String {
        guard let raw, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return "" }
        return raw
    }

    private static func givesNoRelease(_ row: CoreStream) -> Bool {
        guard group(row.behaviorHints?.bingeGroup).isEmpty, EpisodePreparationSelection(row) != nil else { return false }
        let file = memberLeaf(row) == nil ? nil : StreamRanking.episodeFile(row)
        return file?.teamKey == nil || file?.grade == nil
    }

    func ownsCurrent(_ current: CoreStream) -> Bool {
        guard release == Self.group(current.behaviorHints?.bingeGroup) else { return false }
        if !release.isEmpty { return true }
        if knowsOnlyAnswers { return installedInstant && sameAddonName && Self.givesNoRelease(current) }
        let file = StreamRanking.episodeFile(current)
        return installedInstant && sameAddonName && teamKey != nil && file.teamKey == teamKey &&
            grade != nil && file.grade == grade && (file.height ?? 0) >= floor &&
            !current.isTorrent && EpisodePreparationSelection(current) != nil
    }

    func requiresFileProof(_ row: CoreStream) -> Bool {
        release.isEmpty || Self.group(row.behaviorHints?.bingeGroup).isEmpty
    }

    /// Preparation, fresh replies and alternate openings use the same language
    /// that played. Without one, all of the viewer's own filters still apply.
    @MainActor fileprivate func passesPlaybackFilters(_ row: CoreStream, cachedHashes: Set<String> = []) -> Bool {
        func permits() -> Bool {
            StreamRanking.passesUserFilters(row, debridCachedHashes: cachedHashes, episodeTitle: episodeTitle)
        }
        guard let language = confirmedLanguage else { return permits() }
        return TrackPreferences.$audioLanguagesOverride.withValue([language], operation: permits)
    }

    fileprivate func keepsWatchedAudio(_ row: CoreStream) -> Bool {
        guard let language = confirmedLanguage else { return true }
        let text = audioText(row)
        return StreamRanking.episodeAudioPriority(row, desired: language, text: text) >= 0 &&
            !StreamRanking.continuityLanguageMismatch(row, desired: language, text: text)
    }

    /// Only a playable file of the watched team can pass `provesFiles`.
    fileprivate func offersFile(_ row: CoreStream) -> Bool {
        guard requiresFileProof(row), !row.isTorrent, row.playableURL != nil, let teamKey, let name = Self.memberLeaf(row) else { return false }
        let file = StreamRanking.episodeFile(row, basename: name)
        return file.teamKey == teamKey && (file.height ?? 0) >= floor
    }

    private func provesFiles(_ row: CoreStream, watching current: CoreStream, title: String, fileProxy: Bool) -> Bool {
        guard let teamKey, let grade, let name = Self.memberLeaf(row), let last = Self.memberLeaf(current),
              let old = current.playableURL, let url = row.playableURL, Self.mediaPath(old) != Self.mediaPath(url),
              !row.isTorrent, !current.isTorrent, name != last, !title.isEmpty else { return false }
        // The file that plays now was admitted before. Its link may have run out since.
        for (source, leaf, now) in [(current, last, Date.distantPast), (row, name, Date())] {
            let file = StreamRanking.episodeFile(source, basename: leaf)
            guard StreamRanking.numberedTitle(leaf) != nil,
                  StreamRanking.perFileSeries(source, title: title, required: true),
                  file.teamKey == teamKey, let height = file.height, height >= floor,
                  let actual = StreamRanking.sourceGrade(leaf), actual.bonus >= grade.bonus,
                  let direct = EpisodePreparationSelection(source)?.url, direct.scheme == "https",
                  let owner = direct.host, SourceIndexContract.isPublicPooledHost(owner),
                  direct.port == nil || direct.port == 443,
                  fileProxy || !direct.pathComponents.contains(where: { ["redirect", "resolve", "unrestrict", "proxy"].contains($0.lowercased()) }),
                  fileProxy || Self.playbackRoute(direct)?.last?.lowercased() == "playback" || Self.admitsDirectURL(direct, now: now),
                  StreamRanking.perFileURLLabel(source)?.lowercased() == leaf else { return false }
        }
        return true
    }

    private func admits(file: StreamRanking.EpisodeFile, multiple: Bool = false, advancing: Bool = true,
                        allowWebRip: Bool = false) -> Bool {
        if advancing, let numberedFileKey, numberedFileKey == file.numberedFileKey { return false }
        // Missing tags are inconclusive. They cannot break a tie inside a broad release group.
        if multiple && ((grade != nil && file.grade == nil) || (teamKey != nil && file.teamKey == nil)) { return false }
        if let height = file.height, height < floor { return false }
        if let grade, let next = file.grade, next.bonus < grade.bonus,
           !(allowWebRip && grade == .webDL && next == .webRip) { return false }
        if let teamKey, let next = file.teamKey, next != teamKey { return false }
        return true
    }

    /// Only metadata may name the successor. Never infer one from the last completed history row.
    static func isSuccessor(_ target: String, after current: String?,
                            in ordered: [(id: String, season: Int?, episode: Int?)],
                            releaseDate: Date? = nil, now: Date = Date()) -> Bool {
        if let releaseDate, releaseDate > now { return false }
        guard let current, !current.isEmpty, !target.isEmpty, target != current,
              let index = ordered.firstIndex(where: { $0.id == current }), index + 1 < ordered.count,
              ordered[index + 1].id == target,
              let start = EpisodePlaybackIdentity.provenEpisodeNumbers(
                season: ordered[index].season, episode: ordered[index].episode),
              let next = EpisodePlaybackIdentity.provenEpisodeNumbers(
                season: ordered[index + 1].season, episode: ordered[index + 1].episode) else { return false }
        for (i, item) in ordered.enumerated() where i != index && i != index + 1 {
            if item.id == current || item.id == target
                || (item.season == start.season && item.episode == start.episode)
                || (item.season == next.season && item.episode == next.episode) { return false }
        }
        if start.season == next.season { return next.episode - 1 == start.episode }
        return next.season - 1 == start.season && next.episode == 1
    }

    // A provider may put the filename after a playback request. A GET on
    // that route can start work even when the path ends in a media extension.
    private static func playbackRoute(_ url: URL) -> ArraySlice<String>? {
        let path = url.pathComponents
        for index in path.indices.dropFirst() {
            switch (path[index - 1].lowercased(), path[index].lowercased()) {
            case ("debrid", "playback"), ("engine", "stream"): return path[...index]
            default: continue
            }
        }
        return nil
    }

    /// Only a media path can automatically replace playback. Expiring or redirect-shaped rows with
    /// unknown lifetime remain available for an explicit choice in the full source list.
    static func admitsDirectURL(_ url: URL, now: Date = Date(), signedQueryOnly: Bool = false) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil,
              playbackRoute(url) == nil, !url.pathComponents.contains(where: { $0.lowercased() == "proxy" }),
              ["mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd"].contains(url.pathExtension.lowercased()),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        var hasSignature = false
        var hasExpiry = false
        let fields = components.queryItems ?? []
        let coordinates = EpisodePlaybackIdentity.DeliveryQuery(fields)
        if case .invalid = coordinates { return false }
        for item in fields {
            switch item.name.lowercased() {
            case "expires", "expire", "expiry", "exp", "e":
                if coordinates.isEpisodeField(item) { continue }
                guard let value = item.value, let expiry = Int64(value), expiry > 0,
                      TimeInterval(expiry > 10_000_000_000 ? expiry / 1000 : expiry) > now.timeIntervalSince1970 else { return false }
                hasExpiry = true
            case "token", "sig", "signature", "auth", "auth_key", "hdnea", "hdnts", "policy":
                hasSignature = true
            case "url", "redirect", "target", "x-amz-expires", "x-goog-expires": return false
            default: if signedQueryOnly { return false }
            }
        }
        return !hasSignature || hasExpiry
    }

    func admits(_ stream: CoreStream, cachedHashes: Set<String> = [], directOnly: Bool = false) -> Bool {
        rejection(stream, cachedHashes: cachedHashes, directOnly: directOnly) == nil
            && admits(file: StreamRanking.episodeFile(stream))
    }

    private enum Rejection: String, CaseIterable {
        case duplicate, release, resolution, foreignAudio, unprovenAudio, torrent, cache, link, episode, file
    }

    // A file-specific group may rotate only its final 40-digit identifier.
    // Preserve the complete namespace, including any configured service.
    private static func perFileNamespace(_ token: String?) -> Substring? {
        guard let token, token.utf8.count <= 512, let separator = token.lastIndex(of: "|") else { return nil }
        let hash = token[token.index(after: separator)...]
        let namespace = token[..<separator]
        guard hash.utf8.count == 40, hash.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              !namespace.isEmpty, namespace.split(separator: "|", omittingEmptySubsequences: false).allSatisfy({ field in
                  !field.isEmpty && field.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 }
              }) else { return nil }
        return namespace
    }

    // A public HTTP address can still be a request to start a peer transfer.
    // Keep ordinary delivery signatures and resolver paths separate from a
    // torrent locator paired with an index.
    private static func requestsPeer(_ url: URL) -> Bool {
        func isHash(_ value: String) -> Bool { value.utf8.count == 40 && value.allSatisfy(\.isHexDigit) }
        let path = url.pathComponents
        if path.count >= 2, isHash(path[path.count - 2]), Int(url.lastPathComponent) != nil { return true }
        let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return fields.contains { field in
            guard let value = field.value else { return false }
            return value.lowercased().hasPrefix("magnet:") ||
                (["link", "hash", "infohash", "info_hash", "torrent", "magnet"].contains(field.name.lowercased()) && isHash(value))
        }
    }

    private static func permitsEpisodeAsset(_ row: CoreStream) -> Bool {
        guard !row.isYouTubeTrailer else { return false }
        // The add-on heading can identify a peer offer. A team suffix (-P2P)
        // or a line describing a cached file does not change its transport.
        let offer = row.name?.lowercased() ?? ""
        if offer.range(of: #"(?<![a-z0-9])(?:p2p|peer[ ._-]*to[ ._-]*peer)(?![a-z0-9])"#,
                       options: .regularExpression) != nil { return false }
        if let description = row.description, description.range(
            of: #"(?im)^\h*(?:(?:source|type|transport)\h*[:=]\h*)?[\[(]?(?:p2p|peer[ ._-]*to[ ._-]*peer)[\])]?\h*(?:$|[|·,•]|[0-9]+\h+(?:[0-9]|seeds?|seeders?|peers?))"#,
            options: .regularExpression) != nil { return false }
        if let direct = row.url.flatMap(URL.init(string:)), requestsPeer(direct) { return false }
        let trailer = #"(?<![a-z0-9])trailers?(?![a-z0-9])"#
        let tags = StreamRanking.perFileTags(row)
        guard tags.contains("trailer"), tags.range(of: trailer, options: .regularExpression) != nil else { return true }
        guard let leaf = memberLeaf(row) else { return false }
        let suffix = StreamRanking.perFileTags(leaf)
        guard suffix != leaf else { return false }
        if suffix.range(of: trailer, options: .regularExpression) != nil {
            // A real episode titled "The Trailer" still needs a full-size,
            // matching media file. Never use a bare trailer or clip as proof.
            return suffix.range(of: #"^[ ._-]+the[ ._-]+trailer[ ._-]+"#, options: .regularExpression) != nil &&
                (row.behaviorHints?.videoSize ?? 0) > 128 * 1024 * 1024 &&
                row.playableURL?.lastPathComponent.lowercased() == leaf
        }
        // "Trailer Park Boys" can be repeated in a season or pack heading.
        return leaf.contains("trailer") && offer.range(of: trailer, options: .regularExpression) == nil
    }

    private func rejection(_ stream: CoreStream, cachedHashes: Set<String>, directOnly: Bool,
                           perFile: Bool = false, checkingMember: @autoclosure () -> Bool = false) -> Rejection? {
        let group = stream.behaviorHints?.bingeGroup
        if perFile {
            guard let source = Self.perFileNamespace(release), source == Self.perFileNamespace(group) else { return .release }
            // A different grade is a different edition when a token changes per file.
            if let grade, StreamRanking.episodeFile(stream).grade != grade { return .file }
        } else if release.isEmpty || group != release { return .release }
        guard Self.permitsEpisodeAsset(stream) else { return .file }
        // Most rows belong to other releases. Compare filenames only for the survivors.
        let checkingMember = checkingMember()
        let signature = StreamRanking.signature(stream)
        if let rank = StreamRanking.knownResolution(signature) {
            guard (rank == 4000 ? 2160 : rank) >= floor else { return .resolution }
        } else if !checkingMember { return .resolution }
        // Rank the final owned, same-team reply by audio after checking delivery.
        let rankAudioLater = perFile && checkingMember && !SourcePreferences.reading.preferredAudioOnly
        if let language = confirmedLanguage, !rankAudioLater {
            let text = audioText(stream)
            guard !StreamRanking.continuityLanguageMismatch(stream, desired: language, text: text) else { return .foreignAudio }
            let advertised = StreamRanking.advertisesAudio(stream, language: language, text: text)
                || StreamRanking.declaredEpisodeAudio(stream, language: language) != nil
            if perFile {
                guard StreamRanking.permitsPerFileAudio(stream, language: language, advertised: advertised,
                    confirmingSelection: checkingMember, watchedMember: checkingMember, text: text) else { return .unprovenAudio }
            } else if !advertised || StreamRanking.knownResolution(signature) == nil {
                return .unprovenAudio
            } else if checkingMember && !usesPerFileGroups && !permitsAudio(stream, confirmingSelection: true) {
                // A general add-on heading can disagree with the named file.
                // Leave this copy for the watched release's last-resort pass.
                return .foreignAudio
            }
        } else if !perFile || !checkingMember { return .unprovenAudio }
        if stream.isTorrent {
            guard !directOnly, let hash = stream.infoHash?.lowercased(), !hash.isEmpty else { return .torrent }
            return cachedHashes.contains(hash) ? nil : .cache
        }
        guard let direct = EpisodePreparationSelection(stream), Self.admitsDirectURL(direct.url, signedQueryOnly: perFile) else { return .link }
        return nil
    }

    func admits(saved pick: PreparedEpisodePick) -> Bool {
        guard !release.isEmpty, let language = confirmedLanguage,
              EpisodePlaybackIdentity.provenEpisodeNumbers(season: pick.season, episode: pick.episode) != nil,
              pick.installation == installation,
              pick.bingeGroup == release, !pick.torrent, pick.infoHash == nil, pick.debridService == nil,
              let url = URL(string: pick.url), WatchedRelease.admitsDirectURL(url),
              AppleCWCard.permitsMediaLocation(url, season: pick.season, episode: pick.episode),
              let text = pick.qualityText, let label = StreamRanking.knownResolution(text),
              (label == 4000 ? 2160 : label) >= floor else { return false }
        if let file = pick.fileEvidence {
            let grade = file.sourceGrade.flatMap(StreamRanking.SourceGrade.init(rawValue:))
            guard file.sourceGrade == nil || grade != nil,
                  admits(file: .init(height: file.height, grade: grade, teamKey: file.releaseTeamKey,
                                     numberedFileKey: file.numberedFileKey)) else { return false }
        } else if grade != nil || teamKey != nil || numberedFileKey != nil { return false }
        return StreamRanking.advertisesAudio(in: text, language: language)
            || (pick.stickyAudioLanguage == language
                && pick.fileEvidence?.declaredAudioLanguage == AudioLanguagePolicy.canonical(language))
    }

    // A playable label is not proof of the episode. Inspect split and abbreviated
    // coordinates in all visible fields before treating any delivery key as neutral.
    private static let extraCoordinates = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])(?:s(?:eason)?[ ._-]*([0-9]{1,4})[ ./_\-]*)?e(?:p(?:isode)?)?[ ./_\-]*([0-9]{1,4})(?:v[0-9]{1,2})?(?![a-z0-9])"#)

    // Only the proven pack heading can be disregarded for episode numbering.
    // Keep the rest of the add-on's text for all the ordinary checks, including
    // other filenames, conflicting language declarations and secondary labels.
    private static func episodeDescription(_ row: CoreStream, season: Int, episode: Int) -> String? {
        guard let text = row.description, text.utf8.count <= 4096,
              let filename = row.behaviorHints?.filename, !filename.contains("/"), !filename.contains("\\"),
              DebridFile.packExpression?.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
        else { return row.description }
        let file = DebridFile(id: 0, name: filename, shortName: "", size: 0, mimetype: nil)
        guard file.isVideo && !file.isSample,
              DebridResolve.episodeMatches(file, episode: .init(season: season, episode: episode))
        else { return text }
        var lines = text.split(whereSeparator: \.isNewline)
        guard let heading = lines.firstIndex(where: {
            !$0.contains("/") && !$0.contains("\\") && !$0.contains("%") &&
                DebridFile.packCovers(String($0), season: season, episode: episode, displayOnly: true) &&
                !DebridFile(id: 0, name: String($0), shortName: "", size: 0, mimetype: nil).isVideo
        }) else { return text }
        lines.remove(at: heading)
        // Allow one well-formed audio field. A malformed one or a list of
        // subtitle languages cannot supply the episode's audio confirmation.
        if let audio = lines.firstIndex(where: { StreamRanking.declaredAudioTracks(in: $0) != nil }) {
            lines.remove(at: audio)
        }
        for line in lines where line != filename {
            let label = line.trimmingCharacters(in: .whitespaces)
            if DebridFile(id: 0, name: label.removingPercentEncoding ?? label, shortName: "", size: 0, mimetype: nil).isVideo {
                return text
            }
            if line.range(of: #"(?i)^\s*(?:audio|subtitles?)\s*[:=：＝]|(?<![a-z0-9])(?:s(?:eason)?|e(?:p(?:isode)?)?)[ ._-]*[0-9]{1,4}(?![a-z0-9])"#,
                          options: .regularExpression) != nil { return text }
        }
        return lines.joined(separator: "\n")
    }

    // Only the explicit season/episode slots in these provider routes carry
    // coordinates. An ordinary numeric directory or file index is opaque.
    private static let routeCoordinates = try? NSRegularExpression(
        pattern: #"(?i)/(?:playback/[a-f0-9]{40}/[0-9]+/[0-9]+|play(?:back)?/[a-z0-9_-]+/(?:[^/]+/)?[a-f0-9]{40}|tt[0-9]{4,})/([0-9]+)/([0-9]+)(?:/[^/]+)?/?$"#)

    private static func permitsRoute(_ url: URL, season: Int, episode: Int,
                                     catalogue: (Int?, Int?)? = nil, file: String? = nil) -> Bool {
        let path = url.path
        guard let pattern = routeCoordinates else { return false }
        guard let match = pattern.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) else { return true }
        guard let s = Range(match.range(at: 1), in: path), let e = Range(match.range(at: 2), in: path) else { return false }
        // MediaFusion can address catalogue episode /7/2/ while the member is S07E144.
        // Only the exact named file may carry that separate, already established count.
        if case let (guideSeason?, guideEpisode?)? = catalogue, (guideSeason, guideEpisode) != (season, episode),
           path.hasPrefix("/streaming_provider/"), let file, url.lastPathComponent == file,
           let label = CWInstalledSource.label(file), label.season == season, label.number == episode {
            return Int(path[s]) == guideSeason && Int(path[e]) == guideEpisode
        }
        return Int(path[s]) == season && Int(path[e]) == episode
    }

    private static func permitsCoordinates(_ row: CoreStream, season: Int, episode: Int, location: URL? = nil,
                                           catalogue: (Int?, Int?)? = nil) -> Bool {
        if let url = location ?? row.playableURL,
           !permitsRoute(url, season: season, episode: episode, catalogue: catalogue, file: row.behaviorHints?.filename) { return false }
        guard let pattern = extraCoordinates else { return false }
        let path = (location ?? row.playableURL).flatMap { url in
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath
        }.map { raw in
            let parts = raw.split(separator: "/")
            return parts.indices.suffix(2).map { index in
                var part = parts[index]
                if UUID(uuidString: part.removingPercentEncoding ?? String(part)) != nil { return "" }
                // The proxy's "e." prefix precedes a key that can begin with
                // digits. It is never a short episode label in this envelope.
                if index > 0, index == parts.count - 2, parts[index - 1] == "proxy", part.hasPrefix("e.") {
                    let fields = part.split(separator: ".", omittingEmptySubsequences: false)
                    if fields.count == 3, fields[1].utf8.count >= 20, fields[2].utf8.count >= 20 {
                        part = part.dropFirst(2)
                    }
                }
                let label = AppleCWCard.withoutCodes(String(part))
                if index == parts.count - 2, DebridFile.packCovers(label, season: season, episode: episode) {
                    // The member itself and this path are checked independently by episodeMatches.
                    return ""
                }
                return label
            }.joined(separator: "/")
        }
        let description = episodeDescription(row, season: season, episode: episode)
        let fields = [row.name, description, row.behaviorHints?.filename, path]
        for case let text? in fields {
            guard text.utf8.count <= 4096 else { return false }
            var paired: String.Index?
            for match in pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                guard let e = Range(match.range(at: 2), in: text) else { return false }
                if let s = Range(match.range(at: 1), in: text) {
                    guard Int(text[s]) == season else { return false }
                    paired = e.upperBound
                } else if let paired, !text[paired..<e.lowerBound].contains(where: {
                    $0.isNewline || $0 == "/" || $0 == "\\"
                }) {
                    // A following absolute number is meaningful only in the same label.
                    continue
                }
                if Int(text[e]) != episode { return false }
            }
        }
        return true
    }

    fileprivate static func confirmsEpisode(_ row: CoreStream, season: Int, episode: Int) -> Bool {
        guard let name = memberLeaf(row), permitsCoordinates(row, season: season, episode: episode),
              matchesEpisode(row, season: season, episode: episode) else { return false }
        let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
        return member.isVideo && !member.isSample &&
            DebridResolve.episodeMatches(member, episode: .init(season: season, episode: episode))
    }

    static func matchesEpisode(_ stream: CoreStream, season: Int?, episode: Int?, catalogue: (Int?, Int?)? = nil) -> Bool {
        guard permitsEpisodeAsset(stream),
              let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode) else { return false }
        func matches(_ name: String, corroboratedBy filename: String?, requireMember: Bool = false) -> Bool {
            let expected = DebridEpisode(season: numbers.season, episode: numbers.episode, sourceFilename: filename)
            let file = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
            return DebridResolve.episodeMatches(file, episode: expected, directRow: !requireMember)
        }
        // A filename can confirm the absolute number in another label. It can never confirm itself.
        let filename = stream.behaviorHints?.filename
        if let filename, !matches(filename, corroboratedBy: nil) { return false }
        func validLabel(_ name: String) -> Bool {
            if matches(name, corroboratedBy: nil) { return true }
            // Use the separate filename only to resolve a dual-number label.
            guard let filename else { return false }
            return matches(name, corroboratedBy: filename)
        }
        if let name = stream.name, !validLabel(name) { return false }
        if let raw = stream.url, let url = URL(string: raw) {
            guard permitsRoute(url, season: numbers.season, episode: numbers.episode,
                               catalogue: catalogue, file: filename) else { return false }
            // Numeric URL handles need no corroboration. Only consult the separate
            // filename if the path or an explicit member uses dual numbering.
            guard AppleCWCard.permitsMediaLocation(url, season: season, episode: episode)
                || (filename != nil && AppleCWCard.permitsMediaLocation(
                    url, season: season, episode: episode, filename: filename)) else { return false }
        }
        guard let description = episodeDescription(stream, season: numbers.season, episode: numbers.episode)
            .map(StreamRanking.joiningLanguageLists) else { return true }
        // Matching episode numbers cannot reconcile two different filenames.
        // A provider may decorate the same file with a leading icon or label.
        if description.contains(where: \.isNewline), let member = memberLeaf(stream) {
            for line in description.split(whereSeparator: \.isNewline) {
                let name = (line.removingPercentEncoding ?? String(line)).trimmingCharacters(in: .whitespaces)
                let displayed = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
                guard displayed.isVideo else { continue }
                guard !displayed.isSample else { return false }
                let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last?.lowercased() ?? ""
                guard StreamRanking.isEpisodeDisplayName(leaf, of: member) else { return false }
            }
        }
        // A slash between audio languages is not a directory boundary. Strip only a
        // complete audio field alongside the title and member, before interpreting paths.
        var lines = description.split(maxSplits: 3, whereSeparator: \.isNewline)
        if lines.count == 3, let audio = lines.firstIndex(where: { StreamRanking.declaredAudioTracks(in: $0) != nil }) {
            lines.remove(at: audio)
            if validLabel(lines.joined(separator: "\n")) { return true }
        } else if validLabel(description) { return true }
        // A two-line pack/title and exact filename is the same evidence as parent/member.
        // Require positive proof from the member and check the entire parent for conflicts.
        guard lines.count == 2, let filename, lines[1] == filename,
              lines[0].range(of: #"(?i)^[^/%\\]*\bs[0-9]{1,4}e[0-9]{1,4}(?:\s*\p{Pd}\s*e?[0-9]{1,4})?\s*$"#,
                             options: .regularExpression) != nil,
              matches(filename, corroboratedBy: nil, requireMember: true) else { return false }
        return matches(lines.joined(separator: "/"), corroboratedBy: nil, requireMember: true)
    }

    static func engineBase(for stream: CoreStream, groups: [CoreStreamSourceGroup], profile: String,
                           selectedInstallation: String?) -> String? {
        guard let origin = mountedOrigin(stream: stream, url: stream.url.flatMap(URL.init(string:)),
                                         resolvedHash: stream.infoHash, groups: groups, profile: profile,
                                         selectedInstallation: selectedInstallation) else { return nil }
        return groups.first {
            PlaybackInstallation.token(for: $0.id, profile: profile) == origin.installation && lists(stream, in: $0)
        }?.id
    }

    func preparedRow(in groups: [CoreStreamSourceGroup], url: URL, season: Int?, episode: Int?) -> CoreStreamSourceGroup? {
        let eligible = self.groups(groups, directOnly: true, advancing: true, matchesTarget: {
            Self.matchesEpisode($0, season: season, episode: episode)
        })
        for group in eligible {
            if let row = group.streams.first(where: { $0.url.flatMap(URL.init(string:)) == url }) {
                return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [row])
            }
        }
        return nil
    }

    /// The picker must show only the latest replies. Store continuity evidence
    /// separately so an omitted, possibly expired URL cannot become selectable.
    struct Panel {
        let titleID: String
        let videoID: String
        let groups: [CoreStreamSourceGroup]
        let evidence: [CoreStreamSourceGroup]
        // A Continue Watching launch can precede the first decoded frame. Only this
        // exact verified row can supply a missing installation during that window.
        var resumeInstallation: String? = nil
    }

    /// A file that counts in its own way, as in "S07E143" for S07E01, was accepted under that label when it started.
    /// Its later proof has to use the same one.
    static func ownNumbers(_ stream: CoreStream, season: Int?, episode: Int?) -> (season: Int?, episode: Int?) {
        guard let season, let episode, let label = CWInstalledSource.label(stream.behaviorHints?.filename),
              // "S07E03" for S07E01 is a neighbour from the same list, not a count of its own.
              label.season != season || label.number - 5 > episode else { return (season, episode) }
        return (label.season, label.number)
    }

    static func resumeEvidence(titleID: String, videoID: String, scopedGroups: [CoreStreamSourceGroup],
                               stream: CoreStream?, url: URL?, resolvedHash: String?, profile: String?,
                               installation: String?, installed: [(base: String, name: String)],
                               suppliedBy addon: String? = nil, season: Int? = nil, episode: Int? = nil) -> Panel? {
        guard !titleID.isEmpty, !videoID.isEmpty, let stream, let profile else { return nil }
        let catalogue = (season, episode)
        let (season, episode) = ownNumbers(stream, season: season, episode: episode)
        // The engine can unload Details or publish other providers before the mounted one.
        // Only its verified launch row may fill that gap. A reply from the same installation about
        // this address, including a contradictory or ambiguous one, always takes precedence.
        var groups = scopedGroups
        if let addon, !addon.isEmpty, let installation,
           leavesMountOpen(groups, installation: installation, profile: profile, release: stream.behaviorHints?.bingeGroup,
                           season: season, episode: episode, listing: {
                               sameMount($0, stream: stream, url: url, resolvedHash: resolvedHash)
                           }) {
            let mounts = installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == installation }
            guard mounts.count == 1, let mount = mounts.first, mount.name == addon,
                  titleID != videoID, !stream.indicatesLive, !stream.isYouTubeTrailer, stream.archive == nil,
                  matchesEpisode(stream, season: season, episode: episode, catalogue: catalogue) else { return nil }
            groups = [CoreStreamSourceGroup(id: mount.base, addon: addon, streams: [stream])]
        }
        guard let origin = mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash, groups: groups,
                                         profile: profile, selectedInstallation: installation,
                                         season: catalogue.0, episode: catalogue.1) else { return nil }
        let matches = installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == origin.installation }
        guard matches.count == 1, let group = groups.first(where: {
            PlaybackInstallation.token(for: $0.id, profile: profile) == origin.installation
                && $0.streams.contains { sameMount($0, stream: stream, url: url, resolvedHash: resolvedHash) }
        }) else { return nil }
        let accepted = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [stream])
        return Panel(titleID: titleID, videoID: videoID, groups: [], evidence: [accepted],
                     resumeInstallation: origin.installation)
    }

    /// An add-on that signs every answer lists the running episode only under new addresses.
    /// That says nothing against the link already mounted. The same release of the same episode
    /// must be there, so the list of another episode never counts as such an answer.
    static func leavesMountOpen(_ groups: [CoreStreamSourceGroup], installation: String, profile: String,
                                release: String?, season: Int?, episode: Int?,
                                listing mounted: (CoreStream) -> Bool) -> Bool {
        let own = groups.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == installation }
        guard !own.isEmpty else { return true }
        let rows = own.flatMap(\.streams)
        guard let release, !release.isEmpty, !rows.contains(where: mounted) else { return false }
        return rows.contains {
            $0.behaviorHints?.bingeGroup == release && matchesEpisode($0, season: season, episode: episode)
        }
    }

    static func episodePanel(titleID: String, videoID: String, groups: [CoreStreamSourceGroup],
                             previous: Panel?, stream: CoreStream?, url: URL?, resolvedHash: String?,
                             profile: String?, installation: String?, season: Int? = nil, episode: Int? = nil) -> Panel {
        guard let previous, let profile, previous.titleID == titleID, previous.videoID == videoID else {
            return Panel(titleID: titleID, videoID: videoID, groups: groups, evidence: groups)
        }
        let proof = refreshingPanel(groups, previous: previous.evidence, stream: stream, url: url,
                                    resolvedHash: resolvedHash, profile: profile,
                                    installation: installation ?? previous.resumeInstallation,
                                    season: season, episode: episode)
        var panel = Panel(titleID: titleID, videoID: videoID, groups: groups, evidence: proof)
        if installation == nil, let launch = previous.resumeInstallation,
           mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash, groups: proof,
                         profile: profile, selectedInstallation: nil, season: season, episode: episode)?.installation == launch {
            panel.resumeInstallation = launch
        }
        return panel
    }

    /// The sources panel can finish with only other add-ons' replies. It must not
    /// erase the row proving which release is on screen. Never restore alternatives
    /// or resolve conflicting evidence in favour of the older list.
    static func refreshingPanel(_ fresh: [CoreStreamSourceGroup], previous: [CoreStreamSourceGroup],
                                stream: CoreStream?, url: URL?, resolvedHash: String?, profile: String,
                                installation: String?, season: Int? = nil, episode: Int? = nil) -> [CoreStreamSourceGroup] {
        guard !fresh.isEmpty else { return previous }
        guard let stream, let installation,
              mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash,
                            groups: previous, profile: profile, selectedInstallation: installation,
                            season: season, episode: episode) != nil,
              let prior = previous.first(where: {
                  PlaybackInstallation.token(for: $0.id, profile: profile) == installation
                      && $0.streams.contains { sameMount($0, stream: stream, url: url, resolvedHash: resolvedHash) }
              }) else { return fresh }
        var slot: Int?
        for (index, group) in fresh.enumerated() {
            guard PlaybackInstallation.token(for: group.id, profile: profile) == installation else { continue }
            if group.streams.contains(where: { sameMount($0, stream: stream, url: url, resolvedHash: resolvedHash) }) {
                // Keep the live picker intact, but never attribute an ambiguous
                // same-address reply to the episode that is already playing.
                guard mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash,
                                    groups: fresh, profile: profile, selectedInstallation: installation,
                                    season: season, episode: episode) != nil else { return [] }
                return fresh
            }
            if slot == nil { slot = index }
        }
        var result = fresh
        if let slot {
            let group = result[slot]
            result[slot] = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [stream] + group.streams)
        } else {
            result.append(CoreStreamSourceGroup(id: prior.id, addon: prior.addon, streams: [stream]))
        }
        return result
    }

    private static func sameMount(_ row: CoreStream, stream: CoreStream, url: URL?, resolvedHash: String?) -> Bool {
        if let resolvedHash, !resolvedHash.isEmpty {
            return row.infoHash?.lowercased() == resolvedHash.lowercased() && row.fileIdx == stream.fileIdx
        }
        guard let url else { return false }
        return row.url.flatMap(URL.init(string:)) == url
    }

    private static func lists(_ stream: CoreStream, in group: CoreStreamSourceGroup) -> Bool {
        group.streams.contains {
            sameMount($0, stream: stream, url: stream.url.flatMap(URL.init(string:)), resolvedHash: stream.infoHash)
        }
    }

    // Saved rows may omit a field that two fresh listings disagree about. Collect
    // file evidence across the whole mount so a sparse first row cannot break a tie.
    private struct MountedFile {
        var group: String?
        var filename: String?
        var videoHash: String?
        var infoHash: String?
        var index: Int?
        var codes = Set<[Int]>()

        mutating func accepts(_ row: CoreStream, season: Int?, episode: Int?, catalogue: (Int?, Int?)) -> Bool {
            func keep<T: Equatable>(_ value: T?, in field: inout T?) -> Bool {
                guard let value else { return true }
                if let field { return field == value }
                field = value
                return true
            }
            func present(_ text: String?) -> String? {
                guard let text, !text.isEmpty else { return nil }
                return text
            }
            let hints = row.behaviorHints
            guard keep(present(hints?.bingeGroup), in: &group),
                  keep(present(hints?.filename)?.lowercased(), in: &filename),
                  keep(present(hints?.videoHash)?.lowercased(), in: &videoHash),
                  keep(present(row.infoHash)?.lowercased(), in: &infoHash),
                  keep(row.fileIdx, in: &index) else { return false }
            if let season, let episode {
                return permitsCoordinates(row, season: season, episode: episode, catalogue: catalogue) &&
                    matchesEpisode(row, season: season, episode: episode, catalogue: catalogue)
            }
            let named = episodeCodes(row)
            if !named.isEmpty {
                if !codes.isEmpty, named != codes { return false }
                codes = named
            }
            return true
        }
    }

    private static let episodeCode = try? NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9])(?:s([0-9]{1,4})[ ._-]*e|([0-9]{1,2})x)([0-9]{1,4})(?![0-9])"#)

    private static func episodeCodes(_ row: CoreStream) -> Set<[Int]> {
        let text = [row.name, row.description, row.behaviorHints?.filename].compactMap { $0 }.joined(separator: "\n")
        let codes = episodeCode?.matches(in: text, range: NSRange(text.startIndex..., in: text)) ?? []
        return Set(codes.compactMap { code in
            let numbers = (1...3).compactMap { Range(code.range(at: $0), in: text).flatMap { Int(text[$0]) } }
            return numbers.count == 2 ? numbers : nil
        })
    }

    static func mountedOrigin(stream: CoreStream?, url: URL?, resolvedHash: String?,
                              groups: [CoreStreamSourceGroup], profile: String,
                              selectedInstallation: String? = nil, season: Int? = nil,
                              episode: Int? = nil) -> (addon: String, installation: String)? {
        guard let stream else { return nil }
        let catalogue = (season, episode)
        let (season, episode) = ownNumbers(stream, season: season, episode: episode)
        var match: (addon: String, installation: String)?
        var evidence = MountedFile()
        var checkingListings = false
        for group in groups {
            let token = PlaybackInstallation.token(for: group.id, profile: profile)
            if let selectedInstallation, token != selectedInstallation { continue }
            for row in group.streams {
                guard sameMount(row, stream: stream, url: url, resolvedHash: resolvedHash) else { continue }
                guard let token, match == nil || match?.installation == token else { return nil }
                // A refresh can change flags, seeder counts and other display text.
                // Keep the cheap exact match for the ordinary, non-refreshed path.
                if row != stream {
                    guard row.vortxProvider == stream.vortxProvider, row.indicatesLive == stream.indicatesLive else { return nil }
                    if !checkingListings {
                        guard evidence.accepts(stream, season: season, episode: episode, catalogue: catalogue) else { return nil }
                        checkingListings = true
                    }
                    guard evidence.accepts(row, season: season, episode: episode, catalogue: catalogue) else { return nil }
                }
                match = (group.addon, token)
            }
        }
        return match
    }

    /// This device's own server, link-local and disguised addresses are never an add-on's file host.
    private static func ownDevice(_ host: String) -> Bool { ReceiverURLPolicy.scope(host) == .forbidden }

    private static func homeHost(_ host: String) -> Bool {
        if host.lowercased().hasSuffix(".local") {
            return host.range(of: #"(?i)\A(?:[a-z0-9][a-z0-9-]{0,62}\.)+local\z"#, options: .regularExpression) != nil
        }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        guard bytes.count == 4, bytes.map(String.init).joined(separator: ".") == host,
              bytes[3] != 0, bytes[3] != 255 else { return false }
        return bytes[0] == 10 || (bytes[0] == 172 && (16...31).contains(bytes[1])) ||
            (bytes[0] == 192 && bytes[1] == 168)
    }

    func admitsPrepared(_ stream: CoreStream, url: URL, base: String?) -> Bool {
        guard let base, PlaybackInstallation.token(for: base, profile: profile) == installation,
              let selection = EpisodePreparationSelection(stream), selection.url == url,
              url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
              let host = url.host, !Self.homeHost(host), Self.permitsPlaybackQuery(url) else { return false }
        if admits(stream, directOnly: true) { return true }
        return rejection(stream, cachedHashes: [], directOnly: true, checkingMember: true) == .unprovenAudio
            && canCheckAudioOnOpen(stream, confirmingSelection: true, forPlayback: true)
    }

    private static let dimensions = try? NSRegularExpression(
        pattern: #"(?<![a-z0-9])(?:([0-9]{3,5})\s*[x×]\s*([0-9]{3,5})[pi]?|([0-9]{1,5})[pi])(?![a-z0-9])"#)

    // A 4K heading cannot conceal a smaller file. Within the same width tier,
    // use the player's bounded crop allowance against the actual watched height.
    fileprivate func meetsPictureFloor(_ row: CoreStream, member: String, displayed: Int) -> Bool {
        let sameRelease = row.behaviorHints?.bingeGroup == release
        let label = StreamRanking.knownResolution(StreamRanking.signature(row)) ?? StreamRanking.knownResolution(member)
        guard label != nil || sameRelease, (label == 4000 ? 2160 : label ?? floor) >= floor, let pattern = Self.dimensions,
              (StreamRanking.watchedPictureHeight(row) ?? floor) >= floor,
              (StreamRanking.watchedPictureHeight(member) ?? floor) >= floor,
              sameRelease || !StreamRanking.implausibleForResolution(StreamRanking.signature(row)) else { return false }
        if !sameRelease, let bytes = row.behaviorHints?.videoSize,
           StreamRanking.implausibleForResolution(height: label ?? floor, megabytes: Double(bytes) / 1_048_576, isEpisode: true) {
            return false
        }
        let sizes = pattern.matches(in: member, range: NSRange(member.startIndex..., in: member))
        guard sameRelease || StreamRanking.minimumEpisodeHeight(member) != nil || !sizes.isEmpty else { return false }
        for size in sizes {
            if let y = Range(size.range(at: 3), in: member) {
                guard let height = Int(member[y]) else { return false }
                if label != nil, [23, 24, 25, 30, 48, 50, 59, 60, 100, 120].contains(height) { continue }
                guard height >= floor else { return false }
                continue
            }
            guard let x = Range(size.range(at: 1), in: member), let width = Int(member[x]),
                  let y = Range(size.range(at: 2), in: member), let height = Int(member[y]),
                  let tier = EpisodicAssetSanityPolicy.decodedFloor(width: width, height: height), tier >= floor
            else { return false }
            if sameRelease { continue }
            let sameWidth = EpisodicAssetSanityPolicy.decodedResolutionClass(width: width, height: 0) == floor
            let allowance = displayed < floor && sameWidth ? min(16, displayed / 100) : 0
            if height < displayed - allowance { return false }
        }
        return true
    }

    // A one-episode dub can change the remembered group without changing
    // the viewer's preference. Only read a complete provider format group.
    private static func groupNamesOtherAudio(_ release: String, language: String?) -> Bool {
        guard let language, release.utf8.count <= 512 else { return false }
        let fields = release.lowercased().split(separator: "|", omittingEmptySubsequences: false)
        guard (4...15).contains(fields.count), !fields[0].isEmpty,
              StreamRanking.minimumEpisodeHeight(String(fields[1])) != nil,
              StreamRanking.sourceGrade(String(fields[2])) != nil,
              let tracks = StreamRanking.groupAudioTracks(fields.dropFirst(3)) else { return false }
        return !tracks.contains(AudioLanguagePolicy.canonical(language))
    }

    // A missing language does not authorize another release, a saved pick, or a
    // profile override. The actual file still has to match the pending episode.
    fileprivate func permitsAudio(_ row: CoreStream, confirmingSelection: Bool, verifiedEdition: Bool = false) -> Bool {
        let same = verifiedEdition || row.behaviorHints?.bingeGroup == release
        guard let language = confirmedLanguage else { return confirmingSelection && same }
        if groupAudioMismatch && row.behaviorHints?.bingeGroup == release { return false }
        let text = audioText(row)
        let advertised = StreamRanking.advertisesAudio(row, language: language, text: text)
            || StreamRanking.declaredEpisodeAudio(row, language: language) != nil
        return !StreamRanking.continuityLanguageMismatch(row, desired: language, text: text) &&
            (!confirmingSelection || !same || StreamRanking.episodeAudioPriority(row, desired: language, text: text) >= 0) &&
            StreamRanking.permitsPerFileAudio(row, language: language, advertised: advertised,
                confirmingSelection: confirmingSelection, watchedMember: same, text: text)
    }

    /// The existing player route supplies the URL. Neither an add-on URL nor
    /// an implicit file index can authorize a peer transfer.
    static func peerMediaURL(_ row: CoreStream) -> URL? {
        torrentMemberURL(row, held: false)
    }

    fileprivate static func torrentMemberURL(_ row: CoreStream, held: Bool) -> URL? {
        guard !PlaybackSettings.torrentsDisabled, row.isTorrent, row.url == nil,
              let hash = row.infoHash, hash.utf8.count == 40, hash.allSatisfy(\.isHexDigit), hash.contains(where: { $0 != "0" }),
              let index = row.fileIdx, index >= 0, !row.indicatesLive, !row.blocksOfflineCopy,
              row.ytId == nil, row.externalUrl == nil, row.vortxProvider == nil, row.archive == nil,
              row.nzbUrl == nil, row.nzbUrls == nil, row.servers == nil, row.fileMustInclude == nil,
              row.mediaServerPlaybackURL == nil, row.mediaServerSelectionID == nil, row.mediaServerLinkedFile != true,
              row.installedServiceID == nil, row.indexerEvidence == nil, row.communityPlaybackGrant == nil,
              ["", "torrent", "episode", "series", "video"].contains(row.declaredType?.lowercased() ?? ""),
              let name = row.behaviorHints?.filename?.lowercased(), name.utf8.count <= 4096,
              StreamRanking.perFileTags(name) != name,
              StreamRanking.junkClass(StreamRanking.perFileTags(row)) == nil,
              let url = row.playableURL(isEpisode: true), url.query == nil,
              EpisodePlaybackIdentity.DeliveryQuery.permitsPlaybackURL(url, now: Date()) else { return nil }
        let signature = StreamRanking.signature(row)
        let type = StreamRanking.sourceType(row, signature)
        if held {
            guard type == .torrent || type == .debrid, !StreamRanking.deniesInstant(row, signature) else { return nil }
        } else {
            guard type == .torrent, !StreamRanking.isCachedSource(row) else { return nil }
        }
        let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
        return member.isVideo && !member.isSample ? url : nil
    }

    /// This only admits an already cached episode to the cold resolver. The
    /// caller still needs a successful resolved reference before issuing playback.
    func permitsUnlabelledCachedAudio(_ row: CoreStream, base: String?, season: Int?, episode: Int?,
                                      cachedHashes: Set<String>) -> Bool {
        guard installedInstant, sameAddonName, let base, PlaybackInstallation.token(for: base, profile: profile) == installation,
              row.behaviorHints?.bingeGroup == release,
              row.url == nil, row.isTorrent, !row.isUsenet, !row.indicatesLive, !row.blocksOfflineCopy,
              row.ytId == nil, row.externalUrl == nil, row.vortxProvider == nil, row.archive == nil,
              row.servers == nil, row.fileMustInclude == nil, row.nzbUrl == nil, row.nzbUrls == nil,
              let hash = row.infoHash?.lowercased(), hash.utf8.count == 40, hash.allSatisfy(\.isHexDigit),
              cachedHashes.contains(hash), (row.fileIdx ?? 0) >= 0,
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              let name = row.behaviorHints?.filename, let height = StreamRanking.minimumEpisodeHeight(name.lowercased()),
              height >= floor, meetsPictureFloor(row, member: name.lowercased(), displayed: floor),
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)), admits(file: StreamRanking.episodeFile(row)),
              permitsAudio(row, confirmingSelection: true), Self.matchesEpisode(row, season: target.season, episode: target.episode)
        else { return false }
        let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
        return member.isVideo && !member.isSample &&
            DebridResolve.episodeMatches(member, episode: .init(season: target.season, episode: target.episode))
    }

    private func exactEdition(_ row: CoreStream, perFile: Bool = false) -> Bool {
        let file = StreamRanking.episodeFile(row)
        return installedInstant && sameAddonName && (perFile || row.behaviorHints?.bingeGroup == release) &&
            teamKey != nil && grade != nil && teamKey == file.teamKey && grade == file.grade &&
            (file.height ?? 0) >= floor && admits(file: file)
    }

    fileprivate static func permitsPlaybackQuery(_ url: URL, live: Bool = false) -> Bool {
        guard !requestsPeer(url), EpisodePlaybackIdentity.DeliveryQuery.permitsPlaybackURL(url, now: Date()),
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              !url.pathComponents.contains(where: { [".", ".."].contains($0) }) else { return false }
        // The installed source may change folders, ports, keys or delivery hosts.
        // Never allow an indirect destination or a malformed explicit lifetime.
        var keys = Set<String>()
        for field in parts.queryItems ?? [] {
            let key = field.name.lowercased()
            guard !key.isEmpty, keys.insert(key).inserted, !["url", "redirect", "target", "action"].contains(key) else { return false }
            guard let value = field.value, !value.isEmpty else {
                guard live, !["token", "sig", "signature", "auth", "auth_key", "hdnea", "hdnts", "policy",
                              "x-amz-signature", "x-goog-signature"].contains(key) else { return false }
                continue
            }
            guard !value.contains("://"), !value.hasPrefix("//"),
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            if ["expires", "expire", "expiry", "exp", "e"].contains(key),
               !value.utf8.allSatisfy({ (48...57).contains($0) }) { return false }
        }
        return true
    }

    private func permitsDelivery(_ row: CoreStream, url: URL, forPlayback: Bool = false) -> Bool {
        let exact = exactEdition(row)
        return Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row), exact: exact)
            && Self.permitsPlaybackQuery(url) && Self.admitsDirectURL(url, signedQueryOnly: !(exact && forPlayback))
    }

    private func canCheckAudioOnOpen(_ row: CoreStream, confirmingSelection: Bool, forPlayback: Bool = false) -> Bool {
        guard installedInstant, sameAddonName,
              let direct = EpisodePreparationSelection(row), direct.url.scheme?.lowercased() == "https",
              direct.url.port == nil || direct.url.port == 443, row.mediaServerLinkedFile != true, row.archive == nil,
              permitsDelivery(row, url: direct.url, forPlayback: forPlayback),
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              permitsAudio(row, confirmingSelection: confirmingSelection) else { return false }
        let file = StreamRanking.episodeFile(row)
        guard admits(file: file), admits(file: StreamRanking.episodeFile(row, basename: direct.url.lastPathComponent.lowercased()))
        else { return false }
        if confirmingSelection {
            guard let name = Self.memberLeaf(row) else { return false }
            return meetsPictureFloor(row, member: name, displayed: floor)
        }
        return teamKey != nil && grade != nil && file.teamKey == teamKey && file.grade == grade && file.height != nil
    }

    func groups(_ input: [CoreStreamSourceGroup], cachedHashes: Set<String> = [],
                directOnly: Bool = false, advancing: Bool = false,
                audioCheck: SourceTitleMatch.Target? = nil, report: ((String) -> Void)? = nil,
                audioFileHost: ((String) -> Bool)? = nil, watching current: CoreStream? = nil,
                matchesTarget: (CoreStream) -> Bool = { _ in true }) -> [CoreStreamSourceGroup] {
        guard !release.isEmpty else { return [] }
        // The mounted episode can vouch for a replacement without advancing.
        // Unlabelled copies still need the full file checks below.
        let checkingCopy = !advancing && directOnly && audioFileHost != nil && current.map {
            ownsCurrent($0) && Self.matchesEpisode($0, season: audioCheck?.season, episode: audioCheck?.episode)
        } == true
        var unchecked: [CoreStream] = []
        var otherAudio = 0
        let ranked = filteredGroups(input, advancing: advancing, report: report) { row in
            if advancing, StreamRanking.isEpisodeSupplement(row, watched: current?.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle) { return .file }
            if let reason = rejection(row, cachedHashes: cachedHashes, directOnly: directOnly,
                                      checkingMember: audioFileHost != nil && advancing && audioCheck != nil) {
                if reason == .foreignAudio { otherAudio += 1 }
                if reason == .unprovenAudio, advancing || checkingCopy, audioCheck != nil {
                    if checkingCopy, StreamRanking.isEpisodeSupplement(row, watched: current?.behaviorHints?.videoSize ?? 0,
                                                                        episodeTitle: episodeTitle) { return .file }
                    if audioFileHost != nil, let language = confirmedLanguage, TrackLanguage(language)?.base != "fr",
                       StreamRanking.namesFrenchDub(StreamRanking.perFileTags(row)), !permitsAudio(row, confirmingSelection: true) {
                        otherAudio += 1
                        return .foreignAudio
                    }
                    unchecked.append(row)
                }
                return reason
            }
            if audioFileHost != nil, advancing, !usesPerFileGroups, let member = Self.memberLeaf(row), row.url != nil,
               !meetsPictureFloor(row, member: member, displayed: floor) { return .resolution }
            return matchesTarget(row) ? nil : .episode
        }
        if let report, audioFileHost != nil, !unchecked.isEmpty || otherAudio > 0 {
            let multi = unchecked.filter { StreamRanking.isMultiLanguage(StreamRanking.perFileTags($0)) }.count
            report("pending audio unlabelled=\(unchecked.count - multi) multi=\(multi) other=\(otherAudio)")
        }
        if !ranked.isEmpty {
            guard audioFileHost != nil, advancing, !usesPerFileGroups else { return ranked }
            let verified = ranked.compactMap { group -> CoreStreamSourceGroup? in
                guard let raw = input.first(where: { $0.id == group.id }) else { return nil }
                let preferred = preferredEdition(group.streams, watching: current)
                let members = uniqueMembers(preferred, in: raw.streams)
                let removed = group.streams.count - members.count
                if removed > 0 { report?("confirmed audio duplicate=\(removed)") }
                return members.isEmpty ? nil : .init(id: group.id, addon: group.addon, streams: members)
            }
            if !verified.isEmpty { return verified }
        }
        guard !unchecked.isEmpty, let target = audioCheck,
              let season = target.season, let episode = target.episode else { return [] }
        let selected = input.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == installation }
        guard selected.count == 1, let group = selected.first, group.addon == addon else { return [] }
        let candidates = unchecked.filter { row in
            guard StreamRanking.perFileSeries(row, title: target.title, required: true), matchesTarget(row) else { return false }
            if row.isTorrent {
                return !directOnly && audioFileHost != nil && permitsUnlabelledCachedAudio(row, base: group.id,
                    season: season, episode: episode, cachedHashes: cachedHashes)
            }
            guard canCheckAudioOnOpen(row, confirmingSelection: audioFileHost != nil),
                  let name = row.behaviorHints?.filename ?? (audioFileHost != nil ? StreamRanking.perFileURLLabel(row) : nil),
                  let host = row.playableURL?.host, audioFileHost?(host) != false,
                  Self.matchesEpisode(row, season: season, episode: episode) else { return false }
            let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
            return member.isVideo && !member.isSample
                && DebridResolve.episodeMatches(member, episode: .init(season: season, episode: episode))
        }
        if candidates.count < unchecked.count { report?("pending audio refused member=\(unchecked.count - candidates.count)") }
        guard !candidates.isEmpty else { return [] }
        // Reject only disputed paths. A unique neutral delivery name is fine
        // when the separate named member positively proves the episode.
        var paths: [String: Int] = [:]
        for row in group.streams {
            if let url = row.url.flatMap(URL.init(string:)) { paths[Self.mediaPath(url), default: 0] += 1 }
        }
        guard audioFileHost != nil || candidates.count == 1 else { return [] }
        let viable = candidates.filter { row in
            if row.isTorrent { return true }
            guard let url = row.playableURL, paths[Self.mediaPath(url)] == 1 else { return false }
            return StreamRanking.perFileURLLabel(row) == nil || Self.memberLeaf(row) == url.lastPathComponent.lowercased()
        }
        let preferred = preferredEdition(viable, watching: current)
        let members = audioFileHost == nil ? preferred : uniqueMembers(preferred, in: group.streams,
                                                                       replacing: checkingCopy ? current : nil)
        if members.count < preferred.count { report?("pending audio duplicate=\(preferred.count - members.count)") }
        guard !members.isEmpty else { return [] }
        report?("pending audio inventory=\(members.count)")
        return [.init(id: group.id, addon: group.addon, streams: members)]
    }

    fileprivate static func memberLeaf(_ row: CoreStream) -> String? {
        if let file = row.behaviorHints?.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last?.lowercased() {
            if let url = row.playableURL, url.deletingPathExtension().lastPathComponent.lowercased() == file {
                return url.lastPathComponent.lowercased()
            }
            return file
        }
        for line in row.description?.split(whereSeparator: \.isNewline) ?? [] {
            let name = line.trimmingCharacters(in: .whitespaces).lowercased()
            if DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil).isVideo { return name }
        }
        return StreamRanking.perFileURLLabel(row)?.lowercased()
    }

    // An add-on can use one group for every upload of a given quality.
    // A long pilot or the reported size of an entire pack can dwarf
    // a full episode. Compare only like formats and known byte counts.
    private func fullEpisodes(_ rows: [CoreStream], watching current: CoreStream?) -> [CoreStream] {
        guard rows.count > 1 else { return rows }
        // A missing byte count can leave a recap with the only exact suffix.
        // Prefer a full episode, without excluding a lone or titled member.
        let watchedSize = current?.behaviorHints?.videoSize ?? 0
        let preferred = rows.indices.filter { index in
            let row = rows[index]
            if watchedSize > 0, (row.behaviorHints?.videoSize ?? 0) > 0 { return true }
            return !StreamRanking.isEpisodeSupplement(row, watched: 0, episodeTitle: episodeTitle, competing: true)
        }
        var rows = rows
        if !preferred.isEmpty, preferred.count < rows.count {
            // "The Interview" can be the actual episode title, even when
            // the catalogue is translated. Compare within one credit only.
            // An unparsed final credit is a tie-breaker, never proof of identity.
            func credit(_ row: CoreStream) -> String? {
                guard var leaf = Self.memberLeaf(row) else { return nil }
                let end = (leaf as NSString).pathExtension
                // An uploader can add its own tail behind the team.
                leaf = (leaf as NSString).deletingPathExtension.replacingOccurrences(
                    of: #"(?:\[[^\]]*\]|-(?:postbot|asrequested|rakuv[a-z0-9]*|obfuscated|xpost|buymore|chamele0n))+$"#, with: "", options: .regularExpression) + "." + end
                if let team = StreamRanking.perFileTeam(leaf) { return team }
                let stem = (leaf as NSString).deletingPathExtension
                return stem.split { !$0.isLetter && !$0.isNumber }.last.map(String.init)
            }
            // Use the row index since two files can have the same URL or no URL at all.
            let keep = Set(preferred)
            let full = preferred.map { rows[$0] }
            let alternatives = Set(full.filter {
                permitsAudio($0, confirmingSelection: true, verifiedEdition: true)
            }.compactMap(credit))
            // Some providers put sizes only in the description.
            let smallest = full.map(StreamRanking.sizeForSort).filter { $0 > 0 }.min()
            let last = current.map(StreamRanking.sizeForSort) ?? 0
            rows = rows.enumerated().compactMap { index, row in
                if keep.contains(index) { return row }
                let size = StreamRanking.sizeForSort(row)
                if size > 0, let smallest, size <= smallest / 4, last <= 0 || size <= last / 4 { return nil }
                guard let team = credit(row) else { return row }
                return alternatives.contains(team) ? nil : row
            }
        }
        guard rows.count > 1, let watched = current?.behaviorHints?.videoSize, watched > 0,
              rows.contains(where: { row in
                  let size = row.behaviorHints?.videoSize ?? 0
                  return size > 0 && size <= watched / 4
              }) else { return rows }
        struct Format: Hashable {
            let height: Int
            let grade: StreamRanking.SourceGrade
        }
        var largest: [Format: Int64] = [:]
        let formats = rows.map { row -> Format? in
            let file = StreamRanking.episodeFile(row)
            guard let height = file.height, let grade = file.grade else { return nil }
            let format = Format(height: height, grade: grade)
            largest[format] = max(largest[format] ?? 0, row.behaviorHints?.videoSize ?? 0)
            return format
        }
        return zip(rows, formats).compactMap { row, format in
            guard let format, let limit = largest[format] else { return row }
            return StreamRanking.isExtra(row, largest: limit, watched: watched, watchedFile: current,
                                         episodeTitle: episodeTitle) ? nil : row
        }
    }

    // Rank only already eligible files. For unparsed credits, an identical
    // technical suffix is a preference, never evidence for opening a file.
    private func preferredEdition(_ rows: [CoreStream], watching current: CoreStream?) -> [CoreStream] {
        guard rows.count > 1 else { return rows }
        let features = fullEpisodes(rows, watching: current)
        if let teamKey {
            let same = features.filter { StreamRanking.episodeFile($0).teamKey == teamKey }
            if !same.isEmpty { return current.map { StreamRanking.sameSeriesSpelling(same, watching: $0) } ?? same }
        }
        guard let current else { return features }
        let matched = matchingEnding(features, watching: current)
        return StreamRanking.sameSeriesSpelling(matched, watching: current)
    }

    // The episode title often sits between the number and the technical
    // suffix. Preserve unparsed credits such as "(1080p WEB-DL x265 Ghost)".
    private func matchingEnding(_ rows: [CoreStream], watching current: CoreStream) -> [CoreStream] {
        guard rows.count > 1, let name = Self.memberLeaf(current) else { return rows }
        let suffix = Self.ending(name)
        guard suffix != name, StreamRanking.minimumEpisodeHeight(suffix) != nil else { return rows }
        let same = rows.filter { row in
            guard let leaf = Self.memberLeaf(row) else { return false }
            return Self.ending(leaf) == suffix
        }
        return same.isEmpty ? rows : same
    }

    // A filename alone cannot prove two addresses carry the same media.
    // Hash and URL conflicts still count across the complete provider reply.
    private func uniqueMembers(_ candidates: [CoreStream], in raw: [CoreStream], replacing mounted: CoreStream? = nil) -> [CoreStream] {
        func hash(_ row: CoreStream) -> String? {
            guard let value = row.behaviorHints?.videoHash, !value.isEmpty else { return nil }
            return value.lowercased()
        }
        let names = Dictionary(grouping: candidates, by: Self.memberLeaf)
        let hashes = Dictionary(grouping: raw, by: hash)
        var unique: [CoreStream] = []
        var seen = Set<String>()
        for row in candidates {
            guard let name = Self.memberLeaf(row), row.url != nil else { unique.append(row); continue }
            guard seen.insert(name).inserted else { continue }
            var copies = names[name] ?? []
            let key = hash(row)
            guard copies.count > 1 || (key != nil && (hashes[key]?.count ?? 0) > 1) else {
                unique.append(row)
                continue
            }
            // Independent offers on a different service, release or transport
            // cannot invalidate a legitimate file by sharing its name alone.
            let same = row.behaviorHints?.bingeGroup == release
            let service = StreamRanking.perFileService(row, addon: "")
            // The dead link was excluded from playback. Count it in the
            // fingerprint comparison so an identical mirror can prove its file.
            let replacingCopy = key != nil && service != nil && mounted.map {
                Self.memberLeaf($0) == name && hashes[key]?.contains($0) == true
            } == true
            if replacingCopy, let mounted { copies.append(mounted) }
            if let key {
                guard key.utf8.count == 16, key.allSatisfy(\.isHexDigit), key.contains(where: { $0 != "0" }),
                      copies.count == hashes[key]?.count else { continue }
            } else if !same { continue }
            let labelled = confirmedLanguage.map { StreamRanking.advertisesAudio(row, language: $0, text: audioText(row)) } ?? false
            let identified: Bool
            if case .identified = service { identified = true } else { identified = false }
            guard identified || (same && (labelled || replacingCopy)),
                  same || (row.behaviorHints?.videoSize ?? 0) > 0,
                  copies.allSatisfy({ copy in
                      hash(copy) == key && copy.behaviorHints?.videoSize == row.behaviorHints?.videoSize
                          && copy.playableURL?.lastPathComponent.lowercased() == name
                          && copy.behaviorHints?.bingeGroup == row.behaviorHints?.bingeGroup
                          && StreamRanking.perFileService(copy, addon: "") == service
                  }) else { continue }
            unique.append(row)
        }
        return unique
    }

    fileprivate var hasFileSpecificRelease: Bool { Self.perFileNamespace(release) != nil }

    fileprivate var usesPerFileGroups: Bool {
        installedInstant && hasFileSpecificRelease && (confirmedLanguage != nil || grade != nil)
    }

    static func memberName(_ row: CoreStream) -> String {
        row.behaviorHints?.filename ?? row.description?.split(whereSeparator: \.isNewline).first.map(String.init)
            ?? row.playableURL?.lastPathComponent ?? ""
    }

    /// Check all raw identities, even if a conflicting row will lose strict ranking.
    /// A rotated signature is not a new file. A URL may contradict the title or
    /// edition, but cannot by itself override a conflicting member or label.
    fileprivate func directClaims(_ input: [CoreStreamSourceGroup], title: String, target: DebridEpisode, watching: CoreStream,
                                  excluding: Set<URL>, recovering: Bool) -> (CoreStream) -> Bool {
        let fallback = recovering && usesPerFileGroups && !SourcePreferences.reading.preferredAudioOnly &&
            witnessedEdition(watching)
        guard watching.behaviorHints?.bingeGroup == release,
              StreamRanking.perFileSeries(watching, title: title, required: recovering),
              fallback || confirmedLanguage.map({ StreamRanking.permitsPerFileAudio(watching, language: $0, advertised: true,
                  text: .init(watching, series: title, episode: nil)) }) != false,
              let service = StreamRanking.perFileService(watching, addon: addon) else { return { _ in false } }
        let blocked = Set(excluding.map(Self.mediaPath))
        let series = StreamRanking.WatchedSeries(watching: watching, title: title)
        let watchedTeam = StreamRanking.perFileTeam(Self.memberName(watching).lowercased())
        let linkTeam = StreamRanking.perFileTeam(watching.playableURL?.lastPathComponent.lowercased() ?? "")
        return directClaims(input, title: title, target: target, recovering: recovering, fallback: fallback ? watching : nil) { row in
            guard let url = row.playableURL, !blocked.contains(Self.mediaPath(url)), series.admits(row),
                  service.admits(StreamRanking.perFileService(row, addon: addon), recovering: recovering) else { return false }
            let teams = [watchedTeam, linkTeam, StreamRanking.perFileTeam(Self.memberName(row).lowercased()),
                         StreamRanking.perFileTeam(url.lastPathComponent.lowercased())]
            return Set(teams.compactMap { $0 }).count <= 1
        }
    }

    private func directClaims(_ input: [CoreStreamSourceGroup], title: String, target: DebridEpisode,
                              recovering: Bool, fallback: CoreStream? = nil, sameSource: @escaping (CoreStream) -> Bool) -> (CoreStream) -> Bool {
        let selected = input.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == installation }
        guard sameAddonName, selected.allSatisfy({ $0.addon.caseInsensitiveCompare(addon) == .orderedSame })
        else { return { _ in false } }
        var paths: [String: Int] = [:]
        for group in selected {
            for row in group.streams {
                if let url = row.url.flatMap(URL.init(string:)) { paths[Self.mediaPath(url), default: 0] += 1 }
            }
        }
        return { row in
            guard let url = row.playableURL, paths[Self.mediaPath(url)] == 1, sameSource(row),
                  Self.admitsDirectURL(url, signedQueryOnly: true),
                  !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
                  StreamRanking.perFileSeries(row, title: title, required: recovering),
                  confirmedLanguage.map({ StreamRanking.permitsPerFileAudio(row, language: $0, advertised: true, text: self.audioText(row)) }) != false ||
                    fallback.map({ matchesFileEdition(row, watching: $0) }) == true
            else { return false }
            let leaf = url.lastPathComponent.lowercased()
            let name = Self.memberName(row).lowercased()
            if let label = StreamRanking.perFileURLLabel(row) {
                let file = DebridFile(id: 0, name: label, shortName: "", size: 0, mimetype: nil)
                guard DebridResolve.episodeMatches(file, episode: target),
                      StreamRanking.junkClass(StreamRanking.perFileTags(leaf)) == nil else { return false }
            }
            guard admits(file: StreamRanking.episodeFile(row, basename: leaf)),
                  (StreamRanking.minimumEpisodeHeight(leaf) ?? floor) >= floor else { return false }
            if let linked = StreamRanking.sourceGrade(StreamRanking.perFileTags(leaf)),
               let stated = StreamRanking.sourceGrade(StreamRanking.perFileTags(name)),
               linked != stated { return false }
            return true
        }
    }

    /// A file-specific token may change between episodes. It never proves
    /// the actual file, service or edition by itself.
    func directNextGroups(_ input: [CoreStreamSourceGroup], title: String, season: Int, episode: Int,
                          watching: CoreStream, audio: String, excluding: Set<URL>) -> [CoreStreamSourceGroup] {
        guard usesPerFileGroups, observedAudio == audio else { return [] }
        let target = DebridEpisode(season: season, episode: episode)
        let consistent = directClaims(input, title: title, target: target, watching: watching, excluding: excluding, recovering: true)
        let team = StreamRanking.perFileTeam(Self.memberName(watching).lowercased())
        return directNextGroups(input, target: target, team: team, watching: watching,
            watchingHash: watching.behaviorHints?.videoHash, consistent: consistent)
    }

    /// Reuse the same admission rules across a relaunch. The caller supplies only
    /// comparison against the previously verified file, never a reconstructed stream.
    func directNextGroups(_ input: [CoreStreamSourceGroup], title: String, season: Int, episode: Int,
                          sameSource: @escaping (CoreStream) -> Bool) -> [CoreStreamSourceGroup] {
        guard usesPerFileGroups, confirmedLanguage != nil else { return [] }
        let target = DebridEpisode(season: season, episode: episode)
        let consistent = directClaims(input, title: title, target: target, recovering: true, sameSource: sameSource)
        return directNextGroups(input, target: target, team: nil, watchingHash: nil, consistent: consistent)
    }

    // These IDs identify individual files. Without an encoder credit, require
    // two matching numbered names on the verified service. A known dub is
    // interchangeable only if the technical ending also matches.
    private func matchesFileEdition(_ row: CoreStream, watching: CoreStream) -> Bool {
        if teamKey != nil { return witnessedEdition(watching) && exactEdition(row, perFile: true) }
        guard let grade, installedInstant, sameAddonName, hasFileSpecificRelease,
              let current = Self.memberLeaf(watching), current == watching.playableURL?.lastPathComponent.lowercased(),
              let next = Self.memberLeaf(row), next == row.playableURL?.lastPathComponent.lowercased(),
              let name = StreamRanking.numberedTitle(current), name == StreamRanking.numberedTitle(next),
              [current, next].allSatisfy({ member in
                  StreamRanking.sourceGrade(member) == grade && StreamRanking.minimumEpisodeHeight(member) == floor &&
                  StreamRanking.perFileTeam(member) == nil
              }) else { return false }
        guard confirmedLanguage != nil else { return true }
        let before = Self.ending(current), after = Self.ending(next)
        if before == after { return true }
        // A mixed-audio label may appear or disappear. Leave the
        // original endings intact for exact-copy preference in preferredFiles.
        let (marked, plain) = before.utf8.count > after.utf8.count ? (before, after) : (after, before)
        if StreamRanking.afterAudioList(marked, including: language) != plain {
            guard let marker = marked.range(of: #"^(?:multi|dual)[ ._]|[ ._](?:multi|dual)(?=[ ._])"#, options: .regularExpression),
                  marked.replacingCharacters(in: marker, with: "") == plain else { return false }
        }
        return permitsAudio(row, confirmingSelection: true, verifiedEdition: true)
    }

    private static func ending(_ name: String) -> String {
        StreamRanking.perFileTags(name, audioOnly: true)
    }

    fileprivate func preferredFiles(_ rows: [CoreStream], watching: CoreStream) -> [CoreStream] {
        var copies = fullEpisodes(rows, watching: watching)
        if teamKey == nil, let previous = Self.memberLeaf(watching) {
            let ending = Self.ending(previous)
            let matching = copies.filter { Self.memberLeaf($0).map(Self.ending) == ending }
            if !matching.isEmpty { copies = matching }
        } else if let previous = Self.memberLeaf(watching) {
            func change(_ row: CoreStream) -> Int { Self.memberLeaf(row).map { StreamRanking.pictureChange($0, from: previous) } ?? 0 }
            copies = copies.enumerated().map { (offset: $0.offset, row: $0.element, change: change($0.element)) }
                .sorted { ($0.change, $0.offset) < ($1.change, $1.offset) }.map(\.row)
        }
        guard copies.count > 1, let heard = confirmedLanguage else { return copies }
        let labelled = copies.filter { StreamRanking.episodeAudioPriority($0, desired: heard, text: audioText($0)) > 0 }
        return labelled.isEmpty ? copies : labelled
    }

    private func witnessedEdition(_ row: CoreStream) -> Bool {
        let file = StreamRanking.episodeFile(row)
        return grade != nil && grade == file.grade && teamKey == file.teamKey
    }

    private func directNextGroups(_ input: [CoreStreamSourceGroup], target: DebridEpisode, team: String?,
                                  watching: CoreStream? = nil, watchingHash: String?, consistent: (CoreStream) -> Bool) -> [CoreStreamSourceGroup] {
        filteredGroups(input, advancing: true, report: nil) { row in
            guard [row.name, row.description, row.behaviorHints?.filename, row.url].allSatisfy({
                ($0?.utf8.count ?? 0) <= 4096
            }) else { return .file }
            if let reason = rejection(row, cachedHashes: [], directOnly: true, perFile: true,
                                      checkingMember: watching.map { matchesFileEdition(row, watching: $0) } == true) { return reason }
            if StreamRanking.isEpisodeSupplement(row, watched: watching?.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle) { return .file }
            if let hash = row.behaviorHints?.videoHash, !hash.isEmpty,
               hash.lowercased() == watchingHash?.lowercased() { return .duplicate }
            let text = StreamRanking.perFileTags(row)
            guard let url = EpisodePreparationSelection(row)?.url, url.scheme?.lowercased() == "https",
                  url.port == nil || url.port == 443, consistent(row),
                  Self.permitsDirectMember(row, url: url, tags: text) else { return .link }
            guard Self.matchesEpisode(row, season: target.season, episode: target.episode) else { return .episode }
            // Older replies include the complete filename as the first title line.
            // A bare title, directory or unnumbered member cannot establish identity.
            let name = Self.memberName(row)
            let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
            let link = DebridFile(id: 0, name: url.lastPathComponent, shortName: "", size: 0, mimetype: nil)
            guard member.isVideo, !member.isSample, link.isVideo, !link.isSample,
                  DebridResolve.episodeMatches(member, episode: target),
                  let leaf = name.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last,
                  team == nil || team == StreamRanking.perFileTeam(leaf.lowercased()),
                  admits(file: StreamRanking.episodeFile(row, basename: leaf.lowercased()), multiple: true),
                  (StreamRanking.minimumEpisodeHeight(text + " " + url.lastPathComponent.lowercased()) ?? floor) >= floor
            else { return .file }
            return nil
        }
    }

    fileprivate static func permitsSourceClass(_ tags: String, watching current: CoreStream?) -> Bool {
        guard let quality = StreamRanking.junkClass(tags) else { return true }
        guard let current, let leaf = memberLeaf(current) else { return false }
        let watched = StreamRanking.perFileTags(leaf)
        guard StreamRanking.junkClass(watched) == quality else { return false }
        guard quality == "Upscaled" else { return true }
        // The display badge groups several distinct picture treatments.
        for kind in [#"re[ ._-]?graded?"#, #"ai[ ._-]?enhanced?"#, #"ai[ ._-]?(?:upscaled?|up[ ._-]?rez)"#,
                     #"(?<!not[ ._-])(?<!non[ ._-])(?:upscaled?|up[ ._-]?rez)"#] {
            if StreamRanking.boundedMatch(tags, kind) != StreamRanking.boundedMatch(watched, kind) { return false }
        }
        return true
    }

    fileprivate static func permitsDirectMember(_ row: CoreStream, url: URL, tags: String, exact: Bool = false,
                                            witnessedProxy: Bool = false, watching current: CoreStream? = nil) -> Bool {
        if row.hasNonProxyPlaybackRestrictions || ((row.blocksOfflineCopy || row.behaviorHints?.proxyHeaders != nil) &&
            !(exact && row.hasEmptyProxyHeaders)) {
            guard exact, !row.hasNonProxyPlaybackRestrictions, let headers = row.requestHeaders,
                  headers.allSatisfy({ field, value in
                      guard value.utf8.count <= 1024, !value.isEmpty, value.utf8.allSatisfy({ (32...126).contains($0) }) else { return false }
                      if field.lowercased() == "user-agent" { return true }
                      if field.lowercased() == "accept" {
                          guard value == "*/*", let current, current.requestHeaders == headers,
                                let prior = current.playableURL, prior.scheme == "https", url.scheme == "https",
                                prior.host == url.host, prior.port == url.port else { return false }
                          return true
                      }
                      guard ["referer", "origin"].contains(field.lowercased()), let origin = URL(string: value),
                            origin.scheme == "https", origin.host != nil, origin.user == nil, origin.password == nil,
                            origin.query == nil, origin.fragment == nil else { return false }
                      return true
                  }) else { return false }
        }
        return !url.pathComponents.contains(where: {
            ["redirect", "unrestrict"].contains($0.lowercased()) || (!exact && $0.lowercased() == "resolve")
                || (!witnessedProxy && $0.lowercased() == "proxy")
        })
            && ["", "episode", "series", "video", "direct"].contains(row.declaredType?.lowercased() ?? "")
            && row.playableURL(isEpisode: true) == url && !row.indicatesLive && row.vortxProvider == nil
            && row.installedServiceID == nil && row.communityPlaybackGrant == nil && row.indexerEvidence == nil
            && row.mediaServerPlaybackURL == nil && row.mediaServerSelectionID == nil
            && StreamRanking.sourceType(row, tags) != .usenet && permitsSourceClass(tags, watching: current)
    }

    // Separate the media identity from the existing proxy configuration.
    // This is not a playback grant. Rotating a wrapper cannot revive a failed file.
    private static func proxyMedia(_ url: URL) -> (file: URL, configuration: URL)? {
        guard url.scheme?.lowercased() == "https", url.pathComponents.contains(where: { $0.lowercased() == "proxy" }),
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), var fields = parts.queryItems,
              let index = fields.firstIndex(where: { $0.value?.contains("://") == true }),
              let raw = fields[index].value, let file = URL(string: raw), file.scheme?.lowercased() == "https" else { return nil }
        if url.pathComponents.suffix(3).starts(with: ["proxy", "stream"]) {
            guard fields[index].name == "d", url.lastPathComponent == file.lastPathComponent,
                  !url.lastPathComponent.isEmpty, let slash = parts.percentEncodedPath.lastIndex(of: "/"),
                  parts.percentEncodedPath.split(separator: "/").last?.removingPercentEncoding == file.lastPathComponent
            else { return nil }
            // Only the final filename may change. Keep every mount setting
            // and the entire route when comparing the two deliveries.
            parts.percentEncodedPath = String(parts.percentEncodedPath.prefix(through: slash)) + "member"
        }
        fields[index].value = "media"
        parts.queryItems = fields
        guard let configuration = parts.url else { return nil }
        return (file, configuration)
    }

    fileprivate static func mediaPath(_ url: URL) -> String {
        let media = proxyMedia(url)?.file ?? url
        return (media.host?.lowercased() ?? "") + media.standardized.path
    }

    private func filteredGroups(_ input: [CoreStreamSourceGroup], advancing: Bool, report: ((String) -> Void)?,
                                classify: (CoreStream) -> Rejection?) -> [CoreStreamSourceGroup] {
        // A row eliminated for the wrong release may still contradict the proposed
        // physical file. Count identities on the complete selected installation first.
        let selected = input.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == installation }
        var urls: [URL: Int] = [:]
        var files: [String: [Int?: Int]] = [:]
        for group in selected {
            for row in group.streams {
                if let url = row.url.flatMap(URL.init(string:)) { urls[url, default: 0] += 1 }
                if let hash = row.infoHash?.lowercased(), !hash.isEmpty {
                    files[hash, default: [:]][row.fileIdx, default: 0] += 1
                }
            }
        }
        // Attribute each row to the first failed check during selection. Never re-rank for
        // diagnostics or include provider identifiers, URLs, hashes, filenames or titles.
        var counts: [Rejection: Int] = [:]
        func reject(_ reason: Rejection) -> Bool {
            if report != nil { counts[reason, default: 0] += 1 }
            return false
        }
        let eligible = selected.compactMap { group -> CoreStreamSourceGroup? in
            let candidates = group.streams.filter { row in
                if let url = row.url.flatMap(URL.init(string:)), urls[url] != 1 { return reject(.duplicate) }
                if let hash = row.infoHash?.lowercased(), !hash.isEmpty, files[hash]?[row.fileIdx] != 1 { return reject(.duplicate) }
                if let reason = classify(row) { return reject(reason) }
                return true
            }
            let rows = candidates.filter {
                admits(file: StreamRanking.episodeFile($0), multiple: candidates.count > 1, advancing: advancing) || reject(.file)
            }
            return rows.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: rows)
        }
        if let report {
            let total = input.reduce(0) { $0 + $1.streams.count }
            let exact = selected.reduce(0) { $0 + $1.streams.count }
            let admitted = eligible.reduce(0) { $0 + $1.streams.count }
            let reasons = Rejection.allCases.compactMap { reason in counts[reason].map { "\(reason.rawValue)=\($0)" } }
            report((["input=\(total)", "installation=\(exact)", "eligible=\(admitted)"] + reasons).joined(separator: " "))
        }
        return eligible
    }
}

// MARK: - Episode source owner

struct PreparedEpisodeLaunch: Equatable {
    let entry: LastStreamStore.Entry
    let choice: SeriesSourceSticky.Snapshot
}

extension WatchedRelease {
    fileprivate static func confirmsEpisode(_ row: CoreStream, meta: PlaybackMeta) -> Bool {
        guard let season = meta.season, let episode = meta.episode else { return false }
        return confirmsEpisode(row, season: season, episode: episode)
    }

    private enum Refusal: String, CaseIterable {
        case installation, release, service, transport, height, grade, link, title, episode, foreign, duplicate, filter
    }

    // Neither a cache probe nor the raw engine URL proves which cached
    // member was mounted. The host attests the live reference and its service.
    fileprivate static func mountedMedia(_ row: CoreStream, url: URL, meta: PlaybackMeta,
                                         verifiedCurrentHash: String?, currentService: DebridService?) -> Bool {
        if verifiedCurrentHash == nil && currentService == nil {
            return (EpisodePreparationSelection(row)?.url ?? peerMediaURL(row)) == url
        }
        guard currentService != nil, let verifiedCurrentHash, verifiedCurrentHash == row.infoHash?.lowercased(),
              torrentMemberURL(row, held: true) != nil,
              let previous = EpisodePlaybackIdentity.provenEpisodeNumbers(season: meta.season, episode: meta.episode),
              confirmsEpisode(row, season: previous.season, episode: previous.episode) else { return false }
        return permitsPeerUpgradeURL(row, url: url, season: previous.season, episode: previous.episode)
    }

    private func provesTorrentEdition(_ row: CoreStream, watching current: CoreStream, title: String) -> Bool {
        guard let namespace = Self.perFileNamespace(release), let grade, let teamKey,
              let service = StreamRanking.perFileService(current, addon: "", includeTorrent: true),
              service == StreamRanking.perFileService(row, addon: "", includeTorrent: true) else { return false }
        return [current, row].allSatisfy { item in
            let file = StreamRanking.episodeFile(item)
            guard let group = item.behaviorHints?.bingeGroup, Self.perFileNamespace(group) == namespace,
                  item.infoHash?.lowercased() == group.suffix(40).lowercased(),
                  file.grade == grade, file.teamKey == teamKey, (file.height ?? 0) >= floor else { return false }
            return StreamRanking.perFileSeries(item, title: title, required: true)
        }
    }

    func permitsPeerMember(_ row: CoreStream, base: String?, watching current: CoreStream?,
                           season: Int?, episode: Int?, title: String?, held: Bool = false) -> Bool {
        let fileSpecific = row.isTorrent && hasFileSpecificRelease
        guard installedPeer || (installedInstant && held && fileSpecific),
              sameAddonName, let base, let current, let title, !title.isEmpty,
              !StreamRanking.isEpisodeSupplement(row, watched: current.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle),
              PlaybackInstallation.token(for: base, profile: profile) == installation,
              current.behaviorHints?.bingeGroup == release,
              fileSpecific ? provesTorrentEdition(row, watching: current, title: title) : row.behaviorHints?.bingeGroup == release,
              let previous = Self.torrentMemberURL(current, held: installedInstant),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              let member = Self.memberLeaf(row), member != Self.memberLeaf(current),
              !Self.matchesEpisode(current, season: target.season, episode: target.episode),
              Self.confirmsEpisode(row, season: target.season, episode: target.episode),
              StreamRanking.witnessedSeries(row, watching: current, title: title),
              admits(file: StreamRanking.episodeFile(row)), meetsPictureFloor(row, member: member, displayed: floor),
              permitsAudio(row, confirmingSelection: true, verifiedEdition: fileSpecific) ||
                (!fileSpecific && !SourcePreferences.reading.preferredAudioOnly) else { return false }
        if let hash = current.behaviorHints?.videoHash?.lowercased(), !hash.isEmpty,
           hash == row.behaviorHints?.videoHash?.lowercased() { return false }
        if row.isTorrent {
            guard let next = Self.torrentMemberURL(row, held: held), next != previous,
                  row.infoHash?.lowercased() != current.infoHash?.lowercased() || row.fileIdx != current.fileIdx
            else { return false }
            return true
        }
        guard !held, let url = EpisodePreparationSelection(row)?.url, row.archive == nil,
              row.mediaServerLinkedFile != true, !row.isYouTubeTrailer,
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row), exact: true)
        else { return false }
        return Self.permitsPeerUpgradeURL(row, url: url, season: target.season, episode: target.episode)
    }

    // A provider reference can resolve a pack to a different URL. Reject any
    // explicit disagreement with the exact member before accepting that URL.
    static func permitsPeerUpgradeURL(_ row: CoreStream, url: URL, season: Int, episode: Int) -> Bool {
        guard url.scheme?.lowercased() == "https", let host = url.host, SourceIndexContract.isPublicPooledHost(host),
              url.port == nil || url.port == 443, Self.admitsDirectURL(url), Self.permitsPlaybackQuery(url),
              !url.pathComponents.contains(where: { ["redirect", "proxy", "unrestrict"].contains($0.lowercased()) }),
              AppleCWCard.permitsMediaLocation(url, season: season, episode: episode),
              Self.permitsCoordinates(row, season: season, episode: episode, location: url),
              let name = Self.memberLeaf(row) else { return false }
        return StreamRanking.perFileURLLabel(url).map { $0.lowercased() == name } ?? true
    }

    /// A selected, untagged track can continue on the verified episode. This
    /// never overrides a concrete mismatch from the player's track inventory.
    func permitsUnlabelledAudio(_ row: CoreStream, url: URL, base: String?, season: Int?, episode: Int?) -> Bool {
        guard row.behaviorHints?.bingeGroup == release,
              let host = url.host, SourceIndexContract.isPublicPooledHost(host),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              let name = Self.memberLeaf(row), admitsPrepared(row, url: url, base: base),
              canCheckAudioOnOpen(row, confirmingSelection: true),
              Self.matchesEpisode(row, season: target.season, episode: target.episode) else { return false }
        let member = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
        return member.isVideo && !member.isSample &&
            DebridResolve.episodeMatches(member, episode: .init(season: target.season, episode: target.episode))
    }

    // A current, mounted file can corroborate an alternate catalogue name or
    // delivery route. It cannot grant a new origin access to a private service.
    private enum Delivery: Int {
        case direct, live, languageVariant, formatSibling, otherDirect, otherLive
        var directMember: Bool { self == .direct || self == .otherDirect }
        var otherAudio: Bool { self == .otherDirect || self == .otherLive }
    }

    // A format group can gain or lose a language list between episodes. Match
    // the fixed prefix exactly and require independent evidence from both files.
    // A release team, an arbitrary suffix or a per-file identifier is not audio.
    private func changesOnlyAudio(_ row: CoreStream, watching current: CoreStream, otherAudio: inout Bool) -> Bool {
        guard let group = row.behaviorHints?.bingeGroup, group != release,
              group.utf8.count <= 512, release.utf8.count <= 512, !hasFileSpecificRelease,
              let grade, let teamKey else { return false }
        let earlier = release.split(separator: "|", omittingEmptySubsequences: false)
        let incoming = group.split(separator: "|", omittingEmptySubsequences: false)
        guard (3...15).contains(earlier.count), (3...15).contains(incoming.count),
              !earlier[0].isEmpty, earlier.prefix(3) == incoming.prefix(3),
              StreamRanking.minimumEpisodeHeight(earlier[1].lowercased()) == floor,
              StreamRanking.sourceGrade(earlier[2].lowercased()) == grade else { return false }
        func languageList(_ fields: [Substring], incoming: Bool) -> Bool {
            let suffix = fields.dropFirst(3)
            if suffix.isEmpty { return true }
            if suffix.count == 1, let value = suffix.first,
               ["unknown", "multi", "dual audio", "und"].contains(value.lowercased()) { return true }
            guard let tracks = StreamRanking.groupAudioTracks(suffix) else { return false }
            guard incoming, let desired = confirmedLanguage else { return true }
            if !tracks.contains(AudioLanguagePolicy.canonical(desired)) { otherAudio = true }
            return true
        }
        guard languageList(earlier, incoming: false), languageList(incoming, incoming: true) else { return false }
        // A provider can put both filenames in the response instead of in the links.
        // Never let a filename hint override a readable, conflicting path.
        let handles = StreamRanking.perFileURLLabel(current) == nil && StreamRanking.perFileURLLabel(row) == nil
        for member in [current, row] {
            guard let name = Self.memberLeaf(member), let url = member.playableURL,
                  StreamRanking.sourceGrade(name) == grade, StreamRanking.minimumEpisodeHeight(name) == floor,
                  StreamRanking.episodeFile(member, basename: name).teamKey == teamKey else { return false }
            if name != url.lastPathComponent.lowercased() {
                guard handles, member.behaviorHints?.filename?.lowercased() == name,
                      url.pathExtension.isEmpty, url.lastPathComponent.count >= 5 else { return false }
            }
        }
        return true
    }

    // An aggregator may promise a format across several release teams. A
    // matching file from another team is a last resort on the live request.
    // Arbitrary group names and rotating identifiers make no such promise.
    private func formatSibling(_ row: CoreStream, watching current: CoreStream, name: String?, url: URL) -> Bool {
        guard !hasFileSpecificRelease, let grade, let teamKey, let name,
              name == url.lastPathComponent.lowercased(), let mounted = Self.memberLeaf(current),
              StreamRanking.minimumEpisodeHeight(release.lowercased()) == floor,
              StreamRanking.sourceGrade(release.lowercased()) == grade,
              StreamRanking.episodeFile(current, basename: mounted).teamKey == teamKey,
              StreamRanking.sourceGrade(mounted) == grade else { return false }
        let incoming = StreamRanking.episodeFile(row, basename: name)
        guard let other = incoming.teamKey, other != teamKey, let height = incoming.height, height >= floor,
              let next = StreamRanking.sourceGrade(name), next.bonus >= grade.bonus,
              numberedFileKey == nil || numberedFileKey != incoming.numberedFileKey else { return false }
        return true
    }

    // The decoder may discover that even an advertised match is a dub.
    // Never extend that fallback to a different team in a broad format group.
    // Continue Watching can already have selected a new per-file identifier.
    // This check is only for the audio inventory of that exact launch.
    func confirmsPreparedMember(_ row: CoreStream, url: URL, title: String, season: Int?, episode: Int?) -> Bool {
        guard !requiresFileProof(row),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              row.behaviorHints?.bingeGroup == release || (usesPerFileGroups &&
                  Self.perFileNamespace(row.behaviorHints?.bingeGroup) == Self.perFileNamespace(release)),
              exactEdition(row, perFile: usesPerFileGroups),
              EpisodePreparationSelection(row)?.url == url,
              !row.indicatesLive, row.archive == nil, row.mediaServerLinkedFile != true, !row.isYouTubeTrailer,
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              Self.confirmsEpisode(row, season: target.season, episode: target.episode),
              StreamRanking.perFileSeries(row, title: title, required: true),
              let name = Self.memberLeaf(row), meetsPictureFloor(row, member: name, displayed: floor),
              Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row), exact: true)
        else { return false }
        return Self.permitsPeerUpgradeURL(row, url: url, season: target.season, episode: target.episode)
    }

    func matchesAudioFallback(_ row: CoreStream, watching current: CoreStream?, issued: Bool) -> Bool {
        guard confirmedLanguage != nil, !SourcePreferences.reading.preferredAudioOnly else { return false }
        if requiresFileProof(row) {
            // The caller already confirmed this exact direct or issued member.
            let file = StreamRanking.episodeFile(row)
            return current != nil && installedInstant && sameAddonName && !row.isTorrent &&
                teamKey != nil && file.teamKey == teamKey && grade != nil && admits(file: file, multiple: true)
        }
        if usesPerFileGroups {
            return Self.perFileNamespace(release) == Self.perFileNamespace(row.behaviorHints?.bingeGroup)
                && (exactEdition(row, perFile: true) ||
                    (issued && current.map { matchesFileEdition(row, watching: $0) } == true))
        }
        if row.behaviorHints?.bingeGroup == release {
            guard let leaf = Self.memberLeaf(row) else { return issued }
            let web = grade == .webDL && current.map { StreamRanking.episodeFile($0).grade == .webDL } == true
            return admits(file: StreamRanking.episodeFile(row, basename: StreamRanking.withoutReleasePrefix(leaf)),
                          allowWebRip: web)
        }
        var otherAudio = false
        guard let current else { return false }
        return changesOnlyAudio(row, watching: current, otherAudio: &otherAudio)
    }

    func admitsWatchedMember(_ row: CoreStream, url: URL, base: String?, watching current: CoreStream?,
                             season: Int?, episode: Int?, title: String?) -> Bool {
        witnessedDelivery(row, url: url, base: base, watching: current,
                          season: season, episode: episode, title: title)?.directMember == true
    }

    // Only the receipt can spend this proof. It also rechecks raw membership
    // and duplicate signatures against the entire, still-live installed reply.
    func admitsFreshMember(_ row: CoreStream, url: URL, base: String?, watching current: CoreStream?,
                           season: Int?, episode: Int?, title: String?) -> Bool {
        guard let delivery = witnessedDelivery(row, url: url, base: base, watching: current,
                                                season: season, episode: episode, title: title) else { return false }
        return !delivery.directMember || requiresFileProof(row)
    }

    // A stable request can name a different member of the same pack, or
    // the same index in another episode's pack. Never infer two changes at
    // once, or treat a credential change as a new file.
    private static func packPlaybackQuery(_ row: CoreStream, watching current: CoreStream) -> URL? {
        guard let before = EpisodePreparationSelection(current)?.url, let next = EpisodePreparationSelection(row)?.url,
              let host = next.host, next.scheme == "https", SourceIndexContract.isPublicPooledHost(host),
              next.pathExtension.isEmpty, let first = current.behaviorHints?.filename?.lowercased(),
              let second = row.behaviorHints?.filename?.lowercased(), first != second,
              StreamRanking.perFileTags(first) != first, StreamRanking.perFileTags(second) != second,
              let group = current.behaviorHints?.bingeGroup, group == row.behaviorHints?.bingeGroup else { return nil }
        func pack(_ url: URL) -> (endpoint: URL, collection: Int, member: Int, checked: URL)? {
            guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false), var fields = parts.queryItems else { return nil }
            let locators = fields.indices.filter { ["torrent_id", "usenet_id"].contains(fields[$0].name.lowercased()) }
            guard locators.count == 1, let locator = locators.first, fields[locator].name == fields[locator].name.lowercased(),
                  let raw = fields[locator].value, let collection = Int(raw), collection > 0, String(collection) == raw,
                  let index = fields.firstIndex(where: { $0.name == "file_id" }), let value = fields[index].value,
                  let member = Int(value), member >= 0, String(member) == value else { return nil }
            // Only an unchanged boolean option on this exact file request.
            // Include it in endpoint equality and never forward this exception
            // to generic delivery, saved links or a new destination.
            var checked = url
            if let flag = fields.firstIndex(where: { $0.name == "redirect" }) {
                let kind = fields[locator].name == "torrent_id" ? "torrents" : "usenet"
                guard parts.percentEncodedPath == "/v1/api/\(kind)/requestdl", parts.port == nil || parts.port == 443,
                      fields.count == 4, fields.contains(where: { $0.name == "token" }),
                      parts.percentEncodedQuery?.split(separator: "&").contains("redirect=true") == true else { return nil }
                var query = parts
                var items = fields
                items.remove(at: flag)
                query.queryItems = items
                guard let validated = query.url else { return nil }
                checked = validated
            }
            guard permitsPlaybackQuery(checked, live: true) else { return nil }
            fields[locator].value = nil
            fields[index].value = nil
            parts.queryItems = fields
            return parts.url.map { ($0, collection, member, checked) }
        }
        guard let old = pack(before), let new = pack(next), old.endpoint == new.endpoint else { return nil }
        if old.collection == new.collection { return old.member != new.member ? new.checked : nil }
        let source = StreamRanking.episodeFile(current), candidate = StreamRanking.episodeFile(row)
        guard old.member == new.member, source.grade != nil, source.grade == candidate.grade,
              source.teamKey != nil, source.teamKey == candidate.teamKey else { return nil }
        return new.checked
    }

    fileprivate static func distinctPackMember(_ row: CoreStream, watching current: CoreStream) -> Bool {
        packPlaybackQuery(row, watching: current) != nil
    }

    // A proxy path can carry a changing opaque handle followed by the actual
    // filename. Trust only the same mounted route, never a URL or a new host.
    private static func mountedFileProxy(_ row: CoreStream, url: URL, watching current: CoreStream, previous: URL) -> Bool {
        guard url.scheme == "https", previous.scheme == url.scheme, url.host == previous.host, url.port == previous.port,
              url.query == nil, previous.query == nil, previous.fragment == nil,
              let filename = row.behaviorHints?.filename, filename == url.lastPathComponent,
              let prior = current.behaviorHints?.filename, prior == previous.lastPathComponent, prior != filename else { return false }
        switch (StreamRanking.episodeFile(current).grade, StreamRanking.episodeFile(row).grade) {
        case (nil, nil): break
        case let (grade?, next?) where next.bonus >= grade.bonus: break
        default: return false
        }
        func route(_ link: URL) -> (path: String, key: Substring)? {
            guard let path = URLComponents(url: link, resolvingAgainstBaseURL: false)?.percentEncodedPath else { return nil }
            let parts = path.split(separator: "/", omittingEmptySubsequences: false)
            let prefix = parts.dropLast(2)
            guard prefix.last == "proxy", let key = parts.dropLast().last, (1...4096).contains(key.utf8.count),
                  !["proxy", "redirect", "resolve", "unrestrict"].contains(key.lowercased()),
                  prefix.dropFirst().dropLast().allSatisfy({ !$0.isEmpty && !$0.contains("%") &&
                      ![".", "..", "proxy", "redirect", "resolve", "unrestrict"].contains($0.lowercased()) }) else { return nil }
            let fields = key.split(separator: ".", omittingEmptySubsequences: false)
            guard fields.count <= 2 || (fields.count == 3 && ["e", "u"].contains(fields[0])),
                  fields.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { byte in
                      (65...90).contains(byte) || (97...122).contains(byte) || (48...57).contains(byte) ||
                          byte == 45 || byte == 95
                  } }) else { return nil }
            if key == "stream", parts.count == 5, let token = parts.dropFirst().first,
               (12...4096).contains(token.utf8.count),
               token.utf8.contains(where: { (48...57).contains($0) }),
               token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }),
               token.range(of: #"(?i)(?:^|[_-])(?:s[0-9]+[ ._-]?)?e(?:p)?[0-9]+"#, options: .regularExpression) == nil {
                return ("/{key}/proxy/stream", token)
            }
            return (prefix.joined(separator: "/"), key)
        }
        guard let old = route(previous), let new = route(url) else { return false }
        return old.path == new.path && old.key != new.key
    }

    // A repeated filename and a bounded transfer summary carry no independent
    // episode number. Any other text still requires ordinary member validation.
    private static func onlyMemberSummary(_ description: String?, filename: String) -> Bool {
        guard let description else { return true }
        guard description.utf8.count <= 4096 else { return false }
        var lines = description.split(maxSplits: 2, whereSeparator: \.isNewline)
        if lines.first == Substring(filename) { lines.removeFirst() }
        guard !lines.isEmpty else { return true }
        return lines.count == 1 && lines[0].replacingOccurrences(of: "\u{FE0F}", with: "", options: .literal).range(
            of: #"(?i)^(?:👤\h*[0-9]{1,8}\h+)?💾\h*[0-9]{1,6}(?:[.,][0-9]{1,3})?\h*[kmgt]i?b(?:\h+⚙\h*[\p{L}]{1,32})?$"#,
            options: .regularExpression) != nil
    }

    // An add-on can put each piece of metadata on a separate line after
    // an absolute episode number. Recognize complete fields only. Titles,
    // another episode and a different edition are never summary data.
    private static func numberedSummary(_ description: String?, filename: String) -> Bool {
        guard let description else { return true }
        guard description.utf8.count <= 4096 else { return false }
        let lines = description.split(maxSplits: 8, whereSeparator: \.isNewline)
        guard lines.count <= 8 else { return false }
        return lines.allSatisfy { line in
            let value = line.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\u{FE0F}", with: "")
            if value == filename || onlyMemberSummary(value, filename: filename) { return true }
            let audio = value.replacingOccurrences(of: #"(?i)^(?:🔊|🌐|audio\s*[:=])\h*"#, with: "",
                                                  options: .regularExpression)
            let tracks = "Audio: " + audio
            if StreamRanking.declaredAudioTracks(in: tracks[...]) != nil ||
                StreamRanking.matches(audio, #"(?i)^(?:multi(?: audio)?|dual audio|(?:[\x{1F1E6}-\x{1F1FF}]{2}[\h/,|]*){1,12})$"#) { return true }
            if StreamRanking.matches(value, #"(?i)^(?:[👤👥]\h*[0-9]{1,8}|[0-9]{1,6}(?:[.,][0-9]{1,3})?\h*[kmgt]i?b)$"#) { return true }
            if StreamRanking.matches(value, #"(?i)^(?:📺\h*)?(?:2160p|1080p|720p|480p|4k|hevc|av1|[hx]\.?26[45]|web[ .-]?dl|hdr(?:10\+?)?|10bit|8bit)(?:\h+10bit)?(?:\h*\|\h*(?:aac|ac-?3|e-?ac-?3|ddp|flac|opus|dts(?:-?hd)?|truehd)(?:\h*[257]\.1)?)?$"#) { return true }
            return StreamRanking.matches(value, #"(?i)^(?:(?:⚙|🔍)\h*[\p{L}]{2,32}(?:\.(?:si|org|net|com|io|to))?|nyaa(?:\.si)?)$"#)
                && !StreamRanking.matches(value, #"(?i)\b(?:ova|oad|specials?|movies?|extras?|recap|trailer|sample)\b"#)
        }
    }

    private static func bareFilename(_ name: String) -> Bool {
        name.range(of: #"(?i)^s[0-9]{1,4}[ ._-]?ep?[0-9]{1,4}[ ._-]+(?:[0-9]{3,4}[pi]|4k)\b"#,
                   options: .regularExpression) != nil
    }

    // A season pack can omit the series name on every member. Only a live
    // reply for the same edition with two literal, numbered files may do so.
    private func bareMember(_ row: CoreStream, at url: URL, title: String) -> Bool {
        guard let name = row.behaviorHints?.filename, name == url.lastPathComponent,
              Self.bareFilename(name),
              Self.onlyMemberSummary(row.description, filename: name),
              SourceTitleMatch.score(texts: [row.name], target: .init(title: title)) == nil
        else { return false }
        return exactEdition(row)
    }

    // Additional numbering is useful only on the mounted release. The exact
    // filename must also be the actual URL leaf. Never relax the shared
    // provider inventory parser or retain one of these unconfirmed spellings.
    private func witnessedNumbering(_ row: CoreStream, url: URL, watching current: CoreStream,
                                     season: Int, episode: Int, title: String) -> Bool {
        guard let name = row.behaviorHints?.filename, name == url.lastPathComponent,
              Self.numberedSummary(row.description, filename: name),
              Self.permitsEpisodeAsset(row),
              Self.permitsCoordinates(row, season: season, episode: episode),
              SourceTitleMatch.score(texts: [row.name], target: .init(title: title)) == nil,
              let host = url.host, SourceIndexContract.isPublicPooledHost(host), url.scheme == "https",
              let heading = row.name, AppleCWCard.permitsMedia(heading, season: season, episode: episode)
        else { return false }
        let file = DebridFile(id: 0, name: name, shortName: "", size: 0, mimetype: nil)
        guard file.isVideo, !file.isSample else { return false }
        // A title starting with a number and words precedes a resolution.
        // An adjacent padded number or another episode marker is still a range.
        // Direct delivery is safe here. A mounted provider route still
        // goes through the host, member and single-use checks below.
        if !Self.admitsDirectURL(url) {
            guard let previous = current.playableURL, url.host == previous.host, url.port == previous.port,
                  url.scheme == previous.scheme else { return false }
            let playback = Self.playbackRoute(url).map { Self.playbackRoute(previous) == $0 } == true
            guard playback || Self.mountedFileProxy(row, url: url, watching: current, previous: previous) else { return false }
        }
        let titled = name.replacingOccurrences(
            of: #"(?i)(s[0-9]{1,4}e[0-9]{1,4})\s+\p{Pd}\s+(?:[1-9][0-9]{0,2}\s+|0[0-9]{2,3}\s+\p{Pd}\s+)(\p{L}{3,}(?:\s+\p{L}+)*)[ ._-]+(?=[0-9]{3,4}[pi]\b)"#,
            with: "$1.$2.", options: .regularExpression)
        if titled != name {
            let label = DebridFile(id: 0, name: titled, shortName: "", size: 0, mimetype: nil)
            return StreamRanking.witnessedSeries(row, watching: current, title: title) &&
                DebridResolve.episodeMatches(label, episode: .init(season: season, episode: episode)) &&
                AppleCWCard.permitsMediaLocation(url.deletingLastPathComponent().appendingPathComponent(titled),
                                                 season: season, episode: episode)
        }
        // A first-season sequence may have an absolute episode number between
        // its series name and release tags. Compare the surrounding text too.
        func number(_ stream: CoreStream) -> (value: Int, series: String)? {
            guard let filename = stream.behaviorHints?.filename, filename == stream.playableURL?.lastPathComponent else { return nil }
            let text = filename.replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: #"(?i)\(([0-9]{3,4}p)\)"#, with: "[$1]", options: .regularExpression)
            guard let value = DebridFile.EpisodeHint.absoluteNumber(text),
                  let marker = text.range(of: #"(?i)\s+\p{Pd}\s+[0-9]{1,4}(?:v[0-9]{1,2})?(?=\s*\[)"#,
                                          options: .regularExpression) else { return nil }
            let series = StreamRanking.withoutReleasePrefix(String(text[..<marker.lowerBound]))
            return (value, SourceTitleMatch.normalized(series))
        }
        guard season == 1, let earlier = number(current), let next = number(row),
              earlier.value == episode - 1, next.value == episode, earlier.series == next.series,
              !next.series.isEmpty, next.series == SourceTitleMatch.normalized(title),
              StreamRanking.episodeFile(row).teamKey == teamKey,
              StreamRanking.episodeFile(current).teamKey == teamKey,
              Self.matchesEpisode(row, season: season, episode: episode) else { return false }
        return true
    }

    private func witnessedDelivery(_ row: CoreStream, url: URL, base: String?, watching current: CoreStream?,
                                    season: Int?, episode: Int?, title: String?, series: StreamRanking.WatchedSeries? = nil) -> Delivery? {
        guard installedInstant, sameAddonName, !usesPerFileGroups || requiresFileProof(row), let base, let title, !title.isEmpty,
              !StreamRanking.isEpisodeSupplement(row, watched: current?.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle),
              let current, ownsCurrent(current) else { return nil }
        let fileProof = requiresFileProof(row)
        let changedAudio = !fileProof && row.behaviorHints?.bingeGroup != release
        var otherAudio = false
        guard !changedAudio || changesOnlyAudio(row, watching: current, otherAudio: &otherAudio),
              PlaybackInstallation.token(for: base, profile: profile) == installation,
              let previous = EpisodePreparationSelection(current)?.url, EpisodePreparationSelection(row)?.url == url,
              compatibleService(row, watching: current, verifiedEdition: changedAudio || fileProof),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              !row.indicatesLive, row.archive == nil, row.mediaServerLinkedFile != true, !row.isYouTubeTrailer,
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              !Self.confirmsEpisode(current, season: target.season, episode: target.episode) else { return nil }
        otherAudio = otherAudio || !permitsAudio(row, confirmingSelection: true, verifiedEdition: changedAudio || fileProof)
        guard !otherAudio || !SourcePreferences.reading.preferredAudioOnly else { return nil }
        let query: URL
        if Self.mediaPath(previous) == Self.mediaPath(url) {
            guard let checked = Self.packPlaybackQuery(row, watching: current) else { return nil }
            query = checked
        } else { query = url }
        let name = Self.memberLeaf(row)
        guard meetsPictureFloor(row, member: name ?? "", displayed: floor) else { return nil }
        var requiresLiveNumbering = false
        var bare = false
        if name != nil {
            if Self.confirmsEpisode(row, season: target.season, episode: target.episode) {
                if !(series?.admits(row) ?? StreamRanking.witnessedSeries(row, watching: current, title: title)) {
                    guard !changedAudio, previous.host == url.host, previous.port == url.port,
                          previous.scheme == "https", url.scheme == "https",
                          let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                          bareMember(current, at: previous, title: title), bareMember(row, at: url, title: title)
                    else { return nil }
                    bare = true
                }
            } else {
                guard witnessedNumbering(row, url: url, watching: current, season: target.season,
                                         episode: target.episode, title: title) else { return nil }
                requiresLiveNumbering = true
            }
        } else {
            // No filename can be trusted beyond this episode's own response.
            guard Self.permitsCoordinates(row, season: target.season, episode: target.episode),
                  Self.matchesEpisode(row, season: target.season, episode: target.episode),
                  StreamRanking.perFileSeries(row, title: title, required: false),
                  StreamRanking.perFileSeries(current, title: title, required: false) else { return nil }
        }
        if let hash = current.behaviorHints?.videoHash?.lowercased(), !hash.isEmpty,
           hash == row.behaviorHints?.videoHash?.lowercased() { return nil }
        let web = grade == .webDL && StreamRanking.episodeFile(current).grade == .webDL
        let proxy = Self.proxyMedia(url)
        let fileProxy = url.pathComponents.contains("proxy") &&
            Self.mountedFileProxy(row, url: url, watching: current, previous: previous)
        func sameEdition(_ leaf: String) -> Bool {
            if admits(file: StreamRanking.episodeFile(row, basename: leaf), allowWebRip: web) { return true }
            // An extra bracketed credit cannot override a verified terminal team.
            let trimmed = StreamRanking.withoutReleasePrefix(leaf)
            let file = StreamRanking.episodeFile(row, basename: trimmed)
            return trimmed != leaf && teamKey != nil && teamKey == file.teamKey && admits(file: file, allowWebRip: web)
        }
        let exactEdition = sameEdition(name ?? "") && sameEdition(url.lastPathComponent.lowercased())
        // Only the edition just played can relax the audio preference. Never
        // transfer this permission to a format sibling or inferred numbering.
        guard !otherAudio || (exactEdition && !requiresLiveNumbering),
              exactEdition || formatSibling(row, watching: current, name: name, url: url),
              Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row),
                                       exact: true, witnessedProxy: proxy != nil || fileProxy, watching: current),
              let host = url.host, Self.permitsPlaybackQuery(proxy?.configuration ?? query, live: true) else { return nil }
        let sameOrigin = previous.scheme?.lowercased() == url.scheme?.lowercased()
            && previous.host?.lowercased() == host.lowercased() && previous.port == url.port
        let publicHost = SourceIndexContract.isPublicPooledHost(host)
        let continuingHTTP = previous.scheme?.lowercased() == "http" && publicHost
            && previous.host.map(SourceIndexContract.isPublicPooledHost) == true
        guard publicHost || (sameOrigin && !Self.ownDevice(host)),
              url.scheme?.lowercased() == "https" || sameOrigin || continuingHTTP,
              url.port.map({ (1...65535).contains($0) }) != false,
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        let live: Delivery = otherAudio ? .otherLive : .live
        let variant: Delivery? = changedAudio ? .languageVariant : (!exactEdition ? .formatSibling : nil)
        let route = Self.playbackRoute(url)
        let moved = route != nil && (!sameOrigin || Self.playbackRoute(previous) != route)
        if fileProof || moved {
            guard exactEdition, !bare, !requiresLiveNumbering, !changedAudio,
                  url.scheme == "https", publicHost, url.port == nil || url.port == 443,
                  proxy == nil,
                  Self.confirmsEpisode(row, season: target.season, episode: target.episode),
                  provesFiles(row, watching: current, title: title, fileProxy: fileProxy) else { return nil }
            // Only a stable, direct file on the same host can be retained
            // by this player. A resolver or proxy still requires a fresh reply.
            if fileProof, sameOrigin, route == nil, !fileProxy,
               Self.playbackRoute(previous) == nil,
               url.query == nil, previous.query == nil, url.fragment == nil, previous.fragment == nil,
               row.requestHeaders?.isEmpty != false, Self.admitsDirectURL(url), Self.admitsDirectURL(previous) {
                return otherAudio ? .otherDirect : .direct
            }
            return live
        }
        if route != nil {
            guard proxy == nil, publicHost, url.scheme == "https" else { return nil }
            return otherAudio ? .otherLive : variant ?? .live
        }
        if let variant {
            guard publicHost, sameOrigin, url.scheme == "https", proxy == nil else { return nil }
            let handle = changedAudio && url.pathExtension.isEmpty && StreamRanking.perFileURLLabel(row) == nil &&
                url.deletingLastPathComponent() == previous.deletingLastPathComponent()
            guard fileProxy || handle || Self.admitsDirectURL(url) else { return nil }
            return otherAudio ? .otherLive : variant
        }
        if fileProxy { return publicHost ? live : nil }
        if let proxy {
            let file = proxy.file
            guard publicHost, let mounted = Self.proxyMedia(previous), mounted.configuration == proxy.configuration,
                  mounted.file.host.map(SourceIndexContract.isPublicPooledHost) == true,
                  mounted.file.lastPathComponent.lowercased() == Self.memberLeaf(current),
                  mounted.file.host?.lowercased() == file.host?.lowercased(), mounted.file.port == file.port,
                  mounted.file.user == nil, mounted.file.password == nil, mounted.file.fragment == nil,
                  let name, file.lastPathComponent.lowercased() == name,
                  file.host.map(SourceIndexContract.isPublicPooledHost) == true, file.port == nil || file.port == 443,
                  !file.pathComponents.contains(where: { ["proxy", "redirect", "resolve", "unrestrict"].contains($0.lowercased()) }),
                  Self.permitsPlaybackQuery(file), Self.admitsDirectURL(file, signedQueryOnly: true),
                  AppleCWCard.permitsMediaLocation(file, season: target.season, episode: target.episode),
                  Self.permitsCoordinates(row, season: target.season, episode: target.episode, location: file)
            else { return nil }
            return live
        }
        if publicHost && url.scheme?.lowercased() == "https" && Self.admitsDirectURL(url) {
            let bareOption = parts.queryItems?.contains { $0.value?.isEmpty != false } == true
            return name == nil || bareOption || requiresLiveNumbering || bare ? live : (otherAudio ? .otherDirect : .direct)
        }
        // Neither opaque handles nor links with an unbounded signature can
        // be retained, prefetched or issued without this request's live receipt.
        if url.pathExtension.isEmpty {
            let leaf = url.lastPathComponent
            if let number = Int(leaf) {
                guard leaf.utf8.allSatisfy({ (48...57).contains($0) }), !parts.percentEncodedPath.hasSuffix("/"),
                      leaf.count > 4 ? name != nil : number == target.episode else { return nil }
            }
        }
        return live
    }

    // Opaque handles can stand for alternate deliveries of this request only.
    // Require the same mounted route and identical reply metadata. A repeat
    // of the outgoing list, even if a filter hid that copy, is not a successor.
    private func equivalentHandles(_ copies: [CoreStream], watching current: CoreStream) -> Bool {
        guard let first = copies.first, let mounted = EpisodePreparationSelection(current)?.url,
              let height = StreamRanking.watchedPictureHeight(current),
              let service = StreamRanking.perFileService(current, addon: "")
        else { return false }
        return copies.allSatisfy { row in
            guard let url = EpisodePreparationSelection(row)?.url else { return false }
            return url.scheme == mounted.scheme && url.host == mounted.host && url.port == mounted.port &&
                url.deletingLastPathComponent().path == mounted.deletingLastPathComponent().path &&
                url.pathExtension == mounted.pathExtension && StreamRanking.watchedPictureHeight(row) == height &&
                StreamRanking.perFileService(row, addon: "") == service &&
                row.name == first.name && row.description == first.description && row.behaviorHints == first.behaviorHints
        }
    }

    fileprivate func watchedMembers(_ groups: [CoreStreamSourceGroup], watching current: CoreStream,
                                    target: SourceTitleMatch.Target, directOnly: Bool, fresh: CoreStreamSourceGroup? = nil,
                                    allowing: (CoreStream) -> Bool) -> [CoreStreamSourceGroup] {
        let selected = groups.filter { PlaybackInstallation.token(for: $0.id, profile: profile) == installation }
        guard selected.count == 1, let group = selected.first, group.addon == addon else { return [] }
        // Keep one representative for each verified member, in provider order.
        // Reject contradictions before ranking, including claims on the same URL.
        let paths = Dictionary(grouping: group.streams, by: { $0.url.flatMap(URL.init(string:)).map(Self.mediaPath) })
        let series = StreamRanking.WatchedSeries(watching: current, title: target.title)
        var candidates: [(row: CoreStream, delivery: Delivery)] = []
        var betterLiveMember = false
        var plainLiveMember = false
        var plainLiveTeam = false
        func watchedTeam(_ row: CoreStream) -> Bool {
            teamKey != nil && StreamRanking.episodeFile(row).teamKey == teamKey
        }
        for row in group.streams {
            guard row.behaviorHints?.bingeGroup == release || fresh != nil || directOnly,
                  let url = row.playableURL, allowing(row),
                  let delivery = witnessedDelivery(row, url: url, base: group.id, watching: current,
                      season: target.season, episode: target.episode, title: target.title, series: series)
            else { continue }
            if directOnly && !delivery.directMember {
                if !delivery.otherAudio {
                    betterLiveMember = true
                    if series.hasPlainHeading(row) {
                        plainLiveMember = true
                        if watchedTeam(row) { plainLiveTeam = true }
                    }
                }
                continue
            }
            guard delivery.directMember || delivery == .live ||
                    (fresh?.id == group.id && fresh?.streams.contains(row) == true) else { continue }
            candidates.append((row, delivery))
        }
        let admittedPaths = Dictionary(grouping: candidates, by: { $0.row.playableURL.map(Self.mediaPath) })
        var verified: [(row: CoreStream, delivery: Delivery)] = []
        let names = Dictionary(grouping: candidates, by: { Self.memberLeaf($0.row) })
        var seen = Set<String?>(), members: [CoreStream] = [], variants: [CoreStream] = [], siblings: [CoreStream] = []
        var otherLanguage: [CoreStream] = []
        for candidate in candidates {
            let name = Self.memberLeaf(candidate.row)
            guard seen.insert(name).inserted, let all = names[name],
                  all.allSatisfy({ copy in
                      guard let url = copy.row.playableURL, let raw = paths[Self.mediaPath(url)],
                            raw.count == admittedPaths[Self.mediaPath(url)]?.count,
                            raw.allSatisfy({ Self.memberLeaf($0) == name }) else { return false }
                      return copy.delivery.directMember || raw.filter({ $0 == copy.row }).count == 1
                  }) else { continue }
            // Two distinct deliveries of the same named file can carry
            // different tracks. Compare sizes and servers within the best
            // audio tier only, after checking claims on each address.
            let heard = name == nil ? [] : all.filter { !$0.delivery.otherAudio }
            let copies = heard.isEmpty ? all : heard
            let hashes = Set(all.compactMap { $0.row.behaviorHints?.videoHash?.lowercased() })
            let sizes = Set(copies.compactMap { $0.row.behaviorHints?.videoSize }.filter { $0 > 0 })
            let services = Set(all.compactMap { copy -> String? in
                if case .identified(let id) = StreamRanking.perFileService(copy.row, addon: "") { return id }
                return nil
            })
            let destinations = Set(copies.compactMap { $0.row.playableURL.map(Self.mediaPath) })
            // Nobody named these rows, but the add-on sent them for this episode and each one passed the checks above.
            // Several servers, pictures or languages are then a choice and no contradiction.
            let service = StreamRanking.perFileService(current, addon: "")
            let choices = name == nil && hashes.isEmpty && fresh?.id == group.id && Self.memberLeaf(current) == nil
                && !Self.repeats(current, in: group)
                ? copies.filter { StreamRanking.perFileService($0.row, addon: "") == service } : []
            if !choices.isEmpty {
                let heard = choices.filter { !$0.delivery.otherAudio }
                let usable = heard.isEmpty ? choices : heard
                let like = CWInstalledSource.likeWatched(usable.map(\.row), name: current.name, description: current.description,
                                                         height: StreamRanking.watchedPictureHeight(current)).first
                if let row = usable.first(where: { $0.row == like }) { verified.append(row) }
                continue
            }
            if name == nil {
                let anonymous = group.streams.filter { $0.behaviorHints?.bingeGroup == release && Self.memberLeaf($0) == nil }
                guard anonymous.count == copies.count else { continue }
            }
            if name == nil && destinations.count > 1 {
                if hashes.isEmpty {
                    guard destinations.count == copies.count,
                          equivalentHandles(copies.map(\.row), watching: current) else { continue }
                } else {
                    guard let hash = hashes.first, hash.utf8.count == 16, hash.allSatisfy(\.isHexDigit),
                          hash.contains(where: { $0 != "0" }), let size = sizes.first,
                          copies.allSatisfy({ $0.row.behaviorHints?.videoHash?.lowercased() == hash &&
                              $0.row.behaviorHints?.videoSize == size }),
                          group.streams.filter({ $0.behaviorHints?.videoHash?.lowercased() == hash }).count == copies.count
                    else { continue }
                }
            }
            if sizes.count > 1 {
                // Independent uploads may have slightly different sizes. A
                // single address or content hash cannot claim two byte counts.
                // Add-ons can report a rounded size or the size of the entire pack.
                // Only rank those copies when the paths independently name the same file.
                guard let name, destinations.count == copies.count,
                      copies.allSatisfy({ $0.row.playableURL?.lastPathComponent.lowercased() == name })
                else { continue }
            }
            guard hashes.count <= 1, services.count <= 1,
                  !hashes.isEmpty || Set(copies.compactMap { $0.row.playableURL?.host }).count == 1,
                  !group.streams.contains(where: { row in
                      guard let hash = row.behaviorHints?.videoHash?.lowercased(), hashes.contains(hash) else { return false }
                      return Self.memberLeaf(row) != name
                  }) else { continue }
            let best = copies.max { a, b in
                if a.delivery.otherAudio != b.delivery.otherAudio { return a.delivery.otherAudio }
                let left = StreamRanking.episodeAudioPriority(a.row, desired: confirmedLanguage, text: audioText(a.row))
                let right = StreamRanking.episodeAudioPriority(b.row, desired: confirmedLanguage, text: audioText(b.row))
                if left != right { return left < right }
                if a.delivery != b.delivery { return a.delivery.rawValue > b.delivery.rawValue }
                if sizes.count > 1, let watched = current.behaviorHints?.videoSize, watched > 0,
                   let first = a.row.behaviorHints?.videoSize, first > 0,
                   let second = b.row.behaviorHints?.videoSize, second > 0 {
                    return abs(first - watched) > abs(second - watched)
                }
                let sized = (a.row.behaviorHints?.videoSize ?? 0) > 0
                if sized != ((b.row.behaviorHints?.videoSize ?? 0) > 0) { return !sized }
                let firstPlain = series.hasPlainHeading(a.row)
                if firstPlain != series.hasPlainHeading(b.row) { return !firstPlain }
                return StreamRanking.score(a.row) < StreamRanking.score(b.row)
            }
            if let best { verified.append(best) }
        }
        if candidates.count > 1 && !verified.isEmpty {
            // Contradictory mirrors cannot be opened, but they still show
            // that a much smaller file of this format is likely an extra.
            let full = Set(fullEpisodes(candidates.map(\.row), watching: current).compactMap(\.url))
            verified.removeAll { !full.contains($0.row.url ?? "") }
        }
        if verified.count > 1 || plainLiveMember {
            // A folder label is a tie-breaker after audio and release.
            if betterLiveMember || verified.contains(where: { !$0.delivery.otherAudio }) {
                verified.removeAll { $0.delivery.otherAudio }
            }
            if teamKey != nil {
                let own = verified.filter { watchedTeam($0.row) }
                if !own.isEmpty || plainLiveTeam {
                    verified = own
                    plainLiveMember = plainLiveTeam
                }
            } else if verified.count > 1 {
                let matching = Set(matchingEnding(verified.map(\.row), watching: current).compactMap(\.url))
                verified.removeAll { !matching.contains($0.row.url ?? "") }
            }
            let plain = verified.filter { series.hasPlainHeading($0.row) }
            if !plain.isEmpty || plainLiveMember { verified = plain }
        }
        for best in verified {
            switch best.delivery {
            case .direct, .live: members.append(best.row)
            case .languageVariant: variants.append(best.row)
            case .formatSibling: siblings.append(best.row)
            case .otherDirect, .otherLive: otherLanguage.append(best.row)
            }
        }
        if members.isEmpty { members = variants.isEmpty ? siblings : variants }
        if members.isEmpty && !betterLiveMember { members = otherLanguage }
        members = preferredEdition(members, watching: current)
        if members.count > 1, members.contains(where: requiresFileProof), let language = confirmedLanguage {
            let preferred = members.filter { row in
                let text = StreamRanking.EpisodeAudioText(row, series: target.title, episode: episodeTitle)
                return StreamRanking.episodeAudioPriority(row, desired: language, text: text) > 0
            }
            if !preferred.isEmpty { members = preferred }
        }
        return members.isEmpty ? [] : [.init(id: group.id, addon: group.addon, streams: members)]
    }

    func compatibleService(_ row: CoreStream, watching current: CoreStream, verifiedEdition: Bool = false) -> Bool {
        let same = verifiedEdition || row.behaviorHints?.bingeGroup == release
        let mounted = StreamRanking.perFileService(current, addon: addon, includeTorrent: same)
        let next = StreamRanking.perFileService(row, addon: addon, includeTorrent: same)
        if same {
            if case .identified = mounted, case .identified = next { return mounted == next }
            return true
        }
        guard let mounted, let next else { return false }
        return mounted != .unlabelled && next == mounted
            && StreamRanking.perFileService(current, addon: "") == mounted
            && StreamRanking.perFileService(row, addon: "") == mounted
    }

    /// The watched add-on can use a handle instead of a filename. It still
    /// has to name the requested episode independently of that address.
    fileprivate func permitsOffer(_ row: CoreStream, url: URL, target: EpisodeSourceReceipt.DirectNext,
                                  fileEpisode: Int) -> Bool {
        guard let previous = EpisodePreparationSelection(target.current)?.url,
              url.scheme == "https", url.port == nil || url.port == 443, url.fragment == nil,
              let host = url.host, SourceIndexContract.isPublicPooledHost(host),
              row.archive == nil, row.mediaServerLinkedFile != true,
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              Self.permitsPlaybackQuery(url, live: true), target.permitsRetry(row),
              Self.mediaPath(url) != Self.mediaPath(previous) else { return false }
        let marked = StreamRanking.advertisesCache(StreamRanking.signature(row))
        let prior = previous.scheme == "https" && previous.host == host && previous.port == url.port
        let proxy = url.pathComponents.contains("proxy") && Self.mountedFileProxy(row, url: url, watching: target.current, previous: previous)
        guard Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row), exact: prior && marked,
                                       witnessedProxy: proxy, watching: target.current) else { return false }
        if Self.admitsDirectURL(url) { return true }
        guard marked, !url.lastPathComponent.isEmpty, !url.path.hasSuffix("/") else { return false }
        if let route = Self.playbackRoute(url) { return prior && route == Self.playbackRoute(previous) }
        if let number = Int(url.lastPathComponent), url.lastPathComponent.count <= 4, number != fileEpisode { return false }
        return proxy || url.pathExtension.isEmpty || ["mkv", "mp4", "webm", "m4v", "mov", "m3u8"].contains(url.pathExtension.lowercased())
    }

    /// A whole season, a special or a featurette names no episode, so nothing tells that it is the next one.
    private static func carriesNumber(_ name: String?, of show: String, following previous: String?) -> Bool {
        if CWInstalledSource.label(name) != nil || CWInstalledSource.runningNumber(name) != nil
            || CWInstalledSource.looseNumber(name) != nil || CWInstalledSource.plainNumber(name, of: show) != nil {
            return true
        }
        // Some series use air dates or "Part 2" throughout. Require that convention in both names.
        guard let name, let previous else { return false }
        for format in [#"(?i)\bpart[ ._-]*[0-9]{1,4}\b"#,
                       #"(?<![0-9])(?:(?:19|20)[0-9]{2}[ ._-][01][0-9][ ._-][0-3][0-9]|[0-3][0-9][ ._-][01][0-9][ ._-](?:19|20)[0-9]{2})(?![0-9])"#] {
            if let now = name.range(of: format, options: .regularExpression),
               let old = previous.range(of: format, options: .regularExpression),
               name[now].filter(\.isNumber) != previous[old].filter(\.isNumber) { return true }
        }
        return false
    }

    /// An answer that holds the running address again is the last episode's list, so its rows say nothing of this one.
    private static func repeats(_ current: CoreStream, in group: CoreStreamSourceGroup) -> Bool {
        guard let mounted = EpisodePreparationSelection(current)?.url else { return true }
        return group.streams.contains { EpisodePreparationSelection($0).map { mediaPath($0.url) } == mediaPath(mounted) }
    }

    fileprivate func goesOnWithAnswers(_ current: CoreStream, to row: CoreStream) -> Bool {
        knowsOnlyAnswers || (Self.memberLeaf(current) == nil && Self.memberLeaf(row) == nil)
    }

    /// The watched link had no file name that tells its release, and no group or one that is gone. The same add-on answered
    /// for exactly this episode, so its row is believed unless it names another episode, show or language, a lower picture,
    /// or an extra.
    @MainActor fileprivate func answers(_ row: CoreStream, url: URL, target: EpisodeSourceReceipt.DirectNext) -> Bool {
        let current = target.current
        guard goesOnWithAnswers(current, to: row), ownsCurrent(current), target.audio == observedAudio,
              !CWInstalledSource.groupNamesOther(row, than: current.behaviorHints?.bingeGroup, heard: confirmedLanguage, floor: floor),
              let mounted = EpisodePreparationSelection(current)?.url, EpisodePreparationSelection(row)?.url == url,
              [row.name, row.description, row.behaviorHints?.filename, row.url].allSatisfy({ ($0?.utf8.count ?? 0) <= 4096 }),
              row.archive == nil, row.mediaServerLinkedFile != true,
              !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
              Self.permitsPlaybackQuery(url, live: true), target.permitsRetry(row) else { return false }
        let sameHost = url.scheme == mounted.scheme && url.host == mounted.host && url.port == mounted.port
        guard let host = url.host, !Self.ownDevice(host),
              sameHost || (!ProfileStore.activeIsKids() && SourceIndexContract.isPublicPooledHost(host)
                            && (url.scheme == "https" || (mounted.scheme == "http"
                                && mounted.host.map(SourceIndexContract.isPublicPooledHost) == true))),
              !CWInstalledSource.namesAnotherEpisode(row, than: (target.season, target.episode), after: .init(
                name: current.name, description: current.description, url: mounted, episode: target.watchedEpisode,
                title: episodeTitle, show: target.title)),
              Self.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row), exact: sameHost, watching: current),
              Self.matchesEpisode(row, season: target.season, episode: target.episode),
              Self.memberLeaf(row) == nil || (Self.confirmsEpisode(row, season: target.season, episode: target.episode)
                                                && (StreamRanking.witnessedSeries(row, watching: current, title: target.title)
                                                    || StreamRanking.perFileSeries(row, title: target.title, required: true,
                                                        watchedYear: CWInstalledSource.seriesYear(current.behaviorHints?.filename)))),
              !StreamRanking.isEpisodeSupplement(row, watched: current.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle),
              AppleCWCard.meetsHistoryFloor(row, floor: floor, remembered: StreamRanking.watchedPictureHeight(current) == nil),
              SourceTitleMatch.passes(texts: [row.behaviorHints?.filename, row.description, row.name],
                                      target: .init(title: target.title, season: target.season, episode: target.episode),
                                      threshold: SourcePreferences.shared.titleMatchThreshold),
              StreamRanking.permitsEpisodeHeadings(row, title: target.title, watchedFilename: nil, watching: current)
        else { return false }
        return CWInstalledSource.Continuity(release: nil, language: confirmedLanguage,
                                            titles: [target.title, target.episodeTitle].compactMap { $0 })
            .admits(row, cached: []) && passesPlaybackFilters(row)
    }

    @MainActor fileprivate func answer(in group: CoreStreamSourceGroup, target: EpisodeSourceReceipt.DirectNext,
                                       pin: ResolvedPin?, rank: ([CoreStreamSourceGroup]) -> [CoreStream]) -> CoreStream? {
        guard let mounted = EpisodePreparationSelection(target.current)?.url, target.excluded.contains(mounted),
              group.addon == addon, PlaybackInstallation.token(for: group.id, profile: profile) == installation,
              !Self.repeats(target.current, in: group) else { return nil }
        let rows = group.streams.filter { row in
            guard let url = EpisodePreparationSelection(row)?.url, answers(row, url: url, target: target) else { return false }
            return pin.map { SourcePinStore.matches(row, addon: addon, groupID: group.id, pin: $0) } ?? true
        }
        let ranked = rank([.init(id: group.id, addon: group.addon, streams: rows)])
        if pin != nil || SourcePreferences.reading.useAddonOrder { return ranked.first }
        let allowed = rows.filter(ranked.contains)
        let heard = allowed.filter { StreamRanking.episodeAudioPriority($0, desired: confirmedLanguage) > 0 }
        return CWInstalledSource.likeWatched(heard.isEmpty ? allowed : heard, name: target.current.name,
                                             description: target.current.description,
                                             height: StreamRanking.watchedPictureHeight(target.current)).first
    }

    fileprivate func offeredMembers(_ group: CoreStreamSourceGroup, target: EpisodeSourceReceipt.DirectNext,
                                    pin: ResolvedPin?, chooser: AppleCWSourceChoice) async -> [CoreStream] {
        let current = target.current
        guard installedInstant, sameAddonName, group.addon == addon, target.audio == observedAudio, ownsCurrent(current),
              let mounted = EpisodePreparationSelection(current)?.url, target.excluded.contains(mounted),
              PlaybackInstallation.token(for: group.id, profile: profile) == installation else { return [] }
        let series = StreamRanking.WatchedSeries(watching: current, title: target.title)
        let watchedName = current.behaviorHints?.filename
        let year = CWInstalledSource.seriesYear(watchedName)
        var paths: [String: Int] = [:]
        for row in group.streams {
            if let url = row.url.flatMap(URL.init(string:)) { paths[Self.mediaPath(url), default: 0] += 1 }
        }
        let eligible = group.streams.filter { row in
            guard !Task.isCancelled, [row.name, row.description, row.behaviorHints?.filename, row.url].allSatisfy({ ($0?.utf8.count ?? 0) <= 4096 }),
                  let url = EpisodePreparationSelection(row)?.url, paths[Self.mediaPath(url)] == 1,
                  pin.map({ SourcePinStore.matches(row, addon: addon, groupID: group.id, pin: $0) }) ?? true,
                  let label = chooser.reading(of: row), permitsOffer(row, url: url, target: target, fileEpisode: label.episode),
                  !StreamRanking.isEpisodeSupplement(row, watched: current.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle),
                  let member = Self.memberLeaf(row),
                  target.followsFileCount || CWInstalledSource.agreesWithCatalogue(row.behaviorHints?.filename, following: watchedName,
                                                                                     show: target.title, season: target.season, episode: target.episode,
                                                                                     opensSeason: target.opensSeason),
                  (!target.crossesGap && Self.carriesNumber(row.behaviorHints?.filename, of: target.title, following: watchedName))
                    || Self.confirmsEpisode(row, season: target.season, episode: target.episode)
            else { return false }
            let file = DebridFile(id: 0, name: member, shortName: "", size: 0, mimetype: nil)
            guard file.isVideo, !file.isSample else { return false }
            if let hash = row.behaviorHints?.videoHash?.lowercased(), !hash.isEmpty,
               hash == current.behaviorHints?.videoHash?.lowercased() { return false }
            if series.admits(row) { return true }
            guard StreamRanking.permitsEpisodeHeadings(row, title: target.title, watchedFilename: watchedName, watching: current)
            else { return false }
            return StreamRanking.perFileSeries(row, title: target.title, required: true, watchedYear: year)
                || CWInstalledSource.numberedMember(row.behaviorHints?.filename, following: watchedName, show: target.title)
        }
        // The same file from a second service is another offer of it, so a name has to be unique within its service only.
        var services: [StreamRanking.PerFileService?] = []
        for service in eligible.map({ StreamRanking.perFileService($0, addon: "") }) where !services.contains(service) { services.append(service) }
        return services.flatMap { service in
            func own(_ rows: [CoreStream]) -> [CoreStream] { rows.filter { StreamRanking.perFileService($0, addon: "") == service } }
            return uniqueMembers(own(eligible), in: own(group.streams))
        }
    }

    /// Only a direct, immediate successor from the final owned reply may use a
    /// different edition. Keep speculative preparation and saved picks separate.
    @MainActor fileprivate func providerNext(_ group: CoreStreamSourceGroup, target: EpisodeSourceReceipt.DirectNext,
        displayed: Int, rank: ([CoreStreamSourceGroup]) -> [CoreStream])
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        var refused: [Refusal: Int] = [:]
        defer {
            if !refused.isEmpty {
                let counts = Refusal.allCases.compactMap { key in refused[key].map { "\(key.rawValue)=\($0)" } }
                DiagnosticsLog.log("binge", "continuation refused " + counts.joined(separator: " "))
            }
        }
        guard installedInstant, sameAddonName, group.addon == addon,
              PlaybackInstallation.token(for: group.id, profile: profile) == installation else {
            refused[.installation] = group.streams.count
            return nil
        }
        let current = target.current
        guard !release.isEmpty, current.behaviorHints?.bingeGroup == release, observedAudio == target.audio,
              let mounted = EpisodePreparationSelection(current)?.url, target.excluded.contains(mounted) else {
            refused[.service] = group.streams.count
            return nil
        }
        let blocked = Set(target.excluded.map(Self.mediaPath))
        let title = SourceTitleMatch.Target(title: target.title, season: target.season, episode: target.episode)
        let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true))
        // A refused episode still proves the release exists. A bonus clip does not.
        let hasRelease = group.streams.contains {
            $0.behaviorHints?.bingeGroup == release &&
                !StreamRanking.isEpisodeSupplement($0, watched: current.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle)
        }
        let matchesCatalogue = StreamRanking.perFileSeries(current, title: target.title, required: true)
        let series = StreamRanking.WatchedSeries(watching: current, title: target.title)
        var paths: [String: Int] = [:]
        for row in group.streams {
            if let url = row.url.flatMap(URL.init(string:)) { paths[Self.mediaPath(url), default: 0] += 1 }
        }
        var tiers: [URL: Int] = [:]
        func refusal(_ row: CoreStream) -> Refusal? {
            if (target.selectedByViewer || hasRelease || confirmedLanguage == nil) && row.behaviorHints?.bingeGroup != release { return .release }
            if row.behaviorHints?.bingeGroup == release {
                guard series.admits(row) else { return .title }
            } else if !matchesCatalogue { return .title }
            guard [row.name, row.description, row.behaviorHints?.filename, row.url].allSatisfy({ ($0?.utf8.count ?? 0) <= 4096 }),
                  let groupID = row.behaviorHints?.bingeGroup, !groupID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  let url = EpisodePreparationSelection(row)?.url, !row.isTorrent, !row.isUsenet,
                  row.mediaServerLinkedFile != true, row.archive == nil,
                  !StreamRanking.deniesInstant(row, StreamRanking.signature(row)) else { return .transport }
            guard url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
                  let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                  permitsDelivery(row, url: url),
                  let name = Self.memberLeaf(row), name == url.lastPathComponent.lowercased() ||
                    (groupID == release && StreamRanking.perFileURLLabel(row) == nil) else { return .link }
            guard paths[Self.mediaPath(url)] == 1, !blocked.contains(Self.mediaPath(url)), target.permitsRetry(row)
            else { return .duplicate }
            if let hash = row.behaviorHints?.videoHash?.lowercased(), !hash.isEmpty,
               hash == current.behaviorHints?.videoHash?.lowercased() { return .duplicate }
            guard compatibleService(row, watching: current) else { return .service }
            guard meetsPictureFloor(row, member: name, displayed: displayed) else { return .height }
            if groupID != release {
                guard StreamRanking.perFileSeries(row, title: target.title, required: true),
                      SourceTitleMatch.score(texts: [name], target: title) == 100 else { return .title }
            }
            guard !StreamRanking.isEpisodeSupplement(row, watched: current.behaviorHints?.videoSize ?? 0, episodeTitle: episodeTitle),
                  Self.confirmsEpisode(row, season: target.season, episode: target.episode) else { return .episode }
            guard permitsAudio(row, confirmingSelection: true) else { return .foreign }
            let advertised = confirmedLanguage.map {
                StreamRanking.advertisesAudio(row, language: $0, text: audioText(row)) || StreamRanking.declaredEpisodeAudio(row, language: $0) != nil
            } ?? false
            if let pin, !SourcePinStore.matches(row, addon: addon, groupID: group.id, pin: pin) { return .filter }
            let next = StreamRanking.episodeFile(row)
            let team = teamKey != nil && teamKey == next.teamKey
            if ProfileStore.activeIsKids(), !team, url.host != mounted.host { return .link }
            if groupID == release {
                guard admits(file: next) else { return .grade }
                tiers[url] = team ? 1 : 2
            } else {
                guard let grade, let incoming = next.grade, incoming.bonus >= grade.bonus else { return .grade }
                tiers[url] = team ? 3 : (advertised ? 4 : 5)
            }
            return nil
        }
        let eligible = group.streams.filter { row in
            guard let reason = refusal(row) else { return true }
            refused[reason, default: 0] += 1
            return false
        }
        if eligible.isEmpty && hasRelease {
            let direct = watchedMembers([group], watching: current, target: title, directOnly: true) { row in
                guard let url = row.playableURL, !blocked.contains(Self.mediaPath(url)), target.permitsRetry(row) else { return false }
                return pin.map { SourcePinStore.matches(row, addon: addon, groupID: group.id, pin: $0) } ?? true
            }
            guard !direct.isEmpty else { return nil }
            let selected = rank(direct)
            guard !selected.isEmpty else { return nil }
            refused.removeAll()
            return (direct, selected)
        }
        guard !eligible.isEmpty else { return nil }
        let members = uniqueMembers(eligible, in: group.streams)
        if members.count < eligible.count { refused[.duplicate, default: 0] += eligible.count - members.count }
        guard !members.isEmpty else { return nil }
        func provider(_ rows: [CoreStream]) -> CoreStreamSourceGroup {
            .init(id: group.id, addon: group.addon, streams: rows)
        }
        let ranked = rank([provider(members)])
        if ranked.count < members.count { refused[.filter, default: 0] += members.count - ranked.count }
        guard let tier = ranked.compactMap({ $0.playableURL.flatMap { tiers[$0] } }).min() else { return nil }
        // A tag in an add-on heading never outranks the watched release.
        // Choose the best tier left by live filters, then compare headings.
        let peers = ranked.filter { $0.playableURL.flatMap { tiers[$0] } == tier }
        let selected = StreamRanking.preferringPlainHeadings(peers, watching: current, title: target.title)
        guard Set(selected.compactMap { $0.behaviorHints?.bingeGroup }).count == 1 else {
            refused[.duplicate, default: 0] += selected.count
            return nil
        }
        DiagnosticsLog.log("binge", "continuing tier=\(tier) rows=\(selected.count)")
        return ([provider(selected)], selected)
    }
}

extension EpisodeSourceReceipt.DirectNext {
    static func refusal(of row: CoreStream, cause: RefusedFile.Cause = .audio) -> RefusedFile {
        // These identifiers live only for the attempted transition. A match can
        // only exclude a file, never authorize playback or identify the episode.
        let digest = row.behaviorHints?.videoHash?.lowercased()
        return RefusedFile(cause: cause, location: row.playableURL.map { WatchedRelease.mediaPath($0).hashValue },
                           filename: WatchedRelease.memberLeaf(row)?.hashValue,
                           videoHash: digest.flatMap { $0.isEmpty ? nil : $0.hashValue })
    }

    // URL signatures can rotate between attempts. A second delivery address can
    // also describe exactly the file whose decoded audio was already refused.
    func permitsRetry(_ row: CoreStream) -> Bool {
        if let url = EpisodePreparationSelection(row)?.url {
            guard !excluded.contains(where: { prior in
                WatchedRelease.mediaPath(prior) == WatchedRelease.mediaPath(url) &&
                    !(prior == current.playableURL && WatchedRelease.distinctPackMember(row, watching: current))
            }) else { return false }
        } else if !rejected.isEmpty { return false }
        guard !rejected.isEmpty else { return true }
        let file = Self.refusal(of: row)
        return !rejected.contains { prior in
            (file.location != nil && file.location == prior.location) ||
            (file.videoHash != nil && file.videoHash == prior.videoHash) ||
            (file.filename != nil && file.filename == prior.filename)
        }
    }
}

extension WatchedRelease {
    // Only persistent direct media may survive from preparation to playback.
    // A short-lived provider action must come from this advance's own reply.
    // An add-on can label each episode with a different file hash. Reuse only
    // the proved direct member of the watched edition, never the changed group alone.
    fileprivate func changedFileGroup(_ row: CoreStream) -> Bool {
        guard usesPerFileGroups, let group = row.behaviorHints?.bingeGroup, group != release else { return false }
        return Self.perFileNamespace(group) == Self.perFileNamespace(release)
    }

    fileprivate func directSuccessors(_ groups: [CoreStreamSourceGroup], watching current: CoreStream,
                                      title: String, target: DebridEpisode) -> [CoreStreamSourceGroup] {
        guard usesPerFileGroups, let prior = EpisodePreparationSelection(current)?.url, ownsCurrent(current),
              sameAddonName, let grade, StreamRanking.episodeFile(current).grade == grade,
              groups.contains(where: { $0.streams.contains(where: changedFileGroup) }) else { return [] }
        // Check the original reply for contradictory members before applying any viewer filter.
        let verified = directNextGroups(groups, title: title, season: target.season, episode: target.episode,
                                        watching: current, audio: observedAudio, excluding: [prior])
        return verified.compactMap { group in
            guard group.addon == addon else { return nil }
            let rows = group.streams.filter { row in
                guard changedFileGroup(row), let url = EpisodePreparationSelection(row)?.url,
                      Self.admitsDirectURL(url, signedQueryOnly: true),
                      matchesFileEdition(row, watching: current),
                      Self.confirmsEpisode(row, season: target.season, episode: target.episode),
                      let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                      !url.pathComponents.contains(where: { ["redirect", "resolve", "unrestrict"].contains($0.lowercased()) })
                else { return false }
                return true
            }
            return rows.isEmpty ? nil : CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: rows)
        }
    }

    func admitsRetainedMember(_ row: CoreStream, url: URL, base: String?, watching current: CoreStream?,
                              season: Int?, episode: Int?, title: String?) -> Bool {
        guard let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              Self.confirmsEpisode(row, season: target.season, episode: target.episode) else { return false }
        if changedFileGroup(row) {
            guard let base, let current, let title, EpisodePreparationSelection(row)?.url == url else { return false }
            return !directSuccessors([.init(id: base, addon: addon, streams: [row])],
                                     watching: current, title: title,
                                     target: .init(season: target.season, episode: target.episode)).isEmpty
        }
        if let current, requiresFileProof(row) || (!usesPerFileGroups && current.behaviorHints?.bingeGroup == release),
           EpisodePreparationSelection(current) != nil {
            return admitsWatchedMember(row, url: url, base: base, watching: current,
                                       season: season, episode: episode, title: title)
        }
        if let name = Self.memberLeaf(row), Self.bareFilename(name) { return false }
        return !requiresFileProof(row) && admitsPrepared(row, url: url, base: base)
    }

    /// The answer kept for an episode also names the other files of the watched format: another team, or the same
    /// team under another language list. A plain lasting link to one of them opens from it too.
    func admitsRetainedSibling(_ row: CoreStream, url: URL, base: String?, watching current: CoreStream?,
                               season: Int?, episode: Int?, title: String?) -> Bool {
        guard Self.admitsDirectURL(url), !requiresFileProof(row),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode),
              Self.confirmsEpisode(row, season: target.season, episode: target.episode),
              let delivery = witnessedDelivery(row, url: url, base: base, watching: current,
                                               season: season, episode: episode, title: title) else { return false }
        return delivery == .formatSibling || row.behaviorHints?.bingeGroup != release
    }

    /// A file of another team, or one that its name or the format's language list gives in another language.
    func isLastResort(_ row: CoreStream, watching current: CoreStream) -> Bool {
        if let teamKey, let team = StreamRanking.episodeFile(row).teamKey, team != teamKey { return true }
        if let confirmedLanguage, StreamRanking.continuityLanguageMismatch(row, desired: confirmedLanguage) { return true }
        var otherAudio = false
        return changesOnlyAudio(row, watching: current, otherAudio: &otherAudio) && otherAudio
    }
}

extension EpisodeSourceReceipt {
    /// Called only inside the player's admitted automatic branch. An intentional
    /// skip, a stale catalogue coordinate or a different transport is not this case.
    func expectDirectNext(from meta: PlaybackMeta, route: WholeEpisodeRoute, rows: [AppleManualEpisodeNavigationCandidate],
                          current: CoreStream?, url: URL?, exhausted: Set<URL>, audio: String?, episodeTitle: String? = nil,
                          verifiedCurrentHash: String? = nil, currentService: DebridService? = nil) {
        guard !route.skipsEpisodes, WatchedRelease.isSuccessor(videoID, after: meta.videoId, route: route),
              let next = route.next, rows.indices.contains(next),
              rows[next].id == videoID, let season = rows[next].season, let episode = rows[next].episode,
              let current, let url,
              WatchedRelease.mountedMedia(current, url: url, meta: meta, verifiedCurrentHash: verifiedCurrentHash,
                                          currentService: currentService) else { return }
        directNext = DirectNext(seriesID: meta.libraryId, title: meta.name, season: season, episode: episode,
                                current: current, excluded: exhausted.union([url]), audio: TrackLanguage(audio ?? "")?.base ?? "und",
                                watchedURL: url, numberedCurrent: WatchedRelease.confirmsEpisode(current, meta: meta),
                                currentCachedService: currentService, followsFileCount: Self.usesFileCount(current, meta),
                                opensSeason: episode == 1 && meta.season != season, watchedEpisode: meta.episode)
        directNext?.episodeTitle = episodeTitle
    }

    fileprivate static func usesFileCount(_ row: CoreStream, _ source: PlaybackMeta) -> Bool {
        guard EpisodePreparationSelection(row) != nil, let season = source.season, let number = source.episode,
              let name = row.behaviorHints?.filename, name.utf8.count <= 1024 else { return false }
        if let label = CWInstalledSource.label(name) {
            return label.season != season || label.number != number
        }
        let running = CWInstalledSource.runningNumber(name) ?? CWInstalledSource.plainNumber(name, of: source.name)
        return running.map { $0 != number } ?? false
    }

    /// A tap or remote selection identifies its own episode. It need not be
    /// adjacent to the one playing and confers no right to infer another file.
    func expectSelectedEpisode(from meta: PlaybackMeta, rows: [AppleManualEpisodeNavigationCandidate],
                               current: CoreStream?, url: URL?, exhausted: Set<URL>,
                               choice: SeriesSourceSticky.Snapshot?, releaseDate: Date? = nil, episodeTitle: String? = nil,
                               verifiedCurrentHash: String? = nil, currentService: DebridService? = nil) {
        guard directNext == nil, meta.usesSeriesLifecycle, let choice, choice.seriesKey == meta.libraryId,
              !videoID.isEmpty, videoID != meta.videoId, releaseDate.map({ $0 <= Date() }) ?? true,
              let current, let url, let watched = owner.watchedRelease(choice, watching: current, seriesTitle: meta.name),
              watched.ownsCurrent(current),
              WatchedRelease.mountedMedia(current, url: url, meta: meta, verifiedCurrentHash: verifiedCurrentHash,
                                          currentService: currentService),
              let row = rows.first(where: { $0.id == videoID }),
              let target = EpisodePlaybackIdentity.provenEpisodeNumbers(season: row.season, episode: row.episode),
              (target.season != meta.season || target.episode != meta.episode),
              rows.lazy.filter({ $0.id == row.id || ($0.season == row.season && $0.episode == row.episode) }).prefix(2).count == 1
        else { return }
        let follows = WatchedRelease.isSuccessor(videoID, after: meta.videoId, in: rows.map { ($0.id, $0.season, $0.episode) })
        directNext = DirectNext(seriesID: meta.libraryId, title: meta.name, season: target.season, episode: target.episode,
                                current: current, excluded: exhausted.union([url]), audio: watched.observedAudio,
                                watchedURL: url, numberedCurrent: WatchedRelease.confirmsEpisode(current, meta: meta),
                                currentCachedService: currentService, selectedByViewer: true,
                                followsFileCount: Self.usesFileCount(current, meta),
                                crossesGap: meta.season != target.season && !follows,
                                opensSeason: target.episode == 1 && meta.season != target.season && follows,
                                watchedEpisode: meta.episode)
        directNext?.episodeTitle = episodeTitle
    }

    /// The proposed file is mounted before it earns the episode identity.
    /// Preserve only the outgoing witness for an explicit Retry or audio change,
    /// never a rejected URL, candidate list or spent playback permission.
    struct ViewerRetry {
        fileprivate let owner: EpisodeSourceOwner
        let source: CoreStream
        let watchedURL: URL
        fileprivate let seriesID: String
        fileprivate let from: String
        fileprivate let target: String
        fileprivate let season: Int
        fileprivate let episode: Int
        fileprivate let installation: String
        let currentCachedService: DebridService?
    }

    func viewerRetry(from meta: PlaybackMeta?, choice: SeriesSourceSticky.Snapshot?) -> ViewerRetry? {
        guard let meta, let target = directNext, target.seriesID == meta.libraryId,
              let choice, choice.seriesKey == target.seriesID, let proof = owner.watchedRelease(choice, watching: target.current, seriesTitle: target.title, episodeTitle: target.episodeTitle),
              proof.ownsCurrent(target.current) else { return nil }
        guard let watchedURL = target.watchedURL ?? target.current.playableURL,
              target.excluded.contains(watchedURL) else { return nil }
        return ViewerRetry(owner: owner, source: target.current, watchedURL: watchedURL,
                           seriesID: meta.libraryId, from: meta.videoId, target: videoID,
                           season: target.season, episode: target.episode, installation: proof.installation,
                           currentCachedService: target.currentCachedService)
    }

    func restartSelection(_ retry: ViewerRetry, from meta: PlaybackMeta?,
                          rows: [AppleManualEpisodeNavigationCandidate], choice: SeriesSourceSticky.Snapshot?,
                          exhausted: Set<URL>, releaseDate: Date? = nil,
                          verifiedCurrentHash: String? = nil, currentService: DebridService? = nil) -> Bool {
        guard directNext == nil, retry.owner.isCurrent, retry.target == videoID, let meta, retry.from == meta.videoId,
              retry.seriesID == meta.libraryId, let choice, choice.installation == retry.installation,
              retry.currentCachedService == currentService,
              let target = rows.first(where: { $0.id == videoID }),
              target.season == retry.season, target.episode == retry.episode else { return false }
        expectSelectedEpisode(from: meta, rows: rows, current: retry.source, url: retry.watchedURL,
                              exhausted: exhausted, choice: choice, releaseDate: releaseDate,
                              verifiedCurrentHash: verifiedCurrentHash, currentService: currentService)
        return directNext != nil
    }

    /// Keep a single, directly playable fallback after normal preparation misses.
    /// Only the watched installation can contribute. The player ranks it again at Next.
    func considerAlternate(_ video: CoreVideo, from source: PlaybackMeta?,
                           groups: [CoreStreamSourceGroup], providers: [EpisodeSourceProvider],
                           choice: SeriesSourceSticky.Snapshot?, deadline: TimeInterval) async {
        guard let source, directNext != nil, providers.count == 1, let provider = providers.first,
              provider.matchesWatchedInstallation == true, groups.count == 1, let group = groups.first,
              group.id == provider.source.base, !group.streams.isEmpty, owner.isCurrent,
              !Task.isCancelled, ProcessInfo.processInfo.systemUptime < deadline else { return }
        acceptWatched(group, seriesID: source.libraryId, provider: provider, deadline: deadline)
        preparedAlternate = await prepareNext(video, from: source, choice: choice, deadline: deadline) {
            $0.flatMap(\.streams)
        }
    }

    /// No probe or pre-open. A resolver, playback handle or signed link
    /// needs another answer at the press, even when it won the early list.
    func prepareNext(_ video: CoreVideo, from source: PlaybackMeta?, choice: SeriesSourceSticky.Snapshot?,
                     deadline: TimeInterval? = nil, rank: ([CoreStreamSourceGroup]) -> [CoreStream]) async -> PreparedNext? {
        let kids = ProfileStore.activeIsKids()
        guard let target = directNext, !target.selectedByViewer, target.rejected.isEmpty, !answeredFromPreparation,
              let source, let choice, let reply = watchedReply(seriesID: target.seriesID, requiringFresh: true),
              ProcessInfo.processInfo.systemUptime < (deadline ?? .infinity),
              let result = await recoverNext(video, from: source, choice: choice, rank: rank),
              let row = result.candidates.first, reply.streams.contains(row), Self.lastingFile(row),
              !Task.isCancelled, owner.isCurrent, SeriesSourceSticky.admits(choice), ProfileStore.activeIsKids() == kids,
              ProcessInfo.processInfo.systemUptime < (deadline ?? .infinity),
              watchedReply(seriesID: target.seriesID, requiringFresh: true) == reply else { return nil }
        return PreparedNext(owner: owner, source: source, current: target.current, choice: choice,
                            videoID: videoID, row: row, base: reply.id, kids: kids)
    }

    private static func lastingFile(_ row: CoreStream) -> Bool {
        guard let url = EpisodePreparationSelection(row)?.url, WatchedRelease.admitsDirectURL(url),
              url.scheme == "https", url.port == nil || url.port == 443, url.query == nil,
              row.requestHeaders?.isEmpty != false, row.behaviorHints?.proxyHeaders == nil,
              let leaf = WatchedRelease.memberLeaf(row), leaf == url.lastPathComponent.lowercased(),
              !url.pathComponents.contains(where: { ["resolve", "redirect", "unrestrict", "playback"].contains($0.lowercased()) })
        else { return false }
        return true
    }

    func recoverPreparedNext(_ held: PreparedNext?, video: CoreVideo, from source: PlaybackMeta?,
                             choice: SeriesSourceSticky.Snapshot?, deadline: TimeInterval? = nil,
                             rank: ([CoreStreamSourceGroup]) -> [CoreStream]) async
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        guard let held, let target = directNext, groups == nil, target.rejected.isEmpty,
              target.issuedFreshResolution == nil, target.ranked.isEmpty, !Task.isCancelled,
              held.source == source, held.videoID == videoID, held.current == target.current,
              held.choice == choice, held.kids == ProfileStore.activeIsKids(), held.claim(deadline: deadline)
        else { return nil }
        return await offered(video, from: source, choice: choice, prepared: held, rank: rank)
    }

    /// The strict pass has priority. Only its own still-live reply can supply
    /// another edition, and it can do so only for this transition.
    func recoverNext(_ video: CoreVideo, from source: PlaybackMeta?, choice: SeriesSourceSticky.Snapshot?,
                     rank: ([CoreStreamSourceGroup]) -> [CoreStream]) async
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        guard !Task.isCancelled, owner.isCurrent, let target = directNext, target.issuedFreshResolution == nil,
              watchedReply(seriesID: target.seriesID, requiringFresh: true) != nil else { return nil }
        if !target.followsFileCount, let strict = recoverDirectNext(video, choice: choice, rank: rank) { return strict }
        return await offered(video, from: source, choice: choice, prepared: nil, rank: rank)
    }

    /// Give a proven continuation in the add-on's first listing the same priority
    /// as a catalogue match. Other teams still wait for the normal retry.
    func firstCountedNext(_ video: CoreVideo, choice: SeriesSourceSticky.Snapshot?,
                          rank: ([CoreStreamSourceGroup]) -> [CoreStream]) async
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        guard let target = directNext, target.rejected.isEmpty,
              target.followsFileCount || owner.watchedRelease(choice, watching: target.current)?.knowsOnlyAnswers == true,
              target.issuedFreshResolution == nil, !reusesAnswer, !isUnanswered else { return nil }
        return await offered(video, from: previousMeta, choice: choice, prepared: nil,
                             requireWatchedCount: target.followsFileCount, rank: rank)
    }

    private func offered(_ video: CoreVideo, from source: PlaybackMeta?, choice: SeriesSourceSticky.Snapshot?,
                         prepared: PreparedNext?, requireWatchedCount: Bool = false,
                         rank: ([CoreStreamSourceGroup]) -> [CoreStream]) async
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        guard let target = directNext, let choice, choice.seriesKey == target.seriesID, SeriesSourceSticky.admits(choice),
              let source, source.libraryId == target.seriesID, source.videoId != videoID, source.name == target.title,
              video.id == videoID, video.season == target.season, video.episode == target.episode, !video.indicatesLive,
              video.labelScope.allows(target.seriesID), video.releaseScope.allows(target.seriesID),
              !answeredFromPreparation, let proof = owner.watchedRelease(choice, watching: target.current,
                  seriesTitle: target.title, episodeTitle: target.episodeTitle) else { return nil }
        let reply: CoreStreamSourceGroup
        if let prepared {
            reply = .init(id: prepared.base, addon: proof.addon, streams: [prepared.row])
        } else {
            guard let group = watchedReply(seriesID: target.seriesID, requiringFresh: true) else { return nil }
            reply = group
        }
        let revision = nextRevision
        let kids = ProfileStore.activeIsKids()
        let context = SourcePinContext(metaId: target.seriesID, isSeries: true)
        let pin = SourcePinStore.shared.effectivePin(context)
        func current() -> Bool {
            !Task.isCancelled && revision == nextRevision && owner.isCurrent && SeriesSourceSticky.admits(choice)
                && ProfileStore.activeIsKids() == kids && SourcePinStore.shared.effectivePin(context) == pin
                && (prepared?.isFresh ?? (watchedReply(seriesID: target.seriesID, requiringFresh: true) == reply))
        }
        func group(_ rows: [CoreStream]) -> CoreStreamSourceGroup {
            .init(id: reply.id, addon: reply.addon, streams: rows)
        }
        let playing = target.current
        func answered() -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
            guard prepared == nil, let pick = proof.answer(in: reply, target: target, pin: pin, rank: rank), current() else { return nil }
            DiagnosticsLog.log("binge", "continuing with the add-on's own answer rows=\(reply.streams.count)")
            directNext?.ranked = [pick]
            offeredNext = (choice, pick, (target.season, target.episode), kids, nil)
            return ([group([pick])], [pick])
        }
        if proof.knowsOnlyAnswers { return answered() }
        let file = StreamRanking.episodeFile(playing)
        var saved = LastStreamStore.Entry(videoId: source.videoId, url: playing.url ?? "", title: source.name,
            season: source.season, episode: source.episode, name: source.name, type: "series",
            qualityText: StreamRanking.signature(playing), bingeGroup: playing.behaviorHints?.bingeGroup, savedAt: Date())
        saved.sourceRow = .init(playing)
        let watched = CWInstalledSource.Continuity(release: playing.behaviorHints?.bingeGroup, language: proof.confirmedLanguage,
            team: file.teamKey, grade: file.grade?.rawValue, titles: [target.title, target.episodeTitle].compactMap { $0 })
        let chooser = AppleCWSourceChoice(episode: .init(id: video.id, season: target.season, episode: target.episode),
            resumes: false, saved: saved, watched: watched, remembers: true, floor: proof.floor, pin: pin)
        let rows = await proof.offeredMembers(reply, target: target, pin: pin, chooser: chooser)
        guard current() else { return nil }
        guard !rows.isEmpty else { return requireWatchedCount ? nil : answered() }
        let allowed = rank([group(rows)])
        guard !allowed.isEmpty else { return nil }
        guard let pick = await chooser.next(after: playing, in: group(allowed), isKids: kids), current(),
              !requireWatchedCount || chooser.continuesWatchedCount(pick),
              rows.contains(pick), rank([group([pick])]).contains(pick), proof.passesPlaybackFilters(pick),
              let label = chooser.reading(of: pick), let url = EpisodePreparationSelection(pick)?.url,
              proof.permitsOffer(pick, url: url, target: target, fileEpisode: label.episode) else { return nil }
        directNext?.ranked = [pick]
        offeredNext = (choice, pick, (label.season, label.episode), kids, prepared)
        return ([group([pick])], [pick])
    }

    func recoverDirectNext(_ video: CoreVideo, choice: SeriesSourceSticky.Snapshot?,
                           rank: ([CoreStreamSourceGroup]) -> [CoreStream])
        -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? {
        directNext?.ranked = []
        guard let target = directNext, let choice, choice.seriesKey == target.seriesID, video.id == videoID,
              video.season == target.season, video.episode == target.episode, !video.indicatesLive,
              video.labelScope.allows(target.seriesID), video.releaseScope.allows(target.seriesID),
              let group = watchedReply(seriesID: target.seriesID, requiringFresh: !target.rejected.isEmpty),
              let proof = owner.watchedRelease(choice, seriesTitle: target.title, episodeTitle: video.title ?? target.episodeTitle) else { return nil }
        if let title = video.title { directNext?.episodeTitle = title }
        if !proof.usesPerFileGroups {
            guard let displayed = choice.displayedHeight, let result = proof.providerNext(
                group, target: target, displayed: displayed, rank: rank) else { return nil }
            directNext?.ranked = result.candidates
            return result
        }
        guard target.issuedFreshResolution == nil, watchedReply(seriesID: target.seriesID, requiringFresh: true) == group
        else { return nil }
        let groups = proof.directNextGroups([group], title: target.title, season: target.season, episode: target.episode,
                                            watching: target.current, audio: target.audio, excluding: target.excluded)
        let title = SourceTitleMatch.Target(title: target.title, season: target.season, episode: target.episode)
        let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true))
        let eligible = rank(groups).filter { row in
            if let pin, !SourcePinStore.matches(row, addon: proof.addon, groupID: group.id, pin: pin) { return false }
            guard target.permitsRetry(row), mayReopen(row, proof: proof),
                  let host = row.playableURL?.host, SourceIndexContract.isPublicPooledHost(host) else { return false }
            return SourceTitleMatch.passes(texts: [row.behaviorHints?.filename, row.description], target: title,
                                           threshold: SourcePreferences.shared.titleMatchThreshold)
        }
        // An unavailable, filtered or previously rejected copy cannot crowd
        // out the only usable file from the watched team.
        let preferred = eligible.filter { proof.permitsAudio($0, confirmingSelection: true, verifiedEdition: true) }
        let admitted = preferred.isEmpty && !SourcePreferences.reading.preferredAudioOnly ? eligible : preferred
        var candidates = StreamRanking.sameSeriesSpelling(admitted, watching: target.current)
        // The ordinary ranker only compares languages inside a single group.
        // These files already passed the same release and delivery checks.
        if candidates.count > 1, pin == nil, !SourcePreferences.reading.useAddonOrder {
            candidates = proof.preferredFiles(candidates, watching: target.current)
        }
        guard !candidates.isEmpty else { return nil }
        directNext?.ranked = candidates
        return ([.init(id: group.id, addon: group.addon, streams: candidates)], candidates)
    }

    /// A retry can read the answer that preparation kept. From it only a lasting direct file opens again, by the
    /// rule of the prepared pick itself. A link that makes the add-on or a service act needs an answer of this retry.
    func mayReopen(_ row: CoreStream, proof: WatchedRelease) -> Bool {
        guard answeredFromPreparation else { return true }
        guard let target = directNext, let url = EpisodePreparationSelection(row)?.url,
              let reply = watchedReply(seriesID: target.seriesID, requiringFresh: true) else { return false }
        return proof.admitsRetainedMember(row, url: url, base: reply.id, watching: target.current,
                                          season: target.season, episode: target.episode, title: target.title)
            || proof.admitsRetainedSibling(row, url: url, base: reply.id, watching: target.current,
                                           season: target.season, episode: target.episode, title: target.title)
    }

    // Shared last check immediately before handing a chosen row to either
    // player. A file extension alone cannot authorize a link on another route.
    func admitsMemberForPlayback(_ row: CoreStream, url: URL, base: String?, meta: PlaybackMeta,
                                 choice: SeriesSourceSticky.Snapshot?, resolved: Bool, prepared: Bool,
                                 verifiedCachedHash: String? = nil, verifiedCachedService: DebridService? = nil) -> Bool {
        guard owner.isCurrent, videoID == meta.videoId, let choice,
              meta.libraryId == choice.seriesKey,
              let proof = owner.watchedRelease(choice, watching: directNext?.current, seriesTitle: directNext?.title, episodeTitle: directNext?.episodeTitle)
        else { return false }
        if let offered = offeredNext {
            guard !resolved, !prepared, directNext?.issuedFreshResolution == nil,
                  admitsDirectNext(row, url: url, base: base, meta: meta, choice: choice) else { return false }
            directNext?.issuedLabel = offered.label
            directNext?.issuedInstallation = proof.installation
            directNext?.issuedFreshResolution = row
            directNext?.issuedResolutionURL = url
            return true
        }
        if proof.requiresFileProof(row) || (prepared && proof.changedFileGroup(row)) {
            guard !resolved, let target = directNext, target.numberedCurrent else { return false }
            if !prepared { return admitsFreshResolution(row, url: url, base: base, meta: meta, choice: choice) }
            // Revalidate the live player's retained pair. No stale reply,
            // inferred successor or saved Home pick can open it on its own.
            guard groups == nil, target.issuedFreshResolution == nil, target.ranked.isEmpty,
                  target.rejected.isEmpty, target.seriesID == meta.libraryId, target.title == meta.name,
                  target.season == meta.season, target.episode == meta.episode,
                  target.audio == proof.observedAudio, let base,
                  !target.excluded.contains(where: { WatchedRelease.mediaPath($0) == WatchedRelease.mediaPath(url) }),
                  proof.admitsRetainedMember(row, url: url, base: base, watching: target.current,
                      season: meta.season, episode: meta.episode, title: meta.name),
                  proof.passesPlaybackFilters(row) else { return false }
            if let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true)),
               !SourcePinStore.matches(row, addon: proof.addon, groupID: base, pin: pin) { return false }
            directNext?.issuedInstallation = proof.installation
            directNext?.issuedFreshResolution = row
            return true
        }
        let heldFile = choice.watchedClass == .instant && proof.hasFileSpecificRelease &&
            (row.isTorrent || directNext?.currentCachedService != nil)
        if choice.watchedClass == .peerToPeer || heldFile {
            // Cache classification can veto a raw transfer, never authorize a
            // provider open. The resolver must also attest this exact reference.
            guard !prepared, let target = directNext,
                  target.season == meta.season, target.episode == meta.episode,
                  target.seriesID == meta.libraryId, target.issuedFreshResolution == nil,
                  let reply = watchedReply(seriesID: target.seriesID, requiringFresh: true), reply.id == base,
                  !target.excluded.contains(where: { WatchedRelease.mediaPath($0) == WatchedRelease.mediaPath(url) }),
                  owner.automaticGroups([reply], choice: choice, season: target.season, episode: target.episode,
                                        cachedHashes: target.peerCachedHashes, directOnly: false, cold: self,
                                        checkingAudioFor: target.title)
                    .contains(where: { $0.streams.contains(row) }) else { return false }
            if heldFile {
                guard row.isTorrent, target.current.isTorrent, let service = target.currentCachedService,
                      service == verifiedCachedService else { return false }
            }
            if let hash = row.infoHash?.lowercased(), target.peerCachedHashes.contains(hash) {
                guard resolved, verifiedCachedHash == hash,
                      WatchedRelease.permitsPeerUpgradeURL(row, url: url, season: target.season, episode: target.episode)
                else { return false }
            } else {
                guard !heldFile, !resolved, verifiedCachedHash == nil, verifiedCachedService == nil,
                      (EpisodePreparationSelection(row)?.url ?? WatchedRelease.peerMediaURL(row)) == url else { return false }
            }
            guard proof.passesPlaybackFilters(row, cachedHashes: target.peerCachedHashes) else { return false }
            directNext?.issuedResolutionURL = url
            directNext?.issuedInstallation = proof.installation
            directNext?.issuedFreshResolution = row
            return true
        }
        if let target = directNext {
            guard target.seriesID == meta.libraryId, target.season == meta.season,
                  target.episode == meta.episode, target.issuedFreshResolution == nil,
                  target.rejected.isEmpty || (target.permitsRetry(row) &&
                    watchedReply(seriesID: target.seriesID, requiringFresh: true)?.streams.contains(row) == true)
            else { return false }
            if !target.ranked.isEmpty {
                guard !prepared, !resolved, admitsDirectNext(row, url: url, base: base, meta: meta, choice: choice)
                else { return false }
                if proof.usesPerFileGroups {
                    directNext?.issuedInstallation = proof.installation
                    directNext?.issuedFreshResolution = row
                    directNext?.issuedResolutionURL = url
                }
                return true
            }
        }
        if resolved { return true } // DebridRef admission and cache evidence are checked by the resolver.
        if !proof.changedFileGroup(row),
           proof.admitsRetainedMember(row, url: url, base: base, watching: directNext?.current,
                                      season: meta.season, episode: meta.episode, title: meta.name) { return true }
        return !prepared && admitsFreshResolution(row, url: url, base: base, meta: meta, choice: choice)
    }

    func admitsDirectNext(_ row: CoreStream, url: URL, base: String?, meta: PlaybackMeta,
                          choice: SeriesSourceSticky.Snapshot?) -> Bool {
        guard let target = directNext, target.ranked.contains(row), meta.libraryId == target.seriesID,
              meta.videoId == videoID, meta.season == target.season, meta.episode == target.episode,
              let choice, choice.seriesKey == target.seriesID, let proof = owner.watchedRelease(choice, mounted: target.current, seriesTitle: target.title, episodeTitle: target.episodeTitle), let base,
              proof.ownsCurrent(target.current), proof.observedAudio == target.audio,
              PlaybackInstallation.token(for: base, profile: proof.profile) == proof.installation, mayReopen(row, proof: proof),
              EpisodePreparationSelection(row)?.url == url else { return false }
        if let offered = offeredNext {
            guard target.issuedFreshResolution == nil, offered.row == row, offered.choice == choice,
                  offered.kids == ProfileStore.activeIsKids(), SeriesSourceSticky.admits(choice),
                  target.title == meta.name, !answeredFromPreparation,
                  proof.goesOnWithAnswers(target.current, to: row) ? proof.answers(row, url: url, target: target)
                      : proof.permitsOffer(row, url: url, target: target, fileEpisode: offered.label.episode),
                  proof.passesPlaybackFilters(row) else { return false }
            if let held = offered.held {
                guard held.isFresh, held.row == row, held.current == target.current, held.base == base, Self.lastingFile(row)
                else { return false }
            } else {
                guard let group = watchedReply(seriesID: target.seriesID, requiringFresh: true),
                      group.id == base, group.addon == proof.addon, group.streams.contains(row) else { return false }
            }
            guard let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true)) else { return true }
            return SourcePinStore.matches(row, addon: proof.addon, groupID: base, pin: pin)
        }
        guard WatchedRelease.admitsDirectURL(url) else { return false }
        if proof.usesPerFileGroups {
            guard let group = watchedReply(seriesID: target.seriesID, requiringFresh: true), group.id == base,
                  target.permitsRetry(row), let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                  proof.directNextGroups([group], title: target.title, season: target.season, episode: target.episode,
                      watching: target.current, audio: target.audio, excluding: target.excluded)
                      .contains(where: { $0.streams.contains(row) }) else { return false }
        } else {
            guard let displayed = choice.displayedHeight,
                  proof.meetsPictureFloor(row, member: url.lastPathComponent.lowercased(), displayed: displayed),
                  proof.permitsAudio(row, confirmingSelection: true) ||
                    proof.admitsWatchedMember(row, url: url, base: base, watching: target.current,
                        season: target.season, episode: target.episode, title: target.title) else { return false }
        }
        if let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true)),
           !SourcePinStore.matches(row, addon: proof.addon, groupID: base, pin: pin) { return false }
        return proof.passesPlaybackFilters(row)
    }

    /// Consume a fresh resolver grant only while the exact owner and raw watched
    /// reply are still present. A display group or a prepared pick cannot recreate it.
    func admitsFreshResolution(_ row: CoreStream, url: URL, base: String?, meta: PlaybackMeta,
                               choice: SeriesSourceSticky.Snapshot?) -> Bool {
        guard let target = directNext, target.issuedFreshResolution == nil, target.ranked.isEmpty,
              meta.libraryId == target.seriesID, meta.videoId == videoID,
              meta.season == target.season, meta.episode == target.episode,
              let choice, choice.seriesKey == target.seriesID, let proof = owner.watchedRelease(choice, seriesTitle: target.title, episodeTitle: target.episodeTitle),
              proof.ownsCurrent(target.current), proof.observedAudio == target.audio,
              target.numberedCurrent || !proof.requiresFileProof(row),
              let group = watchedReply(seriesID: target.seriesID, requiringFresh: true), let base,
              PlaybackInstallation.token(for: base, profile: proof.profile) == proof.installation,
              EpisodePreparationSelection(row)?.url == url, mayReopen(row, proof: proof),
              proof.admitsFreshMember(row, url: url, base: base, watching: target.current,
                                      season: target.season, episode: target.episode, title: target.title),
              target.permitsRetry(row),
              (checkedMembers?.choice == choice && checkedMembers?.rows.contains(row) == true)
                || owner.automaticGroups([group], choice: choice, season: target.season, episode: target.episode,
                                         directOnly: false, cold: self, checkingAudioFor: target.title)
                    .contains(where: { $0.streams.contains(row) }),
              proof.passesPlaybackFilters(row) else { return false }
        if let pin = SourcePinStore.shared.effectivePin(.init(metaId: target.seriesID, isSeries: true)),
           !SourcePinStore.matches(row, addon: proof.addon, groupID: base, pin: pin) { return false }
        directNext?.issuedInstallation = proof.installation
        directNext?.issuedFreshResolution = row
        return true
    }

    /// The decoder can identify the exact file that already spent this grant.
    /// This does not grant another open, even for a sibling in the same reply.
    func confirmsIssuedResolution(_ row: CoreStream, url: URL, meta: PlaybackMeta) -> Bool {
        guard owner.isCurrent, let target = directNext, target.issuedFreshResolution == row,
              videoID == meta.videoId, target.seriesID == meta.libraryId,
              target.season == meta.season, target.episode == meta.episode,
              (target.issuedResolutionURL ?? EpisodePreparationSelection(row)?.url ?? WatchedRelease.peerMediaURL(row)) == url
        else { return false }
        return true
    }

    /// A single handoff between two attempts for the same pending successor.
    /// Never replace the original watched row with the rejected incoming file.
    @MainActor final class MemberRetry {
        fileprivate var unspent: EpisodeSourceReceipt?
        fileprivate var pending: (videoID: String, owner: EpisodeSourceOwner,
                                  choice: SeriesSourceSticky.Snapshot, target: DirectNext)?
    }

    // A complete reply can sometimes prove that a quality hop would only
    // reopen the exact same picture. A prepared subset cannot prove that.
    func hasDifferentFile(after row: CoreStream?) -> Bool {
        guard let row, let target = directNext,
              let reply = watchedReply(seriesID: target.seriesID, requiringFresh: true),
              reply.streams.contains(row) else { return true }
        var remaining = target
        remaining.rejected.append(DirectNext.refusal(of: row, cause: .wrongFile))
        return reply.streams.contains(where: remaining.permitsRetry)
    }

    var qualityFailure: String? {
        guard directNext?.rejected.contains(where: { $0.cause == .wrongFile }) == true else { return nil }
        return "This stream plays below the previous episode’s resolution. Choose another source."
    }

    func audioRetry(after row: CoreStream?, url: URL?, choice: SeriesSourceSticky.Snapshot?) -> MemberRetry? {
        guard let target = directNext, BingeAudioContinuityPolicy.shouldRetry(
            newlyRejected: true, rejectedCount: target.rejected.count - target.failedOpenings + 1) else { return nil }
        return retryMember(row, url: url, choice: choice, cause: .audio)
    }

    /// An address that would not open does not condemn every mirror of the
    /// same file. Keep the hop limit across fresh attempts and audio changes.
    func openingRetry(after row: CoreStream?, url: URL?, choice: SeriesSourceSticky.Snapshot?,
                      maxHops: Int, rejectedFile: Bool = false) -> MemberRetry? {
        guard let target = directNext, target.failedOpenings < maxHops,
              choice?.watchedClass != .peerToPeer, target.currentCachedService == nil else { return nil }
        return retryMember(row, url: url, choice: choice, cause: rejectedFile ? .wrongFile : .unavailable)
    }

    private func retryMember(_ row: CoreStream?, url: URL?, choice: SeriesSourceSticky.Snapshot?,
                             cause: DirectNext.RefusedFile.Cause) -> MemberRetry? {
        guard owner.isCurrent, let target = directNext, let choice,
              let proof = owner.watchedRelease(choice, watching: target.current, seriesTitle: target.title, episodeTitle: target.episodeTitle),
              target.seriesID == choice.seriesKey, proof.ownsCurrent(target.current),
              proof.observedAudio == target.audio, let row, let url,
              EpisodePreparationSelection(row)?.url == url, target.permitsRetry(row),
              WatchedRelease.matchesEpisode(row, season: target.issuedLabel?.season ?? target.season,
                                            episode: target.issuedLabel?.episode ?? target.episode),
              !target.excluded.contains(where: { WatchedRelease.mediaPath($0) == WatchedRelease.mediaPath(url) })
        else { return nil }
        // A spent playback or proxy link can prove which file failed, but
        // cannot grant a second opening. The new receipt starts without a reply.
        if let issued = target.issuedFreshResolution {
            guard issued == row, !row.isTorrent,
                  target.issuedInstallation == proof.installation,
                  target.issuedResolutionURL == nil || target.issuedResolutionURL == url else { return nil }
        } else if !proof.compatibleService(row, watching: target.current) {
            return nil
        } else if !target.ranked.contains(row) {
            guard let groups, let base = WatchedRelease.engineBase(for: row, groups: groups, profile: proof.profile,
                                                                   selectedInstallation: proof.installation),
                  proof.admitsRetainedMember(row, url: url, base: base, watching: target.current,
                                             season: target.season, episode: target.episode, title: target.title)
            else { return nil }
        }
        let refusal = cause == .unavailable
            ? DirectNext.RefusedFile(cause: cause, location: WatchedRelease.mediaPath(url).hashValue,
                                     filename: nil, videoHash: nil)
            : DirectNext.refusal(of: row, cause: cause)
        let next = DirectNext(seriesID: target.seriesID, title: target.title, season: target.season,
                              episode: target.episode, current: target.current, excluded: target.excluded,
                              audio: target.audio, episodeTitle: target.episodeTitle, rejected: target.rejected + [refusal],
                              watchedURL: target.watchedURL, numberedCurrent: target.numberedCurrent,
                              currentCachedService: target.currentCachedService,
                              selectedByViewer: target.selectedByViewer, followsFileCount: target.followsFileCount,
                              crossesGap: target.crossesGap, opensSeason: target.opensSeason,
                              watchedEpisode: target.watchedEpisode)
        let retry = MemberRetry()
        retry.unspent = self
        retry.pending = (videoID, owner, choice, next)
        directNext = nil
        return retry
    }

    @discardableResult
    func resumeDirectNext(_ retry: MemberRetry?, choice: SeriesSourceSticky.Snapshot?) -> Bool {
        guard let retry, let pending = retry.pending else { return false }
        retry.pending = nil
        defer { retry.unspent = nil }
        guard directNext == nil, pending.videoID == videoID, pending.choice == choice,
              pending.owner.isCurrent, owner.watchedRelease(choice, mounted: pending.target.current) != nil else { return false }
        directNext = pending.target
        if let prior = retry.unspent { inheritRemaining(from: prior) }
        return true
    }
}

extension EpisodeSourceOwner {
    /// Keep registry order for ranking. Only the watched installation gets the longer request window.
    func providers(seriesID: String?, videoID: String, preferring choice: SeriesSourceSticky.Snapshot?) -> [EpisodeSourceProvider] {
        var providers = providers(seriesID: seriesID, videoID: videoID)
        guard let choice, let installation = choice.installation else { return providers }
        for index in providers.indices {
            let base = providers[index].source.base
            providers[index].matchesWatchedInstallation = PlaybackInstallation.token(for: base, profile: choice.profile) == installation
        }
        return providers
    }

    /// An automatic advance admits rows from exactly one verified installation.
    /// Keep both its metadata and stream legs so a conflicting file cannot pass as unique.
    /// The separate manual picker still uses the complete provider inventory.
    func automaticProviders(seriesID: String?, videoID: String,
                            preferring choice: SeriesSourceSticky.Snapshot?) -> [EpisodeSourceProvider] {
        guard let seriesID, !seriesID.isEmpty, !videoID.isEmpty, choice?.seriesKey == seriesID,
              let proof = watchedRelease(choice) else { return [] }
        let matches = providers(seriesID: seriesID, videoID: videoID).filter {
            PlaybackInstallation.token(for: $0.source.base, profile: proof.profile) == proof.installation
        }
        guard matches.count == 1, var provider = matches.first else { return [] }
        provider.matchesWatchedInstallation = true
        return [provider]
    }

    /// `heard` stands in for the remembered language when the file that plays only has another one.
    /// `mounted` is only needed for a link without a group and a file name, of which the record alone says nothing.
    func watchedRelease(_ choice: SeriesSourceSticky.Snapshot?, watching current: CoreStream? = nil, mounted: CoreStream? = nil,
                        seriesTitle: String? = nil, episodeTitle: String? = nil, heard: String? = nil) -> WatchedRelease? {
        guard let choice, isCurrent, SeriesSourceSticky.admits(choice),
              (choice.measuredResolution ?? 0) > 0, (choice.displayedHeight ?? 0) > 0 else { return nil }
        return WatchedRelease(installed: installed, profile: choice.profile, installation: choice.installation,
                              addon: choice.addon, release: choice.bingeGroup, language: heard ?? choice.audioLanguage,
                              resolution: choice.resolution, measured: choice.measuredResolution,
                              instant: choice.watchedClass.map { $0 == .instant },
                              sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey,
                              numberedFileKey: choice.numberedFileKey, allowMissingAudio: true, watching: current, mounted: mounted,
                              seriesTitle: seriesTitle, episodeTitle: episodeTitle)
    }

    func admitsPick(_ pick: PreparedEpisodePick, choice: SeriesSourceSticky.Snapshot) -> Bool {
        watchedRelease(choice)?.admits(saved: pick) == true
    }

    // Reuse only a direct alternate from the same ranked reply. A redirect
    // conflict cannot authorize a different installation or another resolver.
    func alternateOpening(in groups: [CoreStreamSourceGroup], after rejected: URL, base: String?,
                          choice: SeriesSourceSticky.Snapshot, watching current: CoreStream?,
                          season: Int, episode: Int, title: String,
                          episodeTitle: String? = nil) -> (stream: CoreStream, selection: EpisodePreparationSelection)? {
        guard !Task.isCancelled, isCurrent, !groups.isEmpty, let base, let current,
              let proof = watchedRelease(choice, watching: current, seriesTitle: title, episodeTitle: episodeTitle),
              let group = groups.first(where: { $0.id == base && $0.addon == proof.addon }),
              group.streams.count <= 12 else { return nil }
        let blocked = WatchedRelease.mediaPath(rejected)
        let pin = SourcePinStore.shared.effectivePin(.init(metaId: choice.seriesKey, isSeries: true))
        let offered = automaticGroups([group], choice: choice, season: season, episode: episode, episodeTitle: episodeTitle,
                                      directOnly: true, watching: current, checkingAudioFor: title)
        for row in offered.first?.streams ?? [] {
            guard let selection = EpisodePreparationSelection(row),
                  proof.permitsAudio(row, confirmingSelection: true),
                  row.requestHeaders?.isEmpty ?? true,
                  selection.url != current.playableURL, WatchedRelease.mediaPath(selection.url) != blocked,
                  ["mkv", "webm", "mp4", "m4v", "mov"].contains(selection.url.pathExtension.lowercased()),
                  WatchedRelease.admitsDirectURL(selection.url), proof.passesPlaybackFilters(row),
                  pin.map({ SourcePinStore.matches(row, addon: group.addon, groupID: base, pin: $0) }) ?? true,
                  proof.admitsRetainedMember(row, url: selection.url, base: base, watching: current,
                                             season: season, episode: episode, title: title) else { continue }
            return (row, selection)
        }
        return nil
    }

    func automaticGroups(_ groups: [CoreStreamSourceGroup], choice: SeriesSourceSticky.Snapshot?,
                         season: Int?, episode: Int?, episodeTitle: String? = nil, cachedHashes: Set<String> = [],
                         directOnly: Bool = true, cold: EpisodeSourceReceipt? = nil,
                         watching: CoreStream? = nil, preparingFrom origin: PlaybackMeta? = nil,
                         checkingAudioFor title: String? = nil,
                         recordingPeerCache: Bool = false,
                         allowing: (CoreStream) -> Bool = { _ in true }) -> [CoreStreamSourceGroup] {
        let current = cold?.directNext?.current ?? watching
        let pending = cold?.directNext
        let sameEpisode = pending?.seriesID == choice?.seriesKey && pending?.season == season && pending?.episode == episode
        let name = episodeTitle ?? (sameEpisode ? pending?.episodeTitle : nil)
        guard let proof = watchedRelease(choice, watching: current, seriesTitle: title ?? pending?.title, episodeTitle: name) else {
            DiagnosticsLog.log("binge", "episode selection declined reason=watchedRelease")
            return []
        }
        if proof.knowsOnlyAnswers { return [] }
        guard let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode) else {
            DiagnosticsLog.log("binge", "episode selection declined reason=episodeIdentity")
            return []
        }
        if sameEpisode, let episodeTitle, pending?.episodeTitle != episodeTitle {
            cold?.directNext?.episodeTitle = episodeTitle
        }
        // A catalogue label can name the wrong file when this release uses another season split.
        // Let the full watched reply compare the release's own numbering before the catalogue fallback.
        if sameEpisode, pending?.followsFileCount == true { return [] }
        if let origin, let current, EpisodeSourceReceipt.usesFileCount(current, origin) { return [] }
        if proof.confirmedLanguage == nil, let current, !proof.ownsCurrent(current) { return [] }
        func freshReply() -> CoreStreamSourceGroup? {
            guard !directOnly, let cold, let pending = cold.directNext,
                  pending.seriesID == choice?.seriesKey, pending.title == title,
                  pending.season == numbers.season, pending.episode == numbers.episode,
                  pending.issuedFreshResolution == nil, pending.audio == proof.observedAudio,
                  let fresh = cold.watchedReply(seriesID: pending.seriesID, requiringFresh: true),
                  PlaybackInstallation.token(for: fresh.id, profile: proof.profile) == proof.installation,
                  fresh.addon == proof.addon else { return nil }
            return fresh
        }
        let heldFile = choice?.watchedClass == .instant && proof.hasFileSpecificRelease && current?.isTorrent == true
        if let attempt = cold?.directNext, !attempt.rejected.isEmpty, freshReply() == nil { return [] }
        if choice?.watchedClass == .peerToPeer || heldFile {
            // Only a real foreground advance may continue the torrent route. Read
            // every claim from the fresh reply before trusting an index in a pack.
            guard let fresh = freshReply(), let pending = cold?.directNext, let current,
                  let mounted = WatchedRelease.torrentMemberURL(current, held: heldFile),
                  pending.rejected.isEmpty, pending.ranked.isEmpty else { return [] }
            if heldFile {
                // A read-only comparison may rank two known hits. A real
                // advance requires the outgoing provider's live witness.
                guard pending.currentCachedService != nil ||
                    (!recordingPeerCache && current.infoHash.map { cachedHashes.contains($0.lowercased()) } == true)
                else { return [] }
            } else if pending.currentCachedService != nil || !pending.excluded.contains(mounted) { return [] }
            let pin = SourcePinStore.shared.effectivePin(.init(metaId: pending.seriesID, isSeries: true))
            let offered = groups.filter { $0.id == fresh.id && $0.addon == fresh.addon }
            guard offered.count == 1, let entries = offered.first?.streams else { return [] }
            let admitted = fresh.streams.filter { row in
                let held = row.infoHash.map { cachedHashes.contains($0.lowercased()) } == true
                guard entries.contains(row), allowing(row),
                      proof.permitsPeerMember(row, base: fresh.id, watching: current,
                          season: numbers.season, episode: numbers.episode, title: title, held: held)
                else { return false }
                if let hash = row.infoHash?.lowercased() {
                    guard let url = WatchedRelease.torrentMemberURL(row, held: held), !pending.excluded.contains(url),
                          let name = WatchedRelease.memberLeaf(row),
                          fresh.streams.lazy.filter({ other in
                              other.infoHash?.lowercased() == hash &&
                                  (other.fileIdx == row.fileIdx || WatchedRelease.memberLeaf(other) == name)
                          }).prefix(2).count == 1 else { return false }
                } else {
                    guard let url = EpisodePreparationSelection(row)?.url, pending.permitsRetry(row),
                          fresh.streams.lazy.filter({ other in
                              other.url.flatMap(URL.init(string:)).map(WatchedRelease.mediaPath) == WatchedRelease.mediaPath(url)
                          }).prefix(2).count == 1 else { return false }
                }
                return pin.map { SourcePinStore.matches(row, addon: fresh.addon, groupID: fresh.id, pin: $0) } ?? true
            }
            let preferred = admitted.filter { proof.permitsAudio($0, confirmingSelection: true, verifiedEdition: true) }
            let eligible = preferred.isEmpty ? admitted : preferred
            let pack = eligible.filter { $0.behaviorHints?.bingeGroup == proof.release }
            let rows = pack.isEmpty ? eligible : pack
            if recordingPeerCache {
                let hits = rows.compactMap { $0.infoHash?.lowercased() }.filter(cachedHashes.contains)
                cold?.directNext?.peerCachedHashes.formUnion(hits)
            }
            return rows.isEmpty ? [] : [.init(id: fresh.id, addon: fresh.addon, streams: rows)]
        }
        var consistent: ((CoreStream) -> Bool)?
        if proof.usesPerFileGroups, let target = cold?.directNext {
            let raw = cold?.watchedReply(seriesID: target.seriesID).map { [$0] } ?? groups
            let episode = DebridEpisode(season: target.season, episode: target.episode)
            consistent = proof.directClaims(raw, title: target.title, target: episode, watching: target.current,
                                            excluding: target.excluded, recovering: false)
        }
        let target = title.map { SourceTitleMatch.Target(title: $0, season: numbers.season, episode: numbers.episode) }
        let series = current.flatMap { source in title.map { StreamRanking.WatchedSeries(watching: source, title: $0) } }
        let from = pending?.watchedEpisode ?? origin?.episode
        cold?.checkedMembers = nil
        var filtered = false
        // A supplemental clip can share the watched team's release. Look across
        // teams only for a small labelled file, and scan the reply at most once.
        lazy var largestEpisode: Int64 = {
            var largest: Int64 = 0
            for group in groups {
                for row in group.streams {
                    guard let size = row.behaviorHints?.videoSize, size > largest, row.playableURL != nil,
                          !StreamRanking.isEpisodeSupplement(row, watched: 0, episodeTitle: name, competing: true),
                          WatchedRelease.matchesEpisode(row, season: numbers.season, episode: numbers.episode) else { continue }
                    largest = size
                }
            }
            return largest
        }()
        func isClip(_ row: CoreStream) -> Bool {
            guard let watched = current?.behaviorHints?.videoSize, let size = row.behaviorHints?.videoSize,
                  size > 0, size <= watched / 4,
                  StreamRanking.isEpisodeSupplement(row, watched: 0, episodeTitle: name, competing: true) else { return false }
            return size <= largestEpisode / 4
        }
        func allowed(_ row: CoreStream) -> Bool {
            guard allowing(row) else {
                // A file-specific group can affect preference, but witnessedDelivery
                // never includes it in the comparison of ungrouped members.
                if !proof.usesPerFileGroups || proof.requiresFileProof(row) { filtered = true }
                return false
            }
            if isClip(row) { return false }
            if let current, WatchedRelease.memberLeaf(row) == nil, WatchedRelease.memberLeaf(current) == nil,
               CWInstalledSource.namesAnotherEpisode(row, than: (numbers.season, numbers.episode), after: .init(
                name: current.name, description: current.description, url: current.playableURL,
                episode: from, title: name, show: title)) { return false }
            return cold?.directNext?.permitsRetry(row) != false && cold?.mayReopen(row, proof: proof) != false
        }
        let ordinary = proof.groups(groups, cachedHashes: cachedHashes, directOnly: directOnly, advancing: true, audioCheck: target, report: { counts in
            DiagnosticsLog.log("binge", "episode selection directOnly=\(directOnly) \(counts)")
        }, audioFileHost: SourceIndexContract.isPublicPooledHost, watching: current) { row in
            // A rejected labelled file must not hide a viable unlabelled sibling.
            // Keep the complete input for duplicate and competing-identity checks.
            guard allowed(row),
                  !proof.hasFileSpecificRelease || !row.isTorrent else { return false }
            if row.url != nil, row.infoHash == nil, consistent?(row) == false { return false }
            if !proof.usesPerFileGroups, let target {
                guard !StreamRanking.deniesInstant(row, StreamRanking.signature(row)),
                      WatchedRelease.permitsSourceClass(StreamRanking.perFileTags(row), watching: current),
                      series?.admits(row) ?? StreamRanking.perFileSeries(row, title: target.title, required: true),
                      WatchedRelease.confirmsEpisode(row, season: numbers.season, episode: numbers.episode)
                else { return false }
                if let url = EpisodePreparationSelection(row)?.url {
                    guard let host = url.host, SourceIndexContract.isPublicPooledHost(host),
                          url.scheme?.lowercased() == "https", url.port == nil || url.port == 443,
                          WatchedRelease.permitsPlaybackQuery(url),
                          WatchedRelease.permitsDirectMember(row, url: url, tags: StreamRanking.perFileTags(row),
                                                             exact: current != nil, watching: current) else { return false }
                }
            }
            if !proof.usesPerFileGroups, let current {
                guard proof.compatibleService(row, watching: current) else { return false }
                if let previous = current.playableURL, let incoming = row.playableURL,
                   WatchedRelease.mediaPath(previous) == WatchedRelease.mediaPath(incoming) { return false }
                if let hash = current.behaviorHints?.videoHash?.lowercased(), !hash.isEmpty,
                   hash == row.behaviorHints?.videoHash?.lowercased() { return false }
                if let hash = current.infoHash?.lowercased(), !hash.isEmpty, hash == row.infoHash?.lowercased(),
                   current.fileIdx == nil || row.fileIdx == nil || current.fileIdx == row.fileIdx { return false }
            }
            return WatchedRelease.matchesEpisode(row, season: numbers.season, episode: numbers.episode)
        }
        guard let current, let target else { return ordinary }
        let fresh = freshReply()
        // A notice, a torrent, another team or another episode without a group is no reason to compare files.
        func needsFileProof(_ row: CoreStream) -> Bool {
            proof.offersFile(row) && WatchedRelease.matchesEpisode(row, season: numbers.season, episode: numbers.episode)
        }
        // Compare only the watched installation's reply. Preparation
        // can retain a stable direct file but never a live resolver grant.
        let compareFiles: Bool
        if directOnly, cold == nil {
            compareFiles = origin.map { meta in
                meta.libraryId == choice?.seriesKey && meta.name == target.title &&
                    groups.contains(where: { group in
                        PlaybackInstallation.token(for: group.id, profile: proof.profile) == proof.installation &&
                            group.streams.contains(where: needsFileProof)
                    }) && WatchedRelease.confirmsEpisode(current, meta: meta)
            } == true
        } else {
            compareFiles = pending?.numberedCurrent == true && fresh.map { reply in
                (groups.contains(reply) || EpisodeSourceCollection.displayGroups([reply]).contains(where: groups.contains)) &&
                    reply.streams.contains(where: needsFileProof)
            } == true
        }
        if proof.usesPerFileGroups {
            if directOnly, cold == nil, ordinary.isEmpty, let origin, origin.libraryId == choice?.seriesKey,
               origin.name == target.title, WatchedRelease.confirmsEpisode(current, meta: origin) {
                let rotated = proof.directSuccessors(groups, watching: current, title: target.title,
                                                      target: .init(season: numbers.season, episode: numbers.episode))
                let prepared = rotated.compactMap { group -> CoreStreamSourceGroup? in
                    let rows = group.streams.filter { allowed($0) }
                    guard !rows.isEmpty else { return nil }
                    let sameSeries = StreamRanking.sameSeriesSpelling(rows, watching: current)
                    return .init(id: group.id, addon: group.addon, streams: proof.preferredFiles(sameSeries, watching: current))
                }
                if !prepared.isEmpty { return prepared }
            }
            // The watched release under a new file group goes before a copy without one.
            if !compareFiles || !ordinary.isEmpty { return ordinary }
            let own = proof.directNextGroups(groups, title: target.title, season: numbers.season, episode: numbers.episode,
                                             watching: current, audio: proof.observedAudio, excluding: pending?.excluded ?? [])
            if !own.isEmpty, let choice {
                // A grouped file can only take priority if recovery can actually play it.
                let pin = SourcePinStore.shared.effectivePin(.init(metaId: choice.seriesKey, isSeries: true))
                let eligible = StreamRanking.automaticEpisodeGroups(own, qualityFloor: choice.resolution,
                                                                     keepInstantSource: choice.keepsInstantSource)
                func playable(_ row: CoreStream, in group: CoreStreamSourceGroup) -> Bool {
                    guard allowed(row), proof.keepsWatchedAudio(row), let host = row.playableURL?.host,
                          SourceIndexContract.isPublicPooledHost(host),
                          SourceTitleMatch.passes(texts: [row.behaviorHints?.filename, row.description], target: target,
                                                  threshold: SourcePreferences.shared.titleMatchThreshold) else { return false }
                    if let pin, !SourcePinStore.matches(row, addon: proof.addon, groupID: group.id, pin: pin) { return false }
                    return true
                }
                func canRecover() -> Bool {
                    StreamRanking.applyUserFilters(eligible, debridCachedHashes: cachedHashes, episodeTitle: name)
                        .contains { group in group.streams.contains { playable($0, in: group) } }
                }
                if let language = proof.confirmedLanguage {
                    if TrackPreferences.$audioLanguagesOverride.withValue([language], operation: canRecover) { return ordinary }
                } else if canRecover() { return ordinary }
            }
        }
        // A file under an unfamiliar heading can play alone. Before committing
        // to it, give a normally labelled sibling the same full delivery checks.
        let settled = ordinary.first.map { group in
            !groups.contains(where: { $0.id == group.id && $0.streams.count > group.streams.count }) ||
                !group.streams.allSatisfy({ $0.playableURL != nil && series?.hasPlainHeading($0) == false })
        } == true
        if settled, !compareFiles { return ordinary }
        // Compare the complete watched reply, even when the display hid torrents.
        // A rejected grouped rival must not reappear on the last check before opening.
        let fileReply = proof.usesPerFileGroups && compareFiles ? fresh : nil
        let members = fileReply.map { raw in groups.map { $0.id == raw.id && $0.addon == raw.addon ? raw : $0 } } ?? groups
        let selected = proof.watchedMembers(members, watching: current, target: target, directOnly: directOnly, fresh: fresh) { row in
            guard allowed(row) else { return false }
            if proof.requiresFileProof(row) {
                return compareFiles
            }
            return WatchedRelease.memberLeaf(row) != nil || fresh?.streams.contains(row) == true
        }
        if selected.isEmpty && !directOnly { return ordinary }
        // Only a file without a group that wins itself may change the choice for the others.
        if settled, selected.first?.streams.contains(where: proof.requiresFileProof) != true { return ordinary }
        // A file named in another language or of another team is a last resort. Ask the add-on before taking one
        // from the kept rows.
        if cold?.keptWithoutAsking == true,
           selected.allSatisfy({ $0.streams.allSatisfy { proof.isLastResort($0, watching: current) } }) { return [] }
        // Reuse only the full, unfiltered reply's duplicate and ordering work.
        // Issue still proves ownership, deadline, file, URL, filters and pin.
        if let cold, let choice, let fresh, let rows = selected.first?.streams, !rows.isEmpty {
            if let fileReply, filtered {
                // Re-prove membership with all claims present. A caller may reject a
                // rival without erasing a conflicting hash, address or file size.
                let raw = proof.watchedMembers([fileReply], watching: current, target: target,
                                               directOnly: false, fresh: fileReply) { row in
                    proof.requiresFileProof(row) && !isClip(row) && pending?.permitsRetry(row) != false
                }
                let byURL = Dictionary(grouping: raw.first?.streams ?? [], by: \.url)
                cold.checkedMembers = (choice, rows.filter { byURL[$0.url]?.contains($0) == true })
            } else if !filtered && (fileReply != nil || (cachedHashes.isEmpty && groups == [fresh])) {
                cold.checkedMembers = (choice, rows)
            }
        }
        return selected
    }
}
