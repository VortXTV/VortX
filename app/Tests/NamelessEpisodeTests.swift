import Foundation

/// Simple add-ons give a server, a picture height and an address, but no file name. Next, the episode list, the natural
/// end and the Continue Watching card go on with the row most like the watched one, never with another episode or show.
extension EpisodeAudioSelectionTests {
    private struct Nameless {
        let about: String, watched: CoreStream, rows: [CoreStream]
        var plays: Int?          // the one row that may play
        var next = (1, 3), heard: String? = "en"
        var card = true          // the card has the same answer
    }

    private static func source(_ text: String, _ url: String, group: String? = nil, file: String? = nil,
                               name: String = "Addon", hash: String? = nil) -> CoreStream {
        var row: [String: Any] = ["name": name, "description": text]
        row["url"] = hash == nil ? (url.contains("://") ? url : "https://host.example.org/" + url) : nil
        row["infoHash"] = hash
        var hints: [String: Any] = [:]
        hints["bingeGroup"] = group; hints["filename"] = file
        row["behaviorHints"] = hints.isEmpty ? nil : hints
        return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: row))
    }

    private static func namelessCases() -> [Nameless] {
        var all: [Nameless] = []
        for group in [nil, "addon"] as [String?] {
            let about = group == nil ? "no group" : "one shared group"
            func row(_ text: String, _ url: String, file: String? = nil, hash: String? = nil) -> CoreStream {
                source(text, url, group: group, file: file, hash: hash)
            }
            func add(_ name: String, _ watched: CoreStream, _ rows: [CoreStream], plays: Int?, next: (Int, Int) = (1, 3), card: Bool = true) {
                for heard in ["en", nil] as [String?] {
                    all.append(.init(about: "\(name), \(about), heard \(heard ?? "unknown")", watched: watched, rows: rows,
                                     plays: plays, next: next, heard: heard, card: card))
                }
            }
            let hd = row("1080p English", "a/8f3c.mp4")
            add("one row", hd, [row("1080p English", "a/91bd.mp4")], plays: 0)
            add("three pictures", hd, [row("2160p English", "b/1x.mp4"), row("1080p English", "b/2x.mp4"), row("720p English", "b/3x.mp4")], plays: 1)
            add("the next picture above", hd, [row("2160p English", "b/1x.mp4"), row("1440p English", "b/2x.mp4"), row("720p English", "b/3x.mp4")], plays: 1)
            add("only a lower picture", hd, [row("720p English", "b/3x.mp4")], plays: nil)
            add("two servers", row("Server 2 1080p English", "a/s2.mp4"),
                [row("Server 1 1080p English", "b/s1.mp4"), row("Server 2 1080p English", "b/s2.mp4")], plays: 1)
            add("a size and the episode in the text", row("Example S01E02\nServer 2 1.4 GB 1080p English", "a/8f3c.mp4"),
                [row("Example S01E03\nServer 1 1.4 GB 1080p English", "b/1x.mp4"), row("Example S01E03\nServer 2 1.3 GB 1080p English", "b/2x.mp4")], plays: 1)
            add("no picture named", row("Stream English", "a/8f3c.mp4"), [row("Stream English", "a/91bd.mp4")], plays: 0)
            add("an address that ends in the picture", row("1080p English", "show/1/2/1080.mp4"), [row("1080p English", "show/1/3/1080.mp4")], plays: 0)
            add("an address that ends in a number", row("1080p English", "d/4931.mp4"), [row("1080p English", "d/4933.mp4")], plays: 0)
            add("a folder number that only looks like the episode", row("1080p English", "2/8f3c.mp4"), [row("1080p English", "7/91bd.mp4")], plays: 0)
            add("a playlist", row("1080p English", "x/8f3c/1080.m3u8"), [row("1080p English", "x/91bd/1080.m3u8")], plays: 0)
            add("the first episode of the next season", hd, [row("1080p English", "a/91bd.mp4")], plays: 0, next: (2, 1))
            for server in ["http://host.example.org", "http://192.168.1.20:8080", "http://nas:8080", "https://server.local", "https://host.example.org:8443"] {
                add("the same server \(server)", row("1080p English", server + "/a/8f3c.mp4"), [row("1080p English", server + "/a/91bd.mp4")], plays: 0)
            }
            add("another episode beside it", hd, [row("Example S01E05 1080p English", "b/1x.mp4"), row("1080p English", "b/2x.mp4")], plays: 1)
            add("another show beside it", hd, [row("Another Show S01E03 1080p English", "b/1x.mp4"), row("1080p English", "b/2x.mp4")], plays: 1)
            add("a trailer and a torrent beside it", hd, [row("Trailer 1080p English", "b/t.mp4"),
                row("1080p English", "", hash: String(repeating: "a", count: 40)), row("1080p English", "b/2x.mp4")], plays: 2)
            add("another episode in the text", hd, [row("Example S01E05 1080p English", "a/91bd.mp4")], plays: nil)
            for label in ["Episode 5", "Ep. 5", "E05", "Folge 5", "Odcinek 5"] {
                add("another episode in words \(label)", hd, [row(label + " 1080p English", "a/91bd.mp4")], plays: nil)
            }
            for label in ["Trailer", "Teaser", "Sample", "Recap"] {
                add("only an extra \(label)", hd, [row(label + " 1080p English", "a/91bd.mp4")], plays: nil)
            }
            add("the labelled language first", hd, [row("Server 1 1080p", "b/1x.mp4"), row("Server 2 1080p English", "b/2x.mp4")], plays: 1)
            add("a row without a picture after a labelled one", hd, [row("Mobile English", "b/1x.mp4"), row("2160p English", "b/2x.mp4")], plays: 1)
            add("another episode in the address", row("1080p English", "show/1/2.mp4"), [row("1080p English", "show/1/5.mp4")], plays: nil)
            for path in ["series/Name/season/1/episode/7/master.m3u8", "show/s01/e07/master.m3u8", "ep-7/index.m3u8"] {
                add("an address that spells another episode \(path)", hd, [row("1080p English", path)], plays: nil)
                add("an address that spells the episode \(path)", hd, [row("1080p English", path.replacingOccurrences(of: "7", with: "3"))], plays: 0)
            }
            add("an address that counts along", row("1080p English", "show/1/2/master.m3u8"), [row("1080p English", "show/1/7/master.m3u8")], plays: nil)
            add("a key that only looks like an episode", hd, [row("1080p English", "a3/e7/91bd.m3u8")], plays: 0)
            add("the watched playlist with a new end", row("1080p English", "x/master.m3u8?hdnts=exp=9999999998~hmac=ab"),
                [row("1080p English", "x/master.m3u8?hdnts=exp=9999999999~hmac=cd")], plays: nil)
            add("another show", hd, [row("Another Show S01E03 1080p English", "a/91bd.mp4")], plays: nil)
            add("the file of another show", hd, [row("1080p English", "a/91bd.mp4", file: "Another.Show.S01E03.1080p.WEB-DL.English.x264-TEAM.mkv")], plays: nil)
            add("the watched address", hd, [row("1080p English", "a/8f3c.mp4")], plays: nil)
            add("the watched address, signed again", row("1080p English", "a/x.mp4?token=1&expires=9999999999"),
                [row("1080p English", "a/x.mp4?token=2&expires=9999999998")], plays: nil)
            // A name may stand only in a field of the address, and a file may add a country or a year to the name of the show.
            add("another show in a field of the address", hd, [row("1080p English", "get/91bd?file=Mountain.S01E03.mp4")], plays: nil)
            add("another episode in a field of the address", row("1080p English", "get/8f3c?file=Example.S01E02.mp4"),
                [row("1080p English", "get/91bd?file=Example.S01E05.mp4")], plays: nil)
            add("the episode in a field of the address", hd, [row("1080p English", "get/91bd?file=Example.US.S01E03.mp4")], plays: 0)
            add("a translated name in a field of the address", row("1080p English", "get/8f3c?name=Beispiel.S01E02.mp4"),
                [row("1080p English", "get/91bd?name=Beispiel.S01E03.mp4")], plays: 0)
            func short(_ name: String, _ url: String) -> CoreStream { row("1080p English", url, file: name + ".1080p.mp4") }
            let american = short("Example.US.S01E02", "a/8f3c.mp4")
            add("the same country", american, [short("Example.UK.S01E03", "b/1x.mp4"), short("Example.US.S01E03", "b/2x.mp4")], plays: 1)
            add("only another country", american, [short("Example.UK.S01E03", "a/91bd.mp4")], plays: nil)
            add("only another year", short("Example.2019.S01E02", "a/8f3c.mp4"), [short("Example.2005.S01E03", "a/91bd.mp4")], plays: nil)
            add("only a torrent", hd, [row("1080p English", "", hash: String(repeating: "a", count: 40))], plays: nil)
            add("this device's own server", hd, [row("1080p English", "http://127.0.0.1:8080/a/91bd.mp4")], plays: nil, card: false)
            add("a home server after a public one", hd, [row("1080p English", "http://192.168.1.20:8080/a/91bd.mp4")], plays: nil, card: false)
        }
        all.append(.init(about: "a count of the add-on's own", watched: source("Episode 14 1080p", "a/8f3c.mp4"),
                         rows: [source("Episode 15 1080p", "a/91bd.mp4")], plays: 0))
        all.append(.init(about: "a plain file name", watched: source("1080p", "a/8f3c.mp4", file: "Example S01E02 1080p.mkv"),
                         rows: [source("1080p", "a/91bd.mp4", file: "Example S01E03 1080p.mkv")], plays: 0))
        all.append(.init(about: "a plain file name of another show", watched: source("1080p", "a/8f3c.mp4", file: "Example S01E02 1080p.mkv"),
                         rows: [source("1080p", "a/91bd.mp4", file: "Another Show S01E03 1080p.mkv")], plays: nil))
        // An add-on may name its files, or send a group, for one episode and not for the next.
        func mixed(_ about: String, _ old: (group: String?, file: String?), _ new: (group: String?, file: String?),
                   text: String = "1080p English", plays: Int? = 0) {
            all.append(.init(about: about, watched: source(text, "a/8f3c.mp4", group: old.group, file: old.file),
                             rows: [source(text, "a/91bd.mp4", group: new.group, file: new.file)], plays: plays))
        }
        let file = "Example.S01E03.1080p.WEB-DL.English.x264-TEAM.mkv"
        mixed("M1 then a file name", (nil, nil), (nil, file))
        mixed("M2 then a file name and a group", (nil, nil), ("addon", file))
        mixed("M3 then a group", (nil, nil), ("addon", nil))
        mixed("M4 grouped, then a file name", ("addon", nil), ("addon", file))
        mixed("M5 grouped, then a file name without the group", ("addon", nil), (nil, file))
        mixed("M6 grouped, then no group", ("addon", nil), (nil, nil))
        mixed("M7 grouped, then another group", ("addon", nil), ("addon-2", nil))
        mixed("M8 a group with a lower picture", ("addon-1080p", nil), ("addon-720p", nil), text: "Server", plays: nil)
        mixed("M9 a group in another language", ("addon-1080p-English", nil), ("addon-1080p-French", nil), text: "1080p", plays: nil)
        mixed("M10 the file of another episode", ("addon", nil), (nil, "Example.S01E05.1080p.WEB-DL.English.x264-TEAM.mkv"), plays: nil)
        for server in ["http://host.example.org", "http://192.168.1.20:8080", "http://nas:8080"] {
            func named(_ episode: Int, _ leaf: String) -> CoreStream {
                source("Files", "\(server)/a/\(leaf).mkv", group: "addon-1080p", file: "Example.S01E0\(episode).1080p.WEB-DL.English.x264-TEAM.mkv")
            }
            all.append(.init(about: "a named file at \(server)", watched: named(2, "8f3c"), rows: [named(3, "91bd")], plays: 0))
            all.append(.init(about: "another episode's file at \(server)", watched: named(2, "8f3c"), rows: [named(5, "91bd")], plays: nil))
        }
        return all
    }

    @MainActor static func namelessChecks(_ check: (Bool, String) -> Void) async {
        let base = "https://provider.example.org/configuration", addon = "Addon", profile = UUID().uuidString
        let token = PlaybackInstallation.token(for: base, profile: profile)!
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        // The filter for titles is off unless the viewer turns it on, so it cannot be what keeps another show out.
        SourcePreferences.titleMatchThreshold = 0
        defer { SourcePreferences.titleMatchThreshold = 90 }
        for item in namelessCases() {
            func meta(_ at: (Int, Int)) -> PlaybackMeta {
                .init(libraryId: "tt100", videoId: "tt100:\(at.0):\(at.1)", type: "series", name: "Example", poster: nil, season: at.0, episode: at.1)
            }
            let from = (1, 2), source = meta(from), target = meta(item.next), file = StreamRanking.episodeFile(item.watched)
            let video = CoreVideo(id: target.videoId, title: "A New Story", released: nil, overview: nil, thumbnail: nil,
                                  season: item.next.0, episode: item.next.1)
            let list: [AppleManualEpisodeNavigationCandidate] = [from, item.next].map { .init(id: meta($0).videoId, season: $0.0, episode: $0.1) }
            let provider = EpisodeSourceProvider(source: .init(base: base, name: addon), videoID: target.videoId, streamID: target.videoId,
                                                 metadataID: nil, matchesWatchedInstallation: true)
            let choice = SeriesSourceSticky.Snapshot(seriesKey: "tt100", profile: profile, addon: addon,
                bingeGroup: item.watched.behaviorHints?.bingeGroup, audioLanguage: item.heard,
                resolution: StreamRanking.knownResolution(StreamRanking.signature(item.watched)), watchedClass: .instant,
                installation: token, measuredResolution: 1080, displayedHeight: 1080,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey, numberedFileKey: file.numberedFileKey)
            func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
                StreamRanking.rankedCandidates(groups, continuity: StreamRanking.signature(item.watched),
                    binge: item.watched.behaviorHints?.bingeGroup, pin: nil, sticky: choice.source, stickyAuthoritative: false,
                    preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
                    keepInstantSource: true, strictEpisode: true, episodeTitle: video.title)
            }
            let answer = CoreStreamSourceGroup(id: base, addon: addon, streams: item.rows)
            for picked in [true, false] {
                let receipt = EpisodeSourceReceipt(videoID: target.videoId, owner: owner)
                if picked {
                    receipt.expectSelectedEpisode(from: source, rows: list, current: item.watched, url: item.watched.playableURL,
                                                  exhausted: [], choice: choice, episodeTitle: video.title)
                } else {
                    receipt.expectDirectNext(from: source, route: .init(after: 0, rows: list), rows: list, current: item.watched,
                                             url: item.watched.playableURL, exhausted: [], audio: item.heard, episodeTitle: video.title)
                }
                receipt.previousMeta = source
                receipt.acceptWatched(answer, seriesID: "tt100", provider: provider, deadline: .infinity)
                var rows = rank(owner.automaticGroups(receipt.groups ?? [answer], choice: choice, season: item.next.0, episode: item.next.1,
                    episodeTitle: video.title, directOnly: false, cold: receipt, checkingAudioFor: "Example", recordingPeerCache: true))
                if rows.isEmpty { rows = await receipt.firstCountedNext(video, choice: choice, rank: rank)?.candidates ?? [] }
                // A row without any name has to start from the first answer, not after a second question.
                if item.watched.behaviorHints?.bingeGroup == nil, item.plays != nil {
                    check(!rows.isEmpty, "the first answer is enough: \(item.about)")
                }
                if rows.isEmpty { rows = await receipt.recoverNext(video, from: source, choice: choice, rank: rank)?.candidates ?? [] }
                func opens(_ row: CoreStream) -> Bool {
                    receipt.admitsMemberForPlayback(row, url: row.playableURL!, base: base, meta: target, choice: choice, resolved: false, prepared: false)
                }
                let played = rows.first.flatMap { opens($0) ? $0 : nil }
                check(played == item.plays.map { item.rows[$0] }, "\(picked ? "Next" : "the end") \(item.about)")
                if let played, played.behaviorHints?.filename == nil { check(!opens(played), "one answer opens one episode: \(item.about)") }
            }
            guard item.card else { continue }
            let prior = AppleCWCard(id: "tt100", type: "series", videoID: source.videoId, seconds: 0, upNext: true)
            let wanted = AppleCWCard.Target(id: target.videoId, seconds: nil, episode: .init(id: target.videoId, season: item.next.0, episode: item.next.1))
            var saved = LastStreamStore.Entry(videoId: source.videoId, url: item.watched.url ?? "", title: "Example", season: 1, episode: 2,
                name: "Example", type: "series", qualityText: StreamRanking.signature(item.watched),
                bingeGroup: item.watched.behaviorHints?.bingeGroup, savedAt: Date(),
                playedRelease: CWPlayedRelease(stream: item.watched, installation: token))
            saved.sourceRow = .init(item.watched)
            let mounted = CWInstalledSource(installation: token, profile: profile, type: "series", titleID: "tt100", videoID: target.videoId,
                                            installed: [(base, addon)], providers: [provider], disabled: [])
            let proof = owner.watchedRelease(choice), continuing = CWInstalledSource.Continuity(release: choice.bingeGroup,
                language: choice.audioLanguage, team: choice.releaseTeamKey, grade: choice.sourceGrade, titles: ["Example", "A New Story"])
            func card(_ step: CWInstalledSource.Continuity?) -> CoreStream? {
                mounted?.select(in: .init(id: mounted!.transport, addon: addon, streams: item.rows), card: prior, target: wanted, saved: saved,
                    watched: proof, prepared: nil, pin: nil, cached: [], title: .init(title: "Example", year: nil, season: item.next.0, episode: item.next.1),
                    threshold: 0, floor: AppleCWCard.minimumHeight(savedRank: saved.qualityText.flatMap(StreamRanking.knownResolution),
                                                                   chosenRank: choice.resolution, measuredHeight: 1080),
                    continuing: step, edition: continuing)
            }
            check(((proof == nil ? nil : card(nil)) ?? card(continuing)) == item.plays.map { item.rows[$0] }, "the card \(item.about)")
        }
    }
}
