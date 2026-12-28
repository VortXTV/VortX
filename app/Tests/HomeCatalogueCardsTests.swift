import Foundation

enum HomeCatalogueCardsTests {
    typealias Layout = HomeCatalogueLayout
    private static let a = Layout.catalogue("a")
    private static let b = Layout.catalogue("b")
    private static let viewer = UUID()

    static func run() throws {
        try rowSettingsRoundTrip()
        ranking()
        priority()
        filteredRows()
        print("PASS Home catalogue cards • local choices, stable ranking, repeats, pagination, folders and filtered rows")
    }

    private static func rowSettingsRoundTrip() throws {
        let old = Data(#"{"folders":[],"members":{},"order":[],"pins":{},"visibility":{}}"#.utf8)
        let legacy = HomeCatalogueLayout.read(old)!
        precondition(legacy == .init())
        let saved = Data(#"{"folders":[],"members":{},"order":[],"pins":{},"visibility":{},"rowStyles":{"\#(a)":{"ranking":"latest","shape":"landscape"}},"suppressRepeats":true}"#.utf8)
        let restored = HomeCatalogueLayout.read(saved)!
        let object = try JSONSerialization.jsonObject(with: restored.encoded()) as! [String: Any]
        precondition(object["rowStyles"] != nil && object["suppressRepeats"] as? Bool == true,
                     "Home silently discarded this profile’s catalogue appearance")
        precondition(restored[style: a] == .init(ranking: .latest, shape: .landscape))
        let future = String(decoding: saved, as: UTF8.self).replacingOccurrences(of: "latest", with: "unknown")
        precondition(Layout.read(Data(future.utf8))?[style: a] == .init(shape: .landscape))
        var copy = restored
        copy[style: "r.invalid"] = .init(shape: .portrait)
        precondition((try? copy.encoded()) == nil)
        copy = restored
        copy.releaseSources = [a]
        precondition(copy.resetKeepingReleaseSources.releaseSources == [a])
        precondition(copy.resetKeepingReleaseSources[style: a] == .init())
        let publicRows = copy.rowPresentation(installed: ["a"], hidden: [], ranked: [])!
        precondition(!publicRows.hideRepeats && publicRows[style: a] == .init())
    }

    private static func item(_ id: String, _ extras: [String: Any] = [:], type: String = "movie") -> CoreMeta {
        var object: [String: Any] = ["id": id, "name": "Same title", "type": type]
        object.merge(extras, uniquingKeysWith: { _, new in new })
        return try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private static func row(_ key: String, _ items: [CoreMeta], type: String = "movie") -> CoreBoardRow {
        .init(pageGeneration: "page-\(key)", id: key, title: "Same name", type: type, items: items,
              engineIndex: key == "a" ? 9 : 17)
    }

    private static func ranking() {
        let rows = [row("a", [
            item("unknown"), item("new", ["released": "2025-01-03T18:00:00Z", "year": 1998]),
            item("old", ["releaseInfo": "1990–2001"]), item("equal", ["releaseDate": "2025-01-03"]),
            item("bad", ["released": "2025-02-29"]), item("year", ["year": 2025]),
            item("leap", ["release_date": "2024-02-29"]), item("open", ["releaseInfo": "2021-"]),
            item("fallback", ["released": "n/a", "releaseInfo": "2010"])
        ])]
        var layout = Layout()
        let cache = HomeCatalogueCardCache()
        func cards(_ id: UUID = viewer) -> HomeCatalogueCards {
            cache.cards(.init(board: rows, layout: layout, hidden: []), layout: layout, viewer: id)
        }
        precondition(cards().rows[a]?.map(\.id) == rows[0].items.map(\.id))
        layout[style: a].ranking = .latest
        let first = cards()
        let grid = HomeCatalogueGridOrder()
        precondition(grid.ranked(rows[0].items, by: .latest).map(\.id) == first.rows[a]?.map(\.id))
        precondition(grid.ranked(rows[0].items, by: .provider).first?.id == "unknown")
        precondition(grid.ranked([item("next")], by: .earliest).first?.id == "next")
        let mixed = [item("old", ["year": 1985]), item("live", ["scheduled": true, "year": 2027]),
                     item("special", type: "channel"), item("new", ["year": 2020])]
        precondition(grid.ranked(mixed, by: .latest).map(\.id) == ["new","live","special","old"])
        let local = [item("old", ["year": 1990]), item("local", ["year": 2018, "allowedRegions": ["GB"]])]
        precondition(grid.ranked(local, by: .latest, region: "GB").first?.id == "local")
        precondition(grid.ranked(local, by: .latest, region: "NZ").first?.id == "old")
        precondition(first.rows[a]?.map(\.id) == ["new","equal","year","leap","open","fallback","old","unknown","bad"])
        precondition(first === cards(), "unchanged draws must reuse the result")
        precondition(first !== cards(UUID()), "another viewer cannot reuse a projection")
        layout[style: a].ranking = .earliest
        precondition(cards().rows[a]?.map(\.id) == ["old","fallback","open","leap","year","new","equal","unknown","bad"])
        precondition(cards().pageControls.contains(a), "a sorted append may leave the same final poster on screen")
        precondition(rows[0].items.first?.id == "unknown" && rows[0].engineIndex == 9 && rows[0].pageGeneration == "page-a")
        precondition(!layout.customisesCatalogues)
        layout[style: a].shape = .landscape
        precondition(layout[style: a].shape.landscape(default: false))
        layout[style: a].shape = .portrait
        precondition(!layout[style: a].shape.landscape(default: true))
        layout[style: a] = .init()
        precondition(layout == .init() && layout[style: a].shape.landscape(default: true))
        precondition(!layout[style: a].shape.landscape(default: false))
    }

    private static func priority() {
        let cover = "https://art.invalid/movie.jpg"
        let first = row("a", [item("A", ["poster": cover]), item("B", ["restricted": true, "poster": cover]),
                              item("C", ["hidden": true]), item("D", ["available": false]),
                              item("E", ["behaviorHints": ["blocked": true]]),
                              item("F", ["allowedRegions": ["NZ"]]), item("G", ["background": cover])])
        let later = row("b", ["B","C","D","E","F","a","A"].map { item($0) })
        let tv = Layout.catalogue("tv")
        let rows = [row("live", [item("B")], type: "tv"), first, later,
                    row("tv", [item("A", type: "series")], type: "series")]
        var layout = Layout()
        let cache = HomeCatalogueCardCache()
        func cards(_ expanded: String? = nil, hidden: Set<String> = [],
                   board: [CoreBoardRow]? = nil, country: String = "GB") -> HomeCatalogueCards {
            cache.cards(.init(board: board ?? rows, layout: layout, hidden: hidden),
                        layout: layout, viewer: viewer, expanded: expanded, region: country)
        }
        precondition(cards().rows[b]?.count == 7 && cards().pageControls.isEmpty)
        layout.hideRepeats = true
        precondition(cards().rows[b]?.map(\.id) == ["B","C","D","E","F","a"])
        precondition(cards().rows[tv]?.map(\.id) == ["A"])
        precondition(cards().rows[Layout.catalogue("live")] == nil)
        precondition(cards().pageControls.contains(b))
        precondition(cards(country: "NZ").rows[b]?.contains { $0.id == "F" } == false)
        precondition(cards(hidden: ["a"]).rows[b]?.count == 7)
        precondition(cards(board: [later]).rows[b]?.count == 7)
        let allRepeated = cards(board: [first, row("b", [item("A")])])
        precondition(allRepeated.rows[b]?.isEmpty == true && allRepeated.pageControls.contains(b))
        layout.pins[b] = true
        precondition(cards().rows[b]?.count == 7 && cards().rows[a]?.contains { $0.id == "A" } == false)
        layout.pins[b] = nil
        let folder = layout.createFolder("Tonight")!
        layout.place(a, in: folder)
        precondition(cards().rows[b]?.count == 7 && cards().rows[a] == nil)
        precondition(cards().covers[folder]?.map(\.absoluteString) == [cover])
        precondition(cards(folder).rows[b]?.count == 6)
        layout.visibility[a] = false
        precondition(cards(folder).rows[b]?.count == 7 && cards(folder).covers.isEmpty)
        layout.visibility[a] = nil
        layout.visibility[folder] = false
        precondition(cards(folder).rows[b]?.count == 7 && cards(folder).covers.isEmpty)
        layout.visibility[folder] = nil
        let art = ["http://art.invalid/1.jpg","https://user@art.invalid/2.jpg","https://art.invalid/3.jpg?token=a",
                   "https://art.invalid/4.jpg","https://art.invalid/5.jpg","https://art.invalid/6.jpg","https://art.invalid/7.jpg"]
        let samples = art.enumerated().map { item("sample\($0.offset)", ["poster": $0.element]) }
        precondition(cards(board: [row("a", samples)]).covers[folder]?.map(\.absoluteString) == Array(art[3...5]))
        let rejected = [item("event", ["scheduled": true, "poster": cover]),
                        item("bad", ["isScheduled": "unknown", "poster": cover]),
                        item("live", ["is_live": true, "poster": cover]),
                        item("link", ["links": [["category": "restricted", "name": "true"]], "poster": cover]),
                        item("region", ["links": [["category": "blockedRegions", "name": "GB"]], "poster": cover]),
                        item("still", ["poster": "https://art.invalid/stills/scene.jpg"]),
                        item("mark", ["poster": cover, "logo": cover]),
                        item("scene", ["poster": cover, "background": cover]),
                        item("wide", ["posterShape": "landscape", "poster": cover]),
                        item("ep", ["poster": "https://art.invalid/episode/3.jpg"])]
        let laterCards = ["event", "bad", "live", "link", "region"].map { item($0) }
        let denied = cards(folder, board: [row("a", rejected), row("b", laterCards)])
        precondition(denied.covers.isEmpty && denied.rows[b]?.count == 5, "live titles and episode stills cannot be reused")
        for flag: [String: Any] in [
            ["ageRestricted": true], ["is_age_restricted": true], ["behaviorHints": ["isAgeRestricted": true]],
            ["links": [["category": "ageRestricted", "name": "true"]]], ["ageRating": "NC-17"],
            ["behaviorHints": ["contentRating": "NC-17"]], ["links": [["category": "mpaa", "name": "NC-17"]]]
        ] {
            let withheld = item("same", flag.merging(["poster": cover]) { first, _ in first })
            let samples = [row("a", [withheld]), row("b", [item("same")])]
            let open = cards(folder, board: samples)
            precondition(open.rows[b]?.count == 1 && open.covers.isEmpty && cards(board: samples).covers.isEmpty)
        }
        let routes = cards(folder, board: [row("a", [item("title:é")]), row("b", [item("title:e\u{301}")])])
        precondition(routes.rows[b]?.count == 1, "provider IDs use exact bytes")
        let mixed = cards(folder, board: [row("a", [item("mixed", type: "series")]),
                                          row("b", [item("mixed"), item("mixed", type: "series")])])
        precondition(mixed.rows[b]?.map(\.type) == ["movie"])
        let reset = layout.resetKeepingReleaseSources
        precondition(!reset.hideRepeats && reset[style: a] == .init())
    }

    private static func filteredRows() {
        var layout = Layout()
        layout.hideRepeats = true
        layout.setGenre(.init(value: "Drama", source: Layout.catalogue("source")), for: a)
        let visible = HomeCataloguePresentation(board: [row("a", [item("private")]),
            row("b", [item("0"),item("1"),item("12"),item("private")])], layout: layout, hidden: [])
        let cache = HomeCatalogueCardCache()
        let items = (0...12).map { item(String($0), ["year": 2000 + $0]) }
        precondition(cache.cards(visible, layout: layout, viewer: viewer).rows[b]?.count == 4)
        let shown = cache.cards(visible, layout: layout, viewer: viewer, filtered: [a: items])
        precondition(shown.rows[b]?.map(\.id) == ["12","private"])
        layout[style: a].ranking = .latest
        let ranked = cache.cards(visible, layout: layout, viewer: viewer, filtered: [a: items])
        precondition(ranked.rows[b]?.map(\.id) == ["0","private"] && ranked.rows[a]?.first?.id == "12")
        let page = NSObject(), replacement = NSObject()
        func protected(_ source: [CoreMeta], _ result: NSObject, profile: String = "first") -> HomeCatalogueCards {
            cache.cards(visible, layout: layout, viewer: viewer, profile: profile, filtered: [a: source.filter { _ in true }],
                        origins: [a: ObjectIdentifier(result)])
        }
        let copied = protected(items, page)
        precondition(copied === protected(items, page), "privacy checks may return a new buffer for the same admitted titles")
        precondition(copied !== protected(items, page, profile: "second"))
        let beforeSwap = protected(items, page)
        precondition(beforeSwap !== protected(items, replacement))
        let shortened = protected(Array(items.dropLast()), page)
        precondition(shortened !== protected(Array(items.dropFirst()), page), "same-size admission change was ignored")
        let raw = #"{"history":[{"metaId":"12","type":"movie","name":"Same title","watched":true,"updatedAt":4}],"continueWatching":[]}"#
        let history = HomeWatchHistory.read(try! JSONDecoder().decode(VortxJSON.self, from: Data(raw.utf8)),
                                            options: .init(visibility: .hide), now: 8)
        let watched = cache.cards(visible, layout: layout, viewer: viewer, history: history, filtered: [a: items])
        precondition(watched.rows[b]?.map(\.id) == ["private"] && watched.rows[a]?.first?.id == "11")
        precondition(cache.cards(visible, layout: layout, viewer: viewer).rows[b]?.count == 4)
    }
}
