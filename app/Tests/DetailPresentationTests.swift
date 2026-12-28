import Foundation

// Only the network boundary is substituted. All rows are synthetic.
enum ApiKeys {
    static func effectiveTMDBKey() -> String { "" }
}
enum VortXRatingsClient {
    static let base = ""
    static let isEnabled = true
    static func episodes(seriesID: String, season: Int) async -> [Int: EpisodeScores]? {
        seriesID == "tt9000003" ? [0: EpisodeScores(imdb: 4), 1: EpisodeScores(imdb: .infinity, tmdb: -2),
                                 2: EpisodeScores(imdb: 8.8, tmdb: 444)] : nil
    }
}

extension TMDBClient {
    static func get(_ path: String) async -> [String: Any]? {
        if path.hasPrefix("/find/tt9000002") { return ["tv_results": [["id": 1], ["id": 2]]] }
        if path.hasPrefix("/find/") { return ["tv_results": [["id": 9]], "movie_results": [["id": 8]]] }
        if path.hasPrefix("/movie/8?") { return ["id": 8, "budget": true, "revenue": 231200] }
        if path.hasPrefix("/tv/9/season/1?") {
            let guest: [String: Any] = ["id": 5, "name": "Fox", "character": "Guide"]
            return ["season_number": 1, "episodes": [
                ["show_id": 9, "season_number": 1, "episode_number": 1, "vote_average": 8.3, "vote_count": 20, "guest_stars": [guest]],
                ["show_id": 9, "season_number": 1, "episode_number": 2, "vote_average": 9.9, "vote_count": 2, "guest_stars": [guest]],
                ["show_id": 9, "season_number": 1, "episode_number": 3, "guest_stars": [guest]],
                ["show_id": 9, "season_number": 1, "episode_number": 3, "guest_stars": [guest]],
                ["show_id": 4, "season_number": 1, "episode_number": 4, "guest_stars": [guest]],
                ["show_id": 9, "season_number": 2, "episode_number": 5, "guest_stars": [guest]]
            ]]
        }
        if path.hasPrefix("/tv/9/aggregate_credits?") {
            return ["id": 9, "cast": [
                ["id": 5, "name": "Fox", "roles": [["character": "Guide"], ["character": "Pilot"]]],
                ["id": 5, "name": "Fox", "character": "Doctor"],
                ["id": 5, "name": "Fox", "character": "Guide"],
                ["id": 6, "name": "Fox", "character": "Lead"],
                ["name": "Fox", "character": "Guest", "profile_path": "https://example.invalid/a"],
                ["id": true, "name": "Fox", "character": "Extra"]
            ]]
        }
        return nil
    }
}

