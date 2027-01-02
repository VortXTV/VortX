import Foundation

/// The order in which a Continue Watching press takes a file from the whole list, checked while add-ons are still
/// silent, at the last call and with every answer in.
@MainActor
enum AppleCWSourceChoiceTests {
    private enum List: CaseIterable { case waiting, lastCall, complete }

    private struct Last {
        var file: String? = "Example.S01E01.1080p.WEB-DL.H.264-NTb.mkv"
        var season = 1, episode = 1
        var release: String? = "a|1080p"
        var heard: String? = "en"
        var size: Int64? = nil
        var floor = 1080
        var titles = ["Example", "The Second One"]
    }

    /// The app reads a list away from the main actor, and so does this. Waiting here blocks nothing.
    static func pick(_ choice: inout AppleCWSourceChoice, from offer: AppleCWSourceChoice.Offer) -> CoreStream? {
        final class Box: @unchecked Sendable { var answer: (choice: AppleCWSourceChoice, pick: CoreStream?)? }
        let box = Box(), done = DispatchSemaphore(value: 0), start = choice
        let languages = TrackPreferences.audioLanguagesOverride, preferences = SourcePreferences.stub
        Task.detached {
            await TrackPreferences.$audioLanguagesOverride.withValue(languages) {
                await SourcePreferences.$stub.withValue(preferences) {
                    box.answer = await AppleCWSourceChoice.reading(start, offer)
                }
            }
            done.signal()
        }
        done.wait()
        choice = box.answer!.choice
        return box.answer!.pick
    }

    private static func stream(_ fields: [String: Any]) -> CoreStream {
        try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
    }

    private static func file(_ name: String, group: String? = nil, label: String = "[RD+] 1080p", text: String? = nil,
                             size: Int64? = nil, path: String? = nil, hash: String? = nil) -> CoreStream {
        var hints: [String: Any] = ["filename": name]
        hints["bingeGroup"] = group
        hints["videoSize"] = size
        var fields: [String: Any] = ["name": label, "behaviorHints": hints,
                                     "url": "https://cdn.invalid/" + (path ?? "\(group ?? "none")-\(name.count)-\(abs(name.hashValue))") + ".mkv"]
        fields["description"] = text
        fields["infoHash"] = hash
        return stream(fields)
    }

    private static func torrent(_ name: String, hash: Character, group: String? = nil) -> CoreStream {
        var hints: [String: Any] = ["filename": name]
        hints["bingeGroup"] = group
        return stream(["infoHash": String(repeating: hash, count: 40), "fileIdx": 1, "name": "2160p", "behaviorHints": hints])
    }

    private static func list(_ addon: String, _ rows: [CoreStream]) -> CoreStreamSourceGroup {
        CoreStreamSourceGroup(id: "https://addon.invalid/" + addon.lowercased(), addon: addon, streams: rows)
    }

    private static func pick(_ groups: [CoreStreamSourceGroup], after last: Last?, state: List, season: Int = 1, episode: Int = 2,
                             movie: Bool = false, resumes: Bool = false, pin: ResolvedPin? = nil,
                             change: (inout AppleCWSourceChoice.Offer) -> Void = { _ in }) -> CoreStream? {
        let target = movie ? nil : AppleCWSeriesEpisode(id: "tt1:\(season):\(episode)", season: season, episode: episode)
        var saved = last.map {
            LastStreamStore.Entry(videoId: movie ? "tt1" : "tt1:\($0.season):\($0.episode)", url: "https://old.invalid/file.mkv", title: "Example",
                                  season: movie ? nil : $0.season, episode: movie ? nil : $0.episode, name: "Example",
                                  type: movie ? "movie" : "series", bingeGroup: $0.release, savedAt: Date())
        }
        if let last {
            saved?.sourceRow = .init(name: "[RD+]", description: nil, filename: last.file, bingeGroup: last.release, videoHash: nil,
                                     videoSize: last.size)
        }
        let played = saved.flatMap { $0.replayRow(url: URL(string: "https://watched.invalid/")) }.map(StreamRanking.episodeFile)
        var choice = AppleCWSourceChoice(
            episode: target, resumes: resumes, saved: saved,
            watched: .init(release: last?.release, language: last?.heard, team: played?.teamKey, grade: played?.grade?.rawValue,
                           titles: last?.titles ?? ["Example", "The Second One"]),
            remembers: last != nil, floor: last?.floor ?? 0, pin: pin)
        var offer = AppleCWSourceChoice.Offer(groups: groups, isComplete: state == .complete, waits: state == .waiting)
        change(&offer)
        return pick(&choice, from: offer)
    }

