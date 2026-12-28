import Foundation

/// See All shares the rail's ranking, while keeping every title in the selected source.
final class HomeCatalogueGridOrder {
    private var source = [CoreMeta]()
    private var ranking = HomeCatalogueLayout.RowStyle.Ranking.provider
    private var region = ""
    private var sorted = [CoreMeta]()

    func ranked(_ items: [CoreMeta], by choice: HomeCatalogueLayout.RowStyle.Ranking,
                region: String = "") -> [CoreMeta] {
        guard choice != .provider else { return items }
        if choice != ranking || region != self.region || !items.sharesPage(with: source) {
            source = items
            ranking = choice
            self.region = region
            sorted = HomeCatalogueCards.ranked(items, by: choice, region: region)
        }
        return sorted
    }
}

private extension Array where Element == CoreMeta {
    func sharesPage(with previous: Self) -> Bool {
        guard count == previous.count else { return false }
        return withUnsafeBufferPointer { current in
            previous.withUnsafeBufferPointer { current.baseAddress == $0.baseAddress }
        }
    }
}

/// Retain one immutable board snapshot per mounted Home. Swift arrays share storage until
/// a write, so comparing two live buffers detects even a same-size page replacement. No
/// pointer escapes, and rebuilding the view for a focus change never sorts titles again.
final class HomeCatalogueCardCache {
    private var last: (Input, HomeCatalogueCards)?

    private struct Input: Equatable {
        let viewer: UUID?
        let profile: String?
        let layout: HomeCatalogueLayout
        let expanded: String?
        let groups: [HomeCatalogueLayout.Group]
        let rows: [String: CoreBoardRow]
        let filtered: [String: [CoreMeta]]
        let origins: [String: ObjectIdentifier]
        let exclusions: Set<HomeWatchKey>
        let region: String

        static func == (lhs: Self, rhs: Self) -> Bool {
            guard lhs.viewer == rhs.viewer, lhs.profile == rhs.profile, lhs.origins == rhs.origins,
                  lhs.layout == rhs.layout, lhs.expanded == rhs.expanded,
                  lhs.groups == rhs.groups, lhs.exclusions == rhs.exclusions, lhs.region == rhs.region,
                  lhs.rows.count == rhs.rows.count, lhs.filtered.count == rhs.filtered.count else { return false }
            return lhs.rows.allSatisfy { id, row in
                row.type == rhs.rows[id]?.type && rhs.rows[id]?.items.sharesPage(with: row.items) == true
            } && lhs.filtered.allSatisfy { id, items in
                guard let previous = rhs.filtered[id] else { return false }
                if items.sharesPage(with: previous) { return true }
                // A genre visit appends immutable, unique items. A privacy check may
                // return a fresh array even when this visit admitted exactly the same IDs.
                return lhs.origins[id] != nil && items.elementsEqual(previous) {
                    $0.type == $1.type && $0.id.utf8.elementsEqual($1.id.utf8)
                }
            }
        }
    }

    func cards(_ board: HomeCataloguePresentation, layout: HomeCatalogueLayout, viewer: UUID?,
               profile: String? = nil, expanded: String? = nil, history: HomeWatchHistory = .init(),
               filtered: [String: [CoreMeta]] = [:], origins: [String: ObjectIdentifier] = [:],
               region: String = "") -> HomeCatalogueCards {
        let input = Input(viewer: viewer, profile: profile, layout: layout, expanded: expanded, groups: board.groups,
                          rows: board.rows, filtered: filtered, origins: origins,
                          exclusions: history.releaseExclusions, region: region)
        if let last, last.0 == input { return last.1 }
        let result = HomeCatalogueCards(board, layout: layout, expanded: expanded, history: history,
                                        filtered: filtered, region: region)
        last = (input, result)
        return result
    }
}

/// Only already admitted movie and series pages participate. Keep the board, transport
/// generations, release sources and detail IDs untouched, including on a duplicate-only page.
final class HomeCatalogueCards {
    private(set) var rows: [String: [CoreMeta]] = [:]
    private(set) var pageControls = Set<String>()
    private(set) var covers: [String: [URL]] = [:]
    #if os(macOS)
    private(set) var keyboardIDs: [String: [String]] = [:]
    #endif

