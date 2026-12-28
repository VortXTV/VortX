import Foundation

/// A display-only cross-reference. Provider IDs stay in the current detail page.
enum EpisodeLinks {
    enum Order: String, CaseIterable, Codable, Sendable { case aired, dvd, absolute }
    enum Side: Hashable, Sendable { case provider, alternate }

    struct Number: Hashable, Comparable, Codable, Sendable {
        let season: Int?
        let episode: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.season ?? -1, lhs.episode) < (rhs.season ?? -1, rhs.episode)
        }

        func valid(absolute: Bool) -> Bool {
            (1...999_999).contains(episode) && (absolute ? season == nil : (0...9999).contains(season ?? -1))
        }
    }

    struct Record: Equatable, Sendable {
        let number: Number
        let id: String
        let available: Bool
    }

    struct Catalogue: Sendable {
        let series: String
        let source: String
        let title: String
        let provider: [Record]
        private let alternates: [Order: [Record]]
        private let versions: [Order: String]
        private let providerByNumber: [Number: Record]
        private let alternateByNumber: [Order: [Number: Record]]
        private let providerIDs: [String: Record]
        private let alternateIDs: [Order: [String: Record]]

        /// Use only a fresh response from the preferred installation for the actual selected title.
        /// A retained picture, a different site's inventory or a repeated installation is not proof.
        static func current(_ details: CoreMetaDetails, title: String) -> (base: String, meta: CoreMetaItem)? {
            guard let meta = details.advisoryMetadata, meta.type == "series", meta.permitsAirInventory,
                  meta.id.utf8.elementsEqual(title.utf8), !title.isEmpty, title.utf8.count <= 512,
                  let base = details.selectedEpisodeProvider, !base.isEmpty, base.utf8.count <= 8192,
                  base.trimmingCharacters(in: .whitespacesAndNewlines) == base,
                  base.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
            let key = ProfileAddonPreferencesPolicy.identity(base)
            guard !key.isEmpty, details.metaItems.filter({
                ProfileAddonPreferencesPolicy.identity($0.request.base) == key
            }).count == 1 else { return nil }
            return (base, meta)
        }

        init?(details: CoreMetaDetails, title: String, now: Date = Date()) {
            guard let (base, item) = Self.current(details, title: title),
                  let videos = item.videos, (1...10_000).contains(videos.count) else { return nil }
            self.title = title
            series = ReleaseAgenda.digest(["series", title])
            source = ReleaseAgenda.digest([base])
            var primary = [Record](), byNumber = [Number: Record](), ids = [String: Record]()
            var evidence = [source, series, item.behaviorHints?.defaultVideoId ?? ""]
            var inline = [Order: [Record]]()
            var invalid = Set<Order>()
            for video in videos {
                guard !Task.isCancelled, let season = video.season, let episode = video.episode else { return nil }
                let n = Number(season: season, episode: episode)
                guard n.valid(absolute: false), ids[video.id] == nil, byNumber[n] == nil,
                      Self.validIdentity(video, number: n, title: title) else { return nil }
                let record = Record(number: n, id: video.id, available: Self.admits(video, title: title, now: now))
                primary.append(record)
                byNumber[n] = record
                ids[video.id] = record
                evidence += Self.fields(record, released: video.released)
                guard let numbers = video.alternateNumbers else { invalid.formUnion(Order.allCases); continue }
                for order in Order.allCases {
                    let slot = Self.alternate(numbers, order: order)
                    guard slot.season != nil || slot.episode != nil else { continue }
                    let other = Number(season: slot.season, episode: slot.episode ?? -1)
                    guard other.valid(absolute: order == .absolute) else { invalid.insert(order); continue }
                    inline[order, default: []].append(.init(number: other, id: video.id, available: record.available))
                }
            }
            provider = primary.sorted { $0.number < $1.number }
            if let hint = item.behaviorHints?.defaultVideoId,
               !hint.utf8.elementsEqual(title.utf8), ids[hint] == nil { invalid.formUnion(Order.allCases) }
            providerIDs = ids
            providerByNumber = byNumber
            let inventory = ReleaseAgenda.digest(evidence)
            var orders = [Order: [Record]](), stamps = [Order: String]()
            var indexes = [Order: [Number: Record]](), owners = [Order: [String: Record]]()
            let declarations = item.episodeOrders ?? []
            if item.episodeOrders == nil || declarations.contains(where: { Order(rawValue: $0.order) == nil }) {
                invalid.formUnion(Order.allCases)
            }
            for order in Order.allCases where !invalid.contains(order) {
                guard !Task.isCancelled else { return nil }
                let matching = declarations.filter { $0.order == order.rawValue }
                var rows = inline[order] ?? []
                // Do not choose a winner between two declarations of the same order.
                guard matching.count <= 1, matching.isEmpty || rows.isEmpty else { continue }
                var proof = [inventory, order.rawValue, matching.isEmpty ? "inline" : "inventory"]
                if let group = matching.first {
                    guard group.seriesID.utf8.elementsEqual(title.utf8) else { continue }
                    for video in group.videos {
                        guard !Task.isCancelled, let numbers = video.alternateNumbers else { invalid.insert(order); break }
                        let isAbsolute = order == .absolute
                        let n = Number(season: video.season, episode: (isAbsolute ? numbers["absoluteNumber"] : video.episode) ?? -1)
                        let declared = Self.alternate(numbers, order: order)
                        guard n.valid(absolute: isAbsolute), !isAbsolute || video.episode == nil,
                              declared.season == nil || declared.season == n.season,
                              declared.episode == nil || declared.episode == n.episode,
                              ids[video.id]?.id.utf8.elementsEqual(video.id.utf8) ??
                                  Self.validIdentity(video, number: n, title: title) else {
                            invalid.insert(order)
                            break
                        }
                        let record = Record(number: n, id: video.id, available: Self.admits(video, title: title, now: now))
                        rows.append(record)
                        proof += Self.fields(record, released: video.released)
                    }
                } else {
                    for row in rows { proof += Self.fields(row, released: nil) }
                }
                let numbers = Dictionary(rows.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
                let unique = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                guard !rows.isEmpty, !invalid.contains(order), numbers.count == rows.count, unique.count == rows.count else { continue }
                orders[order] = rows.sorted { $0.number < $1.number }
                stamps[order] = ReleaseAgenda.digest(proof)
                indexes[order] = numbers
                owners[order] = unique
            }
            alternates = orders
            versions = stamps
            alternateByNumber = indexes
            alternateIDs = owners
        }

        private static func alternate(_ numbers: [String: Int], order: Order) -> (season: Int?, episode: Int?) {
            switch order {
            case .aired: (numbers["airedSeason"], numbers["airedEpisode"])
            case .dvd: (numbers["dvdSeason"], numbers["dvdEpisode"])
            case .absolute: (nil, numbers["absoluteNumber"])
            }
        }

        private static func fields(_ record: Record, released: String?) -> [String] {
            [record.id, String(record.number.season ?? -1), String(record.number.episode),
             released ?? "", record.available ? "1" : "0"]
        }

        private static func admits(_ video: CoreVideo, title: String, now: Date) -> Bool {
            video.permitsAirInventory && !video.indicatesLive && !video.shuffleVeto &&
                (video.season == 0 ? video.advisoryScope : video.labelScope).allows(title) &&
                ReleaseAgenda.episodeHasAired(video.released, now: now)
        }

        private static func validIdentity(_ video: CoreVideo, number: Number, title: String) -> Bool {
            let id = video.id
            guard id.utf8.count <= 512, !id.contains("://"), !id.contains("?"),
                  !id.contains(":") || id.hasPrefix(title + ":") else { return false }
            if number.season == nil, id.hasPrefix(title + ":") {
                return id == title + ":" + String(number.episode)
            }
            return EpisodeChart.Coordinate(season: number.season ?? 0, episode: number.episode).accepts(id, title: title)
        }

        func rows(_ order: Order) -> [Record] { alternates[order] ?? [] }

        /// A shared ID can explain a discrepancy before a viewer makes a choice.
        /// It never creates a link or selects a record on the viewer's behalf.
        func declared(_ order: Order, side: Side, number: Number) -> Number? {
            let row = side == .provider ? providerByNumber[number] : alternateByNumber[order]?[number]
            guard let row, row.available else { return nil }
            let other = side == .provider ? alternateIDs[order]?[row.id] : providerIDs[row.id]
            return other?.available == true ? other?.number : nil
        }

        func link(_ order: Order, provider left: [Number], alternate right: [Number]) -> Link? {
            guard let version = versions[order], Link.valid(left, right, order: order) else { return nil }
            for number in left {
                guard let row = providerByNumber[number], row.available else { return nil }
                if alternateIDs[order]?[row.id] != nil {
                    guard left.count == 1, right.count == 1, alternateByNumber[order]?[right[0]]?.id == row.id else { return nil }
                }
            }
            for number in right {
                guard let row = alternateByNumber[order]?[number], row.available else { return nil }
                if providerIDs[row.id] != nil {
                    guard left.count == 1, right.count == 1, providerByNumber[left[0]]?.id == row.id else { return nil }
                }
            }
            return Link(series: series, source: source, version: version, order: order,
                        provider: left.sorted(), alternate: right.sorted())
        }

        fileprivate func target(_ number: Number) -> EpisodeChart.Target? {
            guard let row = providerByNumber[number], row.available, let season = number.season else { return nil }
            return .init(title: title, videoID: row.id, season: season, episode: number.episode)
        }
    }

    struct Link: Hashable, Codable, Sendable {
        let series: String
        let source: String
        let version: String
        let order: Order
        let provider: [Number]
        let alternate: [Number]

        fileprivate static func valid(_ left: [Number], _ right: [Number], order: Order) -> Bool {
            (1...64).contains(left.count) && (1...64).contains(right.count) && (left.count == 1 || right.count == 1)
                && Set(left).count == left.count && Set(right).count == right.count
                && left.allSatisfy { $0.valid(absolute: false) }
                && right.allSatisfy { $0.valid(absolute: order == .absolute) }
        }

        func current(in catalog: Catalogue) -> Bool {
            self == catalog.link(order, provider: provider, alternate: alternate)
        }

        func numbers(_ side: Side) -> [Number] { side == .provider ? provider : alternate }
    }

    /// A bounded, per-viewer document. Losing a catalogue must not erase a viewer's labels.
    struct Book: Codable, Equatable, Sendable {
        private var links: [Link] = []
        var isEmpty: Bool { links.isEmpty }

        static func read(_ data: Data?) -> Self? {
            guard let data else { return Self() }
            guard data.count <= 900_000, let book = try? JSONDecoder().decode(Self.self, from: data),
                  book.links.count <= 2048 else { return nil }
            var endpoints = Set<Endpoint>()
            for link in book.links {
                guard [link.series, link.source, link.version].allSatisfy({
                    $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
                }), Link.valid(link.provider, link.alternate, order: link.order),
                      link.provider == link.provider.sorted(), link.alternate == link.alternate.sorted() else { return nil }
                for side in [Side.provider, .alternate] {
                    for number in link.numbers(side) {
                        guard endpoints.insert(.init(series: link.series, order: link.order, side: side, number: number)).inserted else {
                            return nil
                        }
                    }
                }
            }
            return book
        }

        private struct Endpoint: Hashable {
            let series: String
            let order: Order
            let side: Side
            let number: Number
        }

        func links(for catalog: Catalogue) -> [Link] { links.filter { $0.series == catalog.series } }

        func labels(in catalog: Catalogue) -> [String: [Order: [Number]]] {
            var result = [String: [Order: [Number]]]()
            for link in links(for: catalog) where link.current(in: catalog) {
                for number in link.provider {
                    if let row = catalog.target(number) {
                        result[row.videoID, default: [:]][link.order] = link.alternate
                    }
                }
            }
            return result
        }

        func match(_ order: Order, side: Side, number: Number, in catalog: Catalogue) -> Link? {
            links.first { $0.series == catalog.series && $0.order == order && $0.numbers(side).contains(number) && $0.current(in: catalog) }
        }

        func target(_ link: Link, number: Number, in catalog: Catalogue) -> EpisodeChart.Target? {
            guard links.contains(link), link.current(in: catalog), link.provider.contains(number) else { return nil }
            return catalog.target(number)
        }

        func canInsert(_ link: Link, in catalog: Catalogue) -> Bool {
            guard links.count < 2048, link.current(in: catalog) else { return false }
            return !links.contains { old in
                old.series == link.series && old.order == link.order &&
                    (!Set(old.provider).isDisjoint(with: link.provider) || !Set(old.alternate).isDisjoint(with: link.alternate))
            }
        }

        mutating func insert(_ link: Link, in catalog: Catalogue) -> Bool {
            guard canInsert(link, in: catalog) else { return false }
            links.append(link)
            return true
        }

        mutating func remove(_ link: Link) -> Bool {
            guard let index = links.firstIndex(of: link) else { return false }
            links.remove(at: index)
            return true
        }

        mutating func reset(series: String) { links.removeAll { $0.series == series } }
    }
}

