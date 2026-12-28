import Foundation

@main enum CastMatchesTests {
    static func preview(_ id: String, _ cast: [Any] = [], type: String = "movie", name: String = "Example",
                        links: [[String: String]] = []) -> CoreMeta {
        let wire: [String: Any] = ["id": id, "type": type, "name": name, "cast": cast, "links": links]
        return try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: wire))
    }

    static func main() async throws {
        let first = preview("tt1000001", ["Ada Rivers", ["name": "Kai Field", "character": "Eli"],
            ["name": "Sam Reed", "job": "Director"], 12, ["name": "https://example.invalid"]])
        precondition(first.castRows?.names == ["Ada Rivers", "Kai Field"],
                     "The preview decoder loses supplied cast lists")
        let payload = #"{"cast":[{"name":"Ali Rivers","department":"Writing"},{"name":"Sam Reed","job":"Director"},{"name":"Ada Rivers","character":"Captain"}],"director":[{"name":"Sam Reed","job":"Director"}]}"#
        let detail = try JSONDecoder().decode(CoreMetaItem.Detail.self, from: Data(payload.utf8))
        precondition(detail.names == ["Ada Rivers"] && detail.directors == ["Sam Reed"], "crew must stay on crew lines")
        print("PASS catalogue and detail cast decoders")
        let placeholders = ["Unknown Actor", "Unknown Person", "Cast Member", "Uncredited Actor", "Not Available"]
        let seed = CastMatches.Title(type: "movie", ids: ["tt1000002"], cast: placeholders.map { .init($0) } + [.init("Ada Rivers")])
        let live = try JSONDecoder().decode(CoreMeta.self, from: Data(#"{"id":"tt1000003","type":"movie","name":"Show","behaviorHints":{"hasScheduledVideos":true},"cast":["Ada Rivers"]}"#.utf8))
        let blocked = CastMatches(seed: seed, previews: [live, preview("tt1000004", placeholders)],
                                  details: []) { _, _ in true }
        precondition(blocked.hits.isEmpty, "Scheduled cards and placeholder credits are ineligible")
        admission()
        matches()
        print("PASS shared performers, themes, pairs, ambiguity, title aliases, exclusions and safe routes")
        try await CastMatchAdmissionTests.run()
        print("PASS visible pages, viewer change, kids, omitted mask, registry, disabled sources, hidden rows and watch filters")
        await CastMatchAdmissionTests.evidence()
        print("PASS trusted person IDs and viewer-scoped local credits")
    }
}

extension CastMatchesTests {
    static func admission() {
        let seed = CastMatches.Title(type: "movie", ids: ["tt1000000"], cast: [.init("Kai Field")])
        func card(_ id: String, _ fields: [String: Any] = [:]) -> CoreMeta {
            var value: [String: Any] = ["id": id, "type": "movie", "name": "Example", "cast": ["Kai Field"]]
            value.merge(fields) { _, new in new }
            return try! JSONDecoder().decode(CoreMeta.self, from: JSONSerialization.data(withJSONObject: value))
        }
        func routes(_ items: [CoreMeta], details: [CastMatches.Title] = []) -> [String] {
            CastMatches(seed: seed, previews: items, details: details, region: "GB") { _, _ in true }.hits.map(\.route)
        }
        let original = card("tmdb:movie:42")
        precondition(routes([original, card("tmdb:42")]) == [original.id])
        let cached = CastMatches.Title(type: "movie", ids: ["tt1000001", "tmdb:42"], cast: [.init("Kai Field")])
        for (key, value): (String, Any) in [("hidden", true), ("dismissed", true), ("private", true), ("restricted", true),
                ("isLive", true), ("visible", false), ("isAdult", true), ("regionBlocked", true),
                ("allowedRegions", ["US"]), ("availableRegions", ["FR"]), ("blockedRegions", ["GB"])] {
            let link = (value as? [String])?.joined(separator: ",") ?? String(describing: value)
            let fields: [[String: Any]] = [[key: value], ["behaviorHints": [key: value]],
                                           ["links": [["category": key, "name": link]]]]
            for var evidence in fields {
                precondition(routes([card("tmdb:42", evidence)]).isEmpty)
                evidence["cast"] = []
                let veto = card("tmdb:42", evidence)
                precondition(routes([original, veto]).isEmpty && routes([veto, original]).isEmpty)
                precondition(routes([card("tt1000001"), veto], details: [cached]).isEmpty)
            }
        }
        precondition(routes([card("tmdb:42", ["allowedRegions": ["gb"], "blockedRegions": ["US"]])]) == ["tmdb:42"])
        let bridge = card("tmdb:42", ["cast": [], "behaviorHints": ["defaultVideoId": "tt1000001"]])
        precondition(routes([original, card("tt1000001"), bridge]) == [original.id])
        let linked = CastMatches(seed: seed, previews: [original, bridge], details: []) { _, id in id != "tt1000001" }
        precondition(linked.hits.isEmpty)
        for (key, value) in [("job", "Director"), ("department", "Directing"), ("role", "Writer"),
                             ("known_for_department", "Directing"), ("type", "Producer")] {
            let crew = ["category": "actor", "name": "Kai Field", key: value]
            precondition(routes([card("tmdb:42", ["cast": [], "links": [crew]])]).isEmpty)
            precondition(routes([card("tmdb:42", ["cast": [], "actor": crew])]).isEmpty)
        }
        let actor = ["name": "Kai Field", "department": "Acting", "known_for_department": "Directing", "role": "Captain"]
        precondition(routes([card("tmdb:42", ["cast": [], "actors": [actor]])]) == ["tmdb:42"])
        let known = card("tmdb:42", ["releaseInfo": "2022", "certification": "PG"])
        for other in [["releaseInfo": "2024"], ["releaseDate": "2023-04-23"], ["ageRating": "R"],
                      ["behaviorHints": ["maturityRating": "R"]], ["year": 2023], ["scheduled": true],
                      ["behaviorHints": ["isScheduled": true]]] as [[String: Any]] {
            let conflict = card("tmdb:movie:42", other)
            precondition(routes([known, conflict]).isEmpty && routes([conflict, known]).isEmpty)
        }
        let bad = card("tmdb:movie:42", ["certification": "PG", "rated": "R"])
        precondition(routes([bad]).isEmpty)
        print("PASS cast visibility, regions, late and cached alias vetoes, conflicting facts and actor evidence")
    }

    static func matches() {
        let seed = CastMatches.Title(type: "movie", ids: ["tt1000000", "tmdb:100"],
            cast: [.init("Ada Rivers", 7), .init("A. Rivera", 7), .init("Kai Field", 8), .init("Sam Reed"),
                   .init("Jo Park", 10), .init("Jo Park", 11), .init("Solo", 22), .init("Unknown Actor")],
            genres: ["Drama", "Comedy", "DRAMA", "Unknown"])
        let ada = ["category": "ACTORS", "name": "  ADA  Rivers  "]
        let kai = ["category": "Actor", "name": "Kai Field"]
        let drama = ["category": "Genres", "name": "drama"]
        let credits = [
            CastMatches.Title(type: "movie", ids: ["tt1000001", "tmdb:2"],
                              cast: [.init("New Billing", 7), .init("Kai Field", 8)]),
            CastMatches.Title(type: "movie", ids: ["tt1000003"], cast: [.init("Ada Rivers", 99)]),
            CastMatches.Title(type: "movie", ids: ["tt1000004"], cast: [.init("Solo", 22)]),
        ]
        let previews = [preview("tt1000001", links: [drama]), preview("tt1000002", ["Kai Field"]),
            preview("tt1000003", ["Ada Rivers"]), preview("tt1000004"),
            preview("tt1000005", ["Sam Reed"], links: [kai, kai, drama]),
            preview("tt1000006", ["Jo Park", "Unknown Actor", "Solo", "Sam R.", "Kai", "Ada / Rivers"]),
            preview("tt1000007", links: [["category": "Director", "name": "Kai Field"],
                                          ["category": "writer", "name": "Sam Reed"]]),
            preview("tmdb:movie:2", links: [kai]), preview("imdb:tt1000002", links: [kai]),
            preview("tmdb:movie:100", links: [kai]), preview("tt1000000", links: [kai]),
            preview("tt1000002", type: "series", links: [kai]),
            preview("tt1000008", type: "tv", links: [kai]), preview("tt1000009", name: "https://hidden.invalid", links: [kai]),
            preview("tt1000010", links: [ada]), preview("https://hidden.invalid", links: [kai])]
        let matches = CastMatches(seed: seed, previews: previews, details: credits) { _, _ in true }
        precondition(matches.hits.map(\.id) == ["movie:tt1000001", "movie:tt1000005", "movie:tt1000002",
            "movie:tt1000004", "series:tt1000002"], "dedup, conflicting IDs, unsupported types, self and unsafe rows")
        precondition(matches.hits.first?.names == ["Ada Rivers", "Kai Field"])
        precondition(matches.hits.first?.genres == ["Drama"])
        precondition(matches.visible(["Ada Rivers", "Kai Field"]).map(\.id) == ["movie:tt1000001"])
        precondition(matches.visible(["Kai Field", "Sam Reed"]).map(\.id) == ["movie:tt1000005"])
        precondition(matches.visible(["Sam Reed", "Solo"]).isEmpty)
        precondition(matches.hits[3].names == ["Solo"], "a mononym requires the same stable ID")
        let filtered = CastMatches(seed: seed, previews: previews, details: credits) { type, id in
            type != "movie" || !["tmdb:2", "imdb:tt1000002", "tt1000004", "tt1000005"].contains(id)
        }
        precondition(filtered.hits.map(\.id) == ["series:tt1000002"], "dismissals include aliases but not other types")
        let names = CastMatches(seed: seed, previews: [preview("tt1000010", links: [ada, ada, kai, drama])],
                                details: []) { _, _ in true }
        precondition(names.hits.first?.names == ["Ada Rivers", "Kai Field"])
        let shared = CastMatches.Title(type: "movie", ids: ["tt1000000"], cast: [
            .init("Ada Rivers", 7), .init("Alias River", 7), .init("Same Label", 10), .init("Same Label", 12)])
        let aliases = CastMatches(seed: shared, previews: [
            preview("tt1000001", ["Ada Rivers"]), preview("tt1000002", ["Alias River"]), preview("tt1000003")],
            details: [.init(type: "movie", ids: ["tt1000003"], cast: [.init("Same Label", 10)])]) { _, _ in true }
        precondition(aliases.hits.map(\.names) == [["Ada Rivers"], ["Ada Rivers"]],
                     "one filter for aliases, no merged selection of homonyms")
        precondition(FilmWatchOrders.bundled?.match(type: "movie", ids: ["tt9000021"])?.current.tmdb == 992)
        let known = CastMatches.Title(type: "movie", ids: ["imdb:tt9000021"], cast: [.init("Kai Field")])
        let offline = CastMatches(seed: known, previews: [preview("tmdb:movie:992", links: [kai]),
            preview("tmdb:993", links: [kai]), preview("tmdb:993", type: "series", links: [kai])],
            details: []) { _, id in id != "imdb:tt9000022" }
        precondition(offline.hits.map(\.id) == ["series:tmdb:993"], "offline movie aliases exclude self and hidden titles")
        let empty = CastMatches(seed: seed, previews: [], details: credits) { _, _ in true }
        precondition(empty.hits.isEmpty, "local credits alone never add a candidate")
    }
}
