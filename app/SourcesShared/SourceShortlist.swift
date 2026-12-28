import Foundation

/// An optional projection of the manual list. No URL, provider, title or free text
/// is part of the preference. An empty list of priorities keeps assistance off.
enum SourceShortlist {
    typealias Group = SourceQuickFilterPolicy.Group
    typealias Row = SourceQuickFilterPolicy.Row
    static let wait: Duration = .seconds(5)
    static let labels = [2160: "4K", 1440: "1440p", 1080: "1080p", 720: "720p", 576: "576p", 540: "540p", 480: "480p"]

    enum Requirement: String, Codable, CaseIterable, Sendable {
        case any, hdr, dolbyVision, hevc, h264, av1, remux, atmos, cached, captions
    }
    struct Tier: Codable, Hashable, Sendable {
        let height: Int
        var requirement: Requirement = .any
    }
    enum Format: String, Codable, CaseIterable, Sendable { case full, compact, audioFirst }
    struct Preferences: Codable, Equatable, Sendable {
        private(set) var tiers: [Tier] = []
        var format: Format = .full
        var leastData = false

        mutating func append(_ tier: Tier) {
            guard tiers.count < 3, labels[tier.height] != nil, !tiers.contains(tier) else { return }
            tiers.append(tier)
        }
        mutating func remove(_ index: Int) {
            if tiers.indices.contains(index) { tiers.remove(at: index) }
        }
        mutating func moveUp(_ index: Int) {
            if index > 0 && tiers.indices.contains(index) { tiers.swapAt(index - 1, index) }
        }
        static func key(_ visit: SourceBadgeVisit) -> String {
            "vortx.streams.shortlist.v1." + visit.viewer.profile + "." + visit.viewer.prefix
        }
        static func read(_ visit: SourceBadgeVisit, defaults: UserDefaults = .standard) -> Self {
            guard let bytes = defaults.data(forKey: key(visit)), bytes.count <= 1024,
                  let value = try? JSONDecoder().decode(Self.self, from: bytes),
                  value.tiers.count <= 3, Set(value.tiers).count == value.tiers.count,
                  value.tiers.allSatisfy({ labels[$0.height] != nil }) else { return Self() }
            return value
        }
        func save(for visit: SourceBadgeVisit, current: SourceBadgeVisit?, defaults: UserDefaults = .standard) -> Bool {
            guard visit == current, let data = try? JSONEncoder().encode(self) else { return false }
            if self == Self() { defaults.removeObject(forKey: Self.key(visit)) }
            else { defaults.set(data, forKey: Self.key(visit)) }
            return Self.read(visit, defaults: defaults) == self
        }
    }

    enum Stage: Equatable {
        case off, waiting, matches(Tier), offerFallback(Tier), missing
    }
    static func stage(_ preferences: Preferences, available: Set<Tier>, settled: Bool, expired: Bool) -> Stage {
        guard let first = preferences.tiers.first else { return .off }
        if available.contains(first) { return .matches(first) }
        guard settled || expired else { return .waiting }
        if let next = preferences.tiers.dropFirst().first(where: available.contains) { return .offerFallback(next) }
        return .missing
    }

