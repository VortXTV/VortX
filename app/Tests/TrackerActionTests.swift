import Foundation

/// Only typed models, local in-memory state and synthetic responses participate.
@main struct TrackerActionTests {
    static func main() throws {
        let series = TrackerRatingTarget(catalogID: "tt0000123", type: "series")!
        let film = TrackerRatingTarget(catalogID: "tmdb:movie:123", type: "movie")!
        let episode = TrackerRatingTarget(catalogID: "tt0000123", type: "series", season: 0, episode: 3)!
        let stamp = Date(timeIntervalSince1970: 1_700_000_000)
        for malformed in ["tt", "tt0000000", "tt123456", "tmdb:tv:123", "tmdb:1:2", "tmdb:-1", "tmdb:001", "imdb:tt0000123"] {
            precondition(TrackerRatingTarget(catalogID: malformed, type: "movie") == nil)
        }
        precondition(TrackerRatingTarget(catalogID: "tmdb:movie:123", type: "series") == nil)
        precondition(TrackerRatingTarget(catalogID: "tmdb:123", type: "movie", season: 1, episode: 2) == nil)
        precondition(TrackerRatingTarget(catalogID: "tmdb:123", type: "series", episode: 2) == nil)
        precondition(TrackerRatingTarget(catalogID: "tmdb:123", type: "series", season: 1, episode: 0) == nil)
        precondition(episode.matches(videoID: "tt0000123:0:3", rows: [("tt0000123:0:3", 0, 3, true)]))
        precondition(!episode.matches(videoID: "tt0000789:0:3", rows: [("tt0000789:0:3", 0, 3, true)]))
        precondition(!episode.matches(videoID: "episode", rows: [("episode", 0, 3, true), ("duplicate", 0, 3, true)]))
        precondition(!episode.matches(videoID: "episode", rows: [("episode", 0, 3, false)]))
        precondition(TrackerChange(.simkl, episode, .rate(7)) == nil)
        precondition(TrackerChange(.trakt, episode, .remove) == nil)
        precondition(TrackerChange(.trakt, series, .drop) == nil)
        precondition(TrackerChange(.simkl, film, .drop) == nil)
        precondition(TrackerChange(.simkl, episode, .drop) == nil)
        precondition(TrackerChange(.trakt, episode, .rate(0)) == nil)
        precondition(TrackerChange(.trakt, film, .rate(11)) == nil)
        let rate = TrackerChange(.trakt, episode, .rate(7))!
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let nested = String(decoding: try encoder.encode(rate.traktItems(at: stamp)!), as: UTF8.self)
        precondition(nested == #"{"shows":[{"ids":{"imdb":"tt0000123"},"seasons":[{"episodes":[{"number":3,"rating":7}],"number":0}]}]}"#)
        let approved = #"{"added":{"movies":0,"episodes":1,"shows":0},"not_found":{"episodes":[],"shows":[],"movies":[]}}"#
        precondition(rate.confirms(201, Data(approved.utf8)))
        precondition(!rate.confirms(200, Data(approved.utf8)))
        for malformed in [
            #"{}"#, #"{"added":{"shows":1},"not_found":{"shows":[]}}"#,
            #"{"added":{"episodes":1,"shows":1},"not_found":{"episodes":[]}}"#,
            #"{"added":{"episodes":1,"episodes":1},"not_found":{"episodes":[]}}"#,
            #"{"added":{"episodes":1},"not_found":{"episodes":[],"shows":[{}]}}"#,
            #"{"added":{"episodes":1.0},"not_found":{"episodes":[]}}"#
        ] { precondition(!rate.confirms(201, Data(malformed.utf8))) }

        let drop = TrackerChange(.simkl, series, .drop)!
        let dropped = String(decoding: try encoder.encode(drop.dropItems!), as: UTF8.self)
        precondition(dropped == #"{"shows":[{"ids":{"imdb":"tt0000123"},"to":"dropped"}]}"#)
        let receipt = #"{"added":{"movies":[],"shows":[{"ids":{"imdb":"tt0000123"},"type":"show","to":"dropped"}]},"not_found":{"movies":[],"shows":[]}}"#
        precondition(drop.confirms(201, Data(receipt.utf8)))
        precondition(!drop.confirms(200, Data(receipt.utf8)))
        for replacement in [(#""type":"show""#, #""type":"movie""#), (#""type":"show""#, #""type":"episode""#), ("dropped","completed"), ("tt0000123","tt0000456"), ("[]","[{}]"), ("added","deleted")] {
            precondition(!drop.confirms(201, Data(receipt.replacingOccurrences(of: replacement.0, with: replacement.1).utf8)))
        }
        let simkl = TrackerChange(.simkl, film, .rate(8))!
        let confirmed = #"{"added":{"shows":0,"movies":1,"statuses":[{"request":{"ids":{"tmdb":"123"},"rating":8},"response":{"status":"completed"}}]},"not_found":{"movies":[],"shows":[]}}"#
        precondition(simkl.confirms(201, Data(confirmed.utf8)))
        guard !simkl.confirms(201, Data(confirmed.replacingOccurrences(of: #""shows":0,"#, with: "").utf8)),
              !simkl.confirms(201, Data(confirmed.replacingOccurrences(of: #","shows":[]"#, with: "").utf8)) else {
            print("A missing SIMKL result or not_found bucket cannot confirm a change")
            exit(1)
        }
        precondition(!simkl.confirms(201, Data(confirmed.replacingOccurrences(of: "123", with: "124").utf8)))
        precondition(!simkl.confirms(201, Data(confirmed.replacingOccurrences(of: "8", with: "7").utf8)))
        let cleared = #"{"deleted":{"movies":1,"shows":0},"not_found":{"movies":[],"shows":[]}}"#
        precondition(TrackerChange(.simkl, film, .remove)!.confirms(201, Data(cleared.utf8)))
        precondition(TrackerChange(.trakt, film, .remove)!.confirms(200, Data(cleared.utf8)))
        precondition(!TrackerChange(.trakt, series, .remove)!.confirms(200, Data(cleared.utf8)))
        print("PASS tracker title and episode identity, provider support, wire bodies and strict receipts")
    }
}
