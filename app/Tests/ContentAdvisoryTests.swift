import Foundation

@main enum ContentAdvisoryTests {
    typealias Guide = ContentAdvisory
    typealias Subject = Guide.Subject

    static func decode(_ json: String) throws -> CoreMetaItem {
        try JSONDecoder().decode(CoreMetaItem.self, from: Data(json.utf8))
    }

    static func provider(_ kind: String, selected: String = "A", requested: String = "A") throws -> CoreMetaItem? {
        let json = #"""
        {"selected":{"metaPath":{"resource":"meta","type":"movie","id":"\#(selected)"}},"metaItems":[
         {"request":{"base":"disabled","path":{"resource":"meta","type":"movie","id":"A"}},
          "content":{"type":"Ready","content":{"id":"A","type":"movie","name":"Disabled"}}},
         {"request":{"base":"other","path":{"resource":"meta","type":"movie","id":"A"}},
          "content":{"type":"Ready","content":{"id":"A","type":"movie","name":"Other"}}},
         {"request":{"base":"preferred","path":{"resource":"meta","type":"movie","id":"\#(requested)"}},
          "content":{"type":"\#(kind)","content":{"id":"A","type":"movie","name":"Preferred"}},
          "retainedWhileLoading":{"type":"Ready","content":{"id":"A","type":"movie","name":"Retained"}}}]}
        """#
        return try JSONDecoder().decode(CoreMetaDetails.self, from: Data(json.utf8)).advisoryMetadata
    }

    static func main() throws {
        let preferred = try provider("Ready")
        let retained = try provider("Loading")
        let wrongRequest = try provider("Ready", requested: "B")
        let wrongSelection = try provider("Ready", selected: "B")
        precondition(preferred?.name == "Preferred" && retained == nil && wrongRequest == nil && wrongSelection == nil)
        print("PASS exact ready selected provider, disabled provider exclusion and retained metadata rejection")
        let item = try decode(#"""
        {"id":"show:one","type":"series","name":"Private title","description":"Severe violence",
         "links":[{"category":"Genres","name":"Horror"},{"category":"imdb","name":"7.9"},
                  {"category":"Content advisories","name":"Language: Moderate","url":"do-not-use"},
                  {"category":"Content advisory","name":"Violence: Mild with details"}],
         "contentAdvisories":[{"category":"sex","severity":"mild","spoiler":true,"notes":"hidden"},
          {"category":"language","severity":"moderate"},{"category":"frightening","severity":"bogus"},
          {"category":"violence","severity":"moderate","spoiler":"no"},false],
         "videos":[{"id":"show:one:0:0","season":0,"episode":0,"overview":"Severe language",
          "contentAdvisories":[{"category":"violence","severity":"severe"},
                               {"category":"substances","severity":"mild","spoiler":true}]},
          {"id":"show:one:0:1","season":0,"episode":1,"contentAdvisories":"bad"}]}
        """#)
        let show = Subject(type: "series", id: item.id)!
        let first = Subject(type: "series", id: item.id, videoID: "show:one:0:0", season: 0, episode: 0)!
        let next = Subject(type: "series", id: item.id, videoID: "show:one:0:1", season: 0, episode: 1)!
        let film = Subject(type: "movie", id: item.id)!
        precondition(show.key != film.key && show.key != first.key && first.key != next.key)
        precondition(Subject(type: "series", id: "show:one", videoID: "show:one:0:0", episode: 0) == nil)
        precondition(Subject(type: "series", id: "show:one", videoID: "show:one", season: 1, episode: 0) == nil)
        precondition(Subject(type: "movie", id: "A", videoID: "B") == nil)
        precondition(Subject(type: "tv", id: "station") == nil && Subject(type: "movie", id: " ") == nil)
        precondition(Subject(type: "movie", id: "a\u{301}")?.key != Subject(type: "movie", id: "á")?.key)
        precondition(Subject(type: "series", id: item.id, videoID: "show:one:0:0", season: 2, episode: 0)!
            .metadata(item).isEmpty)
        let titleRows = show.metadata(item)
        let episodeRows = first.metadata(item)
        precondition(titleRows.count == 2 && titleRows[.language]?.severity == .moderate)
        precondition(titleRows[.sex]?.spoiler == true && titleRows[.violence] == nil)
        precondition(episodeRows.count == 2 && episodeRows[.violence]?.severity == .severe)
        precondition(next.metadata(item).isEmpty && film.metadata(item).isEmpty)
        func sample(_ fields: String) throws -> CoreMetaItem {
            try decode(#"""
            {"id":"show:one","type":"series","name":"A","videos":[
             {"id":"show:one:0:0","season":0,"episode":0,\#(fields),
              "contentAdvisories":[{"category":"violence","severity":"severe"}]}]}
            """#)
        }
        let special = try sample(#""isSpecial":true,"parentId":"show:one""#)
        precondition(first.matches(special) && first.metadata(special)[.violence]?.severity == .severe)
        for key in ["parentId", "seriesID", "titleId", "meta_id", "videoId", "episode_id",
                    "isLive", "live", "isTrailer", "hasScheduledVideos"] {
            let field = #""\#(key)":\#(key.hasSuffix("d") || key.hasSuffix("D") ? #""other""# : "true")"#
            for fields in [field, #""behaviorHints":{\#(field)}"#] {
                let mismatch = try sample(fields)
                precondition(!first.matches(mismatch) && first.metadata(mismatch).isEmpty)
            }
        }
        let wrongTargets = try decode(#"""
        {"id":"show:one","type":"series","name":"A",
        "contentAdvisories":[{"severity":"mild","category":"violence","video_id":"other"}],
        "links":[{"category":"Content advisories","name":"Language: Mild","parentId":"other"}]}
        """#)
        precondition(show.metadata(wrongTargets).isEmpty)
        let plain = try decode(#"{"id":"show:one","type":"series","name":"A"}"#)
        let channel = try decode(#"{"id":"show:one","type":"series","name":"A","hasScheduledVideos":true}"#)
        precondition(!show.matches(channel) && !plain.hasSamePresentation(as: channel))
        let duplicate = try decode(#"""
        {"id":"show:one","type":"series","name":"A","videos":[
        {"id":"show:one:0:0","season":0,"episode":0,"contentAdvisories":[{"category":"sex","severity":"mild"}]},
        {"id":"show:one:0:0","season":0,"episode":1}]}
        """#)
        precondition(first.metadata(duplicate).isEmpty && !first.matches(duplicate))
        precondition(first.matches(item) && !film.matches(item))
        let oversized = String(repeating: #"{"category":"violence","severity":"severe"},"#, count: 32)
        let large = try decode(#"{"id":"show:one","type":"movie","name":"A","contentAdvisories":["# + oversized + "{}]}")
        precondition(film.metadata(large).isEmpty)
        let links = try decode(#"""
        {"id":"show:one","type":"movie","name":"A","links":[
          {"category":"Content advisory","name":"Frightening scenes: Mild"},
          {"category":"Content advisory","name":"Sex and nudity: Moderate"},
          {"category":"Content advisory","name":"Sex and nudity: Severe"},
          {"category":"Rating","name":"Substances: Moderate"}]}
        """#)
        precondition(film.metadata(links).count == 1 && film.metadata(links)[.frightening]?.severity == .mild)
        let malformed = try decode(#"{"id":"show:one","type":"movie","name":"A","contentAdvisories":42}"#)
        precondition(film.metadata(malformed).isEmpty)
        let changed = try decode(#"{"id":"show:one","type":"movie","name":"A","contentAdvisories":[{"category":"sex","severity":"moderate"}]}"#)
        precondition(!malformed.hasSamePresentation(as: changed))
        print("PASS bounded supplied metadata, malformed rows, conflicts, title/episode separation and exact identity")

        let flagged = try decode(#"""
        {"id":"show:one","type":"movie","name":"A","links":[
         {"category":"Content advisory","name":"Violence: Severe","spoiler":true},
         {"category":"Content advisory","name":"Sex and nudity: Mild","spoiler":"false"},
         {"category":"Content advisories","name":"Frightening scenes: Severe","spoiler":null},
         {"category":"Content advisories","name":"Language: Mild","spoiler":false}],
         "contentAdvisories":[{"category":"substances","severity":"moderate","spoiler":null}]}
        """#)
        var privacy = Guide()
        privacy.enabled = true
        let masked = privacy.report(film, metadata: flagged, reveal: false)!
        let unmasked = privacy.report(film, metadata: flagged, reveal: true)!
        let padding = String(repeating: #"{"category":"Genres","name":"Drama"},"#, count: 255)
        let overLimit = try decode(#"{"id":"show:one","type":"movie","name":"A","links":[{"category":"Content advisory","name":"Violence: Mild"},"#
            + padding + #"{"category":"Content advisory","name":"Violence: Severe","spoiler":true}]}"#)
        let safeLink = masked.rows.map(\.category) == [.language] && masked.hidden
        let strictFlags = unmasked.rows.map(\.category) == [.violence, .language]
        let bounded = film.metadata(overLimit).isEmpty
        guard safeLink, strictFlags, bounded else {
            print("FAIL supplied link hidden until reveal", safeLink, "malformed flags excluded", strictFlags,
                  "oversized conflict rejected", bounded)
            exit(1)
        }
        print("PASS link spoiler masking, invalid flag exclusion and oversized conflict rejection")

        let nested = try decode(#"""
        {"id":"show:one","type":"series","name":"A","links":[
          {"category":"Content advisory","name":"Violence: Severe","titleId":"other"},
          {"category":"Content advisory","name":"Language: Mild","spoiler":false,"isSpoiler":true}],
         "contentAdvisories":[{"category":"violence","severity":"severe","videoId":"other"},
          {"category":"sex","severity":"moderate","isSpoiler":true},
          {"category":"frightening","severity":"mild","isSpoiler":0}],
         "videos":[{"id":"show:one:0:0","season":0,"episode":0,"contentAdvisories":[
          {"category":"violence","severity":"severe","episodeId":"other"},
          {"category":"substances","severity":"mild","season":4},
          {"category":"language","severity":"mild","episode":8},
          {"category":"sex","severity":"mild","isSpoiler":true}]}]}
        """#)
        guard privacy.report(show, metadata: nested, reveal: false)?.rows.isEmpty == true,
              privacy.report(first, metadata: nested, reveal: false)?.rows.isEmpty == true,
              privacy.report(show, metadata: nested, reveal: true)?.rows.map(\.category) == [.sex, .language],
              privacy.report(first, metadata: nested, reveal: true)?.rows.map(\.category) == [.sex] else {
            print("FAIL nested identity or secondary spoiler flag accepted without consent")
            exit(1)
        }
        print("PASS nested identity rejection, strict isSpoiler flags and spoiler consent")

        var guide = Guide()
        precondition(guide.report(first, metadata: item, reveal: true) == nil)
        guide.enabled = true
        let hidden = guide.report(first, metadata: item, reveal: false)!
        precondition(hidden.rows.map(\.category) == [.violence] && hidden.hidden)
        precondition(hidden.rows.first?.source == .metadata)
        precondition(hidden.unavailable == [.sex, .language, .frightening])
        let revealed = guide.report(first, metadata: item, reveal: true)!
        precondition(revealed.rows.map(\.category) == [.violence, .substances] && !revealed.hidden)
        precondition(guide.report(next, metadata: item, reveal: true)?.rows.isEmpty == true)
        guide.set(.init(severity: .moderate, spoiler: false), for: .violence, on: first)
        guide.set(.init(severity: .severe, spoiler: true), for: .language, on: first)
        guide.categories = [.violence, .language]
        let edited = guide.report(first, metadata: item, reveal: false)!
        precondition(edited.rows.count == 1 && edited.rows.first?.source == .personal)
        precondition(edited.rows.first?.severity == .moderate && edited.hidden)
        precondition(guide.report(next, metadata: nil, reveal: true)?.rows.isEmpty == true)
        let bytes = try guide.encoded()
        let text = String(decoding: bytes, as: UTF8.self)
        for leak in ["Private title", "show:one", "do-not-use", "notes", "overview"] { precondition(!text.contains(leak)) }
        precondition(Guide.read(bytes) == guide && Guide.read(Data("{}".utf8)) == nil)
        precondition(Guide.read(Data(repeating: 0, count: 500_000)) == nil)
        let noHistory = try Guide.read(bytes)!.encoded()
        _ = guide.report(next, metadata: item, reveal: true)
        precondition(Guide.read(noHistory) == guide)
        guide.set(nil, for: .violence, on: first)
        precondition(guide.report(first, metadata: item, reveal: false)?.rows.first?.source == .metadata)
        guide.categories.removeAll()
        precondition(guide.report(first, metadata: item, reveal: true) == nil)
        print("PASS opt-in, filters, attribution, spoiler masking, local overrides, deletion, no history and bounded storage")

        let owner = UUID(), removed = UUID(), survivor = UUID()
        let storage = Guide.Storage(account: UUID())
        let otherAccount = Guide.Storage(account: UUID())
        let key = storage.key(removed)
        let keys = [storage.key(owner), storage.key(survivor), key, otherAccount.key(removed),
                    key + ".backup", "playback." + removed.uuidString]
        let live: Set<UUID> = [owner, survivor]
        precondition(storage.omitted(in: keys, retaining: [], owner: owner, active: owner).isEmpty)
        precondition(storage.omitted(in: keys, retaining: [survivor], owner: owner, active: survivor).isEmpty)
        precondition(storage.omitted(in: keys, retaining: live, owner: owner, active: removed).isEmpty)
        precondition(storage.omitted(in: keys, retaining: live, owner: owner, active: survivor) == [key])
        let tombstones: Set<String> = [removed.uuidString.lowercased(), owner.uuidString, "malformed"]
        precondition(storage.tombstoned(tombstones, owner: owner) == [key])
        print("PASS authoritative roster omission and tombstone only retire the exact non-owner account/profile guide")

        var starts = Guide.Starts()
        precondition(starts.accept(first))
        precondition(!starts.accept(first))
        precondition(starts.accept(next) && !starts.accept(first))
        precondition(Guide.Duration.allCases.map(\.rawValue) == [0, 5, 10, 15])
        print("PASS once per media across source replacement, rewind and binge transitions")
    }
}
