import Foundation

@main enum EpisodeLinksTests {
    typealias Catalogue = EpisodeLinks.Catalogue
    typealias Number = EpisodeLinks.Number
    static let series = "tt1234567"
    static let provider = #"[{"id":"tt1234567:1:1","season":1,"episode":1,"title":"A spoiler","released":"2024-01-01"},{"id":"tt1234567:1:2","season":1,"episode":2},{"id":"tt1234567:2:1","season":2,"episode":1}]"#
    static let dvd = #"{"seriesId":"tt1234567","order":"dvd","videos":[{"id":"alternate-a","season":1,"episode":8},{"id":"alternate-b","season":1,"episode":9},{"id":"alternate-c","season":1,"episode":10}]}"#
    static func details(_ rows: String = provider, orders: String = "[\(dvd)]",
                        base: String = "preferred", extra: String = "", duplicate: Bool = false) throws -> CoreMetaDetails {
        let path = #"{"resource":"meta","type":"series","id":"tt1234567"}"#
        let metadata = #"{"id":"tt1234567","type":"series","name":"Test","videos":\#(rows),"episodeOrders":\#(orders)\#(extra)}"#
        let entry = #"{"request":{"base":"\#(base)","path":\#(path)},"content":{"type":"Ready","content":\#(metadata)}}"#
        let payload = #"{"selected":{"metaPath":\#(path)},"metaItems":[\#(entry)\#(duplicate ? "," + entry : "")]}"#
        return try JSONDecoder().decode(CoreMetaDetails.self, from: Data(payload.utf8))
    }

