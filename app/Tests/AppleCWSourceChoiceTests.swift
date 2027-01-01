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
            copies(check)
        }
    }

    /// A link died while the file played. What its own add-on still lists goes on, never a smaller picture or a download.
    private static func copies(_ check: (Bool, String) -> Void) {
        let base = "https://addon.invalid/a", profile = "p", token = PlaybackInstallation.token(for: base, profile: profile)!
        func copy(of row: CoreStream, _ rows: [CoreStream], movie: Bool = false, heard: String? = "en", height: Int = 1080,
                  from addon: String = "A") -> CoreStream? {
            final class Box: @unchecked Sendable { var row: CoreStream? }
            let box = Box(), ended = AppleCWSourceChoice.Ended(
                row: row, title: "Example", episodeTitle: movie ? nil : "The Second One",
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
