import Foundation

@main enum HomeWatchingTests {
    struct Card: HomeWatchCard, Equatable {
        let type: String
        let id: String
        let caption: String
        init(_ type: String, _ id: String, _ caption: String = "") {
            self.type = type
            self.id = id
            self.caption = caption
        }
    }

    static func main() async throws {
        try preferences()
        await HomeWatchingOwnerTests.run()
        try HomeWatchingRaceTests.run()
        split()
        projection()
        overlappingProgress()
        malformedCompletion()
        try await scaleAndCancel()
        print("PASS Home watching • local layout, typed history, recency, split, paging, cancellation")
    }

    static func preferences() throws {
        let old = Data(#"{"folders":[],"members":{},"order":[],"pins":{},"visibility":{}}"#.utf8)
        var layout = HomeCatalogueLayout.read(old)!
        precondition(layout.watching == .init() && !layout.watching.requiresHistory)
        let future = Data(#"{"folders":[],"members":{},"order":[],"pins":{},"visibility":{},"homeWatching":{"visibility":"future","split":true}}"#.utf8)
        let recovered = HomeCatalogueLayout.read(future)
        precondition(recovered?.watching == .init(split: true), "unknown watch options erased the rest of the layout")
        let user = UUID()
        let a = HomeCatalogueLayout.storageKey(account: "alpha", profile: user)
        let b = HomeCatalogueLayout.storageKey(account: "alpha", profile: UUID())
        let c = HomeCatalogueLayout.storageKey(account: "beta", profile: user)
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        layout.watching.split = true
        precondition(!layout.watching.requiresHistory)
        layout.watching.visibility = .hide
        layout.watching.recent = true
        precondition(!layout.customisesCatalogues)
        precondition(!layout.watching.allowsAutomaticCatalogueBatches && HomeWatchOptions().allowsAutomaticCatalogueBatches)
        precondition(!layout.persist(in: defaults, key: a, current: { false }) && defaults.data(forKey: a) == nil)
        precondition(layout.persist(in: defaults, key: a, current: { true }))
        precondition(defaults.data(forKey: b) == nil && defaults.data(forKey: c) == nil)
        let bytes = defaults.data(forKey: a)!
        precondition(HomeCatalogueLayout.read(bytes) == layout)
        struct Legacy: Decodable { let folders: [HomeCatalogueLayout.Folder] }
        let prior = try JSONDecoder().decode(Legacy.self, from: bytes)
        precondition(prior.folders.isEmpty)
        layout.watching = .init()
        precondition(layout == .init() && layout.persist(in: defaults, key: a, current: { true }))
        precondition(defaults.data(forKey: a).flatMap(HomeCatalogueLayout.read) == layout,
                     "resetting watch preferences keeps the previous layout’s opt-outs")
    }

    static func split() {
        let cards = [Card("series", "a", "Next"), Card("movie", "a", "12%"), Card("tv", "b"),
                     Card("movie", "c"), Card("series", "d"), Card("series", "a", "Older")]
        precondition(HomeContinueSection.sections(items: cards, split: false).map(\.items) == [cards])
        let groups = HomeContinueSection.sections(items: cards, split: true)
        precondition(groups.map(\.id) == [.movies, .series, .other])
        precondition(groups.map(\.items) == [[cards[1], cards[3]], [cards[0], cards[4]], [cards[2]]])
        precondition(HomeContinueSection.sections(items: [cards[0]], split: true).map(\.id) == [.series])
        precondition(HomeContinueSection.sections(items: [Card](), split: true).isEmpty)
    }

    static func row(_ type: String, _ id: String, _ time: UInt64, _ video: String? = nil,
                    watched: Bool = true, name: String = "Example") -> VortxJSON {
        .object(["metaId": .string(id), "type": .string(type), "name": .string(name),
                 "videoId": video.map(VortxJSON.string) ?? .null,
                 "watched": .bool(watched), "updatedAt": .unsigned(time)])
    }

    static func projection() {
        let source = VortxJSON.object(["history": .array([
            row("movie", "a", 27), row("movie", "a", 5), row("series", "a", 29, "a:1:2"),
            row("movie", "rewatching", 31), row("series", "next", 24, "next:1:1"),
            row("movie", "unmarked", 35, watched: false), row("movie", "undated", 0),
            row("movie", "future", 72), row("series", "whole", 26, "whole"),
            row("movie", "anonymous", 25, name: " "), row("tv", "live", 39),
            row("movie", "https://invalid.example/path", 30), row("movie", "vortx:internal", 31),
            .object(["watched": .bool(true), "metaId": .string("missingType")])
        ]), "continueWatching": .array([row("movie", "rewatching", 32, watched: false),
                                        row("series", "next", 28, "next:1:1")])])
        let hidden = HomeWatchHistory.read(source, options: .init(visibility: .hide, recent: true), now: 40)
        let cards = [Card("movie", "a"), Card("series", "a"), Card("movie", "rewatching"),
                     Card("series", "next"), Card("series", "whole"), Card("movie", "unmarked"),
                     Card("movie", "missingType"), Card("movie", ""), Card("movie", "fresh")]
        precondition(hidden.visible(cards) == [cards[1], cards[2], cards[3]] + Array(cards[5...]))
        precondition(!hidden.dims(cards[0]))
        let withResume = hidden.protecting([cards[0], cards[4]])
        precondition(withResume.visible(cards) == cards && !withResume.needsPageControl([cards[0]]))
        let next = hidden.protecting([Card("series", "alternate")], spellings: { _ in ["whole", "a"] })
        precondition(next.visible([cards[4], cards[0]]) == [cards[4]])
        precondition(hidden.recent.map(\.id) == ["a", "a", "whole"], "active rewatch or next-up reached Recent")
        precondition(hidden.recent.map(\.type) == ["series", "movie", "series"])
        precondition(next.recent.map(\.type) == ["movie"] && next.recent.first?.id == "a")
        let dim = HomeWatchHistory.read(source, options: .init(visibility: .dim), now: 40)
        precondition(dim.visible(cards) == cards && dim.recent.isEmpty)
        precondition(dim.dims(cards[0]) && !dim.dims(cards[1]) && !dim.dims(cards[2]))
        let normal = HomeWatchHistory.read(source, options: .init(), now: 40)
        precondition(normal.visible(cards) == cards && !normal.dims(cards[0]) && normal.recent.isEmpty)
        precondition(hidden.needsPageControl([cards[0]]) && hidden.needsPageControl([cards[1], cards[0]]))
        precondition(!hidden.needsPageControl([cards[0], cards[1]]) && !dim.needsPageControl(cards))
    }

    static func malformedCompletion() {
        let source = VortxJSON.object(["history": .array([
            row("movie", "badMovie", 7, "other"), row("series", "badEpisode", 5, "other:1:1"),
            row("movie", "undated", 0), row("movie", "future", 1_000_000),
            row("movie", "private", 6, name: "https://invalid.example"),
            row("movie", "caption", 8, name: "Magnet: A Story"), row("series", "episode", 4, "episode:1:1"),
            row("series", "whole", 3, "whole"), row("series", "unknown", 2)
        ]), "continueWatching": .array([])])
        let cards = [Card("movie", "badMovie"), Card("series", "badEpisode"), Card("movie", "undated"),
                     Card("movie", "future"), Card("movie", "private"), Card("series", "episode"),
                     Card("series", "unknown"), Card("movie", "caption"), Card("series", "whole")]
        let history = HomeWatchHistory.read(source, options: .init(visibility: .hide, recent: true), now: 9)
        precondition(history.visible(cards) == Array(cards.prefix(7)), "untrustworthy mark changed catalogue visibility")
        precondition(history.recent.map(\.id) == ["caption", "episode", "whole"])
    }

    static func overlappingProgress() {
        let active = VortxJSON.object(["metaId": .string("uncertain"), "offsetMs": .unsigned(2)])
        let source = VortxJSON.object([
            "history": .array([row("movie", "uncertain", 1), row("movie", "point", 2),
                               row("movie", "different", 3), row("movie", "rewatch", 4)]),
            "continueWatching": .array([active, row("series", "different", 6), row("movie", "rewatch", 8)]),
            "resumeById": .object(["point": .object(["offsetMs": .unsigned(200), "updatedAt": .unsigned(9)])])
        ])
        let cards = [Card("movie", "uncertain"), Card("movie", "point"), Card("movie", "different")]
        let hidden = HomeWatchHistory.read(source, options: .init(visibility: .hide, recent: true), now: 10)
        precondition(hidden.visible(cards) == Array(cards.prefix(2)), "uncertain or resumed title was hidden")
        precondition(hidden.recent.map(\.id) == ["different"])
        let many = VortxJSON.object([
            "history": .array((1...25).map { row("movie", "m\($0)", UInt64($0)) }),
            "continueWatching": .array([row("movie", "m25", 25)])
        ])
        let recentOnly = HomeWatchHistory.read(many, options: .init(recent: true), now: 25)
        let accepted = recentOnly.protecting([Card("movie", "m24"), Card("movie", "m23")])
        precondition(accepted.recent.count == 20 && accepted.recent.first?.id == "m22"
                     && accepted.recent.last?.id == "m3", "visibility must be applied before the Recent limit")
    }

    static func scaleAndCancel() async throws {
        let rows = (1...20_000).map { row("movie", "m\($0)", UInt64($0)) }
        let source = VortxJSON.object(["history": .array(rows), "continueWatching": .array([])])
        let history = HomeWatchHistory.read(source, options: .init(visibility: .hide, recent: true), now: 21_000)
        let cards = (1...25_000).map { Card("movie", "m\($0)") }
        precondition(history.visible(cards) == Array(cards.suffix(5_000)))
        precondition(history.recent.count == 20 && history.recent.first?.id == "m20000")
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let result = HomeWatchHistory.read(source, options: .init(visibility: .hide, recent: true), now: 21_000)
            precondition(result.recent.isEmpty && result.visible(cards) == cards)
        }
        await task.value
    }
}
