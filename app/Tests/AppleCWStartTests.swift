import Foundation

@main
enum AppleCWStartTests {
    /// A random code in the address proves nothing about an episode. A readable name still does.
    static func checkCodesInAddresses() {
        func permits(_ path: String, movie: Bool = false) -> Bool {
            AppleCWCard.permitsMediaLocation(URL(string: "https://example.invalid/" + path)!,
                                             season: movie ? nil : 2, episode: movie ? nil : 3)
        }
        let right = "/Example.S02E03.Arrival.1080p.BluRay-Group.mkv"
        for path in ["stream/xZ2J-hGkta4X9-2aY2elUR", "stream/7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5",
                     "proxy/e.wjTwF0benMXNIwaSE6gzqI.-o47BjNXSUjDKFBI7pd0x0" + right,
                     "dl/Ep8z5UafTvEUpZBmlICBKm" + right, "dl/zF9x0DpY-07XKwD4JB4hOd.mkv"] {
            precondition(permits(path), path)
        }
        precondition(permits("dl/zF9x0DpY-07x12wD4JB4hOd.mkv", movie: true), "a code is no episode label on a movie")
        // The same draws on every run. Long codes carry a chance pattern most of the time.
        var seed: UInt64 = 20_261_230
        let letters = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        func code(_ count: Int) -> String {
            String((0..<count).map { _ in
                seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return letters[Int(seed >> 58)]
            })
        }
        for size in [43, 128, 400] {
            let refused = (0..<200).filter { _ in !permits("proxy/e.\(code(size)).\(code(size))" + right) }.count
            precondition(refused * 100 <= 200, "\(refused) of 200 right files refused at \(size) characters")
        }
        let long = "e." + code(400)
        for path in ["proxy/\(long)/Example.S02E04.mkv", "proxy/\(long)/Season%202/Episode%204.mkv", "Example.S01E03/\(code(43)).mkv",
                     "dl/q8Zt3-S02E04-kV7xL2mPw9Rb.mkv", "dl/Example%2FS02E04.mkv", "dl/\(code(43)).torrent",
                     "The_Office_US_S02E04_Health_Care_1080p_BluRay_x265-Group.mkv", "Example-Show-2x04-720p-HDTV-x264-LOL.mkv",
                     "S02E04_1080p_x264_DDP5_10bit_HDR10.mkv", "2x04_1080p_x265_10bit_AAC5.mkv", "S02E04-DDP5-1-H264-WEB-DL-1080p.mkv",
                     "MyShowS02E04MULTi1080pWEBx265-TEAM.mkv"] {
            precondition(!permits(path), path)
        }
        // Every number inside a code counts, not only the first one, and so do the separators around it.
        let k = "xZ2JhGkta4X92aY2elURIYQa"
        for path in ["dl/\(k)-S02E03-\(k)-S02E04-\(k).mkv", "dl/\(k)-S02E04-\(k)-S02E03-\(k).mkv", "dl/\(k)?filename=\(k)-S02E03-\(k)-S02E04.mkv",
                     "dl/\(k)-S2E4-\(k).mkv", "dl/\(k)-Episode-04-\(k).mkv", "dl/\(k)-ep4-\(k).mkv", "dl/\(k)-2x4-\(k).mkv", "dl/\(k)_S02E03-E04_\(k).mkv",
                     "dl/\(k)-S02E03-04-\(k).mkv", "dl/\(k)S02E04.mkv", "dl/\(k)-S02E03E04-\(k).mkv"] {
            precondition(!permits(path), path)
        }
        for path in ["dl/\(k)-S02E03-\(k).mkv", "dl/\(k)-S2E3-\(k).mkv", "dl/\(k)-Episode-03-\(k).mkv", "dl/\(k)-2x03-\(k).mkv",
                     "dl/S02E03-\(k)_04-\(k).mkv", "dl/\(k)?filename=\(k)-S02E03-\(k).mkv"] {
            precondition(permits(path), path)
        }
        precondition(!permits("dl/q8Zt3-S02E04-kV7xL2mPw9Rb.mkv", movie: true))
    }