@main enum DetailPresentationTests {
    static func main() async throws {
        let rich = #"""
        {"id":"tt9000001","type":"series","name":"Show","cast":[{"name":"F","character":"C","role":"R","roles":[
            {"character":null,"role":"Guest"},{"character":"Pilot","role":"Voice"},
            "Visitor","Visitor","https://example.invalid",{"role":"No","job":"Writer"}]}],
         "videos":[{"id":"tt9000001:1:1","season":1,"episode":1,"guest_stars":[{"name":"G","roles":["Guest",{"role":"Child"}]}]}]}
        """#
        let richItem = try JSONDecoder().decode(CoreMetaItem.self, from: Data(rich.utf8))
        guard richItem.detailCastCredits.first?.roleNames == ["C", "R", "Guest", "Pilot", "Voice", "Visitor"],
              richItem.episodeGuests["tt9000001:1:1"]?.first?.roleNames == ["Guest", "Child"] else {
            print("FAIL lost distinct role or displayed ineligible label")
            exit(1)
        }
        let cast = await TMDBClient.credits(imdbID: "tt9000001", type: "series")!.cast
        guard cast.map(\.id) == [5, 6, -5, -6] else {
            print("FAIL: repeated provider identity was displayed more than once")
            exit(1)
        }
        precondition(cast[0].roleNames == ["Guide", "Pilot", "Doctor"] && cast[2].profileURL == nil)
        let missing = TMDBClient.CastMember.read([["name": "Provider", "character": "Friend"]])
        let local = DetailPresentation.cast(from: [.init(name: "Add-on", character: "Pilot")])
        guard Set((local + missing).map(\.id)).count == 2 else {
            print("FAIL: unlinked provider and local cast rows have the same ID")
            exit(1)
        }
        let amounts = await TMDBClient.details(imdbID: "tt9000001", type: "movie")
        precondition(amounts?.budget == 0 && amounts?.revenue == 231200)
        let withCurrency = #"{"id":"film","name":"Film","type":"movie","currency":"GBP","budget":3500}"#
        let supplied = try JSONDecoder().decode(CoreMetaItem.self, from: Data(withCurrency.utf8))
        let unknown = try JSONDecoder().decode(CoreMetaItem.self, from: Data(withCurrency.replacingOccurrences(of: "GBP", with: "???").utf8))
        precondition(supplied.boxOffice?.currency == "GBP" && supplied.boxOffice?.budget == 3500 && unknown.boxOffice == nil)
        precondition(DetailPresentation.amounts(supplied.boxOffice, tmdb: amounts)?.revenue == nil)
        precondition(DetailPresentation.amounts(nil, tmdb: amounts)?.currency == "USD")
        let season = await TMDBClient.detailSeason(metaID: "tt9000001", season: 1)
        precondition(season.scores == [1: EpisodeScores(tmdb: 83)])
        precondition(season.guests.keys.sorted() == [1, 2], "wrong series, season and duplicate rows are excluded")
        let other = await TMDBClient.detailSeason(metaID: "tt9000002", season: 1)
        precondition(other.guests.isEmpty)
        let first = await TMDBClient.detailSeason(metaID: "tt9000003", season: 1)
        let wrong = await TMDBClient.detailSeason(metaID: "tt9000001?other", season: 1)
        guard first.guests.isEmpty && first.scores == [2: EpisodeScores(imdb: 8.8)], wrong == DetailSeason() else {
            print("FAIL invalid episode authority or malformed score entered details")
            exit(1)
        }

        let json = #"""
        {"id":"tt9000001","type":"series","name":"Show","original_language":"fr",
          "images":{"logos":[{"iso_639_1":"en","file_path":"/A.png"},{"iso_639_1":"fr","file_path":"/B.png"},
                             {"iso_639_1":"es","file_path":"/a.png?key=1"}]},
          "cast":[{"name":"Fox","character":"Regular"},{"name":"Fox","roles":[{"character":"Spirit"},{"character":"Child"}]}],
          "videos":[
            {"id":"tt9000001:1:1","season":1,"episode":1,"overview":"Whales","guestStars":[
              {"id":5,"name":"Fox","character":"Unknown","profile_path":"/face.png"},
              {"name":"https://example.invalid"},{"name":"Bad","job":"Writer"}]},
            {"id":"tt9000001:1:2","season":1,"episode":2,"guest_stars":["Kit"]},
            {"id":"tt9000001:1:3","season":1,"episode":3,"guest_stars":["Eel"],"seriesId":"other"},
            {"id":"tt9000001:1:4","season":1,"episode":4,"guest_stars":["New"],"released":"2199-01-01"}
          ]}
        """#
        let withheld = #"""
        {"id":"tt9000001","type":"series","name":"Show","original_language":"fr",
         "images":{"logos":[{"iso_639_1":"en","file_path":"/A.png"},{"iso_639_1":"fr","file_path":"/B.png","hidden":true}]},
         "links":[{"category":"cast","name":"Private","hidden":true}],
         "cast":[{"name":"Unlisted","hidden":true},{"name":"Visible","roles":[{"character":"Secret","spoiler":true},{"character":"Guide"}]}],
         "videos":[{"id":"1","guest_stars":[{"name":"Secret","ageRestricted":true},{"name":"Guest"}]},
                   {"id":"2","hidden":true,"guest_stars":["Private"]}]}
        """#
        let limited = try JSONDecoder().decode(CoreMetaItem.self, from: Data(withheld.utf8))
        precondition(limited.detailCastCredits.map(\.name) == ["Visible"])
        precondition(limited.detailCastCredits.first?.roleNames == ["Guide"] && limited.originalDetailLogo == nil)
        precondition(limited.episodeGuests["1"]?.map(\.name) == ["Guest"] && limited.episodeGuests["2"] == nil)
        let item = try JSONDecoder().decode(CoreMetaItem.self, from: Data(json.utf8))
        let videos = item.videos!
        let fields = #""id":"tt9000001:1:1","season":1,"episode":1,"overview":"Story","thumbnail":"still""#
        func record(_ titlePolicy: String, _ episodePolicy: String) throws -> CoreMetaItem {
            let body = #"{"id":"tt9000001","name":"Test","type":"series",\#(titlePolicy)"videos":[{\#(episodePolicy)\#(fields)}]}"#
            return try JSONDecoder().decode(CoreMetaItem.self, from: Data(body.utf8))
        }
        let regular = try record("", "")
        let firstId = regular.videos![0].id
        precondition(!season.cast(in: regular, episode: 1, id: firstId).isEmpty)
        for flag in [#""hidden":true,"#, #""behaviorHints":{"ageRestricted":true},"#,
                     #""links":[{"category":"ageRestricted","name":"yes"}],"#, #""certification":"NC-17","#] {
            for value in [try record(flag, ""), try record("", flag)] {
                precondition(!value.hasSamePresentation(as: regular))
                let row = value.videos![0]
                precondition(row.id == firstId && row.overview == nil && row.thumbnail == nil)
                let copy = row.preview(showTitle: true, showOverview: true, showArtwork: true)
                precondition(copy == row && !copy.permitsDetailPreview)
                let masked = regular.videos![0].preview(showTitle: false, showOverview: false, showArtwork: false)
                precondition(masked.overview == nil && masked.thumbnail == nil && masked.id == firstId)
                precondition(regular.videos![0].overview == "Story" && regular.videos![0].thumbnail == "still")
                precondition(season.cast(in: value, episode: 1, id: firstId).isEmpty)
                precondition(season.rows(for: value, season: 1, watched: [firstId], revealed: [firstId], hidden: [], spoilerSafe: false).isEmpty)
            }
        }
        precondition(item.detailCastCredits.map(\.name) == ["Fox","Fox"])
        precondition(item.detailCastCredits.last?.roleNames == ["Spirit", "Child"])
        precondition(item.originalDetailLogo == "https://image.tmdb.org/t/p/w500/B.png")
        for bad in ["missing", "fr", "../B"] {
            let noVariant = json.replacingOccurrences(of: bad == "fr" ? "/B.png" : #""original_language":"fr""#,
                with: bad == "fr" ? "/A.png" : #""original_language":""# + bad + #"""#)
            let result = try JSONDecoder().decode(CoreMetaItem.self, from: Data(noVariant.utf8))
            precondition(result.originalDetailLogo == nil)
        }