    fileprivate init(_ board: HomeCataloguePresentation, layout: HomeCatalogueLayout, expanded: String?,
                     history: HomeWatchHistory, filtered: [String: [CoreMeta]], region: String) {
        struct Route: Hashable {
            let type: String
            let id: Data
            init(_ item: CoreMeta) { type = item.type; id = Data(item.id.utf8) }
        }
        var claimed = Set<Route>()
        for group in board.groups where layout.visible(group.id) {
            let folder = board.folders[group.id] != nil
            let open = !folder || group.id == expanded
            var art: [URL] = []
            for id in folder ? group.children : [group.id] where layout.visible(id) {
                if !open && art.count == 3 { break }
                let genre = board.genres[id] != nil
                let source = genre ? filtered[id] : board.rows[id]?.items
                let type = genre ? source?.first?.type : board.rows[id]?.type
                guard let source, type == "movie" || type == "series" else { continue }
                let visible = history.visible(source)
                var cards = visible
                if open {
                    let ranking = layout[style: id].ranking
                    cards = Self.ranked(visible, by: ranking, region: region)
                    if layout.hideRepeats {
                        var slots = 0
                        cards = cards.filter { item in
                            let eligible = Self.eligible(item, region: region)
                            if eligible && claimed.contains(Route(item)) { return false }
                            // A filtered rail shows only twelve cards. Loading its full grid
                            // does not give the rest of that page priority over later rails.
                            if eligible && (!genre || slots < 12) { claimed.insert(Route(item)) }
                            slots += 1
                            return true
                        }
                    }
                    rows[id] = cards
                    #if os(macOS)
                    if !genre { keyboardIDs[id] = cards.map(\.id) }
                    #endif
                    if !genre, !source.isEmpty,
                       ranking != .provider || source.last?.catalogIdentity != cards.last?.catalogIdentity {
                        pageControls.insert(id)
                    }
                }
                // Never borrow genre artwork, episode stills, backgrounds or unfiltered
                // titles behind a genre. A closed folder can only use resident posters.
                if folder && !genre && art.count < 3 {
                    for item in cards {
                        guard let cover = Self.cover(item), !art.contains(cover),
                              Self.eligible(item, region: region) else { continue }
                        art.append(cover)
                        if art.count == 3 { break }
                    }
                }
            }
            if !art.isEmpty { covers[group.id] = art }
        }
    }

    private static func cover(_ item: CoreMeta) -> URL? {
        guard item.posterShape == nil || item.posterShape == "poster",
              let raw = item.poster, raw != item.background, raw != item.logo,
              raw.utf8.count <= 2048, let url = URL(string: raw),
              url.scheme?.lowercased() == "https", url.host?.isEmpty == false,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              !url.path.lowercased().split(separator: "/").contains(where: {
                  ["episode", "episodes", "still", "stills", "thumbnail", "thumbnails", "backdrop", "fanart"].contains($0)
              }) else { return nil }
        return url
    }

