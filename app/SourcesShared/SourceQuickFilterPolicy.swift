import Foundation

/// A display budget for ranked, filtered results. Expanding one add-on must never take
/// rows away from another. Remember the visible minimum by identity as late results arrive.
struct SourceResultWindow: Equatable {
    private(set) var requested: [String: Int] = [:]

    mutating func showMore(id: String, shown: Int, total: Int, step: Int) {
        guard shown < total, step > 0 else { return }
        requested[id] = max(requested[id] ?? 0, shown + min(step, total - shown))
    }

    /// The shared button advances by one page of *unseen* rows, even after individual expansions.
    mutating func showAcross(_ groups: [(id: String, shown: Int, total: Int)], step: Int) {
        let additions = Self().takes(groups.map { ($0.id, max(0, $0.total - $0.shown)) }, limit: step)
        for (group, extra) in zip(groups, additions) {
            showMore(id: group.id, shown: group.shown, total: group.total, step: extra ?? 0)
        }
    }

    /// Size and seeders on TV are a single global ordering. Add only the requested results
    /// beyond the first page, preserving that order and every previously visible row.
    func sortedRows<Row>(_ sorted: [Row], limit: Int, id: KeyPath<Row, String>) -> (rows: [Row], counts: [String: Int]) {
        var rows = Array(sorted.prefix(limit))
        var counts: [String: Int] = [:]
        for row in rows { counts[row[keyPath: id], default: 0] += 1 }
        if !requested.isEmpty {
            for row in sorted.dropFirst(limit) {
                let group = row[keyPath: id]
                guard let wanted = requested[group], counts[group, default: 0] < wanted else { continue }
                rows.append(row)
                counts[group, default: 0] += 1
            }
        }
        return (rows, counts)
    }

    /// nil denotes a collapsed section. Distribute unused shares in ranked order.
    func takes(_ groups: [(id: String, count: Int?)], limit: Int) -> [Int?] {
        var budget = max(0, limit)
        let expanded = groups.reduce(0) { $0 + (($1.count ?? 0) > 0 ? 1 : 0) }
        let share = max(1, budget / max(1, expanded))
        var takes = groups.map { group -> Int? in
            guard let count = group.count else { return nil }
            let take = min(count, share, budget)
            budget -= take
            return take
        }
        for index in groups.indices {
            guard let take = takes[index], let count = groups[index].count else { continue }
            let extra = min(count - take, budget)
            budget -= extra
            takes[index] = max(take + extra, min(count, requested[groups[index].id] ?? 0))
        }
        return takes
    }
}

/// A display-only projection of already admitted/ranked sources. Reported tags are not measured
/// playback properties; missing range tags never imply SDR, and missing cache proof never means uncached.
enum SourceQuickFilterPolicy {
    /// Exact installation identities keep configurations with identical names separate.
    /// Unknown and synthetic groups keep their relative order after the installed add-ons.
    static func inAddonOrder(_ groups: [CoreStreamSourceGroup], order: [String]) -> [CoreStreamSourceGroup] {
        guard groups.count > 1, !order.isEmpty else { return groups }
        var slots: [String: Int] = [:]
        for (slot, id) in order.enumerated() where slots[id] == nil { slots[id] = slot }
        return groups.sorted { (slots[$0.id] ?? Int.max) < (slots[$1.id] ?? Int.max) }
    }

    /// The player eagerly formats badges and remote actions. Share its bounded window across
    /// eligible installations, giving any unused capacity to the earlier providers.
    static func playerWindow(_ groups: [CoreStreamSourceGroup], order: [String]) -> [CoreStreamSourceGroup] {
        let ordered = inAddonOrder(groups, order: order)
        let limits = SourceResultWindow().takes(ordered.map { ($0.id, $0.streams.count) }, limit: 60)
        return zip(ordered, limits).compactMap { group, count in
            guard let count, count > 0 else { return nil }
            return CoreStreamSourceGroup(id: group.id, addon: group.addon, streams: Array(group.streams.prefix(count)))
        }
    }