        let choice = LocalizedMeta(title: "", posterPath: "", logoPath: "/A.png")
        let old = try JSONDecoder().decode(LocalizedMeta.self, from: Data(#"{"title":"Hi","posterPath":"","logoPath":"/A.png"}"#.utf8))
        precondition(old.originalLogo(type: "movie") == nil)
        let data: [String: Any] = ["id": 4, "imdb_id": "tt9000001", "original_language": "en", "images": ["logos": [
            ["iso_639_1": "es", "file_path": "/A.png"], ["iso_639_1": "en", "file_path": "/Z.png"]]]]
        var known = choice
        known.admitOriginalLogo(data, id: "tt9000001", kind: "movie", number: "4", language: "es")
        precondition(known.originalLogo(type: "movie") == "https://image.tmdb.org/t/p/w500/Z.png")
        precondition(known.originalLogo(type: "series") == nil)
        var privateLogo = data
        privateLogo["images"] = ["logos": [["iso_639_1": "es", "file_path": "/A.png"],
            ["iso_639_1": "en", "file_path": "/Z.png", "hidden": true]]]
        known.admitOriginalLogo(privateLogo, id: "tt9000001", kind: "movie", number: "4", language: "es")
        precondition(known.originalLogo(type: "movie") == nil)
        let safeCast = TMDBClient.CastMember.read([
            ["name": "Guest", "roles": [["character": "Plot", "spoiler": true], ["character": "Guide"]]],
            ["name": "Private", "hidden": true], ["name": "Private", "ageRestricted": true]])
        precondition(safeCast.map(\.name) == ["Guest"] && safeCast[0].roleNames == ["Guide"])
        for (id, kind, number, language) in [("tt9000002", "movie", "4", "es"), ("tt9000001", "movie", "3", "es"),
                                            ("tt9000001", "movie", "4", "en"), ("tmdb:tv:5", "tv", "4", "es")] {
            var denied = choice
            denied.admitOriginalLogo(data, id: id, kind: kind, number: number, language: language)
            precondition(denied == choice)
        }
        let conflicting = json.replacingOccurrences(of: #""original_language":"fr""#, with: #""original_language":"fr","originalLanguage":"en""#)
        let unclear = try JSONDecoder().decode(CoreMetaItem.self, from: Data(conflicting.utf8))
        let broken = DetailPresentation.read(Data("invalid".utf8))
        guard unclear.originalDetailLogo == nil, broken.hideCast, broken.hideSynopsis else {
            print("FAIL contradictory language or malformed spoiler choices")
            exit(1)
        }
        let fallback = DetailSeason()
        let guests = fallback.rows(for: item, season: 1, watched: [], revealed: [], hidden: [], spoilerSafe: false)
        precondition(guests.count == 2 && guests.map(\.member.name) == ["Fox", "Kit"])
        precondition(guests.allSatisfy { $0.member.id < 0 && $0.member.profileURL == nil })
        let attached = season.rows(for: item, season: 1, watched: [videos[0].id], revealed: [], hidden: [], spoilerSafe: true)
        precondition(attached.filter { $0.member.id == 5 }.first?.targets.map(\.episode) == [1])
        let exposed = season.rows(for: item, season: 1, watched: [videos[0].id], revealed: [videos[1].id], hidden: [], spoilerSafe: true)
        precondition(exposed.filter { $0.member.id == 5 }.first?.targets.map(\.episode) == [1, 2])
        precondition(season.rows(for: item, season: 1, watched: [videos[0].id], revealed: [], hidden: [videos[0].id], spoilerSafe: true).isEmpty)
        for extra in [#"{"id":"tt9000001:1:1","season":2,"episode":3}"#, #"{"id":"other","season":1,"episode":1}"#] {
            let ambiguous = json.replacingOccurrences(of: #""videos":["#, with: #""videos":["# + extra + ",")
            let duplicate = try JSONDecoder().decode(CoreMetaItem.self, from: Data(ambiguous.utf8))
            precondition(season.rows(for: duplicate, season: 1, watched: [videos[0].id], revealed: [], hidden: [],
                                     spoilerSafe: true).isEmpty)
        }
        var nav = EpisodeNavigator()
        nav.search("Whales")
        let filtered = EpisodeDetailPage(navigation: nav, selected: videos, available: videos, season: 1, spoilerSafe: false,
            watched: [], ratings: [:], ratingSeason: nil, ratingTitle: nil, title: item.id, hideSynopsis: true)
        precondition(filtered.episodes.isEmpty)

        let selected = DetailPresentation.Reveal(title: item.id, video: videos[0], profile: UUID())
        precondition(selected.matches(title: item.id, video: videos[0], profile: selected.profile))
        precondition(!selected.matches(title: "other", video: videos[0], profile: selected.profile))
        precondition(!selected.matches(title: item.id, video: videos[1], profile: selected.profile))
        precondition(!selected.matches(title: item.id, video: videos[0], profile: UUID()))
        let long = String(repeating: "Line with 🌊 and punctuation. ", count: 130) + String(repeating: "x", count: 991)
        let chunks = DetailPresentation.paragraphs(long)
        precondition(chunks.joined() == long && chunks.allSatisfy { !$0.isEmpty && $0.count <= 250 })
        var settings = DetailPresentation()
        precondition(!settings.hideCast && !settings.hideSynopsis && !settings.preferOriginalArtwork)
        settings.hideCast = true
        precondition(!settings.hideSynopsis && settings.hideCast)
        settings.hideCast = false
        settings.hideSynopsis = true
        settings.move(.related, by: -1)
        let roundTrip = DetailPresentation.read(try JSONEncoder().encode(settings))
        precondition(roundTrip == settings && !roundTrip.hideCast && roundTrip.order.last == .extras)
        settings.order = [.related, .related]
        let invalid = try JSONEncoder().encode(settings)
        precondition(DetailPresentation.read(invalid).order == DetailPresentation.Section.allCases)
        precondition(DetailPresentation.page(0, count: 41) == 0..<20)
        precondition(DetailPresentation.page(1, count: 41) == 20..<40)
        precondition(DetailPresentation.page(2, count: 41) == 40..<41)
        precondition(DetailPresentation.page(Int.max, count: 20) == 0..<20)
        precondition(DetailPresentation.page(99, count: 0).isEmpty)
        print("PASS detail roles, genuine artwork, season and currency admission, guest links, spoiler-safe search, sections and paging")
    }
}