    static func main() throws {
        let a = Number(season: 1, episode: 1), b = Number(season: 1, episode: 2), c = Number(season: 2, episode: 1)
        let x = Number(season: 1, episode: 8), y = Number(season: 1, episode: 9), z = Number(season: 1, episode: 10)
        func index(_ rows: String = provider, orders: String = "[\(dvd)]",
                   base: String = "preferred", extra: String = "", duplicate: Bool = false) throws -> Catalogue? {
            let value = try details(rows, orders: orders, base: base, extra: extra, duplicate: duplicate)
            return Catalogue(details: value, title: series)
        }
        let original = try details()
        let catalog = try index()!
        let focused = original.meta!.videos![0]
        var spoilers = TVLinkSpoilers(focusedEpisode: focused.id, numberedFocus: focused.id)
        guard spoilers.spoilerVeiled(focused, isWatched: false) else {
            print("FAIL programmatic TV focus revealed an unwatched episode"); exit(1)
        }
        precondition(!spoilers.spoilerVeiled(focused, isWatched: true))
        spoilers.numberedFocus = nil
        precondition(!spoilers.spoilerVeiled(focused, isWatched: false))
        spoilers.focusedEpisode = nil
        precondition(spoilers.spoilerVeiled(focused, isWatched: false))
        spoilers.spoilerSafe = false
        precondition(!spoilers.spoilerVeiled(focused, isWatched: false))
        print("PASS numbered TV focus preserves spoiler cover and ordinary focus can reveal")
        precondition(catalog.provider.map(\.number) == [a,b,c])
        precondition(catalog.rows(.dvd).map(\.number) == [x,y,z])
        precondition(catalog.rows(.aired).isEmpty && catalog.rows(.absolute).isEmpty)
        precondition(Catalogue(details: original, title: "tt9999999") == nil)
        for value in [try index(duplicate: true), try index(base: "disabled"), try index(extra: #","private":true"#),
                      try index(extra: #","partial":true"#), try index(extra: #","live":true"#)] {
            precondition(value == nil)
        }
        var book = EpisodeLinks.Book()
        let one = catalog.link(.dvd, provider: [a], alternate: [x])!
        let split = catalog.link(.dvd, provider: [a], alternate: [y,x])!
        let combined = catalog.link(.dvd, provider: [c,b], alternate: [z])!
        precondition(split.alternate == [x,y] && combined.provider == [b,c])
        precondition(catalog.link(.dvd, provider: [a,b], alternate: [x,z]) == nil)
        precondition(catalog.link(.dvd, provider: [a,a], alternate: [x]) == nil)
        precondition(catalog.link(.dvd, provider: [], alternate: [y]) == nil)
        precondition(catalog.link(.dvd, provider: [a], alternate: [b]) == nil)
        precondition(catalog.link(.absolute, provider: [a], alternate: [x]) == nil)
        precondition(book.insert(one, in: catalog))
        precondition(!book.insert(split, in: catalog))
        precondition(book.remove(one))
        precondition(book.insert(split, in: catalog) && book.insert(combined, in: catalog))
        precondition(book.match(.dvd, side: .provider, number: a, in: catalog) == split)
        precondition(book.match(.dvd, side: .alternate, number: y, in: catalog) == split)
        precondition(book.match(.dvd, side: .alternate, number: z, in: catalog) == combined)
        precondition(book.target(combined, number: c, in: catalog)?.videoID == "tt1234567:2:1")
        precondition(book.target(combined, number: a, in: catalog) == nil)
        let labels = book.labels(in: catalog)
        precondition(labels["tt1234567:1:1"]?[.dvd] == [x,y])
        precondition(labels["tt1234567:1:2"]?[.dvd] == [z] && labels["tt1234567:2:1"]?[.dvd] == [z])
        var review = EpisodeLinks.Review(catalog, season: 2)
        precondition(review.order == .dvd && review.highlighted?.number == c && review.side == .provider)
        review.move(-1)
        precondition(review.highlighted?.number == b)
        review.move(1)
        precondition(review.highlighted?.number == c)
        review.move(1)
        precondition(review.highlighted?.number == c)
        review.browse(.alternate)
        review.move(1)
        precondition(review.highlighted?.number == y)
        review.start()
        review.toggle(y)
        review.toggle(x)
        review.browse(.provider)
        review.toggle(a)
        precondition(review.proposal == split)
        review.toggle(c)
        precondition(review.proposal == nil)
        review.cancel()
        precondition(!review.editing && review.proposal == nil)
        let encoded = try JSONEncoder().encode(book)
        let text = String(decoding: encoded, as: UTF8.self)
        for secret in ["preferred", "alternate-b", "tt1234567", "A spoiler", "2024-01-01"] {
            precondition(!text.contains(secret))
        }
        precondition(EpisodeLinks.Book.read(encoded) == book)
        precondition(EpisodeLinks.Book.read(Data("{}".utf8)) == nil)
        let document = try JSONSerialization.jsonObject(with: encoded) as! [String: Any]
        let saved = document["links"] as! [[String: Any]]
        let ambiguous = try JSONSerialization.data(withJSONObject: ["links": saved + saved])
        precondition(EpisodeLinks.Book.read(ambiguous) == nil)
        print("PASS explicit one-to-one, split and combined, both directions, real jumps, opaque persistence and conflicts")

        for value in [try index(base: "replacement")!,
                      try index(orders: "[\(dvd.replacingOccurrences(of: "alternate-b", with: "replacement"))]")!,
                      try index(provider.replacingOccurrences(of: "tt1234567:1:1", with: "replacement"))!,
                      try index(provider.replacingOccurrences(of: "2024-01-01", with: "2024-01-02"))!,
                      try index(orders: "[]")!] {
            precondition(book.target(split, number: a, in: value) == nil)
            precondition(book.match(.dvd, side: .alternate, number: x, in: value) == nil)
            precondition(!book.insert(one, in: value))
            precondition(book.labels(in: value).isEmpty)
            precondition(!book.links(for: value).isEmpty)
        }
        for bad in [dvd.replacingOccurrences(of: "tt1234567", with: "tt7654321"),
                    dvd.replacingOccurrences(of: "alternate-b", with: "alternate-a"),
                    dvd.replacingOccurrences(of: "episode\":9", with: "episode\":8"),
                    dvd.replacingOccurrences(of: "alternate-b", with: "tt7654321:1:9"),
                    dvd.replacingOccurrences(of: "episode\":9", with: "episode\":9,\"seriesId\":\"other\""),
                    dvd.replacingOccurrences(of: "episode\":9", with: "episode\":9,\"private\":true"),
                    dvd.replacingOccurrences(of: "episode\":9", with: "episode\":9,\"episodeNumber\":7"),
                    dvd + "," + dvd] {
            let other = try index(orders: "[\(bad)]")
            precondition(other?.link(.dvd, provider: [b], alternate: [y]) == nil)
        }
        for bad in [provider.replacingOccurrences(of: "tt1234567:1:1", with: "tt1111111:1:1"),
                    provider.replacingOccurrences(of: "tt1234567:1:2", with: "tt1234567:1:1"),
                    provider.replacingOccurrences(of: "\"episode\":2", with: "\"episode\":1"),
                    provider.replacingOccurrences(of: "2024-01-01", with: "2999-01-01"),
                    provider.replacingOccurrences(of: "\"episode\":1", with: "\"episode\":1,\"behaviorHints\":{\"isPrivate\":true}")] {
            let other = try index(bad)
            precondition(other?.link(.dvd, provider: [a], alternate: [x]) == nil)
        }
        book.reset(series: catalog.series)
        precondition(book.links(for: catalog).isEmpty && book.labels(in: catalog).isEmpty)
        print("PASS exact title, provider, current inventories, invalid dates, refusals, duplicates and reset")

        let inline = #"[{"id":"u","season":1,"episode":1,"airedSeason":1,"airedEpisodeNumber":8,"absolute_number":21,"dvd_season":1,"dvd_episode":8},{"id":"v","season":1,"episode":2,"dvdSeason":1,"dvdEpisodeNumber":9}]"#
        let listed = try index(inline, orders: "[]")!
        let absolute = Number(season: nil, episode: 21)
        precondition(listed.declared(.dvd, side: .provider, number: a) == x)
        precondition(listed.declared(.dvd, side: .alternate, number: y) == b)
        precondition(catalog.declared(.dvd, side: .provider, number: a) == nil)
        precondition(book.match(.dvd, side: .provider, number: a, in: listed) == nil)
        precondition(listed.link(.absolute, provider: [a], alternate: [absolute]) != nil)
        precondition(listed.link(.aired, provider: [a], alternate: [x]) != nil)
        precondition(listed.link(.dvd, provider: [a], alternate: [x]) != nil)
        precondition(listed.link(.dvd, provider: [a], alternate: [y]) == nil)
        precondition(listed.link(.dvd, provider: [a,b], alternate: [y]) == nil)
        precondition(listed.link(.dvd, provider: [a], alternate: [x,y]) == nil)
        for invalid in ["\"dvd_episode\":8,\"dvdEpisode\":9", "\"dvd_episode\":false", "\"dvd_episode\":-1", "\"dvd_episode\":null"] {
            let value = try index(inline.replacingOccurrences(of: "\"dvd_episode\":8", with: invalid), orders: "[]")
            precondition(value?.link(.dvd, provider: [a], alternate: [x]) == nil)
        }
        let independent = try index(orders: #"[{"seriesId":"tt1234567","order":"absolute","videos":[{"id":"abs-1","absoluteNumber":21}]}]"#)!
        precondition(independent.link(.absolute, provider: [b], alternate: [absolute]) != nil)
        let nilEvidence = try index(orders: "[]")!
        precondition(nilEvidence.provider.count == 3 && nilEvidence.rows(.dvd).isEmpty)
        let restricted = try index(provider.replacingOccurrences(of: "2024-01-01\"", with: "2024-01-01\",\"restricted\":true"))
        let restrictedTitle = try index(extra: #","isRestricted":true"#)
        let wrongDefault = try index(extra: #","behaviorHints":{"defaultVideoId":"tt0987654:1:1"}"#)
        guard [restricted, restrictedTitle, wrongDefault].allSatisfy({
            $0?.link(.dvd, provider: [a], alternate: [x]) == nil
        }) else { print("FAIL restricted metadata or a conflicting default episode admitted"); exit(1) }
        let special = Number(season: 0, episode: 3)
        let specialRow = try index(#"[{"id":"tt1234567:0:3","season":0,"episode":3,"isSpecial":true,"absoluteNumber":21}]"#, orders: "[]")
        guard specialRow?.link(.absolute, provider: [special], alternate: [absolute]) != nil
        else { print("FAIL verified season zero rejected"); exit(1) }
        for field in [#""providerId":"foreign""#, #""source_id":"other""#, #""addonId":"elsewhere""#,
                      #""addonBase":"foreign""#, #""behavior_hints":{"addon_base":"foreign"}"#,
                      #""manifestUrl":"foreign""#, #""behaviorHints":{"providerUrl":"foreign"}"#,
                      #""behavior_hints":{"sourceURL":"foreign"}"#, #""addon_url":"foreign""#,
                      #""behaviorHints":{"sourceId":"other"}"#, #""behavior_hints":{"provider_id":"other"}"#,
                      #""order":"aired""#, #""episodeOrder":"aired""#, #""behavior_hints":{"order":"absolute"}"#,
                      #""unavailable":true"#, #""isUnavailable":true"#, #""behaviorHints":{"is_unavailable":true}"#,
                      #""locked":true"#, #""behaviorHints":{"isLocked":true}"#, #""behavior_hints":{"is_locked":true}"#,
                      #""hasAired":false"#, #""behaviorHints":{"has_aired":false}"#, #""isAired":false"#,
                      #""isUpcoming":true"#, #""behaviorHints":{"unreleased":true}"#] {
            let row = dvd.replacingOccurrences(of: #""episode":9"#, with: #""episode":9,"# + field)
            let invalidRow = try index(orders: "[\(row)]")
            guard invalidRow?.link(.dvd, provider: [b], alternate: [y]) == nil
            else { print("FAIL contradictory alternate record admitted", field); exit(1) }
            guard !field.hasPrefix(#""order":"#) else { continue }
            let group = dvd.replacingOccurrences(of: #""videos":"#, with: field + #","videos":"#)
            let invalidGroup = try index(orders: "[\(group)]")
            guard invalidGroup?.link(.dvd, provider: [b], alternate: [y]) == nil
            else { print("FAIL contradictory order owner admitted", field); exit(1) }
        }
        print("PASS provider, alternate order and availability refusals include nested declarations")
        print("PASS explicit aired, DVD, absolute, contradictory aliases, exact identity binding, no guessed order")
    }
}
