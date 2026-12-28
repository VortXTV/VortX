import Foundation

@main enum ServerLibraryTests {
    typealias Library = ServerLibrary
    @MainActor static var checks = 0
    @MainActor static func check(_ value: Bool, _ name: String) {
        precondition(value, name)
        checks += 1
        print("PASS \(name)")
    }

    @MainActor static func main() throws {
        let now = Date(timeIntervalSince1970: 1_735_689_600) // 2025-01-01 UTC
        func read(_ json: String, plex: Bool = false, query: Library.Query = .init(),
                  owner: Bool = true) throws -> Library.Page {
            try Library.decode(Data(json.utf8), plex: plex, query: query, watchAccess: owner, token: "fixture-token")
        }
        let json = #"""
        {"StartIndex":0,"TotalRecordCount":500000,"Items":[
          {"Id":"a","Type":"Movie","Name":"Étoile","ProviderIds":{"Imdb":"tt1234567","Tmdb":"42"},
           "DateCreated":"2024-12-03T02:00:03.1234567Z","PremiereDate":"2022-08-25",
           "Genres":[" Dráma ","dráma","Action"],"UserData":{"Played":false}},
          {"Id":"b","Type":"Movie","Name":"東京","PremiereDate":"2024-12-30","Genres":["Drama"],"UserData":{"Played":true}},
          {"Id":"c","Type":"Movie","Name":"７ Nights","DateCreated":"2024-12-02","UserData":{"PlayCount":0}},
          {"Id":"d","Type":"Movie","Name":"⭐","PremiereDate":"2024-02-31","UserData":{"Played":0}},
          {"Id":"e","Type":"Movie","Name":"Étoile","DateCreated":"2025-01-02","ProviderIds":{"IMDb":"tt1111111","imdb":"tt2222222"}},
          {"Id":"f","Type":"Series","Name":"Other library","ProviderIds":{"Tmdb":"42"}},
          {"Id":"g","Type":"Movie","Name":"fixture-token","ProviderIds":{"Tmdb":"evil"}},
          {"Id":"h","Type":"Movie","Name":"a.private.mkv"},
          {"Id":"i","Type":"Movie","Name":"https://fixture.invalid/private"},
          {"Id":"j","Type":"Movie","Name":"Skipped","PlayAccess":"None"},
          {"Id":"k","Type":"Movie","Name":"Secret","IsPlaceHolder":true}
        ]}
        """#
        let page = try read(json)
        check(page.next == 11 && page.total == 500_000, "raw cursor includes omissions, never guesses from the visible count")
        check(page.rows.map(\.id) == ["a","b","c","d","e"], "admitted shelf only, no token, path, restricted or placeholder titles")
        check(page.rows[0].route == "tt1234567" && page.rows[4].route == nil, "conflicting and missing IDs do not acquire a detail route")
        check(page.rows[0].credits.contains(.init(type: "movie", id: "tmdb:42")) &&
              !page.rows[0].credits.contains(.init(type: "series", id: "tmdb:42")) && page.rows[4].credits.isEmpty,
              "typed credit evidence never joins on a title or across types")
        func ids(_ filter: Library.Filter) -> Set<String> {
            Set(Library.Projection(page.rows, filter: filter, now: now).rows.map(\.id))
        }
        check(ids(.init(search: " eTOiLe ")) == ["a","e"], "accent-insensitive search keeps separate, identically named titles")
        check(ids(.init(search: "7")) == ["c"], "width folding")
        let initial = Library.Projection([.init(id: "a", title: "Été"), .init(id: "b", title: "Night train")],
                                         filter: .init(search: "e", prefix: true))
        check(initial.rows.map(\.id) == ["a"], "an explicit initial search excludes substring-only results")
        let all = Library.Projection(page.rows, filter: .init(), now: now)
        check(Set(all.initials) == ["#","E","東"] && all.firstID(for: "東") == "b" && all.firstID(for: "Z") == nil,
              "index jumps to a returned Unicode grapheme or explicit number group")
        check(all.genres.count == 2 && ids(.init(genre: .named("Drama"))) == ["a","b"] &&
              ids(.init(genre: .unknown)) == ["c","d","e"], "group by normalized genres, retain missing facts")
        check(ids(.init(date: .added)) == ["a"] && ids(.init(date: .released)) == ["b"],
              "thirty UTC days inclusive, no future, independent release and addition dates")
        check(ids(.init(date: .unknownAdded)) == ["b","d"] && ids(.init(date: .unknownRelease)) == ["c","d","e"],
              "missing and impossible dates stay unknown")
        check(ids(.init(watch: .unwatched)) == ["a"] && ids(.init(watch: .played)) == ["b"] &&
              ids(.init(watch: .unknown)) == ["c","d","e"], "explicit played flags only, no inference from sparse or malformed history")
        check(ids(.init(search: "etoile", genre: .named("Action"), date: .released, watch: .unwatched)).isEmpty,
              "filters intersect even when the result is empty")
        check(try read(json, owner: false).rows.allSatisfy { $0.played == nil }, "shared viewers cannot read private server history")

        let plex = #"""
        {"MediaContainer":{"size":5,"offset":0,"totalSize":5,"Metadata":[
          {"ratingKey":"12","type":"show","title":"Ａ Show","addedAt":1735689600,"originallyAvailableAt":"2021-05-25",
           "Guid":[{"id":"tmdb://42"},{"id":"imdb://tt7654321"}],"viewCount":1,"Genre":[{"tag":"Family"}]},
          {"ratingKey":"13","type":"show","title":"B Show","viewCount":0,"Guid":[{"id":"tmdb://12"}]},
          {"ratingKey":"14","type":"show","title":"C Show","viewCount":false},
          {"ratingKey":"15","type":"show","title":"D Show","viewOffset":19},
          {"ratingKey":"16","type":"episode","title":"Never a show","Guid":[{"id":"tmdb://13"}]}
        ]}}
        """#
        let shows = try read(plex, plex: true, query: .init(kind: .series))
        check(shows.next == nil && shows.rows.count == 4 && shows.rows[0].genres == ["Family"] &&
              shows.rows[0].added == now && shows.rows[0].released != now, "Plex show metadata excludes episode GUIDs")
        check(shows.rows.map(\.played) == [true, false, nil, nil] && shows.rows[1].route == "tmdb:12",
              "Plex explicit play counts and route fallback, no progress inference")
        check(try read(plex, plex: true, query: .init(kind: .series), owner: false).rows.allSatisfy { $0.played == nil },
              "Plex shared profiles see no watch status")
        let duplicate = try read(#"{"Items":[{"Id":"a","Type":"Movie","Name":"Title"},{"Id":"a","Type":"Movie","Name":"Other"},{"Id":"b","Type":"Movie","Name":"Title"}]}"#)
        check(duplicate.rows.map(\.id) == ["b"], "conflicting server item identities are withdrawn")
        let last = try read(#"{"Items":[{"Id":"z","Type":"Movie","Name":"Z"}],"StartIndex":499999,"TotalRecordCount":500000}"#,
                            query: .init(offset: 499999))
        check(last.next == nil && last.rows[0].id == "z", "direct access to a large library's final page")
        for invalid in [
            #"{"StartIndex":0,"TotalRecordCount":600,"Items":[]}"#,
            #"{"StartIndex":-1,"Items":[]}"#,
            #"{"StartIndex":1,"Items":[]}"#,
            #"{"StartIndex":true,"Items":[]}"#,
            #"{"TotalRecordCount":0,"Items":[{}]}"#,
            #"{"Items":"not records"}"#,
            "{\"Items\":[\(Array(repeating: "{}", count: Library.limit + 1).joined(separator: ","))]}"
        ] {
            check((try? read(invalid)) == nil, "reject bad paging data")
        }
        let count = 25_000
        let rows = (0..<count).map { i in
            Library.Row(id: "\(i)", title: "Title \(i)", genres: ["Genre \(i % 8)"], played: i.isMultiple(of: 2))
        }
        let selection = Library.Projection(rows, filter: .init(genre: .named("Genre 6"), watch: .played), now: now)
        check(selection.rows.count == count / 8 && selection.initials == ["T"], "large synthetic list groups and narrows deterministically")
        check((try? read(#"{"Items":[],"Items":[]}"#)) == nil, "reject duplicate JSON keys before deriving roles")
        let wrong = try read(#"{"Items":[{"Id":"1","Type":"Movie","Name":"First","ProviderIds":{"Imdb":"tt0000000"}}]}"#)
        check(wrong.rows.first?.route == nil, "an all-zero placeholder cannot acquire a detail route")
        let foreign = try read(#"""
        {"Items":[
            {"Id":"v","Name":"Not present","Type":"Movie","LocationType":"Virtual"},
            {"Id":"w","Name":"Different profile","Type":"Movie","UserId":"other"},
            {"Id":"x","Name":"Different server","Type":"Movie","ServerId":"foreign"},
            {"Id":"y","Name":"Different status","Type":"Movie","UserData":{"UserId":"other","Played":true}},
            {"Id":"z","Name":"Different title","Type":"Movie","UserData":{"ItemId":"unknown","Played":false}},
            {"Id":"allowed","Name":"Sparse","Type":"Movie"}
        ]}
        """#)
        check(foreign.rows.map(\.id) == ["allowed"], "reject virtual titles and conflicting item or viewer assertions")
        let mixed = try read(#"{"MediaContainer":{"Metadata":[{"ratingKey":"41","type":"movie","title":"Title"},{"ratingKey":41,"type":"movie","title":"Conflict"}]}}"#, plex: true)
        check(mixed.rows.isEmpty, "Plex string and number rating keys conflict")
        let empty = try? read(#"{"MediaContainer":{"size":0,"offset":0,"totalSize":0}}"#, plex: true)
        check(empty?.rows.isEmpty == true && empty?.next == nil, "Plex size zero without Metadata is a clean empty page")
        check((try? read(#"{"MediaContainer":{"size":1}}"#, plex: true)) == nil, "missing nonempty Plex rows are invalid")
        let guid = try read(#"{"Items":[{"Id":"0123456789abcdef0123456789abcdef","Name":"A","Type":"Movie","UserData":{"ItemId":"01234567-89AB-CDEF-0123-456789ABCDEF","Played":false}}]}"#)
        check(guid.rows.count == 1 && guid.rows.first?.played == false, "canonical and dashed forms of the same GUID agree")
        let badDates = try read(#"{"Items":[{"Id":"1","Name":"A","Type":"Movie","DateCreated":"2025-01-01T00:00:00Ztail","PremiereDate":"2025-01-01T25:00:00Z"}]}"#)
        check(badDates.rows.first?.added == nil && badDates.rows.first?.released == nil,
              "out of range or partially parsed timestamps are unknown")
        print("PASS ServerLibraryTests — \(checks) checks")
    }
}