    enum Range: String, CaseIterable, Sendable { case dv = "DV", hdr10Plus = "HDR10+", hdr10 = "HDR10", hdr = "HDR", unknown = "Unknown" }
    enum Codec: String, CaseIterable, Sendable { case hevc = "HEVC", av1 = "AV1", h264 = "H.264", unknown = "Unknown" }
    /// Decoder availability is a local hint for an explicitly labelled direct link.
    /// No observation of the container, actual tracks or display is implied.
    struct Device: Equatable, Sendable {
        let hardware: Set<Codec>

        enum Video: Equatable, Sendable {
            case reported(Codec), unknown, unresolved

            // The ordinary badge chooses one best tag. For a positive compatibility hint,
            // reject contradictory reports, even when that badge would hide a second codec.
            private static let reports = try! NSRegularExpression(pattern: #"""
                (?ix) (?<![a-z0-9])
                (?:(no|not|non|without|except|exclude[d]?|excluding|unsupported|avoid|missing|disabled)[\s._:/=-]+)?
                (?:
                    (hevc|[xh][\s._-]?265|hvc1|hev1)
                  | (avc1?|[xh][\s._-]?264)
                  | (av[\s._-]?0?1)
                  | (vp[\s._-]?[89]|mpeg[\s._-]?[124]|vvc|[xh][\s._-]?266|divx|xvid|vc[\s._-]?1)
                ) (?![a-z0-9])
                (?:[\s._:/=-]+(absent|false|off|missing|unsupported|disabled|not[\s._-]+(?:supported|available)))?
                """#)

            static func report(_ stream: CoreStream, codecs: Set<Codec>) -> Self {
                guard stream.archive == nil, stream.vortxProvider == nil, stream.ytId == nil,
                      stream.externalUrl == nil, stream.nzbUrl == nil, stream.nzbUrls == nil,
                      let raw = stream.url, raw.utf8.count <= 8192, let url = URL(string: raw),
                      let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
                      url.host?.isEmpty == false, url.user == nil, url.password == nil else { return .unresolved }
                guard codecs.count == 1, let codec = codecs.first else { return .unknown }
                var found = false
                for case let text? in [stream.name, stream.description, stream.behaviorHints?.filename] {
                    guard text.utf8.count <= 8192 else { return .unknown }
                    for match in reports.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
                        guard match.range(at: 1).location == NSNotFound,
                              match.range(at: 6).location == NSNotFound else { return .unknown }
                        let reported: Codec = match.range(at: 2).location != NSNotFound ? .hevc
                            : match.range(at: 3).location != NSNotFound ? .h264
                            : match.range(at: 4).location != NSNotFound ? .av1 : .unknown
                        guard reported == codec && reported != .unknown else { return .unknown }
                        found = true
                    }
                }
                return found ? .reported(codec) : .unknown
            }
        }

        func matches(_ video: Video) -> Bool {
            guard case .reported(let codec) = video else { return false }
            return hardware.contains(codec)
        }
    }
    /// Only the direct account search can attach a waiting observation. Missing data,
    /// recent cache hits and expired observations all leave a route visible.
    struct Swarm: Equatable, Sendable {
        static let lifetime: TimeInterval = 120
        var minSeeds: Int?
        var maxSeeds: Int?
        var minDays: Int?
        var maxDays: Int?
        var active: Bool { self != .init() }

        func admits(_ stream: CoreStream, confirmed: Bool, now: Date) -> Bool {
            guard active, !confirmed, let sampled = stream.waitingObservedAt, sampled <= now,
                  now.timeIntervalSince(sampled) < Self.lifetime, stream.isTorrent, stream.url == nil,
                  stream.fileIdx == nil, stream.externalUrl == nil, stream.ytId == nil, stream.vortxProvider == nil,
                  stream.nzbUrl == nil, stream.nzbUrls == nil, stream.servers == nil, stream.fileMustInclude == nil
            else { return true }
            if let seeds = stream.waitingSeeders, (0...1_000_000).contains(seeds) {
                if let minSeeds, seeds < minSeeds { return false }
                if let maxSeeds, seeds > maxSeeds { return false }
            }
            if let age = stream.waitingAgeSeconds, age >= 0 {
                if let minDays, age < minDays * 86_400 { return false }
                if let maxDays, age > maxDays * 86_400 { return false }
            }
            return true
        }
    }
    struct Selection: Equatable, Sendable {
        var confirmedCacheOnly = false
        var range: Range?
        var codec: Codec?
        var device: Device?
        /// The typed source search. It is part of the list filters, so Reset clears it, and it is never
        /// remembered: a new title always opens with an empty search.
        var search: SourceSearch.Query = .empty
        var comparison: Comparison?
        var swarm = Swarm()
        var isActive: Bool { swarm.active || comparison != nil || confirmedCacheOnly || requiresReportedTags }
        var requiresReportedTags: Bool { device != nil || range != nil || codec != nil || search.isActive }
        /// Editing or clearing the field leaves the current chips in place.
        func searching(_ text: String) -> Self {
            var next = self
            next.search = SourceSearch.Query(String(text.prefix(SourceSearch.queryLimit)))
            return next
        }
        /// The chips alone, without the search: what Remember filters may keep for the next title.
        var pills: Selection { Selection(confirmedCacheOnly: confirmedCacheOnly, range: range, codec: codec) }
    }
    struct Row: Identifiable, Equatable, Sendable {
        let id: UUID
        let addon: String
        let groupID: String
        let stream: CoreStream
        fileprivate let addonIndex: Int
        fileprivate let ranges: Set<Range>
        fileprivate let codecs: Set<Codec>
        let video: Device.Video?
        fileprivate let cacheHash: String?
        fileprivate let cacheURLs: [String]
        /// The reported tags, parsed once: they serve the chips here and the search words when a search is typed.
        fileprivate let tags: [String]
    }
    struct Group: Identifiable, Equatable, Sendable {
        let group: CoreStreamSourceGroup
        let rows: [Row]
        var addonRows: [Row]
        let latestWaitingExpiry: Date?
        var id: String { group.id }

        init(group: CoreStreamSourceGroup, rows: [Row], latestWaitingExpiry: Date?) {
            self.group = group
            self.rows = rows
            self.latestWaitingExpiry = latestWaitingExpiry
            // Both views contain only the rows that survived admission and the current
            // list filters. Preserve occurrence IDs, including identical releases.
            self.addonRows = zip(rows, rows.dropFirst()).allSatisfy { $0.addonIndex <= $1.addonIndex }
                ? rows : rows.sorted { $0.addonIndex < $1.addonIndex }
        }
    }
    /// A choice holds only the row identities from the current visible list. Replacements
    /// and newly arrived providers must never inherit an earlier comparison.
    struct Comparison: Equatable, Sendable {
        let ids: Set<UUID>
        let first: UUID
    }

    /// Built only for an open chooser. The selection keeps IDs alone, never this display snapshot.
    struct ComparisonPages: Sendable {
        private static let size = 12
        private let choices: [Comparison]
        let samples: [UUID: CoreStream]
        var lastPage: Int { max(0, (choices.count - 1) / Self.size) }

        init(groups: [Group]) {
            choices = comparisons(in: groups)
            let wanted = Set(choices.map(\.first))
            var rows: [UUID: CoreStream] = [:]
            for group in groups {
                for row in group.rows where wanted.contains(row.id) { rows[row.id] = row.stream }
            }
            samples = rows
        }

        func page(_ position: Int) -> ArraySlice<Comparison> {
            guard (0...lastPage).contains(position) else { return [] }
            return choices.dropFirst(position * Self.size).prefix(Self.size)
        }
    }

    /// One explicit file within this title, from at least two installations. Metadata can
    /// veto a match, never establish it. Each result keeps its own route and playback facts.
    static func comparisons(in groups: [Group]) -> [Comparison] {
        struct Key: Hashable {
            let hash: String
            let index: Int
            let labels: [String?]
            let size: Int64?
            let reported: [String]
        }
        var matches: [Key: [Row]] = [:]
        var order: [Key] = []
        for group in groups where !group.id.isEmpty {
            for row in group.rows {
                let s = row.stream
                let hints = s.behaviorHints
                guard s.isTorrent, s.url == nil, s.externalUrl == nil, s.ytId == nil, s.vortxProvider == nil,
                      s.nzbUrl == nil, s.nzbUrls == nil, s.servers == nil, s.fileMustInclude == nil,
                      hints?.proxyHeaders == nil, hints?.notWebReady != true,
                      let index = s.fileIdx, index >= 0, index <= Int(Int32.max),
                      let hash = s.infoHash, hash.utf8.count == 40, hash.utf8.contains(where: { $0 != 48 }),
                      hash.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
                let key = Key(hash: hash.lowercased(), index: index,
                              labels: [s.name, s.description, hints?.filename, hints?.bingeGroup, hints?.videoHash],
                              size: hints?.videoSize, reported: row.tags)
                if matches[key] == nil { order.append(key) }
                matches[key, default: []].append(row)
            }
        }
        return order.compactMap { key in
            guard let rows = matches[key], let first = rows.first,
                  rows.contains(where: { $0.groupID != first.groupID }) else { return nil }
            return Comparison(ids: Set(rows.map(\.id)), first: first.id)
        }
    }

    /// Equality uses the complete actual record, not CoreStream.id (which omits transport hints).
    /// Hash every stored field to keep duplicate-ID buckets bounded; equality still resolves collisions.
    private struct RecordKey: Hashable, Sendable {
        let groupID: String
        let addon: String
        let stream: CoreStream
        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.groupID == rhs.groupID && lhs.addon == rhs.addon && lhs.stream == rhs.stream
        }
        func hash(into hasher: inout Hasher) {
            hasher.combine(groupID); hasher.combine(addon)
            hasher.combine(stream.url); hasher.combine(stream.ytId); hasher.combine(stream.infoHash)
            hasher.combine(stream.fileIdx); hasher.combine(stream.sources); hasher.combine(stream.externalUrl)
            hasher.combine(stream.name); hasher.combine(stream.description); hasher.combine(stream.nzbUrl)
            hasher.combine(stream.nzbUrls); hasher.combine(stream.servers); hasher.combine(stream.fileMustInclude)
            hasher.combine(stream.vortxProvider)
            hasher.combine(stream.waitingObservedAt)
            hasher.combine(stream.waitingAgeSeconds)
            hasher.combine(stream.waitingSeeders)
            let hints = stream.behaviorHints
            hasher.combine(hints != nil); hasher.combine(hints?.notWebReady); hasher.combine(hints?.bingeGroup)
            hasher.combine(hints?.filename); hasher.combine(hints?.videoHash); hasher.combine(hints?.videoSize)
            hasher.combine(hints?.proxyHeaders != nil)
            let headers = hints?.proxyHeaders?.request
            hasher.combine(headers != nil)
            for key in headers?.keys.sorted() ?? [] { hasher.combine(key); hasher.combine(headers?[key]) }
        }
    }
    struct Index: Sendable {
        typealias BestScore = @Sendable (CoreStreamSourceGroup, CoreStream) -> Int
        let groups: [Group]
        fileprivate var wantsBest = false
        private let bestScore: BestScore?
        private var bestGroups: [Group]?
        private let searchWords: SearchWords
        let waitingExpiries: [Date]
        func nextWaitingExpiry(now: Date) -> Date? {
            waitingExpiries.first { $0 > now && $0.timeIntervalSince(now) <= Swarm.lifetime }
        }
        private let includesReportedTags: Bool
        static let empty = Index(groups: [], reportedTags: { _ in [] })

        /// Called once in SourceListModel's existing detached rebuild, never from a View body.
        /// Reuse IDs by full record before filtering/sorting, including across changed ranking order.
        /// `searchLabel` is the row's quality label for search ("Other" adds nothing). The search words are
        /// not built here: see `SearchWords`.
        init(groups: [CoreStreamSourceGroup], previous: Index? = nil,
             supplied: [CoreStreamSourceGroup]? = nil, addonOrder: [String] = [], includeReportedTags: Bool = true,
             reportedTags: (CoreStream) -> [String], searchLabel: @escaping @Sendable (CoreStream) -> String = { _ in "Other" },
             bestScore: BestScore? = nil) {
            self.bestScore = bestScore
            self.includesReportedTags = includeReportedTags
            let priorWords = previous?.searchWords.reusable() ?? [:]
            var keptWords: [UUID: SourceSearch.Document] = [:]
            var priorIDs: [RecordKey: [UUID]] = [:]
            var positions: [RecordKey: [Int]] = [:]
            for group in previous?.groups ?? [] {
                for row in group.rows {
                    let key = RecordKey(groupID: group.id, addon: row.addon, stream: row.stream)
                    priorIDs[key, default: []].append(row.id)
                    // Lazy tag/search preparation has the same rows but no provider response.
                    if supplied == nil { positions[key, default: []].append(row.addonIndex) }
                }
            }
            for group in supplied ?? [] {
                for (offset, stream) in group.streams.enumerated() {
                    let key = RecordKey(groupID: group.id, addon: group.addon, stream: stream)
                    positions[key, default: []].append(offset)
                }
            }
            let display = SourceQuickFilterPolicy.inAddonOrder(groups, order: addonOrder)
            var used: [RecordKey: Int] = [:]
            var expiries: Set<Date> = []
            self.groups = display.map { group in
                var latest: Date?
                let rows = group.streams.enumerated().map { offset, stream in
                    if let sample = stream.waitingObservedAt {
                        let expiry = sample.addingTimeInterval(Swarm.lifetime)
                        expiries.insert(expiry)
                        latest = max(latest ?? expiry, expiry)
                    }
                    let key = RecordKey(groupID: group.id, addon: group.addon, stream: stream)
                    let occurrence = used[key, default: 0]
                    used[key] = occurrence + 1
                    let previous = priorIDs[key] ?? []
                    let id = occurrence < previous.count ? previous[occurrence] : UUID()
                    // The same record keeps its identity, so it keeps its search words too.
                    if occurrence < previous.count, let words = priorWords[id] { keptWords[id] = words }
                    let reported = includeReportedTags ? reportedTags(stream) : []
                    let tags = Set(reported)
                    var ranges = Set(Range.allCases.filter { $0 != .unknown && tags.contains($0.rawValue) })
                    var codecs = Set(Codec.allCases.filter { $0 != .unknown && tags.contains($0.rawValue) })
                    if ranges.isEmpty { ranges.insert(.unknown) }
                    if codecs.isEmpty { codecs.insert(.unknown) }
                    let offsets = positions[key] ?? []
                    let index = occurrence < offsets.count ? offsets[occurrence] : offset
                    return Row(id: id,
                        addon: group.addon, groupID: group.id, stream: stream,
                        addonIndex: index, ranges: ranges, codecs: codecs,
                        video: includeReportedTags ? .report(stream, codecs: codecs) : nil,
                        cacheHash: stream.isUsenet ? nil : stream.infoHash?.lowercased(),
                        cacheURLs: stream.isUsenet ? stream.usenetURLs : [], tags: reported)
                }
                return Group(group: group, rows: rows, latestWaitingExpiry: latest)
            }
            waitingExpiries = expiries.sorted()
            self.searchWords = SearchWords(label: searchLabel, kept: keptWords)
        }

        /// Untouched and cache-only lists need exact rows, but no bulk tag parsing. Never
        /// interpret a missing scan as a reported Unknown or show unfiltered search results.
        fileprivate func needsPreparation(_ selection: Selection) -> Bool {
            !groups.isEmpty && ((!includesReportedTags && selection.requiresReportedTags)
                || (selection.search.isActive && !searchWords.isReady)
                || (wantsBest && bestScore != nil && bestGroups == nil))
        }

        /// A snapshot owns one word store, including for identical re-ranks of the same title.
        func matches(_ other: Index) -> Bool { searchWords === other.searchWords }

        private init(copying source: Index) {
            groups = source.groups
            bestScore = source.bestScore
            bestGroups = source.bestGroups
            waitingExpiries = source.waitingExpiries
            includesReportedTags = source.includesReportedTags
            searchWords = SearchWords(label: source.searchWords.label, kept: source.searchWords.reusable())
        }

        /// Called off-main on first use. Work on a fresh store so the visible list never waits
        /// for a scan under its lock. A search following a chip reuses that chip's parsed rows.
        func prepared(for selection: Selection, reportedTags: (CoreStream) -> [String]) -> Index? {
            guard !Task.isCancelled else { return nil }
            var ready = includesReportedTags || !selection.requiresReportedTags ? Index(copying: self) :
                Index(groups: groups.map(\.group), previous: self,
                      reportedTags: { Task.isCancelled ? [] : reportedTags($0) }, searchLabel: searchWords.label,
                      bestScore: bestScore)
            ready.wantsBest = wantsBest
            if wantsBest, ready.bestGroups == nil, let bestScore {
                // Keep the original projection for Add-on and tie-breaking in Size/Seeders.
                // Score once per admitted occurrence, never while rendering or opening Watch.
                var sorted: [Group] = []
                for group in ready.groups {
                    var scored: [(row: Row, score: Int)] = []
                    for row in group.rows {
                        guard !Task.isCancelled else { return nil }
                        scored.append((row, bestScore(group.group, row.stream)))
                    }
                    let rows = scored.sorted { $0.score > $1.score }.map(\.row)
                    sorted.append(.init(group: .init(id: group.id, addon: group.group.addon, streams: rows.map(\.stream)),
                                        rows: rows, latestWaitingExpiry: group.latestWaitingExpiry))
                }
                ready.bestGroups = sorted
            }
            guard !Task.isCancelled else { return nil }
            if selection.search.isActive { ready.prepareSearch() }
            return Task.isCancelled ? nil : ready
        }

        /// Builds every row's search words now. The rank rebuild calls it off the main actor while a search
        /// is typed, so the projection on the main actor only reads them.
        func prepareSearch() {
            _ = searchWords.documents(for: groups)
        }

        func project(_ selection: Selection, cachedHashes: Set<String>, cachedUsenetURLs: Set<String>,
                     now: Date = Date()) -> [Group] {
            let visible = wantsBest ? bestGroups ?? groups : groups
            guard selection.isActive else { return visible }
            guard includesReportedTags || !selection.requiresReportedTags else { return [] }
            let words = selection.search.isActive ? searchWords.documents(for: groups) : [:]
            return visible.compactMap { group in
                let rows = group.rows.filter { row in
                    let confirmed = row.cacheHash.map(cachedHashes.contains) == true
                        || row.cacheURLs.contains(where: cachedUsenetURLs.contains)
                    return (selection.comparison?.ids.contains(row.id) ?? true)
                        && (selection.device?.matches(row.video ?? .unknown) ?? true)
                        && (!selection.confirmedCacheOnly || confirmed)
                        && selection.swarm.admits(row.stream, confirmed: confirmed, now: now)
                        && (selection.range.map(row.ranges.contains) ?? true)
                        && (selection.codec.map(row.codecs.contains) ?? true)
                        && (!selection.search.isActive
                            || words[row.id].map { SourceSearch.matches(selection.search, $0) } == true)
                }
                guard !rows.isEmpty else { return nil }
                return Group(group: .init(id: group.group.id, addon: group.group.addon, streams: rows.map(\.stream)), rows: rows,
                             latestWaitingExpiry: group.latestWaitingExpiry)
            }
        }
    }
    /// Each row's search words, by row identity. The rank rebuild runs on every source that arrives, so it
    /// builds none while nobody searches: they are built once per list, the first time a search is typed (or
    /// by `prepareSearch` while one is typed), and never per keystroke. A rebuild takes over the words of
    /// every row it keeps, so a search typed while sources are still arriving builds only the new rows' words.
    /// Copies of an index share one box. The lock covers the first build, which the main actor and a
    /// detached rebuild reading this index as its previous one can reach at the same time.
    private final class SearchWords: @unchecked Sendable {
        private let lock = NSLock()
        let label: @Sendable (CoreStream) -> String
        var isReady: Bool { lock.withLock { complete } }
        private var words: [UUID: SourceSearch.Document]
        private var complete = false

        init(label: @escaping @Sendable (CoreStream) -> String, kept: [UUID: SourceSearch.Document]) {
            self.label = label
            self.words = kept
        }

        /// The words built or taken over so far, for the next rebuild to keep.
        func reusable() -> [UUID: SourceSearch.Document] {
            lock.withLock { words }
        }

        func documents(for groups: [Group]) -> [UUID: SourceSearch.Document] {
            lock.withLock {
                if !complete {
                    for group in groups {
                        for row in group.rows where words[row.id] == nil {
                            guard !Task.isCancelled else { return [:] }
                            words[row.id] = SourceSearch.document(addon: row.addon, stream: row.stream,
                                                                  qualityLabel: label(row.stream), tags: row.tags)
                        }
                    }
                    complete = true
                }
                return words
            }
        }
    }
    /// The actual model's display lifecycle, independent of ranking/registry availability. Cache
    /// validity can hide an active Confirmed facet, but never the unchanged All-source projection.
    struct Session: Sendable {
        private(set) var index = Index.empty
        private(set) var selection = Selection()
        var manualBest: Bool {
            get { index.wantsBest }
            set { index.wantsBest = newValue }
        }
        private(set) var awaitingRefresh = false
        var isPreparing: Bool { awaitingRefresh || index.needsPreparation(selection) }
        private(set) var groups: [Group] = []
        /// A reset (new title, profile or account scope) starts from `restoring`: the remembered chips when
        /// Remember filters is on, otherwise nothing. A search never survives a reset.
        mutating func install(_ index: Index, resetSelection: Bool, restoring: Selection = .init(),
                              cachedHashes: Set<String>, cachedUsenetURLs: Set<String>) {
            let requested = manualBest
            self.index = index
            manualBest = requested
            awaitingRefresh = false
            if resetSelection { selection = restoring.pills }
            refresh(cachedHashes: cachedHashes, cachedUsenetURLs: cachedUsenetURLs)
        }
        mutating func select(_ selection: Selection, cachedHashes: Set<String>, cachedUsenetURLs: Set<String>) {
            self.selection = selection
            refresh(cachedHashes: cachedHashes, cachedUsenetURLs: cachedUsenetURLs)
        }
        mutating func refresh(cachedHashes: Set<String>, cachedUsenetURLs: Set<String>) {
            guard !isPreparing else { groups = []; return }
            groups = index.project(selection, cachedHashes: cachedHashes, cachedUsenetURLs: cachedUsenetURLs)
        }
        /// A same-title Re-find preserves the query and reusable record IDs, but no
        /// previous row may return through a late scan or cache event.
        mutating func beginRefresh() {
            awaitingRefresh = true
            groups = []
        }
        /// A same-title gate closure invalidates the feed, while the visible sort control stays mounted.
        mutating func invalidate(preservingOrder: Bool = false) {
            let requested = preservingOrder && manualBest
            self = Session()
            manualBest = requested
        }
        func displayed(scopeIsCurrent: Bool, cacheIsCurrent: Bool) -> [Group] {
            guard scopeIsCurrent, !selection.confirmedCacheOnly || cacheIsCurrent else { return [] }
            return groups
        }
    }
}