    /// Reject generic series runtimes, bare numbers and permissive substring matches.
    static func duration(milliseconds: Double?, movieRuntime: String?, episode: Bool, exactVideo: Bool) -> Double? {
        if exactVideo, let ms = milliseconds, (60_000...86_400_000).contains(ms) { return ms / 1000 }
        guard !episode, let movieRuntime, movieRuntime.utf8.count <= 32 else { return nil }
        let value = movieRuntime.lowercased().trimmingCharacters(in: .whitespaces)
        if let match = value.wholeMatch(of: #/([1-9][0-9]{0,3})\s*(?:m|min|mins|minutes?)/#),
           let minutes = Int(match.1), minutes <= 1440 { return Double(minutes * 60) }
        guard let match = value.wholeMatch(of: #/([1-9][0-9]?)\s*(?:h|hr|hours?)(?:\s*([0-5]?[0-9])\s*(?:m|min|mins|minutes?))?/#),
              let hours = Int(match.1), hours < 24 else { return nil }
        return Double(hours * 3600 + (match.2.flatMap { Int($0) } ?? 0) * 60)
    }

    static func rate(bytes: Int64?, seconds: Double?) -> Double? {
        guard let bytes, (1...9_007_199_254_740_991).contains(bytes),
              let seconds, (60...86_400).contains(seconds) else { return nil }
        return Double(bytes) / 1_000_000_000 * (3600 / seconds)
    }

    struct ServerFile: Sendable {
        let height: Int
        let bytes: Int64?
        let seconds: Double?
        let tracks: ServerEmbeddedTracks
    }
    struct Basis: Sendable {
        var best: CoreStream
        let bestGroup: String?
        let duration: Double?
        let audio: [String]
        var explicitAudio = false
        var episode: (season: Int, number: Int)?
        var minimumHeight = 0
        var target: SourceTitleMatch.Target?
        var titleThreshold = 0
        var manualOnly = Set<String>()
        var filter: String?
        var servers: [UUID: ServerFile] = [:]
        var cachedUsenet = Set<String>()
        var releases: UsenetReleaseMemory.Snapshot = .empty
        var blocked: @Sendable (CoreStream) -> Bool = { _ in false }
    }

    struct Offer: Identifiable, Sendable {
        let row: Row
        var id: UUID { row.id }
        let addon: String
        let quality: String
        let height: Int
        let requirements: Set<Requirement>
        let audio: [String]
        let captions: [String]
        let hourlyGB: Double?
        let release: String?
        let winner: Bool
        let sameGroup: Bool
        let sameRelease: Bool
        let grade: Int
        let badges: [SourceBadge]

        func detail(_ format: Format) -> String {
            let parts = badges.filter { item in
                switch item.spec.category {
                case "quality": return false
                case "languages": return audio.isEmpty
                case "sourceType", "codec": return format != .compact
                default: return true
                }
            }
            let items = format == .audioFirst
                ? parts.filter { $0.spec.category == "audio" || $0.spec.category == "languages" }
                    + parts.filter { $0.spec.category != "audio" && $0.spec.category != "languages" }
                : parts
            return items.map { format == .compact ? $0.shortLabel ?? $0.label : $0.label }.joined(separator: " · ")
        }
    }

    struct Projection: Sendable {
        let offers: [Offer]
        let choices: Set<Tier>
        let complete: Bool
        var heights: [Int] { Set(choices.map(\.height)).sorted(by: >) }

        /// Run once when the feed or controls change, never from a row's body.
        func rows(_ tier: Tier, leastData: Bool) -> [Offer] {
            offers.filter { $0.height == tier.height && $0.requirements.contains(tier.requirement) }.sorted { a, b in
                if a.winner != b.winner { return a.winner }
                if a.sameRelease != b.sameRelease { return a.sameRelease }
                if a.sameGroup != b.sameGroup { return a.sameGroup }
                guard leastData else { return false }
                if a.grade != b.grade { return a.grade > b.grade }
                return (a.hourlyGB ?? .infinity) < (b.hourlyGB ?? .infinity)
            }
        }
    }

    static func current(_ offer: Offer, in groups: [Group]) -> Row? {
        let matching = groups.filter { $0.id == offer.row.groupID }
        guard matching.count == 1, let row = matching[0].rows.first(where: { $0.id == offer.id }),
              row == offer.row else { return nil }
        return row
    }

    static func project(_ groups: [Group], basis: Basis,
                        progress: (@Sendable (Projection) -> Void)? = nil) -> Projection? {
        guard !Task.isCancelled else { return nil }
        let quality = StreamRanking.qualityLabel(basis.best)
        let floor = max(basis.minimumHeight, labels.first { $0.value == quality }?.key ?? 0)
        let grade = StreamRanking.sourceGrade(StreamRanking.signature(basis.best))?.bonus ?? 0
        let preferred = Set(basis.audio.map(AudioLanguagePolicy.canonical))
        let requireAudio = basis.explicitAudio || preferred.contains {
            StreamRanking.advertisesAudio(basis.best, language: $0)
        }
        var offers = [Offer]()
        var nextBatch = 1
        var choices = Set<Tier>()
        let counts = Dictionary(grouping: groups, by: \.id)
        let names = groups.map { SourceBadgeSample.title($0.group.addon, fallback: String(localized: "Add-on")) }
        let duplicates = Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }
        for (index, group) in groups.enumerated() where !group.id.isEmpty && counts[group.id]?.count == 1 &&
            !basis.manualOnly.contains(group.id) && (basis.filter == nil || basis.filter == group.id) {
            let name = names[index]
            let title = duplicates[name] == nil ? name : "\(name) (\(index + 1))"
            for row in group.rows {
                guard !Task.isCancelled else { return nil }
                guard let offer = offer(row, addon: title, basis: basis, floor: floor, grade: grade,
                                        preferred: preferred, requireAudio: requireAudio) else { continue }
                offers.append(offer)
                for requirement in offer.requirements { choices.insert(.init(height: offer.height, requirement: requirement)) }
                // Show the first choice immediately, then a page and progressively larger
                // batches. A partial scan cannot settle the fallback decision.
                if let progress, offers.count == nextBatch, !Task.isCancelled {
                    progress(Projection(offers: offers, choices: choices, complete: false))
                    nextBatch = nextBatch == 1 ? 12 : nextBatch * 4
                }
            }
        }
        return Task.isCancelled ? nil : Projection(offers: offers, choices: choices, complete: true)
    }

    private static func offer(_ row: Row, addon: String, basis: Basis, floor: Int, grade: Int,
                              preferred: Set<String>, requireAudio: Bool) -> Offer? {
        let s = row.stream
        guard s.archive == nil, s.infoHash == nil, s.ytId == nil, s.externalUrl == nil,
              s.communityPlaybackGrant == nil, !s.isCommunityJavaScriptProvider,
              s.sources?.isEmpty != false, !basis.blocked(s),
              [s.name, s.description, s.behaviorHints?.filename].allSatisfy({ ($0?.utf8.count ?? 0) <= 8192 })
        else { return nil }
        let descriptors = [s.name, s.description, s.behaviorHints?.filename]
        if let target = basis.target, !SourceTitleMatch.passes(texts: descriptors, target: target,
                                                               threshold: basis.titleThreshold) { return nil }
        guard descriptors.allSatisfy({ $0.map { singleVideo($0, episode: basis.episode) } ?? true }) else { return nil }
        let signature = StreamRanking.signature(s)
        var fileHeight: Int?
        let cached: Bool
        let server: ServerFile?
        let hourly: Double?
        if let id = s.mediaServerSelectionID {
            guard let file = basis.servers[id], s.mediaServerPlaybackURL != nil, s.vortxProvider != nil,
                  s.nzbUrl == nil, s.nzbUrls == nil, s.behaviorHints?.videoSize == file.bytes else { return nil }
            cached = false
            server = file
            hourly = rate(bytes: file.bytes, seconds: file.seconds)
        } else {
            guard s.mediaServerPlaybackURL == nil, s.vortxProvider == nil, s.servers?.isEmpty != false,
                  s.fileMustInclude == nil, s.fileIdx == nil else { return nil }
            server = nil
            if s.isUsenet {
                guard s.usenetURLs.count == 1, let raw = s.usenetURLs.first, basis.cachedUsenet.contains(raw),
                      let url = URL(string: raw), ReceiverURLPolicy.permits(url),
                      StreamRanking.releaseVerdict(s, in: basis.releases) != .dead else { return nil }
                cached = true
                hourly = nil
            } else {
                guard s.nzbUrl == nil, s.nzbUrls == nil, let raw = s.url, raw.utf8.count <= 8192,
                      !raw.contains("\\"), !raw.contains(where: \.isWhitespace),
                      let url = URL(string: raw), ReceiverURLPolicy.permits(url) else { return nil }
                cached = false
                let files = ["mkv", "mp4", "m4v", "mov", "webm", "avi", "ts"]
                let ext = url.pathExtension.lowercased()
                guard files.contains(ext) || ["m3u8", "mpd"].contains(ext),
                      singleVideo(url.lastPathComponent, episode: basis.episode) else { return nil }
                let leaf = url.lastPathComponent.lowercased()
                guard StreamRanking.junkClass(String(leaf.dropLast(ext.count + 1))) == nil,
                      !formatConflict(signature, leaf: leaf) else { return nil }
                fileHeight = StreamRanking.minimumEpisodeHeight(leaf)
                let hint = s.behaviorHints?.filename
                let exact = files.contains(url.pathExtension.lowercased()) && (hint == nil ||
                    (hint?.contains(where: { "/\\?#".contains($0) }) == false &&
                     (hint as NSString?)?.pathExtension.lowercased() == url.pathExtension.lowercased()))
                hourly = exact ? rate(bytes: s.behaviorHints?.videoSize, seconds: basis.duration) : nil
            }
        }
        guard !StreamRanking.deniesInstant(s, signature), StreamRanking.junkClass(signature) == nil,
              !StreamRanking.implausibleForResolution(signature) else { return nil }
        let facts = StreamRanking.rowFacts(s, debridCached: cached).admitted(showSwarm: false)
        let sourceGrade = StreamRanking.sourceGrade(signature)?.bonus ?? 0
        guard let quality = facts.quality, let height = labels.first(where: { $0.value == quality })?.key,
              height >= floor, (height > floor || sourceGrade >= grade),
              (server?.height ?? height) == height, (fileHeight ?? height) == height,
              (StreamRanking.minimumEpisodeHeight(signature) ?? height) == height,
              (StreamRanking.minimumEpisodeHeight(s.behaviorHints?.filename?.lowercased() ?? "") ?? height) == height
        else { return nil }
        if let bytes = s.behaviorHints?.videoSize {
            guard (1...9_007_199_254_740_991).contains(bytes),
                  !StreamRanking.implausibleForResolution(height: height, megabytes: Double(bytes) / 1_048_576,
                                                          isEpisode: basis.episode != nil) else { return nil }
        }
        let sample = SourceBadgeSample(quality: quality, pills: facts.pills, facts: facts.facts,
                                       cached: cached, languages: facts.languageCodes)
        guard sample.badges.contains(where: { $0.spec.category == "quality" }),
              !sample.badges.contains(where: { $0.spec.category == "warning" }) else { return nil }
        let tracks = server?.tracks ?? ServerEmbeddedTracks()
        let audio = languages(tracks.audio)
        let captions = languages(tracks.captions)
        if !preferred.isEmpty {
            let declared = audio.isEmpty ? facts.languageCodes : audio
            let match = audio.isEmpty ? preferred.contains { StreamRanking.advertisesAudio(s, language: $0) }
                                      : !preferred.isDisjoint(with: audio)
            if !match && (requireAudio || !declared.isEmpty || preferred.allSatisfy({
                StreamRanking.continuityLanguageMismatch(s, desired: $0)
            })) { return nil }
        }
        let ids = Set(sample.badges.map(\.spec.id))
        var requirements: Set<Requirement> = [.any]
        if cached { requirements.insert(.cached) }
        if !captions.isEmpty { requirements.insert(.captions) }
        if ids.contains("source.remux") { requirements.insert(.remux) }
        if ids.contains("audio.atmos") { requirements.insert(.atmos) }
        if ids.contains("range.dv") { requirements.insert(.dolbyVision) }
        if ids.contains(where: { $0.hasPrefix("range.hdr") }) { requirements.insert(.hdr) }
        let codecs = Set(facts.facts.compactMap(SourceQuickFilterPolicy.Codec.init(rawValue:)))
        if case .reported(let codec) = SourceQuickFilterPolicy.Device.Video.report(s, codecs: codecs) {
            switch codec {
            case .hevc: requirements.insert(.hevc)
            case .h264: requirements.insert(.h264)
            case .av1: requirements.insert(.av1)
            case .unknown: break
            }
        }
        let same = basis.bestGroup == row.groupID
        let release = basis.best.behaviorHints?.bingeGroup
        return Offer(row: row, addon: addon, quality: quality, height: height, requirements: requirements,
                     audio: audio, captions: captions, hourlyGB: hourly,
                     release: StreamRanking.releaseLabel(s, in: basis.releases),
                     winner: same && basis.best == s, sameGroup: same,
                     sameRelease: same && release?.isEmpty == false && release == s.behaviorHints?.bingeGroup,
                     grade: sourceGrade, badges: sample.badges)
    }

    // These markers only veto a suggestion. They never supply a quality, size, title or language.
    private static func formatConflict(_ signature: String, leaf: String) -> Bool {
        let text = signature + " | " + leaf
        if StreamRanking.boundedMatch(text, #"(?<!no[ ._-])(?<!not[ ._-])(?<!non[ ._-])(?<!without[ ._-])sdr"#),
           StreamRanking.hdrTag(text) != nil || StreamRanking.isDolbyVisionDisplay(text) ||
            StreamRanking.boundedMatch(text, "hlg") { return true }
        var found = false
        for pattern in ["hevc|[xh][ ._-]?265|hvc1|hev1", "avc1?|[xh][ ._-]?264",
                        "av[ ._-]?0?1", "vp[ ._-]?9", "mpeg[ ._-]?2"]
            where StreamRanking.boundedMatch(text, pattern) {
            if found { return true }
            found = true
        }
        return false
    }

    private static let multiple = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:(?:cd|disc|disk|part)[ ._-]*\d+|s\d{1,3}[ ._-]*(?:-|to)[ ._-]*s?\d{1,3}|packs?|collections?|complete[ ._-]*(?:series|seasons?|s\d+)|s(?:eason)?[ ._-]*\d+(?![ ._-]*e(?:p(?:isode)?)?[ ._-]*\d)|multi[ ._-]*(?:cut|part|file)s?|[2-9]\d*[ ._-]*(?:files|parts|cuts)|part[ ._-]*\d+[ ._-]*of[ ._-]*\d+|extras?|trailers?|samples?|bonus)(?![a-z0-9])"#)
    private static let episodeMarker = try! NSRegularExpression(pattern:
        #"(?i)(?<![a-z0-9])(?:s(?:eason)?[ ._-]*(\d{1,3})[ ._-]*e(?:p(?:isode)?)?[ ._-]*(\d{1,4})|(\d{1,2})x(\d{1,3}))(?!\d)([ ._-]*e\d+|[ ._]*-[ ._]*\d{1,3}(?![a-z0-9]))?"#)

    private static func singleVideo(_ text: String, episode: (season: Int, number: Int)?) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        guard multiple.firstMatch(in: text, range: range) == nil else { return false }
        for match in episodeMarker.matches(in: text, range: range) {
            let start = match.range(at: 1).location == NSNotFound ? 3 : 1
            guard let episode, match.range(at: 5).location == NSNotFound,
                  let season = Range(match.range(at: start), in: text),
                  let number = Range(match.range(at: start + 1), in: text),
                  Int(text[season]) == episode.season, Int(text[number]) == episode.number else { return false }
        }
        return true
    }

    static func languages(_ codes: [String]) -> [String] {
        var seen = Set<String>()
        return codes.map(AudioLanguagePolicy.canonical).filter {
            SourceBadgeBook.shared.languages[$0] != nil && seen.insert($0).inserted
        }
    }
}