extension EpisodeLinks {
    /// Independent cursors keep a split across seasons visible while choosing its other end.
    /// They never borrow the player's current episode or replace its ordering.
    struct Review {
        let catalog: Catalogue
        private(set) var order: Order
        private(set) var side = Side.provider
        private(set) var editing = false
        private var positions = [Side: Int]()
        private var checked = [Side: Set<Number>]()

        init(_ catalog: Catalogue, season: Int) {
            self.catalog = catalog
            order = Order.allCases.first { !catalog.rows($0).isEmpty } ?? .aired
            positions[.provider] = catalog.provider.firstIndex { $0.number.season == season } ?? 0
        }

        var rows: [Record] { side == .provider ? catalog.provider : catalog.rows(order) }
        var position: Int { positions[side] ?? 0 }
        var highlighted: Record? { rows.indices.contains(position) ? rows[position] : nil }
        var hasEvidence: Bool { !catalog.rows(order).isEmpty }
        var page: Range<Int> {
            let first = position / 8 * 8
            return first..<min(first + 8, rows.count)
        }
        var proposal: Link? {
            guard editing else { return nil }
            return catalog.link(order, provider: choices(.provider), alternate: choices(.alternate))
        }

        func choices(_ side: Side) -> [Number] { checked[side]?.sorted() ?? [] }

        mutating func select(_ kind: Order) {
            guard !editing, !catalog.rows(kind).isEmpty else { return }
            order = kind
            positions[.alternate] = 0
        }

        mutating func browse(_ side: Side) {
            if side == .provider || hasEvidence { self.side = side }
        }

        mutating func locate(_ index: Int) {
            guard rows.indices.contains(index) else { return }
            positions[side] = index
        }

        mutating func move(_ delta: Int) {
            guard delta == -1 || delta == 1 else { return }
            locate(position + delta)
        }

        mutating func start() {
            guard hasEvidence else { return }
            checked = [:]
            editing = true
        }

        mutating func toggle(_ number: Number) {
            guard editing, let index = rows.firstIndex(where: { $0.number == number }), rows[index].available else { return }
            locate(index)
            if checked[side]?.remove(number) == nil, (checked[side]?.count ?? 0) < 64 {
                checked[side, default: []].insert(number)
            }
        }

        mutating func cancel() {
            checked = [:]
            editing = false
        }
    }
}
