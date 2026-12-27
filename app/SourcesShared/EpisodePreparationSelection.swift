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
    let floor: Int
    private let grade: StreamRanking.SourceGrade?
    private let teamKey: String?
    private let numberedFileKey: String?

    init?(installed: [(base: String, name: String)], profile: String, installation: String?, addon: String?,
          release: String?, language: String?, resolution: Int?, measured: Int?, instant: Bool?,
          sourceGrade: String? = nil, releaseTeamKey: String? = nil, numberedFileKey: String? = nil) {
        guard let release, !release.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let addon, !addon.isEmpty, instant != nil,
              let language, !["", "und", "unknown", "mul", "zxx"].contains(language.lowercased()),
              let measured, measured > 0 else { return nil }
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
        self.language = language
        self.floor = floor
        self.grade = sourceGrade.flatMap(StreamRanking.SourceGrade.init(rawValue:))
        self.teamKey = releaseTeamKey
        self.numberedFileKey = numberedFileKey
    }

    private func admits(file: StreamRanking.EpisodeFile, multiple: Bool = false, advancing: Bool = true) -> Bool {
        if advancing, let numberedFileKey, numberedFileKey == file.numberedFileKey { return false }
        // Missing tags are inconclusive. They cannot break a tie inside a broad release group.
        if multiple && ((grade != nil && file.grade == nil) || (teamKey != nil && file.teamKey == nil)) { return false }
        if let height = file.height, height < floor { return false }
        if let grade, let next = file.grade, next.bonus < grade.bonus { return false }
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

    /// Only a media path can automatically replace playback. Expiring or redirect-shaped rows with
    /// unknown lifetime remain available for an explicit choice in the full source list.
    static func admitsDirectURL(_ url: URL, now: Date = Date()) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.fragment == nil,
              ["mkv", "mp4", "m4v", "webm", "mov", "avi", "ts", "m2ts", "m3u8", "mpd"].contains(url.pathExtension.lowercased()),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return false }
        var hasSignature = false
        var hasExpiry = false
        for item in components.queryItems ?? [] {
            switch item.name.lowercased() {
            case "expires", "expiry", "exp", "e":
                guard let value = item.value, let expiry = Int64(value), expiry > 0,
                      TimeInterval(expiry > 10_000_000_000 ? expiry / 1000 : expiry) > now.timeIntervalSince1970 else { return false }
                hasExpiry = true
            case "token", "sig", "signature", "auth", "auth_key", "hdnea", "hdnts", "policy":
                hasSignature = true
            case "url", "redirect", "target", "x-amz-expires", "x-goog-expires": return false
            default: break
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

    private func rejection(_ stream: CoreStream, cachedHashes: Set<String>, directOnly: Bool) -> Rejection? {
        guard stream.behaviorHints?.bingeGroup == release else { return .release }
        let signature = StreamRanking.signature(stream)
        guard let rank = StreamRanking.knownResolution(signature),
              (rank == 4000 ? 2160 : rank) >= floor else { return .resolution }
        guard !StreamRanking.continuityLanguageMismatch(stream, desired: language) else { return .foreignAudio }
        guard StreamRanking.advertisesAudio(stream, language: language)
                || StreamRanking.declaredEpisodeAudio(stream, language: language) != nil
        else { return .unprovenAudio }
        if stream.isTorrent {
            guard !directOnly, let hash = stream.infoHash?.lowercased(), !hash.isEmpty else { return .torrent }
            return cachedHashes.contains(hash) ? nil : .cache
        }
        guard let direct = EpisodePreparationSelection(stream), Self.admitsDirectURL(direct.url) else { return .link }
        return nil
    }

    func admits(saved pick: PreparedEpisodePick) -> Bool {
        guard EpisodePlaybackIdentity.provenEpisodeNumbers(season: pick.season, episode: pick.episode) != nil,
              pick.installation == installation,
              pick.bingeGroup == release, !pick.torrent, pick.infoHash == nil, pick.debridService == nil,
              let url = URL(string: pick.url), WatchedRelease.admitsDirectURL(url),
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

    static func matchesEpisode(_ stream: CoreStream, season: Int?, episode: Int?) -> Bool {
        guard let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode) else { return false }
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
        if let component = stream.url.flatMap({ URL(string: $0)?.lastPathComponent }), !validLabel(component) { return false }
        guard let description = stream.description else { return true }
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
            $0.streams.contains(stream) && PlaybackInstallation.token(for: $0.id, profile: profile) == origin.installation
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

    static func resumeEvidence(titleID: String, videoID: String, scopedGroups: [CoreStreamSourceGroup],
                               stream: CoreStream?, url: URL?, resolvedHash: String?, profile: String?,
                               installation: String?, installed: [(base: String, name: String)]) -> Panel? {
        guard !titleID.isEmpty, !videoID.isEmpty, let stream, let profile,
              let origin = mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash, groups: scopedGroups,
                                         profile: profile, selectedInstallation: installation) else { return nil }
        let matches = installed.filter { PlaybackInstallation.token(for: $0.base, profile: profile) == origin.installation }
        guard matches.count == 1, let group = scopedGroups.first(where: {
            PlaybackInstallation.token(for: $0.id, profile: profile) == origin.installation && $0.streams.contains(stream)
        }) else { return nil }
        let accepted = CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: [stream])
        return Panel(titleID: titleID, videoID: videoID, groups: [], evidence: [accepted],
                     resumeInstallation: origin.installation)
    }

    static func episodePanel(titleID: String, videoID: String, groups: [CoreStreamSourceGroup],
                             previous: Panel?, stream: CoreStream?, url: URL?, resolvedHash: String?,
                             profile: String?, installation: String?) -> Panel {
        guard let previous, let profile, previous.titleID == titleID, previous.videoID == videoID else {
            return Panel(titleID: titleID, videoID: videoID, groups: groups, evidence: groups)
        }
        let proof = refreshingPanel(groups, previous: previous.evidence, stream: stream, url: url,
                                    resolvedHash: resolvedHash, profile: profile,
                                    installation: installation ?? previous.resumeInstallation)
        var panel = Panel(titleID: titleID, videoID: videoID, groups: groups, evidence: proof)
        if installation == nil, let launch = previous.resumeInstallation,
           mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash, groups: proof,
                         profile: profile, selectedInstallation: nil)?.installation == launch {
            panel.resumeInstallation = launch
        }
        return panel
    }

    /// The sources panel can finish with only other add-ons' replies. It must not
    /// erase the row proving which release is on screen. Never restore alternatives
    /// or resolve conflicting evidence in favour of the older list.
    static func refreshingPanel(_ fresh: [CoreStreamSourceGroup], previous: [CoreStreamSourceGroup],
                                stream: CoreStream?, url: URL?, resolvedHash: String?, profile: String,
                                installation: String?) -> [CoreStreamSourceGroup] {
        guard !fresh.isEmpty else { return previous }
        guard let stream, let installation,
              mountedOrigin(stream: stream, url: url, resolvedHash: resolvedHash,
                            groups: previous, profile: profile, selectedInstallation: installation) != nil,
              let prior = previous.first(where: {
                  PlaybackInstallation.token(for: $0.id, profile: profile) == installation && $0.streams.contains(stream)
              }) else { return fresh }
        var slot: Int?
        for (index, group) in fresh.enumerated() {
            guard PlaybackInstallation.token(for: group.id, profile: profile) == installation else { continue }
            if group.streams.contains(where: { sameMount($0, stream: stream, url: url, resolvedHash: resolvedHash) }) {
                // The refresh already speaks for this identity. Duplicate or
                // contradictory rows must still fail mountedOrigin's check.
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

    static func mountedOrigin(stream: CoreStream?, url: URL?, resolvedHash: String?,
                              groups: [CoreStreamSourceGroup], profile: String,
                              selectedInstallation: String? = nil) -> (addon: String, installation: String)? {
        guard let stream else { return nil }
        var match: (addon: String, installation: String)?
        for group in groups {
            let token = PlaybackInstallation.token(for: group.id, profile: profile)
            if let selectedInstallation, token != selectedInstallation { continue }
            for row in group.streams {
                guard sameMount(row, stream: stream, url: url, resolvedHash: resolvedHash) else { continue }
                // Count collisions on the mounted identity before trusting a reconstructed first row.
                guard match == nil, let token, row == stream else { return nil }
                match = (group.addon, token)
            }
        }
        return match
    }

    func admitsPrepared(_ stream: CoreStream, url: URL, base: String?) -> Bool {
        guard let base, PlaybackInstallation.token(for: base, profile: profile) == installation,
              let selection = EpisodePreparationSelection(stream), selection.url == url else { return false }
        return admits(stream, directOnly: true)
    }

    func groups(_ input: [CoreStreamSourceGroup], cachedHashes: Set<String> = [],
                directOnly: Bool = false, advancing: Bool = false,
                report: ((String) -> Void)? = nil,
                matchesTarget: (CoreStream) -> Bool = { _ in true }) -> [CoreStreamSourceGroup] {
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
                if let reason = rejection(row, cachedHashes: cachedHashes, directOnly: directOnly) { return reject(reason) }
                return matchesTarget(row) || reject(.episode)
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

    func watchedRelease(_ choice: SeriesSourceSticky.Snapshot?) -> WatchedRelease? {
        guard let choice, isCurrent, SeriesSourceSticky.admits(choice),
              (choice.measuredResolution ?? 0) > 0, (choice.displayedHeight ?? 0) > 0 else { return nil }
        return WatchedRelease(installed: installed, profile: choice.profile, installation: choice.installation,
                              addon: choice.addon, release: choice.bingeGroup, language: choice.audioLanguage,
                              resolution: choice.resolution, measured: choice.measuredResolution,
                              instant: choice.watchedClass.map { $0 == .instant },
                              sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey,
                              numberedFileKey: choice.numberedFileKey)
    }

    func admitsPick(_ pick: PreparedEpisodePick, choice: SeriesSourceSticky.Snapshot) -> Bool {
        watchedRelease(choice)?.admits(saved: pick) == true
    }

    func automaticGroups(_ groups: [CoreStreamSourceGroup], choice: SeriesSourceSticky.Snapshot?,
                         season: Int?, episode: Int?, cachedHashes: Set<String> = [],
                         directOnly: Bool = true) -> [CoreStreamSourceGroup] {
        guard let proof = watchedRelease(choice) else {
            DiagnosticsLog.log("binge", "episode selection declined reason=watchedRelease")
            return []
        }
        guard let numbers = EpisodePlaybackIdentity.provenEpisodeNumbers(season: season, episode: episode) else {
            DiagnosticsLog.log("binge", "episode selection declined reason=episodeIdentity")
            return []
        }
        return proof.groups(groups, cachedHashes: cachedHashes, directOnly: directOnly, advancing: true, report: { counts in
            DiagnosticsLog.log("binge", "episode selection directOnly=\(directOnly) \(counts)")
        }) {
            WatchedRelease.matchesEpisode($0, season: numbers.season, episode: numbers.episode)
        }
    }
}