    static func main() throws {
        let tv = try String(contentsOfFile: "app/SourcesTV/HomeView.swift", encoding: .utf8)
        let touch = try String(contentsOfFile: "app/SourcesiOS/iOSRootView.swift", encoding: .utf8)
        guard tv.contains("AppleCWSourceResolver.resolve("), touch.contains("AppleCWSourceResolver.resolve(") else {
            print("FAIL a Continue Watching press without a stored request opens Details before resolving a source")
            exit(1)
        }
        guard tv.contains("onUnavailable: { resolveResume(item) }"),
              touch.contains("headers: launch.ref == nil ? stream.requestHeaders : nil"),
              touch.contains("iOSLibraryCWDetailTarget") else {
            print("FAIL stale download, resolved source headers or Library offset")
            exit(1)
        }
        let resolver = try String(contentsOfFile: "app/SourcesShared/AppleCWSourceResolver.swift", encoding: .utf8)
        guard resolver.contains("appleCWPlayEpisodes(for:"),
              tv.contains("manualSource = fallback"),
              touch.contains("path.append(fallback)"),
              !tv.contains("no current source, opening details") else {
            print("FAIL an automatic Play miss must keep the exact episode instead of falling back to the series list")
            exit(1)
        }
        typealias Row = AppleCWSeriesEpisode
        let series = "tt1234567"
        let one = Row(id: series + ":1:1", season: 1, episode: 1)
        let two = Row(id: series + ":1:2", season: 1, episode: 2)
        let three = Row(id: series + ":1:3", season: 1, episode: 3)
        let nextSeason = Row(id: series + ":2:1", season: 2, episode: 1)
        func card(_ video: String? = nil, offset: Double = 65.75, upNext: Bool = false, movie: Bool = false) -> AppleCWCard {
            AppleCWCard(id: series, type: movie ? "movie" : "series", videoID: video, seconds: offset, upNext: upNext)
        }
        let pressID = UUID(), owner = UUID()
        let pending = AppleCWPendingPlay(requestID: pressID, card: card(one.id), owner: owner)
        precondition(pending.matches(pressID, card: card(one.id), owner: owner))
        precondition(!pending.matches(nil, card: card(one.id), owner: owner))
        precondition(!pending.matches(UUID(), card: card(one.id), owner: owner))
        precondition(!pending.matches(pressID, card: card(one.id), owner: UUID()))
        precondition(!pending.matches(pressID, card: card(two.id), owner: owner))
        precondition(!pending.matches(pressID, card: card(one.id, offset: 66), owner: owner))
        precondition(!pending.matches(pressID, card: card(one.id, upNext: true), owner: owner))
        let now = Date(timeIntervalSince1970: 10_000)
        let floor = AppleCWCard.minimumHeight(savedRank: 1080, chosenRank: 4000, measuredHeight: 2160)
        precondition(floor == 2160 && 1080 < floor, "a remembered 4K label admits 2160 lines and rejects 1080")
        precondition(AppleCWCard.minimumHeight(savedRank: 4000, chosenRank: 1080, measuredHeight: nil) == 2160)
        precondition(AppleCWCard.minimumHeight(savedRank: 720, chosenRank: 1080, measuredHeight: 1440) == 1440)
        precondition(AppleCWCard.minimumHeight(savedRank: nil, chosenRank: nil, measuredHeight: nil) == 0)
        precondition(AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?expires=12345")!, now: now))
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?expires=1234")!, now: now))
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?e=1234")!, now: now))
        precondition(AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?e=12345")!, now: now))
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?exp=broken")!, now: now))
        for prefix in ["X-Amz-", "X-Goog-"] {
            let signed = "https://example.invalid/file?" + prefix + "Date=19700101T000000Z&" + prefix + "Expires="
            precondition(AppleCWCard.permitsPlaybackURL(URL(string: signed + "12345")!, now: now))
            precondition(!AppleCWCard.permitsPlaybackURL(URL(string: signed + "1234")!, now: now))
            precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?" + prefix + "Expires=100")!))
        }
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file#private")!))
        for suffix in ["s=1&e=2", "s=1&e=2&expires=12345", "e=2&season=1&exp=12345"] {
            precondition(AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?" + suffix)!, now: now),
                         "episode coordinates are not timestamps")
        }
        for suffix in ["s=1&e=2&expire=1", "s=1&e=2&expiry=bad", "s=1&e=2&exp=1234", "s=1&e=bad"] {
            precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "https://example.invalid/file?" + suffix)!, now: now),
                         "coordinates cannot hide an expired or invalid deadline")
        }
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "file:///unowned")!))
        precondition(!AppleCWCard.permitsPlaybackURL(URL(string: "magnet:?xt=synthetic")!))
        precondition(!AppleCWCard.permitsMedia("Seaside.S01E02.Sample.mkv", season: 1, episode: 2))
        precondition(!AppleCWCard.permitsMedia("/TRAILER.mp4", season: nil, episode: nil))
        precondition(!AppleCWCard.permitsMedia("/Season%202/Episode%202.mp4", season: 1, episode: 2))
        precondition(!AppleCWCard.permitsMedia("/Season%201/Episode%203.mp4", season: 1, episode: 2))
        precondition(AppleCWCard.permitsMedia("/Season%201/Episode%202.mp4", season: 1, episode: 2))
        precondition(AppleCWCard.permitsMedia("/Trailer.Park.Boys.S01E02.mp4", season: 1, episode: 2))
        for title in ["The.Last.Episode", "Inside.The.Episode", "The.Final.Ep", "Episode"] {
            for resolution in ["480p", "720p", "1080i", "1080p", "2160P", "4K", "8k"] {
                let suffix = "\(title).\(resolution).WEB-DL-Group.mkv"
                let right = URL(string: "https://example.invalid/Example.S01E02." + suffix)!
                precondition(AppleCWCard.permitsMediaLocation(right, season: 1, episode: 2))
                precondition(!AppleCWCard.permitsMediaLocation(right, season: 1, episode: 3))
                precondition(!AppleCWCard.permitsMedia("Example.S01E02." + suffix + "/EP03.mp4", season: 1, episode: 2))
            }
        }
        for (file, number) in [("One Piece - Episode 1080 [1080p].mkv", 1080), ("Example.Ep.720.mkv", 720)] {
            precondition(AppleCWCard.permitsMedia(file, season: 1, episode: number))
            precondition(!AppleCWCard.permitsMedia(file, season: 1, episode: 2))
        }
        precondition(!AppleCWCard.permitsMedia("Example.Ep.333p.mkv", season: 1, episode: 2))
        precondition(!AppleCWCard.permitsMedia("Example.Episode.1080.720p.mkv", season: 1, episode: 2))
        precondition(!AppleCWCard.permitsMedia("Example.Episode.3.1080p.mkv", season: 1, episode: 2))
        precondition(AppleCWCard.permitsMedia("/media/1080p.mkv", season: nil, episode: nil))
        func acceptsMember(_ query: String) -> Bool {
            let location = URL(string: "https://example.invalid/stream?" + query)!
            return AppleCWCard.permitsMediaLocation(location, season: 1, episode: 2)
        }
        for query in ["s=01&e=02", "season=1&episode=2", "Episode=2&S=1&e=4102444800",
                      "s=signature&e=4102444800", "s=1&e=2&expires=4102444800"] {
            precondition(acceptsMember(query), query)
        }
        for query in ["s=1&e=3", "s=0&episode=2", "s=1&e=2&E=2", "s=1&season=1&e=2", "season=1&e=2&episode=3",
                      "season=1&episode=bad", "s=1&e=0", "season=bad&episode=2", "season=1&episode=3&e=4102444800"] {
            precondition(!acceptsMember(query), query)
        }
        for query in ["s=1&e=2", "Season=1&Episode=2"] {
            let movie = URL(string: "https://example.invalid/stream?" + query)!
            precondition(!AppleCWCard.permitsMediaLocation(movie, season: nil, episode: nil))
        }
        precondition(!acceptsMember("filename=Seaside.S01E03.mkv"))
        precondition(!acceptsMember("File=S01E02.mkv&file=S01E03.mkv"))
        precondition(!acceptsMember("path=Season+2%2FEpisode+2.mp4"))
        precondition(!acceptsMember("name=Sample.mp4"))
        precondition(!acceptsMember("name=Show.7Z"))
        precondition(acceptsMember("file=Show.S01E02.mkv&opaque=S02E17.7z"))
        checkCodesInAddresses()
        let movie = card(movie: true)
        precondition(AppleCWCard.isMovieVideo(series, season: nil, episode: nil))
        precondition(!AppleCWCard.isMovieVideo(one.id, season: nil, episode: nil))
        precondition(!AppleCWCard.isMovieVideo("opaque", season: 1, episode: 2))
        precondition(!AppleCWCard.isMovieLabel("Some.title.S01E02.1080p.mkv"))
        precondition(!AppleCWCard.isMovieLabel("series 1x02"))
        precondition(AppleCWCard.isMovieLabel("Movie.2024.1920x1080.mkv"))
        precondition(movie.target(in: []) == .init(id: series, seconds: 65.75, episode: nil))
        precondition(card(one.id, movie: true).target(in: []) == nil)
        precondition(card("tt9999999", movie: true).target(in: []) == nil)
        precondition(card(offset: .nan, movie: true).target(in: []) == nil)
        precondition(card(offset: -1, movie: true).target(in: []) == nil)
        precondition(card(one.id, offset: 0).target(in: [one])?.seconds == 0)
        precondition(card(two.id).target(in: [three, one, two]) == .init(id: two.id, seconds: 65.75, episode: two))
        precondition(card(two.id).target(in: [one]) == nil && card().target(in: [one]) == nil)
        precondition(card(two.id).target(in: [two, two]) == nil)
        precondition(card(two.id).target(in: [two, Row(id: "alternate", season: 1, episode: 2)]) == nil)
        precondition(card(one.id).target(in: [Row(id: one.id, season: 2, episode: 2)]) == nil)
        let zero = card(one.id, offset: 0)
        precondition(zero.target(in: [one, two], watched: [one.id])?.id == two.id)
        precondition(zero.target(in: [one], watched: [one.id]) == nil)
        let custom = AppleCWCard(id: "custom:123", type: "series", videoID: "custom:123:1:2", seconds: 100, upNext: false)
        precondition(!custom.matches(type: "series", videoID: "custom:123:1:2", season: 2, episode: 1))
        precondition(custom.target(in: [.init(id: "custom:123:1:2", season: 2, episode: 1)]) == nil)
        let otherTitle = AppleCWCard(id: "custom:123", type: "series", videoID: "custom:456:1:2", seconds: 100, upNext: false)
        precondition(otherTitle.target(in: [.init(id: "custom:456:1:2", season: 1, episode: 2)]) == nil)
        let finished = card(one.id, offset: 0, upNext: true)
        precondition(finished.target(in: [two, one]) == .init(id: two.id, seconds: nil, episode: two))
        precondition(finished.target(in: [one, nextSeason])?.id == nextSeason.id)
        precondition(finished.target(in: [one]) == nil && finished.target(in: []) == nil)
        precondition(finished.target(in: [three, one]) == nil)
        precondition(finished.target(in: [one, two], unavailable: [two.id]) == nil)
        precondition(finished.target(in: [one, two, three], watched: [two.id])?.id == three.id)
        precondition(finished.target(in: [one, two, three], watched: [two.id, three.id]) == nil)
        let other = Row(id: "tt9000000:1:2", season: 1, episode: 2)
        precondition(finished.target(in: [one, other]) == nil)
        precondition(!finished.matches(type: "series", videoID: one.id, season: 1, episode: 1))
        precondition(card(one.id).matches(type: "series", videoID: one.id, season: 1, episode: 1))
        precondition(!card(one.id).matches(type: "series", videoID: one.id, season: 1, episode: 2))
        precondition(!card(one.id).matches(type: "movie", videoID: one.id, season: nil, episode: nil))
        precondition(!movie.matches(type: "movie", videoID: "tt9000000", season: nil, episode: nil))
        precondition(!movie.matches(type: "movie", videoID: series, season: 1, episode: 1))
        print("PASS exact resume, explicit zero, unrelated titles, episode moves, unavailable or ambiguous successors and season rollover")
    }
}