    /// Ambiguous or denied previews cannot represent another catalogue's card or decorate
    /// a folder. The original source remains responsible for its own access and display.
    private static func eligible(_ item: CoreMeta, region: String) -> Bool {
        let hints = item.behaviorHints
        guard item.type == "movie" || item.type == "series", !item.indicatesLive, !item.excludesTitleSearch,
              !item.id.isEmpty, !item.name.isEmpty, hints?.excludesGroupPicks != true,
              item.hasScheduledVideos == nil || item.hasScheduledVideos?.value == false else { return false }
        let ratings = [item.previewCertification, item.previewAgeRating, item.previewContentRating, item.previewMPAA,
                       item.previewMPAARating, item.previewRated, item.previewMaturityRating, item.previewMaturity,
                       item.previewParentalRating].compactMap { $0 } + (hints?.certificates ?? [])
        guard ratings.allSatisfy({ $0.value.map(CoreLink.eligibleCertificate) == true }) else { return false }
        let denied = [item.previewAdult, item.previewIsAdult, item.previewNSFW, item.previewIsNSFW,
                      item.previewSensitive, item.previewIsSensitive, item.previewHidden, item.previewIsHidden,
                      item.previewDismissed, item.previewNotInterested, item.previewHiddenRecommendations,
                      item.previewRestricted, item.previewIsRestricted, item.previewBlocked, item.previewPrivate,
                      item.previewIsPrivate, item.previewGeoBlocked, item.previewRegionBlocked, item.previewLive,
                      item.previewIsLive, item.snakeLiveFlag, item.previewScheduled, item.previewIsScheduled,
                      item.previewSnakeIsScheduled, item.previewSnakeSchedule]
        let grants = [item.previewVisible, item.previewAvailable, item.previewAvailableInRegion,
                      item.previewRegionAvailable, item.canPlay, item.allowPlayback]
        guard denied.allSatisfy({ $0 == nil || $0?.value == false }),
              grants.allSatisfy({ $0 == nil || $0?.value == true }) else { return false }
        func permits(_ codes: [String]?, allowed: Bool) -> Bool {
            guard region.utf8.count == 2, let codes, codes.count <= 256,
                  codes.allSatisfy({ $0.utf8.count == 2 && $0.uppercased().utf8.allSatisfy { (65...90).contains($0) } })
            else { return false }
            return codes.contains { $0.uppercased() == region } == allowed
        }
        guard (item.links?.count ?? 0) <= 64 else { return false }
        for link in item.links ?? [] {
            guard link.category.utf8.count <= 64 else { return false }
            let category = link.category.lowercased().filter(\.isLetter)
            switch category {
            case "agerating", "certification", "contentrating", "mpaa", "mpaarating", "rated",
                 "maturityrating", "maturity", "parentalrating":
                guard CoreLink.eligibleCertificate(link.name) else { return false }
            case "agerestricted", "isagerestricted", "adult", "isadult", "sensitive", "issensitive", "nsfw", "isnsfw", "hidden", "ishidden",
                 "dismissed", "notinterested", "regionblocked", "live", "islive", "hasscheduledvideos",
                 "private", "isprivate", "restricted", "isrestricted", "blocked", "scheduled", "isscheduled",
                 "geoblocked", "hiddenfromrecommendations":
                guard link.name.utf8.count <= 5, link.name.lowercased() == "false" else { return false }
            case "availableinregion", "regionavailable", "available", "visible", "canplay", "allowplayback":
                guard link.name.utf8.count <= 4, link.name.lowercased() == "true" else { return false }
            case "allowedregions", "availableregions", "blockedregions":
                guard link.name.utf8.count <= 1024 else { return false }
                let codes = link.name.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
                guard permits(codes, allowed: category != "blockedregions") else { return false }
            default: break
            }
        }
        return [item.previewAllowedRegions, item.previewAvailableRegions, hints?.allowedRegions,
                hints?.availableRegions].allSatisfy { $0 == nil || permits($0?.value, allowed: true) }
            && [item.previewBlockedRegions, hints?.blockedRegions].allSatisfy { $0 == nil || permits($0?.value, allowed: false) }
    }

    static func ranked(_ items: [CoreMeta], by ranking: HomeCatalogueLayout.RowStyle.Ranking,
                       region: String = "") -> [CoreMeta] {
        guard ranking != .provider, items.count > 1 else { return items }
        let slots = items.indices.filter { eligible(items[$0], region: region) }
        let dates = slots.map { releaseDay(items[$0]) }
        let order = dates.indices.sorted { left, right in
            switch (dates[left], dates[right]) {
            case let (a?, b?) where a != b: return ranking == .latest ? a > b : a < b
            case (_?, nil): return true
            case (nil, _?): return false
            default: return left < right
            }
        }
        var result = items
        for (destination, index) in zip(slots, order) { result[destination] = items[slots[index]] }
        return result
    }

    /// Use the calendar day printed by the catalogue. Equal dates keep provider order,
    /// and a bare year or series range sorts at the beginning of its first year.
    private static func releaseDay(_ item: CoreMeta) -> Int? {
        for raw in [item.released?.value, item.releaseDate?.value, item.previewReleaseDate?.value,
                    item.previewFirstAirDate?.value, item.releaseInfo].compactMap({ $0 }) {
            guard (10...35).contains(raw.utf8.count),
                  raw.utf8.count == 10 || HomeReleases.timestamp(raw) != nil else { continue }
            let date = Array(raw.utf8.prefix(10))
            guard date[4] == 45, date[7] == 45 else { continue }
            var day = 0
            for index in date.indices where index != 4 && index != 7 {
                guard (48...57).contains(date[index]) else { day = 0; break }
                day = day * 10 + Int(date[index] - 48)
            }
            let y = day / 10000, m = day / 100 % 100
            guard y > 0, (1...12).contains(m) else { continue }
            let leap = y % 4 == 0 && (y % 100 != 0 || y % 400 == 0)
            let days = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            if (1...days[m - 1]).contains(day % 100) { return day }
        }
        for raw in [item.previewReleaseYear?.value, item.previewYear?.value, item.releaseInfo].compactMap({ $0 }) {
            guard raw.utf8.count <= 32,
                  raw.range(of: #"\A[0-9]{4}(?:\s*[-–—]\s*(?:[0-9]{4})?)?\z"#, options: .regularExpression) != nil,
                  let year = Int(raw.prefix(4)), year > 0 else { continue }
            return year * 10000 + 101
        }
        return nil
    }
}