    static func run(_ check: (Bool, String) -> Void) {
        TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
            order(check)
            languages(check)
            episodes(check)
            opening(check)
            names(check)
            numbers(check)
            copies(check)
        }
    }

    /// Files that count a show in their own way, over all seasons or with other seasons than the catalogue. The watched
    /// file shows which way, and the next one follows it. Any other number is another episode.
    private static func numbers(_ check: (Bool, String) -> Void) {
        func plays(_ show: String, _ watched: String, _ names: [String], _ want: String?, from: (Int, Int) = (7, 1), to: (Int, Int) = (7, 2)) {
            func choice(_ season: Int, _ episode: Int, resumes: Bool) -> AppleCWSourceChoice {
                var saved = LastStreamStore.Entry(videoId: "tt1:\(from.0):\(from.1)", url: "https://old.invalid/file.mkv", title: show, season: from.0,
                                                  episode: from.1, name: show, type: "series", bingeGroup: "g", savedAt: Date())
                saved.sourceRow = .init(name: "[RD+] 1080p", description: nil, filename: watched, bingeGroup: "g", videoHash: nil, videoSize: nil)
                let played = saved.replayRow(url: URL(string: "https://watched.invalid/")!).map(StreamRanking.episodeFile)
                return AppleCWSourceChoice(
                    episode: .init(id: "tt1:\(season):\(episode)", season: season, episode: episode), resumes: resumes, saved: saved,
                    watched: .init(release: "g", language: "en", team: played?.teamKey, grade: played?.grade?.rawValue, titles: [show, "Some Title"]),
                    remembers: true, floor: 1080, pin: nil)
            }
            func answer(_ choice: AppleCWSourceChoice, _ names: [String]) -> String? {
                var choice = choice
                return pick(&choice, from: .init(groups: [list("A", names.map { file($0, group: "g") })], waits: false))?.behaviorHints?.filename
            }
            let next = answer(choice(to.0, to.1, resumes: false), names)
            check(next == want, "after \(watched) of \(names): \(next ?? "nothing")")
            let same = answer(choice(from.0, from.1, resumes: true), names + [watched])
            check(same == watched, "back to \(watched): \(same ?? "nothing")")
            let now = choice(from.0, from.1, resumes: true), own = file(watched, group: "g")
            check(now.reading(of: own).map { AppleCWCard.acceptsMedia(own, episode: $0) } == true, "its own numbers open \(watched)")
        }
        func follows(_ shape: (Int) -> String, _ number: Int = 143, show: String = "Example Chronicles", from: (Int, Int) = (7, 1), to: (Int, Int) = (7, 2)) {
            let old = shape(number), next = shape(number + 1), others = [shape(number + 2), shape(number - 1)]
            plays(show, old, others + [old, next], next, from: from, to: to)
            plays(show, old, others, nil, from: from, to: to)
        }
        let tails = ["1080p.WEBRip.AV1.10bit.Opus.2.0-TeamOne.mkv", "1080p.BluRay.x265.10bit.AAC.2.0-TeamOne.mkv", "1080p.AV1.Opus.mkv"]
        for tail in tails {
            for shape in ["Example.Chronicles.#.", "Example.Chronicles.E#.", "Example.Chronicles.S07E#.", "Example.Chronicles.S01E#.",
                          "Example Chronicles - # - ", "Example Chronicles Ep # ", "Example Chronicles Episode # ", "# - Example Chronicles "] {
                follows { shape.replacingOccurrences(of: "#", with: String($0)) + tail }
                follows({ shape.replacingOccurrences(of: "#", with: String($0)) + tail }, 142, from: (6, 31), to: (7, 1))
            }
            follows({ "Example.Chronicles.S08E\($0)." + tail }, 20)
            follows({ "Example.Chronicles.S08E\($0)." + tail }, 20, from: (6, 31), to: (7, 1))
            follows({ "Example.Chronicles.S01E\($0)." + tail }, 58, from: (2, 1), to: (2, 2))
            let want = "Example.Chronicles.144.The.Long.Night." + tail
            plays("Example Chronicles", "Example.Chronicles.143.Dawn." + tail,
                  ["Example.Chronicles.S07E02.1080p.WEB-DL.H.264-Other.mkv", "Example.Chronicles.144.The.Long.Night.1080p.WEB-DL.H.264-Other.mkv", want], want)
        }
        follows { "[TeamOne]_Example_Chronicles_\($0)_[1080p].mkv" }
        follows { "\($0).mkv" }
        follows { "[TeamOne] Exmple Chronikles - \($0) [1080p].mkv" }
        // The team goes back to the catalogue's numbers, or only another team has the episode.
        let right = "Example.Chronicles.S07E02.1080p.WEB-DL.H.264-Other.mkv"
        for watched in ["Example.Chronicles.143.1080p.AV1-TeamOne.mkv", "Example.Chronicles.S01E143.1080p.AV1-TeamOne.mkv", "Example.Chronicles.S08E20.1080p.AV1-TeamOne.mkv"] {
            plays("Example Chronicles", watched, [right], right)
        }
        let old = "[TeamOne] Example Chronicles - 143 (1080p).mkv"
        for other in ["[TeamOne] Example - 144 (1080p).mkv", "Another.Example.Chronicles.Story.S01E144.1080p.AV1-TeamOne.mkv", "Example.Chronicles.The.Movie.2007.1080p.BluRay.AV1-TeamOne.mkv"] {
            plays("Example Chronicles", old, [other], nil)
        }
        plays("Example Chronicles", "Example.Chronicles.S07E01.1080p.AV1-TeamOne.mkv", ["Example.Chronicles.S01E144.1080p.AV1-TeamOne.mkv"], nil)
        // Shows with a number in their name, dates and the short form of season and episode.
        for show in ["24", "The 100", "9-1-1", "Babylon 5", "1923", "Space 1999", "Beverly Hills 90210", "Room 104", "11.22.63", "Zone 720"] {
            let dotted = show.replacingOccurrences(of: " ", with: ".").replacingOccurrences(of: "-", with: ".")
            for shape in ["\(dotted).S01E0#.1080p.WEB-DL.H264-TeamOne.mkv", "[TeamOne] \(show) - 0# (1080p).mkv", "\(dotted).0#.1080p.WEB-DL.H264-TeamOne.mkv"] {
                func name(_ number: Int) -> String { shape.replacingOccurrences(of: "#", with: String(number)) }
                plays(show, name(1), [name(3), name(2)], name(2), from: (1, 1), to: (1, 2))
            }
        }
        for (before, after) in [("2024.12.05", "2024.12.06"), ("2024.12.05", "2024.12.12"), ("05.12.2024", "12.12.2024")] {
            plays("Example", "Example.\(before).1080p.WEB.h264-TeamOne.mkv", ["Example.\(after).1080p.WEB.h264-TeamOne.mkv"],
                  "Example.\(after).1080p.WEB.h264-TeamOne.mkv", from: (10, 40), to: (10, 41))
        }
        plays("Example", "example.101.1080p.hdtv-team.mkv", ["example.103.1080p.hdtv-team.mkv", "example.102.1080p.hdtv-team.mkv"], "example.102.1080p.hdtv-team.mkv", from: (1, 1), to: (1, 2))
        plays("Example", "example.112.1080p.hdtv-team.mkv", ["example.202.1080p.hdtv-team.mkv", "example.201.1080p.hdtv-team.mkv"], "example.201.1080p.hdtv-team.mkv", from: (1, 12), to: (2, 1))
    }

    /// A link died while the file played. What its own add-on still lists goes on, never a smaller picture or a download.
    private static func copies(_ check: (Bool, String) -> Void) {
        let base = "https://addon.invalid/a", profile = "p", token = PlaybackInstallation.token(for: base, profile: profile)!
        func copy(of row: CoreStream, _ rows: [CoreStream], movie: Bool = false, heard: String? = "en", height: Int = 1080,
                  from addon: String = "A", titled title: String = "Example") -> CoreStream? {
            final class Box: @unchecked Sendable { var row: CoreStream? }
            let box = Box(), ended = AppleCWSourceChoice.Ended(
                row: row, title: title, episodeTitle: movie ? nil : "The Second One",
                episode: movie ? nil : .init(id: "tt1:1:2", season: 1, episode: 2), profile: profile, installation: token,
                language: heard, height: height, pin: nil)
            var done = false
            Task { @MainActor in
                box.row = await AppleCWSourceChoice.copy(of: ended, in: [list(addon, rows)]) { $0 != row }?.row
                done = true
            }
            while !done { RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01)) }
            return box.row
        }
        let name = "Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv"
        let played = file(name, group: "a|1080p", path: "old")
        let same = file(name, group: "a|1080p", path: "new"), flux = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "a|1080p")
        check(copy(of: played, [played, flux, same]) == same, "the same file at another address goes on")
        check(copy(of: played, [played, flux]) == flux, "another team of the group when the watched one has none left")
        check(copy(of: played, [played]) == nil, "the dead link is no copy of itself")
        check(copy(of: played, [same], from: "B") == nil, "another add-on does not take over")
        let regrouped = file(name, group: "a|1080p|English", path: "label")
        check(copy(of: played, [flux, regrouped]) == regrouped, "a label on one side only keeps the same file")
        let ntb = file("Example.S01E02.The.Second.One.1080p.WEB-DL.H.264-NTb.mkv", group: "z", label: "1080p", path: "x?h=1&f=")
        check(copy(of: played, [flux, ntb]) == ntb, "an ordinary query without a label")
        check(copy(of: played, [file("Example.S01E02.720p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", label: "[RD+] 720p")]) == nil, "never a smaller picture")
        check(copy(of: played, [file("Example.S01E03.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p")]) == nil, "never another episode")
        check(copy(of: played, [torrent(name, hash: "a", group: "a|1080p")]) == nil, "never a torrent")
        check(copy(of: played, [file(name, group: "a|1080p", label: "[RD download] 1080p")]) == nil, "never a download for the service")
        check(copy(of: played, [file(name, group: "a|1080p", label: "[TB] 1080p")]) == nil, "never an unmarked file of another service")
        let box = file(name, group: "a|1080p", label: "[TB+] 1080p")
        check(copy(of: played, [flux, box]) == box, "a file that another service holds")
        let german = file("Example.S01E02.GERMAN.1080p.WEB-DL.H.264-FLUX.mkv", group: "a|1080p")
        check(copy(of: played, [german]) == nil, "never another team in another language")
        check(copy(of: played, [german, flux]) == flux, "the heard language goes first")
        let sample = file(name, group: "a|1080p", size: 60_000_000, path: "sample")
        let full = file(name, group: "a|1080p", size: 2_000_000_000, path: "full")
        check(copy(of: file(name, group: "a|1080p", size: 2_000_000_000, path: "old"), [sample, full]) == full, "a full file before a small one")
        let film = file("Example.2020.1080p.BluRay.x264-NTb.mkv", group: "a|1080p", path: "old")
        let other = file("Example.2020.1080p.BluRay.x264-FLUX.mkv", group: "b|1080p"), again = file("Example.2020.1080p.BluRay.x264-NTb.mkv", group: "a|1080p", path: "new")
        check(copy(of: film, [film, other, again], movie: true) == again, "a film goes on with the same file")
        check(copy(of: film, [film, other], movie: true) == other, "a film goes on with another team")
        check(copy(of: film, [file("Example.2020.480p.DVDRip.x264-NTb.mkv", label: "[RD+] 480p")], movie: true) == nil, "a film never gets smaller")
        let bare = stream(["name": "Example", "url": "https://cdn.invalid/one.mkv"]), tall = file("Example.2020.1080p.WEB-DL-NTb.mkv")
        check(copy(of: bare, [file("Example.2020.720p.WEB-DL-NTb.mkv", label: "[RD+] 720p"), tall], movie: true) == tall, "a file without a label keeps the height of its picture")
        copiesStayThere({ copy(of: $0, $1, movie: $2, heard: $3, height: $4, titled: $5) }, check)
    }

    private typealias Copy = (CoreStream, [CoreStream], Bool, String?, Int, String) -> CoreStream?

    /// A copy takes over in the middle of a file. It may not turn into another language, another title or a smaller picture.
    private static func copiesStayThere(_ copy: Copy, _ check: (Bool, String) -> Void) {
        let giga: Int64 = 1_000_000_000
        func at(_ host: String, _ name: String, group: String? = "a|1080p", label: String = "[RD+] 1080p", size: Int64? = nil) -> CoreStream {
            var hints: [String: Any] = ["filename": name]
            hints["bingeGroup"] = group
            hints["videoSize"] = size
            return stream(["name": label, "behaviorHints": hints, "url": "https://\(host).invalid/\(abs(name.hashValue))"])
        }
        func series(_ row: CoreStream, _ rows: [CoreStream], heard: String? = "en", height: Int = 1080) -> CoreStream? { copy(row, rows, false, heard, height, "Example") }
        func film(_ row: CoreStream, _ rows: [CoreStream], heard: String? = "en", titled title: String = "Example") -> CoreStream? { copy(row, rows, true, heard, 1080, title) }

        // The language. A file that is named after it goes on in one that is named after it too, whatever its group.
        for (kind, name) in [(false, "Example.S01E02"), (true, "Example.2020")] {
            func pick(_ row: CoreStream, _ rows: [CoreStream]) -> CoreStream? { kind ? film(row, rows, heard: "it") : series(row, rows, heard: "it") }
            let watched = file("\(name).iTALiAN.1080p.WEB-DL.H.264-MeM.mkv", group: "a|w")
            let plain = file("\(name).1080p.WEB-DL.H.264-FLUX.mkv", group: "a|w"), far = file("\(name).iTALiAN.1080p.BluRay.x264-NovaRip.mkv", group: "a|b")
            let dual = file("\(name).iTA.ENG.1080p.WEB-DL.x264-NovaRip.mkv", group: "a|w")
            check(pick(watched, [plain, far]) == far, "\(name): the heard language in another group before an unlabelled file")
            check(pick(watched, [plain, dual]) == dual, "\(name): also when it is one of two")
            check(pick(dual, [plain, far]) == far, "\(name): also after a file with two")
            check(pick(watched, [plain]) == plain, "\(name): an unlabelled file when nothing else is there")
            let own = file("\(name).REPACK.1080p.WEB-DL.H.264-MeM.mkv", group: "a|w")
            check(pick(watched, [far, own]) == own, "\(name): the watched team before every other team")
            let again = file("\(name).iTALiAN.1080p.WEB-DL.H.264-MeM.mkv", group: "a|w", path: "again")
            check(pick(watched, [own, far, again]) == again, "\(name): the same file before everything")
        }

        // The title.
        let show = at("one", "Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", size: 2 * giga), right = at("one", "Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", size: 2 * giga)
        let wrong = at("one", "Different.Show.S01E02.1080p.WEB-DL.H.264-NTb.mkv", size: 2 * giga)
        check(series(show, [wrong, right]) == right, "the right show from another team")
        check(series(show, [wrong]) == nil, "never another show once the name is known")
        let foreign = at("one", "Das.Beispiel.S01E02.1080p.WEB-DL.H.264-NTb.mkv")
        check(series(foreign, [right]) == right, "a translated name may go on under the title of the catalogue")
        check(series(foreign, [at("one", "Das.Beispiel.S01E02.1080p.WEB-DL.H.264-FLUX.mkv")]) != nil, "and under the same translated name")
        check(series(foreign, [at("one", "El.Ejemplo.S01E02.1080p.WEB-DL.H.264-FLUX.mkv")]) != nil, "a third spelling is the last resort, as in a press")
        let movie = at("one", "Example.2020.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga)
        let goal = at("one", "Example.2020.1080p.WEB-DL.x264-FLUX.mkv", group: "b", size: 8 * giga)
        for (name, size) in [("Example.2.2022.1080p.BluRay.x264-NTb.mkv", 10), ("Different.Movie.2020.1080p.BluRay.x264-NTb.mkv", 10), ("Example.1987.1080p.BluRay.x264-NTb.mkv", 10),
                             ("Example.2020.Extras.1080p.BluRay.x264-NTb.mkv", 1), ("Example.2020.Bonus.1080p.BluRay.x264-NTb.mkv", 1), ("Example.2020.Featurette.1080p.BluRay.x264-NTb.mkv", 1),
                             ("Example.Trailer.1080p.WEB-DL.x264-NTb.mkv", 0), ("Example.Part.Two.2020.1080p.BluRay.x264-NTb.mkv", 10)] {
            let bad = at("one", name, group: "a", size: max(Int64(size) * giga, 60_000_000))
            check(film(movie, [bad, goal]) == goal, "the watched film before \(name)")
            check((film(movie, [bad]) == nil) != name.contains("Part.Two"), "nothing else than the watched film: \(name)")
        }
        for name in ["Example.2021.1080p.BluRay.x264-NTb.mkv", "The.Example.2020.1080p.BluRay.x264-NTb.mkv", "Example.(2020).REMASTERED.1080p.BluRay.x264-NTb.mkv",
                     "Example.2020.EXTENDED.1080p.BluRay.x264-NTb.mkv", "folder/Example 2020 1080p BluRay x264-NTb.mkv", "Example-1080p-BluRay-x264-NTb.mkv"] {
            let good = at("one", name, group: "a", size: 9 * giga)
            check(film(movie, [goal, good]) == good, "another spelling of the watched film: \(name)")
        }
        let translated = at("one", "Das.Beispiel.2020.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga)
        check(film(translated, [goal]) == goal, "a film with a translated name goes on under the title of the catalogue")
        check(film(translated, [goal, at("one", "Das.Beispiel.2020.PROPER.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga)])?.behaviorHints?.filename?.hasPrefix("Das") == true,
              "and under its own name first")
        let number = at("one", "1917.1080p.BluRay.x264-NTb.mkv", group: "a"), numbered = at("one", "1917.2019.1080p.WEB-DL.x264-FLUX.mkv", group: "a")
        let blade = at("one", "Example.2049.2017.1080p.BluRay.x264-NTb.mkv", group: "a"), short = at("one", "Example.2049.1080p.WEB-DL.x264-NTb.mkv", group: "a")
        check(film(blade, [short], titled: "Example 2049") == short && film(short, [blade], titled: "Example 2049") == blade, "a year in the title")
        check(film(number, [at("one", "1918.2020.1080p.BluRay.x264-NTb.mkv", group: "a"), numbered]) == numbered, "a title that is a number")

        // An edition carries its own year next to that of the film. Another film of the same name has neither.
        for (seen, good) in [("Example.1979.1080p.BluRay.x264-NTb.mkv", "Example.1979.Remastered.2019.1080p.BluRay.x264-NTb.mkv"), ("Example.1979.1080p.BluRay.x264-NTb.mkv", "Example.(1979).40th.Anniversary.(2019).1080p.BluRay.x264-NTb.mkv"),
                             ("Example.1982.Final.Cut.2007.1080p.BluRay.x264-NTb.mkv", "Example.1982.1080p.WEB-DL.x264-FLUX.mkv"), ("Example.1977.1080p.BluRay.x264-NTb.mkv", "Example.1977.1997.Special.Edition.1080p.BluRay.x264-NTb.mkv")] {
            let row = at("one", seen, group: "a"), edition = at("one", good, group: "a")
            check(film(row, [edition]) == edition && film(edition, [row]) == row, "an edition of the same film: \(good)")
        }
        let first = at("one", "Example.1995.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga), proper = at("one", "Example.1995.1080p.WEB-DL.x264-FLUX.mkv", group: "b", size: 8 * giga)
        for name in ["Example 2.mkv", "Example Collection/Example 2.mkv", "Different Movie.mkv", "Example (1995)/Featurettes/Designing It.mkv", "Example.1995.Interviews.1080p.BluRay.x264-NTb.mkv", "Example.1995.Gag.Reel.1080p.BluRay.x264-NTb.mkv"] {
            let bad = at("one", name, group: "a", size: 10 * giga)
            check(film(first, [bad, proper]) == proper && film(first, [proper, bad]) == proper, "the watched film before \(name)")
        }
        // The first year is that of the film. A new edition of the old one can be from the year of the remake.
        for (seen, old) in [("Example.2019.1080p.BluRay.x264-NTb.mkv", "Example.1992.Signature.Edition.2019.1080p.BluRay.x264-NTb.mkv"), ("Example.2018.1080p.BluRay.x264-NTb.mkv", "Example.1978.40th.Anniversary.2018.1080p.BluRay.x264-NTb.mkv"),
                            ("Example.1992.1080p.BluRay.x264-NTb.mkv", "Example.2019.1080p.BluRay.x264-NTb.mkv")] {
            let row = at("one", seen, group: "a"), other = at("one", old, group: "a"), good = at("one", seen.replacingOccurrences(of: "BluRay.x264-NTb", with: "WEB-DL.x264-FLUX"), group: "b")
            check(film(row, [other, good]) == good && film(row, [other]) == nil, "the watched film before the one from another year: \(old)")
        }
        // A word for a clip in the title, or in the text of the watched row, says nothing about another such word.
        let talk = at("one", "Interview.with.the.Example.1994.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga), talked = at("one", "Interview.with.the.Example.1994.1080p.WEB-DL.x264-FLUX.mkv", group: "b", size: 8 * giga)
        for clip in ["Trailer", "Extras", "Featurette", "Deleted.Scenes", "Interviews"] {
            let bad = at("one", "Interview.with.the.Example.1994.\(clip).1080p.BluRay.x264-NTb.mkv", group: "a", size: giga)
            check(film(talk, [bad, talked], titled: "Interview with the Example") == talked && film(talk, [bad], titled: "Interview with the Example") == nil, "a clip of a film with such a title: \(clip)")
        }
        let chat = at("one", "The.Interview.2014.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga), chatted = at("one", "The.Interview.2014.1080p.WEB-DL.x264-FLUX.mkv", group: "b", size: 8 * giga)
        for clip in ["Cast.Interview", "Interview", "Interviews", "Trailer"] {
            let bad = at("one", "The.Interview.2014.\(clip).1080p.BluRay.x264-NTb.mkv", group: "a", size: giga / 2)
            check(film(chat, [bad, chatted], titled: "The Interview") == chatted && film(chat, [bad], titled: "The Interview") == nil, "a clip that repeats the word of the title: \(clip)")
        }
        let again = at("one", "The.Interview.2014.PROPER.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga)
        check(film(chat, [chatted, again], titled: "The Interview") == again, "the film itself has the word once")
        let bare = at("one", "Example.mkv", group: "a", size: 10 * giga), nameless = at("one", "a8f3c1.mkv", group: "a", size: 10 * giga)
        check(film(first, [proper, bare]) == bare && film(first, [nameless]) == nameless, "a bare title is the film, and a name that says nothing plays last")
        let web = at("one", "Examples.Web.2006.1080p.BluRay.x264-NTb.mkv", group: "a"), remade = at("one", "Examples.Web.1973.1080p.BluRay.x264-NTb.mkv", group: "a"), charlotte = at("one", "Examples.Web.2006.1080p.WEB-DL.x264-FLUX.mkv", group: "b")
        check(film(web, [remade, charlotte], titled: "Examples Web") == charlotte && film(web, [remade], titled: "Examples Web") == nil, "a technical word in the title")
        // Without file names only the text is there, and the watched row has one as well.
        func text(_ text: String, _ path: String) -> CoreStream { stream(["name": "[RD+] 1080p", "description": text, "url": "https://one.invalid/\(path)", "behaviorHints": ["bingeGroup": "a"]]) }
        check(film(text("Example (1999) + Extras (1080p BluRay x265)", "1"), [text("Example (1999) + Extras (1080p BluRay x265)", "2")]) != nil, "the same text with extras")
        check(film(text("Example (1999) (1080p BluRay x265)", "1"), [text("Example (1999) Extras (1080p BluRay x265)", "2")]) == nil, "extras that the watched row did not have")
        check(film(text("Example (1999) + Extras (1080p BluRay x265)", "1"), [text("Example (1999) + Extras (1080p BluRay x265) Making of Example", "2")]) == nil, "a clip among the same extras")
        for (words, opens) in [("The Interview (2014) 1080p\nThe Interview BluRay x265", true), ("The Interview (2014) 1080p\nCast Interview of The Interview", false)] {
            check((film(text("The Interview (2014) 1080p", "1"), [text(words, "2")], titled: "The Interview") != nil) == opens, "a text that names the film in two lines: \(opens)")
        }

        // The add-on's text tells the film where there is no file name.
        let told = text("Example (1999) (1080p BluRay x265)", "1"), fine = text("Example (1999) (1080p WEB-DL x264)", "fine")
        for (words, standing) in [("Different Movie (2019) (1080p BluRay x265)", 0), ("Example (2019) (1080p BluRay x265)", 0), ("Example (1999)\nExample.1987.1080p.BluRay.x264-NTb", 0),
                                  ("Example 2 (1999) (1080p BluRay x265)", 1), ("BluRay x265\n10 GB", 1), ("Example (1998) 1080p", 2), ("Example\n1080p BluRay", 2), ("Seeds 1950\nExample (1999)", 2)] {
            let row = text(words, "2")
            check((film(told, [row]) != nil) == (standing > 0), "text \(words.debugDescription) alone: \(standing)")
            if standing < 2 { check(film(told, [row, fine]) == fine && film(told, [fine, row]) == fine, "the watched film before text \(words.debugDescription)") }
        }
        check(film(text("BluRay x265", "1"), [text("WEB-DL x264", "2")]) != nil, "texts that never name the film")
        for words in ["Added 2024 1080p WEB-DL", "Added 2024 1080p\n4 GB", "Seeds 1950 1080p WEB"] {
            check(film(told, [text(words, "2")]) != nil && film(told, [text(words, "2"), fine]) == fine, "a line with a date is no other film: \(words.debugDescription)")
        }
        check(film(told, [text("Different.Movie.2004.1080p.BluRay.x264-SPARKS", "2")]) == nil && film(told, [text("📄 Different Movie 2004 1080p BluRay x264-SPARKS", "2")]) == nil, "the name of another release is one")
        let twice = at("one", "L'Interview.qui.tue.The.Interview.2014.MULTi.1080p.BluRay.x264-LOST.mkv", group: "a", size: 10 * giga)
        check(film(chat, [twice], titled: "The Interview") == twice && film(chat, [twice, again], titled: "The Interview") == again, "the title in two languages is no clip, and goes last")
        let inFront = at("one", "Interview - The Interview (2014) 1080p.mkv", group: "a", size: 10 * giga)
        check(film(chat, [inFront, chatted], titled: "The Interview") == chatted && film(chat, [inFront], titled: "The Interview") == nil, "a clip in front of the title")
        check(film(told, [at("one", "Example.2019.1080p.BluRay.x264-NTb.mkv", group: "a")]) == nil && film(told, [at("one", "Example.1999.1080p.BluRay.x264-NTb.mkv", group: "a")]) != nil, "a file name against the text of the watched row")

        // The same for an episode. Another show can have the same number.
        for form in ["%@.S01E02.1080p.WEB-DL.H.264-NTb", "%@ S01E02 1080p WEB-DL", "%@ Season 1 Pack 1080p\n%@.S01E02.mkv\n2 GB"] {
            func row(_ show: String, _ path: String) -> CoreStream { text(form.replacingOccurrences(of: "%@", with: show), path) }
            let seen = row("Example", "1"), good = row("Example", "good"), bad = row("Different Show", "bad"), remake = row("Example 1987", "remake")
            check(series(seen, [bad, good]) == good && series(seen, [good, bad]) == good, "the watched show before another one: \(form.debugDescription)")
            check(series(seen, [bad]) == nil, "never another show, also when only the text says it: \(form.debugDescription)")
            check(series(row("Example 2020", "1"), [remake]) == nil && series(row("Example 2020", "1"), [row("Example 2020", "2")]) != nil, "nor the one from another year: \(form.debugDescription)")
            let translated = row("Das Beispiel", "1")
            check(series(translated, [row("Das Beispiel", "2")]) != nil && series(translated, [good]) == good, "a translated name goes on: \(form.debugDescription)")
            check(series(seen, [at("one", "Different.Show.S01E02.1080p.WEB-DL.H.264-NTb.mkv")]) == nil, "a file name of another show: \(form.debugDescription)")
        }
        check(series(text("1080p WEB-DL", "1"), [text("1080p WEB-DL x265", "2")]) != nil, "texts that never name the show")
        for words in ["Example.S01E02.Featurette.1080p.WEB-DL.H.264-NTb", "Example S01E02 Behind the Scenes 1080p", "Example Season 1 Pack\nExample.S01E02.Deleted.Scenes.1080p.mkv"] {
            let seen = text("Example.S01E02.1080p.WEB-DL.H.264-NTb", "1"), good = text("Example.S01E02.1080p.WEB-DL.H.264-FLUX", "good"), clip = text(words, "clip")
            check(series(seen, [clip]) == nil && series(seen, [clip, good]) == good && series(seen, [good, clip]) == good, "a clip that only the text names: \(words.debugDescription)")
        }
        check(series(text("Example.S01E02.1080p.WEB-DL.H.264-NTb", "1"), [text("Example S01E02 1080p WEB-DL\n+ Extras and Featurettes", "2")]) != nil, "a pack with extras is no clip")
        check(series(text("Example.S01E02.1080p.WEB-DL.H.264-NTb", "1"), [text("1080p WEB-DL x265", "2")]) != nil, "a text that says nothing is no other show")

        // A short name of a service that is not known otherwise. Nobody says that the service already has the file.
        func held(_ label: String, _ path: String, _ team: String = "FLUX") -> CoreStream { at(path, "Example.2020.1080p.WEB-DL.x264-\(team).mkv", group: "a", label: label) }
        for team in ["FLUX", "NTb"] {
            check(film(held("1080p", "one", "NTb"), [held("TB 1080p", "two", team)]) == nil, "another service behind a plain label: \(team)")
            check(film(held("1080p", "one", "NTb"), [held("1080p", "two", team)]) != nil && film(held("TB 1080p", "one", "NTb"), [held("TB 1080p", "two", team)]) != nil, "the same kind of label: \(team)")
            check(film(held("RD 1080p", "one", "NTb"), [held("TB 1080p", "two", team)]) == nil, "two such services: \(team)")
        }
        check(film(held("1080p", "one", "NTb"), [held("TB+ 1080p", "two"), held("⚡ TB 1080p", "three")]) != nil, "its own mark says that it is there")

        // The height, wherever it is written.
        for (label, name, text) in [("Addon 1080p", nil as String?, "Example S01E02 720p WEB-DL"), ("Addon 1080p", nil, "Example.S01E02.720p.WEB-DL.H.264-NTb"),
                                    ("Addon 4K", nil, "Example S01E02 480p"), ("Addon 1080p", "Example.S01E02.mkv", "720p x264"), ("Addon HD 1080", "Example.S01E02.mkv", "SD 576p")] {
            var fields: [String: Any] = ["name": label, "description": text, "url": "https://one.invalid/low"]
            fields["behaviorHints"] = ["filename": name, "bingeGroup": "a|1080p"].compactMapValues { $0 }
            check(series(show, [stream(fields)]) == nil, "never smaller, also when only the text says it: \(label) / \(text)")
        }
        let high = at("one", "Example.S01E02.2160p.WEB-DL.H.265-FLUX.mkv", group: "a|4k", label: "[RD+] 4k")
        check(series(show, [high]) == high, "a higher one when nothing else is there")
        // The line carried this height, so a larger file waits, whatever the list prefers.
        for (kind, name) in [(false, "Example.S01E02"), (true, "Example.2020")] {
            func pick(_ row: CoreStream, _ rows: [CoreStream], _ heard: String = "en") -> CoreStream? { kind ? film(row, rows, heard: heard) : series(row, rows, heard: heard) }
            for groups in [["a|w", "b|w", "c|4k"], ["a|w", nil, nil]] as [[String?]] {
                let seen = at("one", "\(name).1080p.WEB-DL.H.264-NTb.mkv", group: groups[0], size: 2 * giga), equal = at("one", "\(name).1080p.WEB-DL.H.264-FLUX.mkv", group: groups[1], size: 2 * giga)
                let huge = at("one", "\(name).2160p.REMUX.H.265-FraMeSToR.mkv", group: groups[2], label: "[RD+] 2160p", size: 60 * giga)
                check(pick(seen, [huge, equal]) == equal && pick(seen, [equal, huge]) == equal, "\(name): the watched height before a larger file")
                check(pick(seen, [huge]) == huge, "\(name): a larger file when nothing else is there")
                let heard = at("one", "\(name).FRENCH.2160p.WEB-DL.H.265-FLUX.mkv", group: groups[2], label: "[RD+] 2160p"), own = at("one", "\(name).FRENCH.1080p.WEB-DL.H.264-NTb.mkv", group: groups[0])
                check(pick(own, [equal, heard], "fr") == heard, "\(name): but the heard language before the height")
                // The watched file names no language, so a label with one is no reason for a larger file or another kind.
                for label in ["MULTi", "DUAL", "iTA.ENG"] {
                    let huge = at("one", "\(name).\(label).2160p.UHD.BluRay.REMUX.H.265-FraMeSToR.mkv", group: groups[2], label: "[RD+] 2160p", size: 60 * giga)
                    check(pick(seen, [huge, equal]) == equal && pick(seen, [equal, huge]) == equal, "\(name): the watched height before a larger \(label) file")
                    check(pick(seen, [huge]) == huge, "\(name): the larger \(label) file when nothing else is there")
                }
                let better = at("one", "\(name).1080p.WEB-DL.DDP5.1.H.264-FLUX.mkv", group: groups[1], size: 2 * giga)
                for label in ["MULTi.1080p.WEB.H264-FW", "1080p.WEBRip.Dual.Audio.ORG.x264-HD4u"] {
                    let several = at("one", "\(name).\(label).mkv", group: groups[1], size: 2 * giga)
                    check(pick(seen, [several, better]) == better && pick(seen, [better, several]) == better, "\(name): \(label) does not go before a better file without a label")
                }
                let bigger = at("one", "\(name).2160p.WEB-DL.H.265-NTb.mkv", group: groups[0], label: "[RD+] 2160p", size: 7 * giga)
                check(pick(seen, [equal, bigger]) == bigger, "\(name): the watched team before another one, as everywhere")
            }
            // Nobody knows what was heard, and every file is labelled with a language the viewer does not prefer.
            for label in ["FRENCH", "GERMAN", "iTALiAN"] {
                let seen = at("seen", "\(name).\(label).1080p.WEB-DL.H.264-NTb.mkv", group: "a", size: 3 * giga)
                let equal = at("equal", "\(name).\(label).1080p.WEB-DL.H.264-FLUX.mkv", group: "b", size: 3 * giga)
                let huge = at("huge", "\(name).\(label).2160p.UHD.BluRay.REMUX.HEVC-XYZ.mkv", group: "c", label: "[RD+] 4k", size: 60 * giga)
                func unheard(_ rows: [CoreStream]) -> CoreStream? { kind ? film(seen, rows, heard: nil) : series(seen, rows, heard: nil) }
                check(unheard([huge, equal]) == equal && unheard([equal, huge]) == equal, "\(name).\(label): the watched height when the language was never known")
                check(unheard([huge]) == huge, "\(name).\(label): the larger one when nothing else is there")
            }
            // Some add-ons write the height only into their own text.
            func told(_ text: String, _ path: String, _ file: String? = nil) -> CoreStream {
                var hints: [String: Any] = ["bingeGroup": path]; hints["filename"] = file
                return stream(["name": "[RD+] Addon \(text)", "description": "\(name) \(text)", "url": "https://one.invalid/\(path)", "behaviorHints": hints])
            }
            for file in [nil, "\(name).WEB-DL.x264-FLUX.mkv"] as [String?] {
                let seen = told("1080p", "seen", "\(name).WEB-DL.x264-NTb.mkv"), equal = told("1080p", "equal", file), huge = told("4K BluRay REMUX", "huge", file)
                check(pick(seen, [huge, equal]) == equal && pick(seen, [equal, huge]) == equal, "\(name): the watched height when only the text says it")
                check(pick(seen, [huge]) == huge, "\(name): the larger one of that text when nothing else is there")
            }
            // A file that only says it has several languages goes on in one that names the heard one, or says the same.
            for (several, heard, named) in [("MULTi", "fr", "FRENCH"), ("DUAL", "ja", "JAPANESE"), ("MULTi", "fr", "TRUEFRENCH")] {
                let seen = file("\(name).\(several).1080p.WEB-DL.H.264-FW.mkv", group: "a|w"), plain = file("\(name).1080p.WEB-DL.H.264-FLUX.mkv", group: "a|w")
                let telling = file("\(name).\(named).1080p.BluRay.x264-NovaRip.mkv", group: "b|b"), other = file("\(name).\(several).1080p.WEB-DL.H.264-Tsundere.mkv", group: "a|w")
                check(pick(seen, [plain, telling], heard) == telling && pick(seen, [telling, plain], heard) == telling, "\(name).\(several): a file in \(named) before one that says nothing")
                check(pick(seen, [plain, other], heard) == other && pick(seen, [other, plain], heard) == other, "\(name).\(several): or one with several languages too")
                check(pick(telling, [plain, other], heard) == other, "\(name).\(named): goes on with several languages before one that says nothing")
                check(pick(seen, [plain], heard) == plain, "\(name).\(several): the silent one when nothing else is there")
                for words in ["SUBS", "ESubs", "Soft.Subs", "SRT", "Language.Subtitles"] {
                    let subtitled = file("\(name).\(several).\(words).1080p.WEB-DL.H.264-Tsundere.mkv", group: "a|w")
                    check(pick(telling, [subtitled, other], heard) == other && pick(telling, [other, subtitled], heard) == other, "\(name): several subtitles are no languages: \(words)")
                }
            }
        }
        let unnamed = at("one", "Example.S01E02.WEB-DL.H.265-NTb.mkv", label: "[RD+]"), low = at("one", "Example.S01E02.480p.WEB-DL.H.264-NTb.mkv", label: "[RD+] 480p")
        check(series(unnamed, [low], height: 2160) == nil, "a file without a label is measured by its picture")

        // The service. Only a mark of its own says that another one holds the file.
        let service = at("one", "Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", label: "[RD+] 1080p")
        for (label, opens) in [("[TB+] 1080p", true), ("⚡ TorBox 1080p", true), ("[TB] 1080p", false), ("TorBox 1080p", false), ("[RD] 1080p", true), ("1080p", true), ("TB 1080p", false), ("| TRB | 1080p", false), ("[PKP] 1080p", false), ("[TRB] 1080p", false),
                               ("[4K] 1080p", true), ("[HDR] 1080p", true), ("WEB-DL 1080p", true), ("Addon 1080p", true)] {
            let row = at("one", "Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", label: label, size: giga)
            check((series(service, [row]) != nil) == opens, "a file of the watched team labelled \(label)")
        }
        check(series(service, [at("one", "Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", label: "1080p")]) == nil, "another team says which service holds its file")

        // A child stays with the watched series and team. Another team may not bring in another host.
        ProfileStore.kids = true
        defer { ProfileStore.kids = false }
        let moved = at("two", "Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv"), stranger = at("two", "Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv")
        check(series(show, [stranger, moved]) == moved, "a child goes on with the watched file from another host")
        check(series(show, [stranger]) == nil, "but not with another team from there")
        check(series(show, [right]) == right, "another team from the same host")
        let named = at("one", "Example.1999.1080p.BluRay.x264-NTb.mkv", group: "a")
        func silent(_ text: String) -> CoreStream { stream(["name": "[RD+] 1080p", "description": text, "url": "https://one.invalid/silent", "behaviorHints": ["bingeGroup": "a"]]) }
        check(film(named, [silent("BluRay 1080p x264\n10 GB")]) != nil, "a child goes on with a copy whose text says nothing")
        check(film(named, [silent("Different Movie (2019) (1080p BluRay x265)")]) == nil && film(named, [silent("Example 2 (1999) (1080p BluRay x265)")]) == nil, "but never with another film")
        let plain = silent("1080p x264\n4 GB")
        for other in ["Different Movie 2019 1080p BluRay x265", "Different Movie 2019 1080p"] {
            check(film(named, [silent(other)]) == nil, "nor with one that only a line in plain words names: \(other)")
            check(film(plain, [silent(other)]) == nil, "also when the watched row names no film")
        }
        check(series(show, [wrong]) == nil && series(foreign, [wrong]) == nil, "never another show for a child")
        check(series(show, [at("two", "Different.Show.S01E02.1080p.WEB-DL.H.264-NTb.mkv")]) == nil, "nor from another host")
        check(film(movie, [at("two", "Different.Movie.2020.1080p.BluRay.x264-NTb.mkv", group: "a", size: 10 * giga)]) == nil, "never another film for a child")
    }

    /// Only names that read like a language are taken out of the rows. That may never change an answer.
    private static func names(_ check: (Bool, String) -> Void) {
        let shows = ["Russian Doll", "The French Dispatch", "English Teacher", "It", "The Italian Job", "Lost in Translation", "Hindi Medium",
                     "Deutschland 83", "The Spanish Princess", "Example", "Dark", "Lupin", "La Casa de Papel", "Dual", "Multi Dimension", "The Dub",
                     "Sub Rosa", "Je Suis Karl", "Das Boot", "Ita", "Kor", "El Camino", "Turkish Detective", "The Latin Kings", "Cz Top Show"]
        for (index, show) in shows.enumerated() {
            let titles = [show, shows[(index + 7) % shows.count]], dotted = titles.map { $0.replacingOccurrences(of: " ", with: ".") }
            for heard in [nil, "en", "it", "fr"] as [String?] {
                let whole = CWInstalledSource.Continuity(release: "g", language: heard, titles: titles), kept = whole.keepingTellingTitles()
                for tag in ["", ".iTALiAN", ".FRENCH", ".MULTi", ".GERMAN.DL", ".English", ".Dual.Audio", ".RUSSIAN"] {
                    for name in ["\(dotted[0]).S01E02\(tag).1080p.WEB-DL-NTb.mkv", "\(dotted[0]).S01E02.\(dotted[1])\(tag).1080p.WEB-DL-NTb.mkv"] {
                        let row = file(name, group: "h", label: "[RD+] 1080p\n" + show, text: titles.joined(separator: " ") + "\n" + name)
                        check(whole.namesAnotherLanguage(row) == kept.namesAnotherLanguage(row)
                              && AppleCWCard.namesOnlyOtherLanguages(row, heard: heard, named: whole) == AppleCWCard.namesOnlyOtherLanguages(row, heard: heard, named: kept),
                              "the same language with fewer names: \(name) heard \(heard ?? "nothing")")
                    }
                }
            }
        }
    }

    private static func order(_ check: (Bool, String) -> Void) {
        let ntb = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "c|1080p")
        let flux = file("Example.S01E02.2160p.WEB-DL.H.265-FLUX.mkv", group: "b|2160p", label: "[RD+] 2160p")
        for state in List.allCases {
            func best(_ groups: [CoreStreamSourceGroup], _ last: Last? = Last(), pin: ResolvedPin? = nil, resumes: Bool = false,
                      movie: Bool = false, episode: Int = 2, change: (inout AppleCWSourceChoice.Offer) -> Void = { _ in }) -> CoreStream? {
                pick(groups, after: last, state: state, episode: episode, movie: movie, resumes: resumes, pin: pin, change: change)
            }
            func wins(_ row: CoreStream) -> (inout AppleCWSourceChoice.Offer) -> Void { { $0.winner = row; $0.winnerOpens = true } }

            check(best([list("B", [flux]), list("C", [ntb])], change: wins(flux)) == ntb, "the watched team before the list's own winner")

            // The viewer's own media server.
            var server = file("Example - S01E02.1080p.mkv", group: AppleCWSourceChoice.serverGroup + "1", label: "Living room 1080p")
            server.mediaServerSelectionID = UUID()
            check(best([list("Server", [server]), list("C", [ntb])], Last(release: AppleCWSourceChoice.serverGroup + "1"), change: wins(server)) == server,
                  "a series from the viewer's own server stays there")
            check(best([list("C", [flux, ntb]), list("Server", [server])], Last(release: AppleCWSourceChoice.serverGroup + "1"), change: wins(flux)) == server,
                  "also when the list puts another file first")
            check(best([list("Server", [server])], change: wins(server)) == server, "a server file plays when the watched team is not there")

            // A pin is the viewer's word.
            let beta = list("Beta", [flux]), gamma = list("Gamma", [ntb])
            let pinned = ResolvedPin(pin: SourcePin(installation: PlaybackInstallation.pinToken(for: beta.id, profile: "viewer"), addon: "Beta",
                                                    quality: "Best", flavor: ""), scope: .global, profile: "viewer")
            check(best([gamma, beta], pin: pinned) == flux, "the pinned add-on before the watched team elsewhere")
            check(best([gamma], pin: pinned) == ntb, "a pin without a file leaves the usual order")

            // The very file that was on screen, in another add-on and under another name.
            let same = file("Example.S01E01.1080p.WEB-DL.H.264-NTb.mkv", group: "z")
            let higher = file("Example.S01E01.2160p.WEB-DL.DV.H.265-NTb.mkv", group: "c|2160p", label: "[RD+] 2160p")
            check(best([list("C", [higher]), list("Z", [same])], resumes: true, episode: 1) == same, "the same file continues")
            let labelled = "Example.S01E01.1080p.WEB-DL.iTALiAN.H.264-MeM.mkv", again = file(labelled, group: "z")
            check(best([list("C", [higher]), list("Z", [again])], Last(file: labelled, release: nil), resumes: true, episode: 1) == again,
                  "the same file continues whatever its label says")
            let sparks = file("Movie.2020.1080p.BluRay.x264-SPARKS.mkv", group: "z"), remux = file("Movie.2020.2160p.REMUX-FraMeSToR.mkv", label: "[RD+] 2160p")
            check(best([list("C", [remux]), list("Z", [sparks])],
                       Last(file: "Movie.2020.1080p.BluRay.x264-SPARKS.mkv", release: nil, titles: ["Movie"]), resumes: true, movie: true) == sparks,
                  "the same film file continues")

            // The watched height of the watched team, when it is there.
            let uhd = file("Example.S01E02.2160p.WEB-DL.DV.H.265-NTb.mkv", group: "x|2160p", label: "[RD+] 2160p DV")
            let release = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p")
            check(best([list("C", [uhd, release])]) == release, "the same release before a higher picture of its team")
            check(best([list("C", [uhd, ntb])]) == ntb, "the watched height before a higher one under other names")
            check(best([list("C", [uhd, flux])]) == uhd, "a higher picture of the team before another team")

            // The heard language counts more than the height, and only inside the team or its group.
            for (team, other) in [("NTb", "NTb"), ("FLUX", "MeM")] {
                let spoken = file("Example.S01E02.2160p.WEB-DL.ENGLISH.H.264-\(team).mkv", group: "a|1080p", label: "[RD+] 2160p")
                let silent = file("Example.S01E02.1080p.WEB-DL.H.264-\(other).mkv", group: "a|1080p")
                check(best([list("B", [spoken, silent])]) == spoken && best([list("B", [silent, spoken])]) == spoken,
                      "a higher file in the heard language before one without a label: " + team)
            }

            // Another show with the same numbers, from the watched team.
            for (name, watched) in [("Example.UK.S01E02", "Example.S01E01"), ("Other.Show.S01E02", "Example.S01E01"), ("Example.1996.S01E02", "Example.2021.S01E01")] {
                let stranger = file(name + ".1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p")
                let right = file((watched.contains("2021") ? "Example.2021" : "Example") + ".S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "b|1080p")
                let last = Last(file: watched + ".1080p.WEB-DL.H.264-NTb.mkv")
                check(best([list("C", [stranger]), list("B", [right])], last) == right, "the right show before the watched team: " + name)
                check(best([list("C", [stranger])], last) == (state == .waiting ? nil : stranger), "a name that may be a translation plays at the end: " + name)
            }
            let casa = file("La.Casa.de.Papel.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p")
            let heist = file("Money.Heist.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "b|1080p")
            check(best([list("B", [heist]), list("C", [casa])],
                       Last(file: "La.Casa.de.Papel.S01E01.1080p.WEB-DL.H.264-NTb.mkv", titles: ["Money Heist", "The Great Escape"])) == casa,
                  "a file named like the watched one belongs to the show, whatever the catalogue calls it")

            // One address from two add-ons.
            let plain = "Example.S01E02.1080p.WEB-DL.AAC2.0.mkv"
            let twin = file(plain, group: "b|1080p", path: "twin"), own = file(plain, group: "a|1080p", path: "twin")
            let nameless = Last(file: "Example.S01E01.1080p.WEB-DL.mkv")
            check(best([list("B", [flux, twin]), list("C", [own])], nameless)?.url == own.url, "the copy of the watched release is found under its address")

            // An add-on whose last link just failed.
            let alpha = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", path: "alpha")
            let copy = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", path: "copy")
            check(best([list("Alpha", [alpha]), list("Beta", [copy])]) { $0.failing = ["alpha"] } == copy, "the add-on that just failed comes later")
        }
    }

    private static func languages(_ check: (Bool, String) -> Void) {
        let flux = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y")
        for state in List.allCases {
            func best(_ rows: [CoreStream], _ last: Last? = Last(), change: (inout AppleCWSourceChoice.Offer) -> Void = { _ in }) -> CoreStream? {
                pick([list("B", rows)], after: last, state: state, change: change)
            }
            func first(_ row: CoreStream) -> (inout AppleCWSourceChoice.Offer) -> Void { { $0.winner = row; $0.winnerOpens = true } }
            // What was heard was never recorded, so nothing speaks against the watched release.
            let french = file("Example.S01E02.1080p.WEB-DL.FRENCH.H.264-FW.mkv", group: "x|1080p")
            let unknown = Last(file: "Example.S01E01.1080p.WEB-DL.FRENCH.H.264-FW.mkv", release: "x|1080p", heard: nil)
            check(best([flux, french], unknown, change: first(flux)) == french && best([french], unknown) == french,
                  "the watched release without a recorded language simply plays")
            let german = file("Example.S01E02.1080p.WEB-DL.GERMAN.mkv", group: "x|1080p")
            check(best([flux, german], Last(file: "Example.S01E01.1080p.WEB-DL.GERMAN.mkv", release: "x|1080p", heard: nil)) == german,
                  "also without a team in its name")

            // The watched file had no such label, so one in another language comes after the viewer's own.
            let english = file("Example.S01E02.1080p.WEB-DL.ENGLISH.H.264-FLUX.mkv", group: "x|1080p")
            let plain = Last(release: "x|1080p", heard: nil)
            check(best([german, english], plain, change: first(english)) == english && best([german, flux], plain, change: first(flux)) == flux,
                  "nothing recorded, and a label in another language comes last")
            check(best([german], plain) == (state == .waiting ? nil : german), "it still plays when nothing else is there")
            let germanTeam = file("Example.S01E02.1080p.WEB-DL.GERMAN.H.264-NTb.mkv", group: "q"), strangers = file("Example.S01E02.1080p.WEB-DL.GERMAN.H.264-MeM.mkv", group: "q")
            check(best([strangers, german, germanTeam], plain, change: first(strangers)) == (state == .waiting ? nil : germanTeam),
                  "the watched team also goes first among files in another language")
            let film = file("Example.2020.1080p.WEB-DL.ENGLISH.H.264-FLUX.mkv", group: "x|1080p")
            let dubbedFilm = file("Example.2020.1080p.WEB-DL.GERMAN.H.264.mkv", group: "x|1080p")
            check(pick([list("B", [film, dubbedFilm])], after: Last(file: "Example.2020.1080p.WEB-DL.H.264-NTb.mkv", release: "x|1080p", heard: nil, titles: ["Example"]),
                       state: state, movie: true, resumes: true, change: first(film)) == film, "a film never has a recorded language")
            let frenchTeam = file("Example.2020.VFF.1080p.WEB-DL.H.264-NTb.mkv", group: "x|1080p"), silentFilm = file("Example.2020.1080p.WEB-DL.H.264-MeM.mkv", group: "q")
            check(pick([list("B", [frenchTeam, silentFilm])], after: Last(file: "Example.2020.1080p.WEB-DL.H.264-NTb.mkv", release: "x|1080p", heard: nil, titles: ["Example"]),
                       state: state, movie: true, resumes: true, change: first(frenchTeam)) == silentFilm, "VFF is French there as well")

            // Rows are read in blocks, and the wanted one can stand anywhere.
            let crowd = (0..<50).map { file("Example.S01E03.1080p.WEB-DL.H.264-FLUX.mkv", group: "y", path: "crowd\($0)") }
            let wanted = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y")
            for place in [0, 15, 16, 17, 47, 48, 49, 50] {
                check(best(Array(crowd[..<place]) + [wanted] + crowd[place...], Last()) == wanted, "the only fitting file at place \(place)")
            }

            // A language in the name of the show is no language of the file.
            let doll = file("Russian.Doll.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y")
            let dolls = Last(file: "Russian.Doll.S01E01.1080p.WEB-DL.H.264-NTb.mkv", heard: nil, titles: ["Russian Doll", "The Great Escape"])
            check(best([doll], dolls) == doll, "Russian Doll in the viewer's language")
            for (show, text) in [("The French Dispatch", "The French Dispatch S01E02 1080p"), ("The Italian Job", "The Italian Job\nS01E02 1080p")] {
                let dotted = show.replacingOccurrences(of: " ", with: ".")
                let row = file(dotted + ".S01E02." + dotted + ".1080p.WEB-DL.H.264-FLUX.mkv", group: "y", text: text)
                let before = Last(file: dotted + ".S01E01.1080p.WEB-DL.H.264-NTb.mkv", heard: nil, titles: [show, "The Great Escape"])
                check(AppleCWCard.namesOnlyOtherLanguages(row), "without the name this file seems to be foreign: " + show)
                check(best([row], before) == row, "the name of the show is taken out first: " + show)
            }

            // The heard language, then several languages, then none.
            let italian = file("Example.S01E02.1080p.WEB-DL.iTALiAN.H.264-MeM.mkv", group: "z")
            let uhd = file("Example.S01E02.2160p.WEB-DL.DDP5.1.Atmos.H.265-FLUX.mkv", group: "y", label: "[RD+] 2160p")
            let heardItalian = Last(file: "Example.S01E01.1080p.WEB-DL.iTALiAN.H.264-NTb.mkv", heard: "it")
            check(best([uhd, flux, italian], heardItalian, change: first(uhd)) == italian, "another team in the heard language before one without a label")
            let dubbed = Last(file: "[Yameii] Example - 01 [English Dub] [CR WEB-DL 1080p].mkv", release: "a")
            let subs = file("[SubsPlease] Example - 02 (1080p).mkv", group: "s")
            let dual = file("[EMBER] Example - 02 (1080p) [Dual Audio] (Japanese + English).mkv", group: "e")
            let dub = file("[Judas] Example - 02 (1080p) [English Dub].mkv", group: "j")
            check(best([subs, dub], dubbed) == dub && best([subs, dual], dubbed) == dual && best([subs], dubbed) == subs,
                  "a dub or both languages before a file that says nothing")

            // Another team in another language stays refused, also when the list puts it first.
            check(best([italian], change: first(italian)) == nil, "another team in another language stays refused")
            check(best([italian, flux], change: first(italian)) == flux, "the right file before the winner in another language")
            let own = file("Example.S01E02.1080p.WEB-DL.iTALiAN.H.264-NTb.mkv", group: "c")
            check(best([own, flux], change: first(own)) == flux, "another team in the heard language before the own one in another")
            check(best([own]) == (state == .waiting ? nil : own), "the watched team in another language plays at the end")
            check(best([italian], nil, change: first(italian)) == (state == .waiting ? nil : italian), "with nothing remembered the only file plays at the end")

            // A language in the name of the show is no label.
            for sign in ["", "📄 ", "📁 "] {
                let name = "Russian.Doll.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", spoken = "Russian Doll - S01E02 - The Great Escape.mkv"
                let titles = ["Russian Doll", "The Great Escape"]
                let doll = file(name, group: "y", text: sign + name)
                let dolled = Last(file: "Russian.Doll.S01E01.1080p.WEB-DL.H.264-NTb.mkv", titles: titles)
                check(best([doll], dolled) == doll, "a language in the name of the show")
                let words = file(spoken, group: "y", text: sign + spoken)
                check(best([words], dolled) == words, "the same in plain words")
                let real = file("Russian.Doll.S01E02.1080p.WEB-DL.iTALiAN.H.264-MeM.mkv", group: "y",
                                text: sign + "Russian.Doll.S01E02.1080p.WEB-DL.iTALiAN.H.264-MeM.mkv")
                check(best([real], dolled) == nil, "a real label still counts there")
            }
        }
    }

    private static func episodes(_ check: (Bool, String) -> Void) {
        for state in List.allCases {
            func best(_ rows: [CoreStream], _ last: Last?, season: Int = 1, change: (inout AppleCWSourceChoice.Offer) -> Void = { _ in }) -> CoreStream? {
                pick([list("B", rows)], after: last, state: state, season: season, change: change)
            }
            let full = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y", size: 3_000_000_000)
            for clip in ["Inside.the.Episode", "Behind.the.Scenes", "Featurette", "Recap"] {
                let extra = file("Example.S01E02.\(clip).1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", size: 200_000_000)
                check(best([extra, full], Last(size: 3_000_000_000)) == full, "no bonus clip in place of the episode: \(clip)")
            }
            let small = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", size: 40_000_000)
            check(best([small, full], Last(size: 3_000_000_000)) == full, "a tiny copy comes after a full file")
            check(best([small], Last(size: 42_000_000)) == small, "a short episode is as small as the last one")

            // Numbers without a season.
            let wanted = file("Example.S02E02.1080p.WEB-DL.H.264-VARYG.mkv", group: "v")
            let anime = Last(file: "[SubsPlease] Example S2 - 01 (1080p).mkv", season: 2, release: "s", heard: nil)
            for wrong in ["[SubsPlease] Example - 02 (1080p).mkv", "[SubsPlease] Example S1 - 02 (1080p).mkv"] {
                check(best([file(wrong, group: "s"), wanted], anime, season: 2) == wanted, "never the same number of another season")
                check(best([file(wrong, group: "s")], anime, season: 2) == nil, "not even when it is the only one")
            }
            let right = file("[SubsPlease] Example S2 - 02 (1080p).mkv", group: "s"), other = file("[EMBER] Example S2 - 02 (1080p).mkv", group: "e")
            check(best([wanted, other, right], anime, season: 2) == right, "the next number of the watched season")
            let running = Last(file: "[SubsPlease] Example - 13 (1080p).mkv", season: 2, release: "s", heard: nil)
            let next = file("[SubsPlease] Example - 14 (1080p).mkv", group: "s")
            check(best([file("[SubsPlease] Example - 02 (1080p).mkv", group: "s"), next], running, season: 2) == next, "a count over all seasons goes on")
            // A word behind the number does not hide it.
            for tail in ["ITA", "SUB ITA", "DUAL", "MULTi", "ITA (1080p)", "1080p ITA", "SUB ITA 1080p"] {
                let before = Last(file: "[MeM] Example - 01 \(tail).mkv", release: "s", heard: nil)
                let third = file("[MeM] Example - 03 \(tail).mkv", group: "s"), second = file("[MeM] Example - 02 \(tail).mkv", group: "s")
                check(best([third, second], before) == second && best([third], before) == nil, "the number in front of " + tail)
            }
            check(CWInstalledSource.runningNumber("Example - 24 Hours.mkv") == nil && CWInstalledSource.runningNumber("Example - 2 English Men.mkv") == nil,
                  "a number that starts a title is none")
            // Such names often say no source. The same team in another language is still the last choice.
            let italianTeam = Last(file: "[FLUX] Example - 01 (1080p) ITA.mkv", release: "owner", heard: "it")
            let inEnglish = file("[FLUX] Example - 02 (1080p) ENGLISH.mkv", group: "b"), strange = file("[MeM] Example - 02 (1080p) ENGLISH.mkv", group: "b")
            check(best([inEnglish], italianTeam) == (state == .waiting ? nil : inEnglish) && best([strange], italianTeam) == nil,
                  "a numbered file of the watched team in another language plays at the end")
            let open = file("[EMBER] Example - 02 (1080p).mkv", group: "e")
            check(best([open], nil, season: 2) == (state == .waiting ? nil : open) && best([open, wanted], nil, season: 2) == wanted,
                  "a number that leaves the season open comes last")
        }
    }

    private static func opening(_ check: (Bool, String) -> Void) {
        let flux = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y")
        let ntb = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "c")
        let hash = String(repeating: "b", count: 40)
        for state in List.allCases {
            func best(_ rows: [CoreStream], _ last: Last? = Last(), change: (inout AppleCWSourceChoice.Offer) -> Void = { _ in }) -> CoreStream? {
                pick([list("B", rows)], after: last, state: state, change: change)
            }
            check(best([ntb, flux]) { $0.refused = [AppleCWSourceChoice.request(ntb)] } == flux, "a file that did not open makes room for the next")
            check(best([ntb]) { $0.refused = [AppleCWSourceChoice.request(ntb)]; $0.winner = ntb; $0.winnerOpens = true } == nil, "and is not tried again")

            // One address under two names is one dead link. A new address or other headers are worth a try.
            func copy(_ row: CoreStream, _ fields: [String: Any]) -> CoreStream {
                let hints: [String: Any] = ["filename": row.behaviorHints!.filename!, "bingeGroup": "e"]
                return stream(["name": "[TB+] 1080p", "url": row.url!, "behaviorHints": hints].merging(fields) { $1 })
            }
            let twin = copy(ntb, [:])
            func dead(_ winner: CoreStream) -> (inout AppleCWSourceChoice.Offer) -> Void {
                { $0.refused = [AppleCWSourceChoice.request(ntb)]; $0.winner = winner; $0.winnerOpens = true }
            }
            check(best([twin, flux], change: dead(twin)) == flux && best([twin], change: dead(twin)) == nil, "a dead address stays dead under another name")
            let moved = copy(ntb, ["url": "https://cdn.invalid/moved.mkv"]), keyed = copy(ntb, [
                "behaviorHints": ["filename": ntb.behaviorHints!.filename!, "notWebReady": true, "proxyHeaders": ["request": ["Referer": "https://a.invalid/"]]]])
            check(best([moved, flux], change: dead(moved)) == moved && best([keyed, flux], change: dead(keyed)) == keyed,
                  "a new address or other headers are a new request")

            let held = torrent("Example.S01E02.2160p.WEB-DL.H.265-NTb.mkv", hash: "b", group: "t")
            var other = held
            other.installedServiceID = UUID()
            check(AppleCWSourceChoice.request(other) != AppleCWSourceChoice.request(held)
                  && AppleCWSourceChoice.request(torrent("x.mkv", hash: "b", group: "u")) == AppleCWSourceChoice.request(held),
                  "a torrent is its hash, its file and the account that is asked")
            check(best([held]) == nil, "a torrent no service is known to hold does not start")
            check(best([held]) { $0.cached = [hash] } == held, "one the service holds does, also with something remembered")
            // And it is the same team in another group too.
            let numbered = Last(file: "[MeM] Example - 01 (1080p).mkv", release: "a|1080p", heard: nil)
            let sameTeam = file("[MeM] Example - 02 (2160p).mkv", group: "b"), otherTeam = file("[FLUX] Example - 02 (1080p).mkv", group: "a|1080p")
            check(best([otherTeam, sameTeam], numbered) == sameTeam, "a numbered file of the watched team before another team in its group")
            check(best([held, ntb]) { $0.cached = [hash] } == ntb && best([held, ntb], nil) { $0.cached = [hash] } == ntb, "a link opens sooner")
            check(best([held]) { $0.cached = [hash]; $0.opensTorrents = false } == nil, "after two that did not open only links are tried")
            for opens in [true, false] {
                func tired(_ offer: inout AppleCWSourceChoice.Offer) {
                    (offer.cached, offer.opensTorrents, offer.winner, offer.winnerOpens) = ([hash], false, held, opens)
                }
                check(best([held], change: tired) == nil && best([held, flux], change: tired) == flux, "also when the list puts a torrent first")
            }
            check(best([held, flux], nil) { $0.cached = [hash]; $0.winner = held; $0.winnerOpens = true } == held,
                  "with nothing remembered the list's winner stays first")
            let peer = best([held], Last()) { $0.winner = held; $0.winnerOpens = state != .waiting }
            check(peer == (state == .waiting ? nil : held), "the viewer's own torrent follows when nothing opens at once")

            // A link that asks the service to fetch the file is the very last resort, and never before every add-on answered.
            let asks = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "d", label: "[RD download] 1080p Uncached")
            for last in [nil, Last()] {
                check(best([asks], last) { $0.winner = asks } == (state == .complete ? asks : nil), "no download link while others can still answer")
                check(best([asks, flux], last) { $0.winner = asks } == flux, "a ready link before it")
            }

            // The list's winner does not fit. The links it came with may ask the service instead, others may not.
            let elsewhere = file("Example.S01E02.1080p.WEB-DL.H.264-MeM.mkv", group: "other", label: "[RD download] 1080p")
            for label in ["[RD download] 2160p", "Beta 2160p"] {
                let late = label.contains("download")
                let third = file("Example.S01E03.2160p.WEB-DL.H.264-FLUX.mkv", group: "d", label: label, hash: late ? nil : hash)
                let second = late ? asks : file("Example.S01E02.1080p.WEB-DL.ENGLISH.H.264-FLUX.mkv", group: "d", label: "Beta 1080p", hash: hash)
                check(best([third, second]) { $0.winner = third } == (state == .complete ? second : nil), "the right episode beside the winner: " + label)
                check(best([third, second]) { $0.winner = third; $0.refused = [AppleCWSourceChoice.request(second)] } == nil, "not when it failed: " + label)
                check(best([third, elsewhere]) { $0.winner = third } == nil, "nor a file the list did not put first: " + label)
            }

            // Neither a team nor a group is known. The same ending alone is no proof.
            let bare = Last(file: "Example.S01E01.1080p.WEB-DL.H.264.mkv", release: nil)
            let unmarked = file("Example.S01E02.1080p.WEB-DL.H.264.mkv", group: "q", label: "Beta 1080p", hash: hash)
            check(best([unmarked, flux], bare) == flux, "a ready file before a link that may have to load first")

            let marked = file("Example.S01E02.1080p.WEB-DL.H.264-NTb.mkv", group: "a|1080p", label: "Beta 1080p", hash: hash)
            let stranger = file("Example.S01E02.1080p.WEB-DL.H.264-FLUX.mkv", group: "y", label: "Beta 1080p", hash: hash)
            check(best([marked]) == marked, "the watched release plays without a cache mark")
            check(best([stranger]) == nil, "another team without one waits for a better file")
            check(best([stranger], nil) { $0.winner = stranger } == (state == .waiting ? nil : stranger), "with nothing remembered it plays at the end")

            // The list's winner belongs to another episode. The right one from any add-on is better than none.
            let wrong = file("Example.S01E03.2160p.WEB-DL.H.265-FLUX.mkv", group: "w", label: "[RD+] 2160p")
            check(pick([list("A", [wrong]), list("B", [flux])], after: nil, state: state) { $0.winner = wrong; $0.winnerOpens = true } == flux,
                  "a mislabelled winner does not hide the right file")
            check(best([wrong]) { $0.winner = wrong; $0.winnerOpens = true } == nil, "never another episode")
            let low = file("Example.S01E02.720p.WEB-DL.H.264-NTb.mkv", group: "a|720p", label: "[RD+] 720p")
            check(best([low]) { $0.winner = low; $0.winnerOpens = true } == nil && best([low, flux]) == flux, "never below the watched height")
        }
        // An add-on that answers late is read next to what is already known.
        var choice = AppleCWSourceChoice(episode: .init(id: "tt1:1:2", season: 1, episode: 2), resumes: false, saved: nil,
                                         watched: .init(release: "c", language: "en"), remembers: true, floor: 0, pin: nil)
        check(pick(&choice, from: .init(groups: [list("A", [flux])], waits: true)) == flux, "the first answer")
        check(pick(&choice, from: .init(groups: [list("A", [flux]), list("C", [ntb])], waits: true)) == ntb, "a later answer with the watched release")
    }
}
