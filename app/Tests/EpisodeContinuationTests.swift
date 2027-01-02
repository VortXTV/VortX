import Foundation

// Exercise the actual cold receipt after the strict pass and any refind have settled.
@MainActor enum EpisodeContinuationTests {
    /// A full watched answer can name the old release but have no file from it for this episode.
    private static func offeredNext(_ check: (Bool, String) -> Void) async {
        let base = "https://provider.example.org/configuration", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let video = CoreVideo(id: "next", title: "A New Story", released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        let meta = PlaybackMeta(libraryId: "series", videoId: video.id, type: "series", name: "Example", poster: nil, season: 1, episode: 2)
        let source = PlaybackMeta(libraryId: "series", videoId: "first", type: "series", name: meta.name, poster: nil, season: 1, episode: 1)
        let provider = EpisodeSourceProvider(source: .init(base: base, name: addon), videoID: video.id, streamID: video.id,
                                             metadataID: nil, matchesWatchedInstallation: true)
        let rows: [AppleManualEpisodeNavigationCandidate] = [.init(id: "first", season: 1, episode: 1), .init(id: "next", season: 1, episode: 2)]
        func file(_ group: String, _ key: String, title: String = "Example", episode: Int = 2, audio: String = ".English",
                  team: String = "Second", label: String = "⚡ 1080p", height: Int = 1080, host: String = "cdn.example.org",
                  path: String? = nil, torrent: Bool = false) -> CoreStream {
            let name = "\(title).S01E0\(episode).A.New.Story.\(height)p.WEB-DL.AV1\(audio)-\(team).mkv"
            var fields: [String: Any] = ["name": label, "behaviorHints": ["filename": name, "bingeGroup": group, "videoSize": 745537536]]
            if torrent { fields["infoHash"] = String(repeating: "a", count: 40) }
            else { fields["url"] = "https://\(host)/" + (path ?? "stream/\(key)/play.mkv") }
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        let current = file("watched", "current", episode: 1, team: "First")
        func snapshot(_ mounted: CoreStream, heard: String?) -> SeriesSourceSticky.Snapshot {
            let source = StreamRanking.episodeFile(mounted)
            return .init(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: mounted.behaviorHints?.bingeGroup, audioLanguage: heard, resolution: 1080, watchedClass: .instant,
                installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 1080,
                displayedHeight: 1080, sourceGrade: source.grade?.rawValue, releaseTeamKey: source.teamKey)
        }
        let exact = file("watched", "exact", audio: ".MULTi", team: "First")
        let wrongTitle = file("watched", "wrong", title: "Another Show", team: "First")
        let wrongEpisode = file("watched", "wrong", episode: 3, team: "First")
        let stale = file("watched", "expired", team: "First", path: "stream/expired/play.mkv?exp=1")
        let clip = file("watched", "extra", audio: ".English.Sample", team: "First")
        let missing = file("watched", "missing", team: "First", label: "⬇ Uncached 1080p")
        let dead = file("watched", "dead", team: "First")
        let heard = file("other", "second"), unknown = file("plain", "third", audio: "", team: "Third")
        let foreign = file("other", "french", audio: ".French")
        let offHost = file("other", "away", host: "mirror.example.org")
        let distractors = (0..<139).map { file("else\($0)", "else\($0)", episode: 3, team: "Else\($0)") }
        let preferred = snapshot(current, heard: "en")
        func receipt(_ streams: [CoreStream], mounted: CoreStream = current, language: String? = "en",
                     panel: Bool = false, deadline: TimeInterval = .infinity) -> EpisodeSourceReceipt {
            let r = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            if panel {
                r.expectSelectedEpisode(from: source, rows: rows, current: mounted, url: mounted.playableURL,
                                        exhausted: [], choice: snapshot(mounted, heard: language))
            } else {
                r.expectDirectNext(from: source, route: .init(after: 0, rows: rows), rows: rows,
                                   current: mounted, url: mounted.playableURL, exhausted: [], audio: language)
            }
            r.acceptWatched(.init(id: base, addon: addon, streams: streams), seriesID: meta.libraryId, provider: provider, deadline: deadline)
            return r
        }
        func pick(_ reply: EpisodeSourceReceipt, choice: SeriesSourceSticky.Snapshot = preferred, excluding: CoreStream? = nil) async -> CoreStream? {
            await reply.recoverNext(video, from: source, choice: choice) { groups in
                StreamRanking.rankedCandidates(groups, continuity: nil, binge: choice.bingeGroup, pin: SourcePinStore.pin,
                    sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage,
                    qualityFloor: choice.resolution, keepInstantSource: true, strictEpisode: true).filter { $0 != excluding }
            }?.candidates.first
        }
        func issue(_ reply: EpisodeSourceReceipt, _ row: CoreStream, choice: SeriesSourceSticky.Snapshot = preferred,
                   origin: String = base, prepared: Bool = false) -> Bool {
            reply.admitsMemberForPlayback(row, url: row.playableURL!, base: origin, meta: meta, choice: choice,
                                          resolved: false, prepared: prepared)
        }
        for (i, blocked) in [wrongTitle, wrongEpisode, stale, clip, missing, dead].enumerated() {
            let list = [blocked] + distractors.prefix(114) + [unknown, heard]
            let reply = receipt(Array(list), panel: i % 2 == 1)
            if blocked == dead { reply.directNext?.rejected = [.init(cause: .unavailable,
                location: EpisodeSourceReceipt.DirectNext.refusal(of: dead).location, filename: nil, videoHash: nil)] }
            check(await pick(reply) == heard, "117 rows, blocked watched member \(i): take the heard language")
            check(!issue(reply, unknown) && !issue(reply, heard, origin: base + "/other") && !issue(reply, heard, prepared: true),
                  "the fallback belongs to one row, one installation and one cold attempt")
            check(issue(reply, heard) && !issue(reply, heard) && reply.confirmsIssuedResolution(heard, url: heard.playableURL!, meta: meta),
                  "117 rows, blocked watched member \(i): issue only once")
        }
        for options in [[heard, unknown], [unknown, heard], [foreign, unknown]] {
            let input = [stale, wrongEpisode] + distractors + options
            let reply = receipt(input)
            DiagnosticsLog.lines = []
            let early = owner.automaticGroups(reply.groups ?? [], choice: preferred, season: 1, episode: 2,
                watching: current, preparingFrom: source, checkingAudioFor: meta.name)
            check(early.isEmpty && DiagnosticsLog.lines.contains(
                "episode selection directOnly=true input=143 installation=143 eligible=0 release=141 link=1 episode=1"),
                "143 rows: only the final watched reply can authorize another team")
            check(await pick(reply) == (options.contains(heard) ? heard : unknown), "143 rows: heard before unknown, even in reverse order")
        }
        check(await pick(receipt([heard, exact])) == exact, "a usable mixed watched release keeps priority")
        check(await pick(receipt([heard, exact]), excluding: exact) == heard, "the caller ruled out the last watched member")
        let anonymous = snapshot(current, heard: nil)
        await TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
            let unmarked = receipt([wrongTitle, foreign, unknown], language: nil, panel: true)
            check(await pick(unmarked, choice: anonymous) == unknown, "unknown heard language keeps another label last")
            check(issue(unmarked, unknown, choice: anonymous), "an unknown heard language survives handoff")
            check(await pick(receipt([wrongTitle, foreign], language: nil), choice: anonymous) == foreign,
                  "unknown heard language may use a labelled last resort")
        }
        check(await pick(receipt([wrongTitle, foreign])) == nil, "known other language from another team cannot take over")
        check(await pick(receipt([wrongTitle, file("other", "torrent", torrent: true)])) == nil, "no raw torrent fallback")
        check(await pick(receipt([wrongTitle, file("other", "wrong", title: "Other")])) == nil, "no other series")
        check(await pick(receipt([wrongTitle, file("other", "low", height: 720)])) == nil, "no smaller picture")
        check(await pick(receipt([wrongTitle, file("other", "bad", path: "play/wrong/Example.S01E03.mkv")])) == nil, "no contrary link")
        check(await pick(receipt([wrongTitle, file("other", "bad", path: "play/bad?url=https://else.invalid")])) == nil, "no indirect link")
        check(await pick(receipt([wrongTitle, file("other", "bad", host: "127.0.0.1")])) == nil, "no private host")
        check(await pick(receipt([wrongTitle, heard], deadline: 0)) == nil, "a spent reply has no fallback")
        let replaced = receipt([wrongTitle, heard])
        _ = await pick(replaced)
        replaced.accept(replaced.groups ?? [], videoID: video.id)
        check(!issue(replaced, heard), "the source panel cannot restore the old grant")
        let pending = receipt([wrongTitle, offHost])
        check(await pick(pending) == offHost, "the same add-on can supply a different public host")
        ProfileStore.kids = true
        check(!issue(pending, offHost), "changing to a child after ranking loses permission")
        check(await pick(receipt([wrongTitle, offHost])) == nil, "a child cannot change host and team")
        check(await pick(receipt([wrongTitle, offHost, unknown])) == unknown, "a child may stay on the playing host")
        ProfileStore.kids = false
        let leaf = heard.behaviorHints!.filename!
        let lasting = file("other", "direct", path: "media/\(leaf)")
        let signed = file("other", "signed", path: "media/\(leaf)?token=one&exp=4102444800")
        func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
            StreamRanking.rankedCandidates(groups, continuity: nil, binge: preferred.bingeGroup, pin: SourcePinStore.pin,
                sticky: preferred.source, stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: "en",
                qualityFloor: 1080, keepInstantSource: true, strictEpisode: true)
        }
        func prepare(_ candidate: CoreStream, deadline: TimeInterval? = nil) async -> EpisodeSourceReceipt.PreparedNext? {
            await receipt([wrongTitle, candidate]).prepareNext(video, from: source, choice: preferred, deadline: deadline, rank: rank)
        }
        func press() -> EpisodeSourceReceipt {
            let r = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            r.expectDirectNext(from: source, route: .init(after: 0, rows: rows), rows: rows,
                               current: current, url: current.playableURL, exhausted: [], audio: "en")
            return r
        }
        let early = press()
        let group = CoreStreamSourceGroup(id: base, addon: addon, streams: [wrongTitle, lasting])
        await early.considerAlternate(video, from: source, groups: [group], providers: [provider],
                                      choice: preferred, deadline: .infinity)
        check(early.preparedAlternate?.row == lasting,
              "a miss on the normal preparation path retains a direct fallback from the watched reply")
        let watchedFile = file("watched", "fresh", audio: ".MULTi", team: "First",
                               path: "media/\(exact.behaviorHints!.filename!)")
        let refreshed = press()
        await refreshed.considerAlternate(video, from: source,
            groups: [.init(id: base, addon: addon, streams: [lasting, watchedFile])], providers: [provider],
            choice: preferred, deadline: .infinity)
        check(refreshed.preparedAlternate?.row == watchedFile,
              "a later listing can replace the early spare with the watched release")
        let mismatch = press()
        await mismatch.considerAlternate(video, from: source, groups: [group], providers: [provider, provider],
                                         choice: preferred, deadline: .infinity)
        check(mismatch.preparedAlternate == nil, "ambiguous preparation cannot supply a handoff")
        let ambiguous = press()
        await ambiguous.considerAlternate(video, from: source, groups: [group, group], providers: [provider],
                                          choice: preferred, deadline: .infinity)
        check(ambiguous.preparedAlternate == nil, "only one watched reply is reusable")
        let held = await prepare(lasting)
        let advance = press()
        check(held?.isFresh == true && held?.row == lasting, "hold only the verified ordinary member")
        check(!issue(advance, lasting), "a saved answer itself never grants a playback")
        let prepared = await advance.recoverPreparedNext(held, video: video, from: source, choice: preferred, rank: rank)
        check(prepared?.candidates == [lasting] && issue(advance, lasting) && !issue(advance, lasting),
              "a rechecked ordinary member opens once on the new advance")
        check(await press().recoverPreparedNext(held, video: video, from: source, choice: preferred, rank: rank) == nil,
              "a second advance may not claim the same answer")
        check(await prepare(heard) == nil, "an aggregator handle needs a fresh reply")
        check(await prepare(signed) == nil, "a signed file needs a fresh reply")
        check(await prepare(lasting, deadline: 0) == nil, "late preparation is discarded")
        check(await press().recoverPreparedNext(await prepare(lasting), video: video, from: source,
              choice: preferred, deadline: 0, rank: rank) == nil, "the handoff cannot outlive the request budget")
        let filtered = await prepare(lasting)
        check(await press().recoverPreparedNext(filtered, video: video, from: source, choice: preferred, rank: { _ in [] }) == nil,
              "the actual player must still allow the row")
        let changedChild = await prepare(lasting)
        ProfileStore.kids = true
        check(await press().recoverPreparedNext(changedChild, video: video, from: source, choice: preferred, rank: rank) == nil,
              "a new child's context cannot take another viewer's choice")
        ProfileStore.kids = false
        let perFile = file("service|" + String(repeating: "a", count: 40), "current", episode: 1, team: "First")
        let other = file("service|" + String(repeating: "b", count: 40), "other")
        let grouped = receipt([other], mounted: perFile)
        let remembered = snapshot(perFile, heard: "en")
        check(await pick(grouped, choice: remembered) == other, "apply the final order after the per-file branch")
        check(issue(grouped, other, choice: remembered), "a per-file fallback can issue its own exact link")
        let canonical = file("watched", "translation", title: "Ejemplo", episode: 1, team: "First")
        check(await pick(receipt([wrongTitle, heard], mounted: canonical), choice: snapshot(canonical, heard: "en")) == heard,
              "the next member can use the canonical name after a translated one")
        let family = file("watched", "year", title: "Example.2020", episode: 1, team: "First")
        check(await pick(receipt([wrongTitle, heard], mounted: family), choice: snapshot(family, heard: "en")) == heard,
              "an edition year can appear on the watched side only")
        let remake = file("other", "remake", title: "Example.2024")
        check(await pick(receipt([wrongTitle, remake], mounted: family), choice: snapshot(family, heard: "en")) == nil,
              "a conflicting remake year still refuses")
        let stalePin = await prepare(lasting)
        let pin = SourcePin(installation: PlaybackInstallation.pinToken(for: base, profile: profile), addon: addon,
                            quality: "1080p", flavor: "", bingeGroup: "watched")
        let changed = receipt([wrongTitle, heard])
        _ = await pick(changed)
        SourcePinStore.pin = .init(pin: pin, scope: .entry, profile: profile)
        check(!issue(changed, heard) && !issue(changed, unknown), "pin changes still apply at issue")
        check(await pick(receipt([wrongTitle, heard])) == nil, "a pin cannot be crossed")
        check(await press().recoverPreparedNext(stalePin, video: video, from: source, choice: preferred, rank: rank) == nil,
              "a pin set after preparation wins")
        SourcePinStore.pin = nil
    }

    /// The catalogue owns progress. The file may count across seasons or split the show differently.
    private static func countedEpisodes(_ check: (Bool, String) -> Void) async {
        let base = "https://provider.example.org/configuration", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let provider = EpisodeSourceProvider(source: .init(base: base, name: addon), videoID: "next", streamID: "next",
                                             metadataID: nil, matchesWatchedInstallation: true)
        func file(_ key: String, _ name: String, route: (Int, Int)? = nil, note: String = "") -> CoreStream {
            let address = route.map {
                "https://addon.example.org/streaming_provider/D-abc123/playback/torbox/" +
                    String(repeating: key == "before" ? "a" : "b", count: 40) + "/\($0.0)/\($0.1)/" + name
            } ?? "https://cdn.example.org/stream/\(key)/play.mkv"
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
                "url": address, "name": "⚡ 1080p", "description": note.isEmpty ? note : name + note,
                "behaviorHints": ["filename": name, "bingeGroup": "watched", "videoSize": 745537536]]))
        }
        func play(_ old: String, _ choices: [String], _ expected: String?, panel: Bool,
                  from: (Int, Int) = (7, 1), to: (Int, Int) = (7, 2), requests: Int? = nil, route: (Int, Int)? = nil,
                  note: String = "") async {
            let playing = file("before", old, route: route == nil ? nil : from, note: note), title = "Example Chronicles"
            let source = PlaybackMeta(libraryId: "series", videoId: "first", type: "series", name: title,
                                      poster: nil, season: from.0, episode: from.1)
            let meta = PlaybackMeta(libraryId: source.libraryId, videoId: "next", type: "series", name: title,
                                    poster: nil, season: to.0, episode: to.1)
            let video = CoreVideo(id: meta.videoId, title: nil, released: nil, overview: nil, thumbnail: nil,
                                  season: to.0, episode: to.1)
            let rows: [AppleManualEpisodeNavigationCandidate] = [
                .init(id: source.videoId, season: from.0, episode: from.1), .init(id: video.id, season: to.0, episode: to.1)]
            let details = StreamRanking.episodeFile(playing)
            let choice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: "en", resolution: 1080, watchedClass: .instant,
                installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 1080,
                displayedHeight: 1080, sourceGrade: details.grade?.rawValue, releaseTeamKey: details.teamKey)
            let ticket = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            ticket.previousMeta = source
            if panel {
                ticket.expectSelectedEpisode(from: source, rows: rows, current: playing, url: playing.playableURL,
                                             exhausted: [], choice: choice)
            } else {
                ticket.expectDirectNext(from: source, route: .init(after: 0, rows: rows), rows: rows,
                                        current: playing, url: playing.playableURL, exhausted: [], audio: "en")
            }
            let group = CoreStreamSourceGroup(id: base, addon: addon, streams: choices.enumerated().map { file("file\($0.offset)", $0.element, route: route, note: note) })
            ticket.acceptWatched(group, seriesID: meta.libraryId, provider: provider, deadline: .infinity)
            func rank(_ list: [CoreStreamSourceGroup]) -> [CoreStream] {
                StreamRanking.rankedCandidates(list, continuity: nil, binge: choice.bingeGroup, pin: nil,
                    sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage,
                    qualityFloor: choice.resolution, keepInstantSource: true, strictEpisode: true)
            }
            if !panel, old.contains("S08E20"), choices.contains(where: { $0.contains("S07E02") }) {
                let speculative = owner.automaticGroups([group], choice: choice, season: to.0, episode: to.1,
                    watching: playing, preparingFrom: source, checkingAudioFor: title)
                check(speculative.isEmpty, "preparation cannot take the decoy before comparing the watched label")
            }
            var candidates = rank(owner.automaticGroups([group], choice: choice, season: to.0, episode: to.1,
                directOnly: false, cold: ticket, checkingAudioFor: title))
            if let requests {
                let now = ProcessInfo.processInfo.systemUptime
                let budget = EpisodeResolutionBudget(episodeID: video.id, origin: panel ? .manual : .automatic, now: now)
                var calls = 0
                let result = await budget.collectRanked(firstDeadline: now + 50, refindEnabled: { true },
                    isCurrent: { true }, now: { now + 30 }, verifiedSelection: panel,
                    ifExhausted: { await ticket.recoverNext(video, from: source, choice: choice, rank: rank) }
                ) { deadline, refind -> (groups: [CoreStreamSourceGroup], candidates: [CoreStream])? in
                    calls += 1
                    if refind {
                        // The second listing uses the rest of the time for fetching. The first deadline has passed.
                        ticket.acceptWatched(group, seriesID: meta.libraryId, provider: provider, deadline: now - 1)
                        _ = ticket.acceptSilence(seriesID: meta.libraryId, provider: provider, retryDeadline: deadline)
                    } else if candidates.isEmpty, let continued = await ticket.firstCountedNext(video, choice: choice, rank: rank) {
                        return continued
                    }
                    return ([group], candidates)
                }
                candidates = result?.candidates ?? []
                check(calls == requests, "listing requests \(calls) expected \(requests) after \(old) for \(expected ?? "-")")
            } else if candidates.isEmpty {
                candidates = await ticket.recoverNext(video, from: source, choice: choice, rank: rank)?.candidates ?? []
            }
            let picked = candidates.first {
                ticket.admitsMemberForPlayback($0, url: $0.playableURL!, base: base, meta: meta, choice: choice,
                                               resolved: false, prepared: false)
            }?.behaviorHints?.filename
            check(picked == expected, "count \(panel ? "panel" : "auto") \(old) expected \(expected ?? "-") got \(picked ?? "-")")
        }
        for panel in [false, true] {
            for prefix in ["S07E", "S01E", "S08E", ""] {
                func member(_ n: Int) -> String { "Example.Chronicles.\(prefix)\(n).1080p.WEB-TeamOne.mkv" }
                let first = prefix == "S08E" ? 20 : 143
                let old = member(first), right = member(first + 1), wrong = member(first + 2)
                await play(old, [wrong, right], right, panel: panel, route: (7, 2))
                await play(old, [wrong], nil, panel: panel, route: (7, 2))
                await play(old, [right], nil, panel: panel, route: (7, 3))
            }
            let usual = "Example.Chronicles.S02E05.1080p.WEB-TeamOne.mkv"
            func name(_ label: String) -> String { "Example Chronicles \(label) 1080p WEB-TeamOne.mkv" }
            for label in ["E07", "207", "- 07", "- 18", "OVA - 06", "2 - 06", "6 - 06", "S03 - 06", "Special - 06"] {
                await play(usual, [name(label)], nil, panel: panel, from: (2, 5), to: (2, 6))
            }
            for label in ["E06", "- 06", "Episode 6", "S02 - 06", "06", "206"] {
                let right = name(label)
                await play(usual, [name("- 18"), right], right, panel: panel, from: (2, 5), to: (2, 6))
            }
            // A release can spell the show its own way, as in "Example 2 - 05". The next file of that spelling follows.
            for (running, next, later) in [("2 - 05", "2 - 06", "2 - 07"), ("Special - 05", "Special - 06", "Special - 07"),
                                           ("- 05 - 100 Days", "- 06 - 100 Days", "- 07 - 100 Days")] {
                await play(name(running), [name(later), name(next)], name(next), panel: panel, from: (2, 5), to: (2, 6))
                await play(name(running), [name(later)], nil, panel: panel, from: (2, 5), to: (2, 6))
            }
            await play(name("- 05"), [name("2 - 06")], nil, panel: panel, from: (1, 5), to: (1, 6))
            // The number of a sequel is not the number of the episode.
            await play(name("- 01"), [name("2 - 02"), name("- 02")], name("- 02"), panel: panel, from: (1, 1), to: (1, 2))
            for wrong in ["2 - 02", "2 Finale - 02", "2 E02", "2 Episode 02"] {
                await play(name("- 01"), [name(wrong)], nil, panel: panel, from: (1, 1), to: (1, 2))
                await play(usual.replacingOccurrences(of: "S02E05", with: "S01E01"), [name(wrong)], nil, panel: panel, from: (1, 1), to: (1, 2))
            }
            await play(name("- 05 - Quiet Name"), [name("- 06 - 6 Days")], name("- 06 - 6 Days"), panel: panel, from: (1, 5), to: (1, 6))
            // A catalogue can list the second season as a show of its own, which starts at season one again.
            for mark in ["S2", "2nd Season", "Season 2"] {
                await play(name(mark + " - 05"), [name(mark + " - 07"), name(mark + " - 06")], name(mark + " - 06"),
                           panel: panel, from: (1, 5), to: (1, 6))
                await play(name("- 05"), [name(mark + " - 06")], nil, panel: panel, from: (1, 5), to: (1, 6))
                // A slash between languages is no folder that belongs to season two.
                for note in ["Japanese / English", "Multi Audio / 🇬🇧 / 🇯🇵", "👤 50 💾 1.4 GB Japanese / English ⚙️ Nyaa"] {
                    await play(name(mark + " - 05"), [name(mark + " - 06")], name(mark + " - 06"),
                               panel: panel, from: (1, 5), to: (1, 6), note: "\n" + note)
                }
            }
            // A count can run on past the end of a season. Anything but the very next number stays out.
            for (running, next, later) in [("- 12", "- 13", "- 14"), ("E12", "E13", "E14"), ("Episode 12", "Episode 13", "Episode 14"),
                                           ("- 12", "- 13", "2 - 13")] {
                await play(name(running), [name(later), name(next)], name(next), panel: panel, from: (1, 12), to: (2, 1))
                await play(name(running), [name(later)], nil, panel: panel, from: (1, 12), to: (2, 1))
            }
            await play(name("- 12"), [name("- 13")], nil, panel: panel, from: (2, 12), to: (2, 1))
            let old = "Example.Chronicles.S02E03.1080p.WEB-TeamOne.mkv"
            let other = "Example.Chronicles.S02E04.1080p.WEB-TeamTwo.mkv"
            let daily = "Example.Chronicles.2024.12.06.1080p.WEB-TeamOne.mkv"
            await play("Example.Chronicles.2024.12.05.1080p.WEB-TeamOne.mkv", [daily], daily,
                       panel: panel, from: (10, 40), to: (10, 41))
            let weekly = "Example Chronicles 12 12 2024 1080p.mkv"
            await play("Example Chronicles 05 12 2024 1080p.mkv", [weekly], weekly,
                       panel: panel, from: (10, 40), to: (10, 41))
            let part = "Example.Chronicles.Part.2.1080p.WEB-TeamOne.mkv"
            await play("Example.Chronicles.Part.1.1080p.WEB-TeamOne.mkv", [part], part,
                       panel: panel, from: (1, 1), to: (1, 2))
            let numbered = "Example.Chronicles.143.1080p.WEB-TeamOne.mkv"
            let same = "Example.Chronicles.144.1080p.WEB-TeamOne.mkv"
            let spare = "Example.Chronicles.144.1080p.WEB-TeamTwo.mkv"
            await play(numbered, [spare, same], same, panel: panel, requests: 1)
            let simple = "Example Chronicles - 30.mkv"
            await play("Example Chronicles - 29.mkv", [simple], simple, panel: panel, requests: 1)
            await play(numbered, [spare], spare, panel: panel, requests: 2)
            await play(numbered, ["Another.Show.144.1080p.WEB-TeamOne.mkv"], nil, panel: panel, requests: 2)
            for tag in ["S02.Featurette", "S00.Special", "S01", "Season.2.Complete"] {
                let extra = "Example.Chronicles." + tag + ".1080p.WEB-TeamOne.mkv"
                await play(old, [extra, other], other, panel: panel, from: (2, 3), to: (2, 4))
                await play(old, [extra], nil, panel: panel, from: (2, 3), to: (2, 4))
            }
        }
        for suffix in ["1080p.WEBRip.AV1.10bit.Opus.2.0-TeamOne.mkv", "1080p.BluRay.x265.10bit.AAC.2.0-TeamOne.mkv"] {
            for shape in ["Example.Chronicles.#.", "Example.Chronicles.E#.", "Example.Chronicles.S07E#.",
                          "Example.Chronicles.S01E#.", "Example Chronicles - # - ", "Example Chronicles Ep # ",
                          "Example Chronicles Episode # ", "# - Example Chronicles ", "Example.Chronicles.S08E#.",
                          "Example.Chronicles.#.The.Long.Night."] {
                func name(_ n: Int) -> String { shape.replacingOccurrences(of: "#", with: "\(n)") + suffix }
                for across in [false, true] {
                    let n = shape.contains("S08") ? 20 : (across ? 142 : 143)
                    let from = across ? (6, 31) : (7, 1), to = across ? (7, 1) : (7, 2)
                    let old = name(n), next = name(n + 1), others = [name(n + 2), name(n - 1)]
                    for panel in [false, true] {
                        await play(old, others + [old, next], next, panel: panel, from: from, to: to)
                        await play(old, others, nil, panel: panel, from: from, to: to)
                    }
                }
            }
            let alternate = "Example.Chronicles.S08E21." + suffix, official = "Example.Chronicles.S07E02." + suffix
            for panel in [false, true] {
                await play("Example.Chronicles.S08E20." + suffix, [official, alternate], alternate, panel: panel)
                await play("Example.Chronicles.S07E01." + suffix, ["Example.Chronicles.S01E144." + suffix], nil, panel: panel)
                await play("Example.Chronicles.S07E01." + suffix, [official], official, panel: panel)
                let old = "Example.Chronicles.143." + suffix
                await play(old, ["Other.Show.144." + suffix, "Other.Show.S07E02." + suffix], nil, panel: panel)
                await play(old, ["Example.Chronicles.142." + suffix], nil, panel: panel)
                await play(old, ["Example.Chronicles.The.End." + suffix], nil, panel: panel)
            }
            await play("Example.Chronicles.S08E20." + suffix, [alternate], nil, panel: true, to: (8, 3))
            let previous = "Example.Chronicles.S08E18." + suffix
            await play("Example.Chronicles.S08E20." + suffix, [alternate, previous], previous, panel: true,
                       from: (7, 3), to: (7, 1))
        }
    }

    /// One opening after another until a file plays, as both players do it: receipt, search, selection and last check.
    /// Only the add-on is a stand-in. It gives `answers` in turn and then repeats the last one. Nil is no answer in time.
    static func ladder(_ check: (Bool, String) -> Void) async {
        await offeredNext(check)
        await countedEpisodes(check)
        let base = "https://provider.example.org/configuration", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        let meta = PlaybackMeta(libraryId: "series", videoId: video.id, type: "series", name: "Example", poster: nil, season: 1, episode: 2)
        func row(_ path: String, _ label: String = "", episode: Int = 2, team: String = "Group", group: String = "watched",
                 host: String = "https://cdn.example.org/") -> CoreStream {
            let name = "Example.S01E0\(episode).2160p.WEB-DL\(label.isEmpty ? "" : "." + label).HEVC-\(team).mkv"
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
                "url": "\(host)\(path)/\(name)", "name": "[RD+] 4K",
                "behaviorHints": ["filename": name, "bingeGroup": group, "videoSize": 3_000_000_000]]))
        }
        var current = row("before", episode: 1)
        let file = StreamRanking.episodeFile(current)
        var choice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
            installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
            displayedHeight: 2160, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        let provider = EpisodeSourceProvider(source: .init(base: base, name: addon), videoID: video.id, streamID: video.id,
                                             metadataID: nil, matchesWatchedInstallation: true)
        func group(_ rows: [CoreStream]) -> CoreStreamSourceGroup { .init(id: base, addon: addon, streams: rows) }
        func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
            StreamRanking.rankedCandidates(groups, continuity: nil, binge: choice.bingeGroup, pin: nil, sticky: choice.source,
                stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: "en", qualityFloor: 2160,
                keepInstantSource: true, strictEpisode: true)
        }
        func evening(_ rows: [CoreStream], dead: [CoreStream], wrongSound: [CoreStream] = [], cold: Bool = false, live: Bool = false,
                     answers: [[CoreStream]?]) async -> (opened: [CoreStream], plays: Bool, questions: Int) {
            var receipt = EpisodeSourceReceipt(videoID: video.id, owner: owner), opened = [rows[0]], questions = 0
            receipt.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                                       current: current, excluded: [current.playableURL!], audio: "en")
            if cold || live {
                // `cold`: the search for this start is over by the time both players gave up.
                receipt.acceptWatched(group(rows), seriesID: meta.libraryId, provider: provider,
                                      deadline: ProcessInfo.processInfo.systemUptime + (live ? 30 : 0.05))
                _ = owner.automaticGroups([group(rows)], choice: choice, season: 1, episode: 2, directOnly: false,
                                          cold: receipt, checkingAudioFor: meta.name)
                if cold { try? await Task.sleep(for: .milliseconds(60)) }
            } else {
                receipt.accept([group([rows[0]])], videoID: video.id)
                receipt.keepPrepared(group(rows), seriesID: meta.libraryId)
            }
            while let playing = opened.last, dead.contains(playing) || wrongSound.contains(playing) {
                let sound = wrongSound.contains(playing)
                let ticket = sound ? receipt.audioRetry(after: playing, url: playing.playableURL, choice: choice)
                    : receipt.openingRetry(after: playing, url: playing.playableURL, choice: choice, maxHops: 4)
                let next = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                guard next.resumeDirectNext(ticket, choice: choice) else { return (opened, false, questions) }
                let now = ProcessInfo.processInfo.systemUptime
                let budget = EpisodeResolutionBudget(episodeID: video.id, origin: sound ? .languageRecovery : .sourceRecovery, now: now)
                let found = await budget.collectRanked(firstDeadline: now + 25, refindEnabled: { true }, isCurrent: { true },
                    verifiedMemberRetry: true, reusesAnswer: { next.reusesAnswer },
                    keptWithoutAsking: { next.keptWithoutAsking }, returnToPrepared: { next.returnToPrepared() },
                    isUnanswered: { next.isUnanswered },
                    ifExhausted: { next.recoverDirectNext(video, choice: choice, rank: rank) }) { deadline, refind in
                    var groups: [CoreStreamSourceGroup] = []
                    if !refind, let kept = next.remainingReply(seriesID: meta.libraryId, provider: provider) { groups = [kept] } else {
                        let answer = answers[min(questions, answers.count - 1)]
                        questions += 1
                        if let answer, !answer.isEmpty {
                            groups = [group(answer)]
                            next.acceptWatched(groups[0], seriesID: meta.libraryId, provider: provider, deadline: deadline)
                        } else {
                            groups = [next.acceptSilence(seriesID: meta.libraryId, provider: provider)].compactMap { $0 }
                        }
                    }
                    let fitting = owner.automaticGroups(groups, choice: choice, season: 1, episode: 2, directOnly: false,
                                                        cold: next, checkingAudioFor: meta.name)
                    return (fitting, rank(fitting))
                }
                guard let pick = found?.candidates.first(where: {
                    next.admitsMemberForPlayback($0, url: $0.playableURL!, base: base, meta: meta, choice: choice,
                                                 resolved: false, prepared: false)
                }) else { return (opened, false, questions) }
                opened.append(pick)
                receipt = next
            }
            return (opened, true, questions)
        }
        let a = row("a"), b = row("b"), c = row("c"), d = row("d"), moved = row("moved", "English")
        let french = row("fr", "French"), notice = try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(
            withJSONObject: ["url": "https://cdn.example.org/notice.mp4", "name": "Search timed out"]))
        var night = await evening([a, b, c, d], dead: [a, b], answers: [nil])
        check(night.plays && night.opened.count == 3 && night.questions == 0, "two kept copies need no question")
        for (answer, name) in [(nil, "no answer"), ([], "an empty answer"), ([notice], "a notice as the only source"),
                               ([a, b, c], "only the files that just failed")] as [([CoreStream]?, String)] {
            night = await evening([a, b, c, d], dead: [a, b, c], answers: [answer])
            check(night.plays && night.opened.last == d && night.questions == 1, "the fourth copy plays after " + name)
        }
        for known in [[a], [a, b], [a, b, c]] {
            night = await evening(known, dead: known, answers: [nil, [moved]])
            check(night.plays && night.opened == known + [moved] && night.questions == 2,
                  "a slow add-on is asked once more before the player stops, \(known.count) known")
            night = await evening(known, dead: known, answers: [nil])
            check(!night.plays && night.opened == known && night.questions == 2,
                  "and not for ever, \(known.count) known")
        }
        // The heard language first, also when that takes a question.
        night = await evening([a, french], dead: [a], answers: [[moved, french]])
        check(night.plays && night.opened == [a, moved] && night.questions == 1, "the same file at a new address before another language")
        for answer in [nil, [notice], [a, french]] as [[CoreStream]?] {
            night = await evening([a, french], dead: [a], answers: [answer])
            check(night.plays && night.opened == [a, french], "another language of the watched team when nothing else came")
        }
        night = await evening([a, french, b], dead: [a], answers: [nil])
        check(night.plays && night.opened == [a, b] && night.questions == 0, "a copy without a label needs no question")
        // A file in the wrong language does not end the evening. The add-on is asked first, and the file stays away.
        for dead in [[], [a]] {
            let wrong = dead.isEmpty ? a : b, left = row("left", "English")
            night = await evening(dead.isEmpty ? [a, left] : [a, b, left], dead: dead, wrongSound: [wrong], answers: [nil])
            check(night.plays && night.opened.last == left && night.questions == (dead.isEmpty ? 1 : night.questions),
                  "another file of the kept answer after one in the wrong language")
            night = await evening(dead.isEmpty ? [a, left] : [a, b, left], dead: dead, wrongSound: [wrong], answers: [[moved, wrong]])
            check(night.plays && night.opened.last != wrong, "the refused file never comes back")
        }
        // A start without preparation keeps what the add-on sent for it.
        night = await evening([a, b], dead: [a], cold: true, answers: [nil])
        check(night.plays && night.opened == [a, b], "the first answer outlives the search it came from")
        night = await evening([a, b, c], dead: [a, b, c], cold: true, answers: [[moved]])
        check(night.plays && night.opened.last == moved, "and a new answer still counts")
        // What an answer left is no question. The add-on is asked when nothing of it fits.
        let stranger = row("x", team: "Another")
        night = await evening([a, stranger], dead: [a], live: true, answers: [[moved]])
        check(night.plays && night.opened == [a, moved] && night.questions == 1, "a new address after the only fitting link of an answer")
        night = await evening([a, stranger], dead: [a], live: true, answers: [nil])
        check(!night.plays && night.opened == [a] && night.questions == 2, "and no endless search")
        night = await evening([a, b], dead: [a], live: true, answers: [[moved]])
        check(night.plays && night.opened == [a, b] && night.questions == 0, "the rest of an answer plays without a question")
        // Two episodes under one address contradict each other, also in a kept answer.
        let twin = try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
            "url": b.url!, "name": "[RD+] 4K", "behaviorHints": ["filename": "Example.S01E03.2160p.WEB-DL.HEVC-Group.mkv",
                                                                "bingeGroup": "watched", "videoSize": 3_000_000_000]]))
        night = await evening([a, b, twin], dead: [a], answers: [nil])
        check(!night.opened.contains(b) && !night.opened.contains(twin), "one address for two episodes opens neither")

        // An add-on that names the format lists every team together. Another team comes after the watched one, and only
        // after the add-on was asked. Then it also plays from the kept answer.
        let format = "provider|2160p|WEB-DL"
        for spoken in ["|English", ""] {
            current = row("before", episode: 1, group: format + spoken)
            choice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: format + spoken, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
                displayedHeight: 2160, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
            let first = row("a", group: format + spoken), again = row("moved", group: format + spoken)
            let other = row("o", team: "Another", group: format + spoken)
            let plain = row("p", group: format + (spoken.isEmpty ? "|English" : ""))
            let dub = row("f", "French", group: format + "|French")
            let grouped = row("g", group: format + "|French")
            let unnumbered = ["Example - S01E02 - 3 Days", "Example - 012 - The Storm"].map { title in
                try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: [
                    "url": "https://cdn.example.org/n/\(title).2160p.WEB-DL.HEVC-Another.mkv".addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)!,
                    "name": "[RD+] 4K", "behaviorHints": ["filename": title + ".2160p.WEB-DL.HEVC-Another.mkv",
                        "bingeGroup": format + spoken, "videoSize": 3_000_000_000]]))
            }
            let strange = row("s", "French", team: "Another", group: format + "|French")
            let acting = row("resolve/abc", team: "Another", group: format + spoken, host: "https://cdn.example.org/debrid/playback/")
            let elsewhere = row("e", team: "Another", group: format + spoken, host: "https://other.example.org/")
            for (rows, answer, opened, asked, name) in [
                ([first, other], nil, [first, other], 1, "another team after a silent add-on"),
                ([first, other], [], [first, other], 1, "another team after an empty answer"),
                ([first, other], [notice], [first, other], 1, "another team after a notice"),
                ([first, other], [again, other], [first, again], 1, "the watched team at a new address first"),
                ([first, dub, other], nil, [first, other], 1, "another team in the heard language before the watched one in another"),
                ([first, dub], nil, [first, dub], 1, "the watched team in another language when nothing else is there"),
                ([first, plain, other], nil, [first, plain], 0, "the watched team under another language list needs no question"),
                ([first, grouped], [again], [first, again], 1, "a file listed in another language waits for the add-on"),
                ([first, grouped], nil, [first, grouped], 1, "a file listed in another language when nothing else is there"),
                ([first, unnumbered[0]], nil, [first], 2, "a kept name that does not prove its episode stays away"),
                ([first, unnumbered[1]], nil, [first], 2, "a kept running number stays away"),
                ([first, strange], nil, [first], 2, "another team in another language stays away"),
                ([first, acting], nil, [first], 2, "a kept link that can start work at a service stays away"),
                ([first, elsewhere], nil, [first], 2, "a kept link of another team on another server stays away")
            ] as [([CoreStream], [CoreStream]?, [CoreStream], Int, String)] {
                night = await evening(rows, dead: [first], answers: [answer])
                check(night.opened == opened && night.plays == (opened.count > 1) && night.questions == asked,
                      "\(name) \(spoken): \(night.opened.map { $0.url ?? "" }) \(night.questions)")
            }
        }
    }

    static func run(_ check: (Bool, String) -> Void) {
        exerciseMissingAudio(check)
        exerciseReleaseEvidence(check)
        exerciseNextFileEvidence(check)
        let base = "https://provider.example.org/configuration", addon = "Provider", profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        let meta = PlaybackMeta(libraryId: "series", videoId: video.id, type: "series", name: "Example",
                                poster: nil, season: video.season, episode: video.episode)
        func row(_ tags: String, release: String? = "new", team: String = "Group", service: String = "[RD+]",
                 episode: Int = 2, title: String = "Example", path: String = "media", query: String = "",
                 hash: String? = nil, size: Int64? = 3_000_000_000, headers: [String: String]? = nil,
                 extra: [String: Any] = [:]) -> CoreStream {
            let suffix = team.isEmpty ? "" : "-\(team)"
            let name = "\(title).S01E0\(episode).\(tags).HEVC\(suffix).mkv"
            var hints: [String: Any] = ["filename": name]
            hints["bingeGroup"] = release
            hints["videoSize"] = size
            hints["videoHash"] = hash
            if let headers { hints["proxyHeaders"] = ["request": headers] }
            let data: [String: Any] = ["url": "https://cdn.example.org/\(path)/\(name)\(query)",
                                       "name": "\(service) 4K", "behaviorHints": hints]
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(extra) { _, value in value }))
        }
        let current = row("2160p.WEB-DL", release: "watched", episode: 1, hash: "1111111111111111")
        let file = StreamRanking.episodeFile(current)
        let choice = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
            bingeGroup: "watched", audioLanguage: "en", resolution: 2160, watchedClass: .instant,
            installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 2160,
            displayedHeight: 1744, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        do {
            let failed = row("2160p.WEB-DL", release: "watched", path: "old")
            let alternate = row("2160p.WEB-DL", release: "watched", path: "new")
            func second(_ candidates: [CoreStream], from route: String = base,
                        sourceOwner: EpisodeSourceOwner = owner) -> CoreStream? {
                sourceOwner.alternateOpening(in: [.init(id: route, addon: addon, streams: candidates)],
                    after: failed.playableURL!, base: base, choice: choice, watching: current,
                    season: 1, episode: 2, title: "Example")?.stream
            }
            check(second([alternate]) == alternate, "read another verified direct delivery before credits")
            var retired = owner
            retired.isCurrent = false
            check(second([alternate], sourceOwner: retired) == nil && second([alternate], from: base + "/new") == nil,
                  "a second opening belongs to one profile and installed provider")
            for invalid in [failed, current, row("2160p.WEB-DL", release: "watched", path: "old", query: "?token=fresh"),
                            row("2160p.WEB-DL", release: "watched", episode: 3),
                            row("1080p.WEB-DL", release: "watched"), row("2160p.WEB-DL", release: "different"),
                            row("2160p.WEB-DL", release: "watched", path: "api/v1/debrid/playback/abc"),
                            row("2160p.WEB-DL.French", release: "watched"),
                            row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example/1"])] {
                check(second([invalid]) == nil, "no replacement from a stale, conflicting or request-only link")
            }
        }
        func receipt(_ rows: [CoreStream], from mounted: CoreStream = current, source: String = base,
                     audio: String = "en", active: EpisodeSourceOwner = owner, deadline: TimeInterval = .infinity) -> EpisodeSourceReceipt {
            let receipt = EpisodeSourceReceipt(videoID: video.id, owner: active)
            receipt.directNext = .init(seriesID: meta.libraryId, title: meta.name, season: 1, episode: 2,
                                       current: mounted, excluded: [mounted.playableURL!], audio: audio)
            receipt.acceptWatched(.init(id: source, addon: addon, streams: rows), seriesID: meta.libraryId,
                provider: .init(source: .init(base: source, name: addon), videoID: video.id, streamID: video.id,
                                metadataID: nil, matchesWatchedInstallation: true), deadline: deadline)
            return receipt
        }
        func recover(_ input: EpisodeSourceReceipt, snapshot: SeriesSourceSticky.Snapshot = choice,
                     excluding: CoreStream? = nil) -> [CoreStream] {
            DiagnosticsLog.lines = []
            return input.recoverDirectNext(video, choice: snapshot) { groups in
                StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup, pin: SourcePinStore.pin,
                    sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                    desiredAudioLanguage: snapshot.audioLanguage, qualityFloor: snapshot.resolution,
                    keepInstantSource: snapshot.keepsInstantSource, strictEpisode: true).filter { $0 != excluding }
            }?.candidates ?? []
        }
        // Run real selection before the end, at the end, and after the final refind.
        func checkPaths(_ rows: [CoreStream], expected: [CoreStream], name: String, from mounted: CoreStream = current,
                        snapshot: SeriesSourceSticky.Snapshot = choice) {
            let input = receipt(rows, from: mounted, audio: TrackLanguage(snapshot.audioLanguage ?? "")?.base ?? "und")
            for prepared in [true, false] {
                let selected = owner.automaticGroups(input.groups ?? [], choice: snapshot, season: 1, episode: 2,
                    directOnly: prepared, cold: prepared ? nil : input, watching: mounted, checkingAudioFor: meta.name)
                let files = StreamRanking.rankedCandidates(selected, continuity: StreamRanking.signature(mounted),
                    binge: snapshot.bingeGroup, sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                    desiredAudioLanguage: snapshot.audioLanguage, qualityFloor: snapshot.resolution,
                    keepInstantSource: true, strictEpisode: true)
                check(files.count == expected.count && expected.allSatisfy(files.contains),
                      "\(name) prepared=\(prepared)")
            }
            let files = recover(input, snapshot: snapshot)
            check(files.count == expected.count && expected.allSatisfy(files.contains),
                  "\(name) after refind")
        }
        // A numbered file from the chosen installation can carry the
        // release when the provider leaves out its optional group.
        for (before, after) in [(nil, nil), ("", "  "), (nil, "watched"), ("watched", nil), ("watched", "watched")] as [(String?, String?)] {
            let active = row("2160p.WEB-DL", release: before, episode: 1)
            let chosen = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: before, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
                sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
            let proof = owner.watchedRelease(chosen, watching: active, seriesTitle: meta.name)
            let label = "\(before ?? "-") to \(after ?? "-")"
            func handoff(_ input: [CoreStream], mounted: CoreStream, manual: Bool = false) -> EpisodeSourceReceipt {
                let r = receipt(input, from: mounted)
                r.directNext = nil
                let origin = PlaybackMeta(libraryId: meta.libraryId, videoId: "first", type: "series",
                                          name: meta.name, poster: nil, season: 1, episode: 1)
                let rows: [AppleManualEpisodeNavigationCandidate] = [
                    .init(id: "first", season: 1, episode: 1), .init(id: video.id, season: 1, episode: 2)
                ]
                if manual {
                    r.expectSelectedEpisode(from: origin, rows: rows, current: mounted, url: mounted.playableURL,
                                            exhausted: [], choice: chosen)
                } else {
                    r.expectDirectNext(from: origin, route: .init(after: 0, rows: rows), rows: rows,
                                       current: mounted, url: mounted.playableURL, exhausted: [], audio: "en")
                }
                return r
            }
            func fresh(_ r: EpisodeSourceReceipt) -> [CoreStream] {
                owner.automaticGroups(r.groups ?? [], choice: chosen, season: 1, episode: 2,
                    directOnly: false, cold: r, checkingAudioFor: meta.name).flatMap(\.streams)
            }
            for path in ["fresh", "api/v1/debrid/playback/provider/1234", "api/v1/proxy/second"] {
                let active = path.hasSuffix("/second")
                    ? row("2160p.WEB-DL", release: before, episode: 1, path: "api/v1/proxy/first")
                    : active
                let next = row("2160p.WEB-DL", release: after, path: path)
                let dub = row("2160p.WEB-DL.French", release: after, path: path)
                let heard = row("2160p.WEB-DL.English", release: after, path: path)
                for input in [[next], [dub], [dub, next], [next, heard]] {
                    let r = handoff(input, mounted: active, manual: input.count == 2)
                    let expected = input.last!
                    let groups = owner.automaticGroups(r.groups ?? [], choice: chosen, season: 1, episode: 2,
                        directOnly: false, cold: r, checkingAudioFor: meta.name)
                    let ranked = StreamRanking.rankedCandidates(groups, continuity: nil, binge: chosen.bingeGroup,
                        sticky: chosen.source, stickyAuthoritative: false, preserveChosenRelease: true,
                        desiredAudioLanguage: "en", qualityFloor: 2160, keepInstantSource: true, strictEpisode: true)
                    check(ranked.first == expected, "named member \(label) \(path) chooses the best available audio")
                    let issued = r.admitsMemberForPlayback(expected, url: expected.playableURL!, base: base,
                        meta: meta, choice: chosen, resolved: false, prepared: false)
                    let audio = proof.flatMap { owner.audioAdmission($0, row: expected, url: expected.playableURL,
                        meta: meta, ref: nil, providers: nil, receipt: r, preparedLaunch: false, episode: 1, source: 2,
                        committed: nil) }
                    check(issued && audio != nil && (expected != dub || audio?.permitsOtherMain == true),
                          "named member \(label) \(path) carries through player admission")
                }
                guard before == nil || after == nil else { continue }
                // An in-memory next pick retains the same active episode.
                // It never grants permission to pre-open a media URL.
                let raw = CoreStreamSourceGroup(id: base, addon: addon, streams: [dub, next, heard])
                func warm(_ group: CoreStreamSourceGroup, originEpisode: Int = 1) -> [CoreStream] {
                    let origin = PlaybackMeta(libraryId: meta.libraryId, videoId: "first", type: "series",
                                              name: meta.name, poster: nil, season: 1, episode: originEpisode)
                    return owner.automaticGroups([group], choice: chosen, season: 1, episode: 2,
                        watching: active, preparingFrom: origin, checkingAudioFor: meta.name).flatMap(\.streams)
                }
                if path == "fresh" {
                    check(warm(raw).first == heard, "prepare the best named direct file \(label)")
                    check(warm(raw, originEpisode: 3).isEmpty, "a different current episode cannot prime a group-less file")
                    for selected in [next, heard, dub] {
                        let group = CoreStreamSourceGroup(id: base, addon: addon, streams: [selected])
                        let url = selected.playableURL!
                        let prepared = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                        prepared.directNext = handoff([selected], mounted: active).directNext
                        let held = proof?.admitsRetainedMember(selected, url: url, base: base,
                            watching: active, season: 1, episode: 2, title: meta.name)
                        check(warm(group) == [selected] && held == true && EpisodePreparationSelection(selected)?.speculativeURL == nil,
                              "retain the selected file only in this player \(label)")
                        check(prepared.admitsMemberForPlayback(selected, url: url, base: base, meta: meta,
                              choice: chosen, resolved: false, prepared: true), "arm the prepared file \(label)")
                        prepared.accept([group], videoID: video.id)
                        let granted = proof.flatMap { owner.audioAdmission($0, row: selected, url: url,
                            meta: meta, ref: nil, providers: nil, receipt: prepared, preparedLaunch: false,
                            episode: 7, source: 2, committed: nil) }
                        check(granted != nil && (selected != dub || granted?.permitsOtherMain == true),
                              "prepared member reaches the decoder \(label)")
                        check(!prepared.admitsMemberForPlayback(selected, url: url, base: base, meta: meta,
                              choice: chosen, resolved: false, prepared: true), "one opening per prepared handoff \(label)")
                        let bare = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                        check(!bare.admitsMemberForPlayback(selected, url: url, base: base, meta: meta,
                              choice: chosen, resolved: false, prepared: true), "no current episode, no prepared file")
                        let wrong = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                        wrong.directNext = handoff([selected], mounted: active).directNext
                        check(!wrong.admitsMemberForPlayback(selected, url: url, base: base + "/other", meta: meta,
                              choice: chosen, resolved: false, prepared: true), "cannot transfer a prepared file to another installation")
                    }
                } else {
                    check(warm(raw).isEmpty, "routed named files still need a fresh answer")
                }
                for manual in [false, true] {
                    let first = handoff([heard, next], mounted: active, manual: manual)
                    let issued = first.admitsMemberForPlayback(heard, url: heard.playableURL!, base: base,
                        meta: meta, choice: chosen, resolved: false, prepared: false)
                    let again = manual ? first.audioRetry(after: heard, url: heard.playableURL, choice: chosen)
                        : first.openingRetry(after: heard, url: heard.playableURL, choice: chosen, maxHops: 2)
                    let retry = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                    check(issued && retry.resumeDirectNext(again, choice: chosen) &&
                          retry.directNext?.numberedCurrent == true && retry.directNext?.issuedFreshResolution == nil,
                          "retry keeps outgoing evidence without the spent link \(label)")
                    retry.acceptWatched(.init(id: base, addon: addon, streams: [heard, next]), seriesID: meta.libraryId,
                        provider: .init(source: .init(base: base, name: addon), videoID: video.id, streamID: video.id,
                                        metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
                    check(fresh(retry) == [next] && retry.admitsMemberForPlayback(next, url: next.playableURL!,
                          base: base, meta: meta, choice: chosen, resolved: false, prepared: false),
                          "retry selects the other numbered file on the watched team \(label)")
                }
                let prior = row("2160p.WEB-DL", release: before, episode: 3)
                check(fresh(handoff([next], mounted: prior)).isEmpty,
                      "the file for a different outgoing episode cannot replace a group")
                let stale = handoff([next], mounted: active)
                check(!stale.admitsMemberForPlayback(next, url: next.playableURL!, base: base, meta: meta,
                    choice: chosen, resolved: false, prepared: true), "an absent group cannot authorize a saved pick")
                var strict = StubPrefs()
                strict.preferredAudioOnly = true
                SourcePreferences.$stub.withValue(strict) {
                    check(fresh(handoff([dub], mounted: active)).isEmpty,
                          "an absent group cannot bypass an explicit language filter")
                }
                for bad in [row("1080p.WEB-DL", release: after, path: path),
                            row("2160p.WEBRip", release: after, path: path),
                            row("2160p.WEB-DL", release: after, team: "Other", path: path),
                            row("2160p.WEB-DL", release: after, episode: 3, path: path),
                            row("2160p.WEB-DL", release: after, title: "Another", path: path),
                            row("2160p.WEB-DL", release: after, path: path, headers: ["X-Test":"1"])] {
                    let r = handoff([bad], mounted: active)
                    check(fresh(r).isEmpty,
                        "an absent group cannot hide a conflicting filename, delivery or grade")
                    check(warm(.init(id: base, addon: addon, streams: [bad])).isEmpty, "no bad member retained")
                }
            }
        }
        do {
            // The server of the prepared pick is down. The same team's unlabelled copy was in that answer too.
            let pick = row("2160p.WEB-DL.English", release: "watched", path: "down")
            let sibling = row("2160p.WEB-DL", release: "watched", path: "up")
            let foreign = row("2160p.WEB-DL.French", release: "watched", team: "Other", path: "foreign")
            let answer = CoreStreamSourceGroup(id: base, addon: addon, streams: [pick, foreign, sibling])
            for complete in [true, false] {
                let start = receipt([pick])
                start.accept([.init(id: base, addon: addon, streams: [pick])], videoID: video.id)
                if complete { start.keepPrepared(answer, seriesID: meta.libraryId) }
                let again = start.openingRetry(after: pick, url: pick.playableURL, choice: choice, maxHops: 4)
                let retry = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                let resumed = retry.resumeDirectNext(again, choice: choice)
                let kept = retry.remainingReply(seriesID: meta.libraryId,
                    provider: .init(source: .init(base: base, name: addon), videoID: video.id, streamID: video.id,
                                    metadataID: nil, matchesWatchedInstallation: true))
                let rows = owner.automaticGroups(retry.groups ?? [], choice: choice, season: 1, episode: 2,
                    directOnly: false, cold: retry, checkingAudioFor: meta.name).flatMap(\.streams)
                check(resumed && kept == (complete ? answer : nil) && rows == (complete ? [sibling] : []),
                      complete ? "a dead prepared pick continues with the same team's other copy"
                          : "the pick alone leaves nothing to continue with")
            }
            // A kept link that makes the add-on or a service act is no lasting file. It needs an answer of this retry.
            func opens(_ copy: CoreStream, kept: Bool) -> Bool {
                let answer = CoreStreamSourceGroup(id: base, addon: addon, streams: [pick, copy]), provider = EpisodeSourceProvider(
                    source: .init(base: base, name: addon), videoID: video.id, streamID: video.id,
                    metadataID: nil, matchesWatchedInstallation: true)
                let start = receipt([pick])
                start.accept([.init(id: base, addon: addon, streams: [pick])], videoID: video.id)
                if kept { start.keepPrepared(answer, seriesID: meta.libraryId) }
                let again = start.openingRetry(after: pick, url: pick.playableURL, choice: choice, maxHops: 4)
                let retry = EpisodeSourceReceipt(videoID: video.id, owner: owner)
                guard retry.resumeDirectNext(again, choice: choice) else { return false }
                if kept { _ = retry.remainingReply(seriesID: meta.libraryId, provider: provider) }
                else { retry.acceptWatched(answer, seriesID: meta.libraryId, provider: provider,
                                           deadline: ProcessInfo.processInfo.systemUptime + 30) }
                let rows = owner.automaticGroups(retry.groups ?? [answer], choice: choice, season: 1, episode: 2,
                    directOnly: false, cold: retry, checkingAudioFor: meta.name).flatMap(\.streams)
                let recovered = retry.recoverDirectNext(video, choice: choice) { $0.flatMap(\.streams) }?.candidates ?? []
                let issued = retry.admitsMemberForPlayback(copy, url: copy.playableURL!, base: base, meta: meta,
                                                           choice: choice, resolved: false, prepared: false)
                check((rows + recovered).contains(copy) == issued, "what a retry offers and what it opens agree")
                return issued
            }
            let name = "Example.S01E02.2160p.WEB-DL.HEVC-Group.mkv"
            check(opens(sibling, kept: true) && opens(sibling, kept: false), "a lasting file opens from both answers")
            for (address, label) in [("https://addon.example.org/resolve/abc/2?token=1", "[RD+] 4K"),
                                     ("https://addon.example.org/api/v1/debrid/playback/provider/1234/" + name, "4K"),
                                     ("https://addon.example.org/debrid/playback/abc/" + name, "[RD+] 4K")] {
                let acting = row("2160p.WEB-DL", release: "watched", path: "act", extra: ["url": address, "name": label])
                check(!opens(acting, kept: true), "a kept link that can start work at a service waits for a new answer")
                check(opens(acting, kept: false), "the same link opens from an answer of this retry")
            }
        }
        for language in ["", ".English"] {
            let tags = "2160p.WEB-DL" + language
            let kept = row(tags, release: "watched", size: nil)
            let copy = row(tags, release: "watched", path: "mirror", size: nil)
            let alternate = row(tags, release: "other", service: "[TB+]", path: "another")
            let foreignService = row(tags, release: "watched", service: "[AD+]", path: "another")
            let unrelatedTorrent = row(tags, release: "watched", extra: ["url": NSNull(), "infoHash": String(repeating: "a", count: 40)])
            for other in [copy, alternate, foreignService, unrelatedTorrent] {
                checkPaths([kept, other], expected: [kept], name: "same file name cannot erase the watched member")
            }
            let small = row(tags, release: "watched", size: 600 * 1024 * 1024)
            checkPaths([small], expected: [small], name: "a short 4K episode is still a 4K episode")
            let shortTags = "1080p.WEB-DL" + language
            let short = row(shortTags, release: "watched", size: 110 * 1024 * 1024, extra: ["name": "[RD+] 1080p"])
            let shortWatch = row(shortTags, release: "watched", episode: 1, size: 110 * 1024 * 1024, extra: ["name": "[RD+] 1080p"])
            let shortChoice = SeriesSourceSticky.Snapshot(seriesKey: choice.seriesKey, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: "en", resolution: 1080, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 1080, displayedHeight: 1080,
                sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
            checkPaths([short], expected: [short], name: "a short 1080p episode keeps its measured class",
                       from: shortWatch, snapshot: shortChoice)
            for marker in ["[PKP+]", "[ND+]", "[EN+]", "[PKP⚡]", "RD+ TorBox"] {
                let same = row(tags, release: "watched", service: marker)
                let previous = row(tags, release: "watched", service: marker, episode: 1)
                checkPaths([same], expected: [same], name: "a service alias is not a contradiction", from: previous)
            }
            for fps in [24, 25, 50, 60, 100, 120] {
                let next = row("\(tags).\(fps)p", release: "watched")
                checkPaths([next], expected: [next], name: "frame rate is not a picture height")
            }
        }
        let labelled = row("2160p.WEB-DL.English", release: "watched", service: "", size: nil)
        let labelledCopy = row("2160p.WEB-DL.English", release: "watched", service: "", path: "mirror", size: nil)
        checkPaths([labelled, labelledCopy], expected: [labelled], name: "matching named and labelled members without sizes")
        let wrapped = row("(2160p.WEB-DL)", release: "watched")
        check(StreamRanking.perFileService(wrapped, addon: addon) == .identified("rd"), "a codec suffix cannot be a service")
        for marker in ["Half.Loop.FRENCH", "FRENCH.REPACK", "Half.Loop.FRENCH.REPACK", "The.Greek.Wedding.French"] {
            let foreign = row(marker + ".2160p.WEB-DL", release: "watched")
            let preferred = row("Half.Loop.ENGLISH.2160p.WEB-DL", release: "watched")
            for pair in [[foreign, preferred], [preferred, foreign]] {
                checkPaths(pair, expected: [preferred], name: "the heard language before the height wins \(marker)")
            }
            checkPaths([foreign], expected: [foreign], name: "the only watched edition can still play \(marker)")
            var limited = StubPrefs()
            limited.preferredAudioOnly = true
            SourcePreferences.$stub.withValue(limited) {
                checkPaths([foreign], expected: [], name: "My audio rejects a foreign tag before the height \(marker)")
            }
        }
        for marker in ["MULTi.VFF", "MULTi.VFI", "MULTi.TRUEFRENCH", "DUAL.VFF.ENG", "ENG.FRE", "MULTi.SUBS"] {
            let mix = row("2160p.WEB-DL." + marker, release: "watched")
            checkPaths([mix], expected: [mix], name: "a multilingual member is eligible for the selected track")
        }
        for field in ["Subs: English", "Subtitles: English, French", "Subs: 🇮🇹", "Subtitles: Czech", "Audio: Atmos", "Dolby Digital Plus Audio 5.1"] {
            let mix = row("2160p.WEB-DL", release: "watched", extra: ["title": field])
            checkPaths([mix], expected: [mix], name: "caption and codec labels do not declare a foreign dub")
        }
        for (code, tag) in [("tr","Turkish"), ("tr","TR"), ("nl","Dutch"), ("pl","Polish"), ("pl","PL"),
                            ("sv","Swedish"), ("fr","🇫🇷"), ("hu","Hungarian"), ("uk","Ukrainian"),
                            ("da","Danish"), ("el","Greek"), ("ro","Romanian"), ("th","Thai"),
                            ("ta","Tamil"), ("cs","CZ"), ("uk","Ukr")] {
            let language = SeriesSourceSticky.Snapshot(seriesKey: choice.seriesKey, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: code, resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
                sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
            let named = row("2160p.WEB-DL." + tag, release: "watched")
            checkPaths([named], expected: [named], name: "the selected language matches its own label", snapshot: language)
            checkPaths([named], expected: [named], name: "an intact watched release may use the only available language")
            var limited = StubPrefs()
            limited.preferredAudioOnly = true
            SourcePreferences.$stub.withValue(limited) {
                checkPaths([named], expected: [], name: "an explicit language filter still excludes \(tag)")
                checkPaths([named], expected: [named], name: "an explicit language filter accepts its own \(tag)",
                           snapshot: language)
            }
        }
        for tag in ["Hungarian.Subs", "Ukr.Subtitles", "Danish.Commentary", "SubGreek", "Romanian.Subbed",
                    "Thai.SDH", "Tamil.CC", "CZ.Subs", "ThaiMULTi", "Czechia"] {
            let candidate = row("2160p.WEB-DL." + tag, release: "watched")
            check(StreamRanking.episodeAudioPriority(candidate, desired: "en") == 0 &&
                  StreamRanking.permitsPerFileAudio(candidate, language: "en", advertised: false,
                      confirmingSelection: true, watchedMember: true),
                  "a caption, commentary or substring is not a dub \(tag)")
        }
        let teamMember = row("2160p.WEB-DL", release: "watched")
        let remux = row("2160p.BluRay.REMUX", release: "watched", team: "")
        checkPaths([remux, teamMember], expected: [teamMember], name: "the known team wins over a teamless upgrade")
        checkPaths([row("2160p.WEB-DL", release: "watched", team: "Different")], expected: [],
                   name: "a conflicting named team cannot pass after refind")
        var missingGrade = choice
        missingGrade.sourceGrade = nil
        check(recover(receipt([row("2160p.HDTV.English")], from: row("2160p", release: "watched", episode: 1)),
                      snapshot: missingGrade).isEmpty, "both grades are required before changing the release")
        for playable in [row("2160p.WEB-DL", release: "watched", path: "resolve"),
                         row("2160p.WEB-DL", release: "watched", query: "?download=1"),
                         row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example/1"])] {
            checkPaths([playable], expected: [playable], name: "a verified exact match keeps its playback address")
            check(owner.watchedRelease(choice)?.admitsPrepared(playable, url: playable.playableURL!, base: base) == true
                  && EpisodePreparationSelection(playable)?.speculativeURL == nil, "resolve only on real playback")
        }
        for unsafe in [row("2160p.WEB-DL", release: "watched", headers: ["Host": "other.example.org"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["Cookie": "fixture"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example"], extra: ["token": "fixture"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example"], extra: ["cookies": "fixture"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["Referer": "https://example.org/?token=fixture"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example\nHost: other"]),
                       row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example"], extra: ["requiresAuth": true]),
                       row("2160p.WEB-DL", release: "watched", headers: ["User-Agent": "Example"], extra: ["drm": true]),
                       row("2160p.WEB-DL", release: "watched", path: "redirect"),
                       row("2160p.WEB-DL", release: "watched", query: "?download=1&target=other")] {
            checkPaths([unsafe], expected: [], name: "additional transport restrictions stay binding")
        }
        let good = (0..<8).map { row("2160p.WEB-DL.V\($0)", release: "watched") }
        let duplicate = row("2160p.WEB-DL", release: "watched", query: "?exp=4102444800")
        checkPaths(good + [teamMember, duplicate], expected: good, name: "one disputed path cannot veto eight other files")
        let invalid = row("2160p.WEB-DL.A", release: "watched", extra: ["url": "https://cdn.example.org/video/Other.S01E02.mkv"])
        checkPaths(good + [invalid], expected: good, name: "a mismatching path loses only its own member")
        let neutral = (0..<9).map { index in
            row("2160p.WEB-DL.N\(index)", release: "watched", extra: ["url": "https://cdn.example.org/m\(index)/video.mkv"])
        }
        checkPaths(neutral, expected: neutral, name: "distinct exact members may have neutral delivery paths")
        let cachedHash = String(repeating: "c", count: 40)
        let cachedMember = row("2160p.WEB-DL", release: "watched", extra: ["url": NSNull(), "infoHash": cachedHash, "fileIdx": 2])
        for (prepared, cached) in [(true, true), (false, false), (false, true)] {
            let hashes: Set<String> = cached ? [cachedHash] : []
            let groups = owner.automaticGroups([.init(id: base, addon: addon, streams: [cachedMember])], choice: choice,
                season: 1, episode: 2, cachedHashes: hashes, directOnly: prepared, watching: current, checkingAudioFor: meta.name)
            check(groups.flatMap(\.streams) == (!prepared && cached ? [cachedMember] : []),
                  "only a confirmed cached member can reach the cold resolver")
            let files = StreamRanking.rankedCandidates(groups, continuity: StreamRanking.signature(current),
                binge: choice.bingeGroup, sticky: choice.source, stickyAuthoritative: false, preserveChosenRelease: true,
                desiredAudioLanguage: choice.audioLanguage, qualityFloor: choice.resolution,
                keepInstantSource: true, strictEpisode: true, debridCachedHashes: hashes)
            check(files == (!prepared && cached ? [cachedMember] : []), "cache proof survives actual cold ranking")
        }
        let proof = owner.watchedRelease(choice)!
        check(proof.permitsUnlabelledCachedAudio(cachedMember, base: base, season: 1, episode: 2, cachedHashes: [cachedHash]) &&
              !proof.permitsUnlabelledCachedAudio(cachedMember, base: base, season: 1, episode: 3, cachedHashes: [cachedHash]) &&
              !proof.permitsUnlabelledCachedAudio(cachedMember, base: base, season: 1, episode: 2, cachedHashes: []),
              "the mounted cached exception requires current cache and episode proof")
        for conflict in [row("2160p.WEB-DL.French", release: "watched", extra: ["url": NSNull(), "infoHash": cachedHash]),
                         row("2160p.WEB-DL", release: "watched", service: "[AD+]", extra: ["url": NSNull(), "infoHash": cachedHash]),
                         row("2160p.WEB-DL", release: "watched", hash: "1111111111111111", extra: ["url": NSNull(), "infoHash": cachedHash]),
                         row("2160p.WEB-DL", release: "watched", episode: 3, extra: ["url": NSNull(), "infoHash": cachedHash]),
                         row("2160p.WEB-DL", release: "watched", extra: ["infoHash": cachedHash]),
                         row("2160p.WEB-DL", release: "watched", extra: ["url": NSNull(), "infoHash": cachedHash, "requiresAuth": true])] {
            let groups = owner.automaticGroups([.init(id: base, addon: addon, streams: [conflict])], choice: choice,
                season: 1, episode: 2, cachedHashes: [cachedHash], directOnly: false, watching: current, checkingAudioFor: meta.name)
            check(groups.isEmpty, "cache confirmation cannot hide an unsafe or mismatched member")
        }
        let address = "https://cdn.example.org/resolve/abc/2"
        func opaque(_ query: String, path: String = address) -> CoreStream {
            row("2160p.WEB-DL", release: "watched", extra: ["url": path + query])
        }
        let fresh = opaque("?token=1")
        // A season-pack size cannot veto an episode when the original
        // size was never supplied or when the old episode was a long pilot.
        // The watched name is never a clip. A name with other words is one when both sizes say so.
        for (size, own, other, words, keep) in [(nil as Int64?, Int64(4_000_000_000), Int64(20_000_000_000), "", true),
                                          (9_000_000_000, 2_500_000_000, 11_000_000_000, "Interview.", true),
                                          (9_000_000_000, 4_000_000_000, 60_000_000_000, "Interview.", true),
                                          (9_000_000_000, 1_000_000_000, 8_000_000_000, "", true),
                                          (9_000_000_000, 1_000_000_000, 8_000_000_000, "Interview.", false)] {
            let previous = row("2160p.WEB-DL.English", release: "watched", episode: 1, size: size)
            let ours = row(words + "2160p.WEB-DL.English", release: "watched", size: own)
            let larger = row("2160p.WEB-DL.English.Atmos", release: "watched", size: other)
            for order in [[ours, larger], [larger, ours]] {
                let input = receipt(order, from: previous)
                let result = owner.automaticGroups(input.groups ?? [], choice: choice, season: 1, episode: 2,
                    directOnly: false, cold: input, watching: previous, checkingAudioFor: meta.name).flatMap(\.streams)
                check(result.contains(ours) == keep && result.contains(larger), "compare like editions only \(own) \(other)")
            }
        }
        // The last episode was only available dubbed. Its group must not
        // overrule the language the viewer heard before that fallback.
        for prefix in ["media", "api/v1/proxy", "api/v1/debrid/playback"] {
            func grouped(_ language: String, _ handle: String, episode: Int = 2) -> CoreStream {
                let path = prefix + "/" + handle + (prefix.hasSuffix("playback") ? "/-/" + handle : "")
                return row("2160p.WEB-DL", release: "provider.example.org|2160p|WEB-DL|" + language,
                           episode: episode, path: path)
            }
            let previous = grouped("French", "Avb9Xh9zR2caHlzL0TrgVb", episode: 1)
            let french = grouped("French", "Zn0yuH16izMCGF3GMgYeSQ")
            let english = grouped("English", "Avb9Xh9zR2caHlzL0TrgVc")
            let prior = SeriesSourceSticky.Snapshot(seriesKey: choice.seriesKey, profile: profile, addon: addon,
                bingeGroup: previous.behaviorHints!.bingeGroup!, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
                sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
            for manual in [true, false] {
                func selected(_ rows: [CoreStream], expected: CoreStream?) -> Bool {
                    let input = receipt(rows, from: previous)
                    input.directNext?.selectedByViewer = manual
                    let result = owner.automaticGroups(input.groups ?? [], choice: prior, season: 1, episode: 2,
                        directOnly: false, cold: input, watching: previous, checkingAudioFor: meta.name).flatMap(\.streams)
                    guard let expected else { return result.isEmpty }
                    return result == [expected] && input.admitsMemberForPlayback(expected, url: expected.playableURL!,
                        base: base, meta: meta, choice: prior, resolved: false, prepared: false)
                }
                for rows in [[english, french], [french, english]] {
                    check(selected(rows, expected: english), "return to the preferred group after a one-off dub \(prefix)")
                }
                check(selected([french], expected: french), "another sole dub stays playable \(prefix)")
                for field in ["English|French", "English", "MULTi", "unknown"] {
                    let alternate = grouped(field, "Zn0yuH16izMCGF3GMgYeSR")
                    check(selected([french, alternate], expected: alternate),
                          "a compatible or unlabelled group beats a known dub \(prefix) \(field)")
                }
                let possible = receipt([french, english], from: previous)
                check(owner.automaticGroups(possible.groups ?? [], choice: prior, season: 1, episode: 2,
                    directOnly: true, watching: previous, checkingAudioFor: meta.name).flatMap(\.streams).isEmpty,
                      "preparation cannot lock in the dub before a better live delivery \(prefix)")
                var limited = StubPrefs()
                limited.preferredAudioOnly = true
                SourcePreferences.$stub.withValue(limited) {
                    check(selected([french], expected: nil), "group-only mismatch respects language-only \(prefix)")
                }
            }
        }
        // Some aggregators group by format rather than release team. Prefer our
        // team first and spend a fresh, exact sibling only when it runs out.
        for (tags, suffix) in [("2160p.WEB-DL", "WEB-DL"), ("2160p.BluRay.REMUX", "BluRay REMUX")] {
            for language in ["", ".English"] {
                let release = "provider.example.org|2160p|" + suffix + (language.isEmpty ? "" : "|English")
                let watched = row(tags + language, release: release, episode: 1)
                let ours = row(tags + language, release: release)
                let sibling = row(tags + language, release: release, team: "Other")
                let evidence = StreamRanking.episodeFile(watched)
                let chosen = SeriesSourceSticky.Snapshot(seriesKey: choice.seriesKey, profile: profile, addon: addon,
                    bingeGroup: release, audioLanguage: "en", resolution: 2160, watchedClass: .instant,
                    installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
                    sourceGrade: evidence.grade?.rawValue, releaseTeamKey: evidence.teamKey)
                func selected(_ input: EpisodeSourceReceipt, preparing: Bool = false) -> [CoreStream] {
                    owner.automaticGroups(input.groups ?? [], choice: chosen, season: 1, episode: 2,
                        directOnly: preparing, cold: preparing ? nil : input, watching: watched, checkingAudioFor: meta.name)
                        .flatMap(\.streams)
                }
                func open(_ input: EpisodeSourceReceipt, prepared: Bool = false) -> Bool {
                    input.admitsMemberForPlayback(sibling, url: sibling.playableURL!, base: base,
                        meta: meta, choice: chosen, resolved: false, prepared: prepared)
                }
                for language in ["French", "VFF", "Français", "German", "🇫🇷", "Czech", "🇮🇹"] {
                    for heading in [["name": "[RD+] 2160p English"], ["title": "Audio: English"],
                                    ["name": "[RD+] 2160p\nAudio: English"]] {
                        let banner = row(tags + ".\(language)", release: release, extra: heading)
                        let mixed = row(tags + ".MULTi", release: release)
                        let known = row(tags + ".English", release: release, team: "Other")
                        for reversed in [true, false] {
                            let sameTeam = receipt(reversed ? [banner, mixed] : [mixed, banner], from: watched)
                            check(selected(sameTeam, preparing: true) == [mixed] && selected(sameTeam) == [mixed],
                                  "an English heading cannot rank a \(language) file over an unconfirmed same-team file")
                            let anotherTeam = receipt(reversed ? [banner, known] : [known, banner], from: watched)
                            check(selected(anotherTeam, preparing: true).isEmpty && selected(anotherTeam) == [known],
                                  "defer autoplay for a matching English sibling before a confirmed dub")
                        }
                        check(selected(receipt([banner], from: watched)) == [banner],
                              "a conflicting banner still allows a last matching file")
                    }
                }
                for label in ["Half.Loop.FRENCH", "FRENCH.REPACK", "Half.Loop.French.REPACK"] {
                    let other = row(label + "." + tags, release: release, team: "Another")
                    let english = row("Half.Loop.ENGLISH." + tags, release: release, team: "Other")
                    check(selected(receipt([other], from: watched)).isEmpty,
                          "a foreign tag before the height cannot authorize an unrelated team \(label)")
                    for pair in [[other, english], [english, other]] {
                        let ticket = receipt(pair, from: watched)
                        check(selected(ticket, preparing: true).isEmpty && selected(ticket) == [english] &&
                              ticket.admitsMemberForPlayback(english, url: english.playableURL!, base: base, meta: meta,
                                  choice: chosen, resolved: false, prepared: false),
                              "a live English sibling beats another team's foreign copy in either order \(label)")
                    }
                }
                let both = receipt([sibling, ours], from: watched)
                check(selected(both) == [ours] && !open(both), "the watched team always wins within a format group")
                let only = receipt([sibling], from: watched)
                check(selected(only, preparing: true).isEmpty && selected(only) == [sibling] &&
                      !open(only, prepared: true) && open(only) && !open(only),
                      "a matching format sibling can be issued once from a fresh answer")
                let expired = receipt([sibling], from: watched, deadline: 0)
                check(selected(expired).isEmpty && !open(expired), "a team fallback needs a fresh answer")
                let common = "provider.example.org|2160p|" + suffix
                let revised = language.isEmpty ? common + "|English|French" : common
                let updated = row(tags, release: revised)
                let ticket = receipt([updated, sibling], from: watched)
                func play(_ input: EpisodeSourceReceipt, prepared: Bool = false) -> Bool {
                    input.admitsMemberForPlayback(updated, url: updated.playableURL!, base: base,
                        meta: meta, choice: chosen, resolved: false, prepared: prepared)
                }
                check(selected(ticket) == [updated] && !play(ticket, prepared: true) && play(ticket),
                      "a missing language suffix retains the exact release ahead of another team")
                if let proof = owner.watchedRelease(chosen, watching: watched) {
                    check(owner.confirmsMember(proof, row: updated, url: updated.playableURL,
                        meta: meta, ref: nil, providers: nil, receipt: ticket),
                        "a proven file stays admitted when the decoder also has no language tag")
                } else { check(false, "the watched release must still be current") }
                // Once the decoder reports a known mismatch on the issued variant, try another file.
                check(ticket.audioRetry(after: sibling, url: sibling.playableURL, choice: chosen) == nil &&
                      ticket.audioRetry(after: updated, url: sibling.playableURL, choice: chosen) == nil,
                      "an unissued sibling or a different mounted URL cannot consume the audio retry")
                let rejected = ticket.audioRetry(after: updated, url: updated.playableURL, choice: chosen)
                let refound = receipt([updated, sibling], from: watched)
                refound.directNext = nil
                check(refound.resumeDirectNext(rejected, choice: chosen) && refound.directNext?.current == watched &&
                      selected(refound) == [sibling] && open(refound),
                      "a confirmed audio mismatch on an issued variant can advance to the verified sibling")
                let replaced = receipt([updated], from: watched)
                _ = play(replaced)
                replaced.directNext?.issuedInstallation = "different"
                check(replaced.audioRetry(after: updated, url: updated.playableURL, choice: chosen) == nil,
                      "a retired installation cannot use the previous decoder's rejection")
                check(selected(receipt([ours, updated], from: watched)).first == ours,
                      "an intact exact group stays first over a language variant")
                // The provider can return an opaque delivery handle with the actual filenames in hints.
                let key = "aY2elURIYQa8xZ2J_hGkta4X9-7I4SO3goUfHNnr3yyeLoUyEcXHmT6mJaJBqPwdgE6X5"
                for path in ["dl/\(key)#", "api/v1/debrid/playback/\(key)/-/\(key)#/bWV0YQ#/unknown",
                             "api/v1/debrid/playback/\(key)/-/\(key)#/bWV0YQ#/Example.S01E0#.\(tags).HEVC-Group.mkv"] {
                    func link(_ episode: Int, team: String = "Group", route: String? = nil,
                              group: String? = nil, host: String = "cdn.example.org") -> CoreStream {
                        let raw = (route ?? path).replacingOccurrences(of: "#", with: String(episode))
                        return row(tags, release: group ?? (episode == 1 ? release : revised), team: team, episode: episode,
                                   extra: ["url": "https://\(host)/\(raw)"])
                    }
                    let active = link(1), advance = link(2)
                    let fresh = receipt([advance], from: active)
                    func matches(_ input: EpisodeSourceReceipt, prepare: Bool = false) -> [CoreStream] {
                        owner.automaticGroups(input.groups ?? [], choice: chosen, season: 1, episode: 2,
                            directOnly: prepare, cold: prepare ? nil : input, watching: active,
                            checkingAudioFor: meta.name).flatMap(\.streams)
                    }
                    check(matches(fresh, prepare: true).isEmpty && matches(fresh) == [advance] &&
                          fresh.admitsMemberForPlayback(advance, url: advance.playableURL!, base: base, meta: meta,
                              choice: chosen, resolved: false, prepared: false),
                          "a delivery handle with verified filenames and a changed audio suffix opens once at play")
                    let dubbed = link(2, group: common + "|French")
                    check(matches(receipt([dubbed], from: active)) == [dubbed],
                          "a known alternate language may use a witnessed handle with exact member identity")
                    for bad in [link(2, team: "Different"), link(3), link(2, host: "elsewhere.example.org"),
                                link(2, route: "dl/1"), link(2, route: "dl/Example.S01E03.2160p.WEB-DL.HEVC-Group.mkv"),
                                link(2, route: "dl/redirect/#"), link(2, route: "api/v2/engine/stream/\(key)#"),
                                link(2, route: "api/v2/debrid/playback/\(key)#"), link(2, team: "Other", group: common + "|French")] {
                        check(matches(receipt([bad], from: active)).isEmpty,
                              "a changed language field cannot override contradictory filename, address or series evidence")
                    }
                }
                func otherMain(_ row: CoreStream, receipt: EpisodeSourceReceipt?, prepared: Bool = false) -> Bool {
                    guard let proof = owner.watchedRelease(chosen, watching: watched) else { return false }
                    return owner.canPlayOtherMain(proof, row: row, url: row.playableURL, meta: meta, ref: nil,
                        providers: nil, receipt: receipt, preparedLaunch: prepared)
                }
                let unknown = row(tags, release: release)
                let englishCopy = row(tags + ".English", release: release)
                let alternate = receipt([unknown, englishCopy], from: watched)
                check(otherMain(unknown, receipt: alternate) && !otherMain(sibling, receipt: only),
                      "an unproven label cannot displace a real track or authorize another team")
                alternate.directNext = nil
                check(otherMain(unknown, receipt: alternate) && otherMain(englishCopy, receipt: alternate),
                      "an already checked episode without a direct retry still plays its only main track")
                check(otherMain(unknown, receipt: nil, prepared: true) && otherMain(englishCopy, receipt: nil, prepared: true)
                      && !otherMain(englishCopy, receipt: nil),
                      "a prepared Continue Watching choice may rely on the current launch alone")
                for dubbed in [row(tags + ".French", release: revised), row(tags, release: common + "|French")] {
                    let chosenDub = receipt([dubbed], from: watched)
                    check(!otherMain(dubbed, receipt: chosenDub) &&
                          chosenDub.admitsMemberForPlayback(dubbed, url: dubbed.playableURL!, base: base,
                              meta: meta, choice: chosen, resolved: false, prepared: false) &&
                          otherMain(dubbed, receipt: chosenDub),
                          "a changed language suffix needs an issued file before using its only main track")
                    var required = StubPrefs()
                    required.preferredAudioOnly = true
                    SourcePreferences.$stub.withValue(required) {
                        check(!otherMain(dubbed, receipt: chosenDub) && !otherMain(unknown, receipt: alternate),
                              "enabling My audio after selection also blocks foreign decoder fallback")
                    }
                    chosenDub.directNext?.issuedInstallation = "retired"
                    check(!otherMain(dubbed, receipt: chosenDub), "an old decoder cannot commit a revoked answer")
                    check(selected(receipt([dubbed], from: watched)) == [dubbed] &&
                          selected(receipt([dubbed, sibling], from: watched)) == [sibling],
                          "the last matching dub stays behind the other team's usable copy")
                    var limited = StubPrefs()
                    limited.preferredAudioOnly = true
                    SourcePreferences.$stub.withValue(limited) {
                        check(selected(receipt([dubbed], from: watched)).isEmpty,
                              "My audio recognizes a language in a verified group suffix or member")
                    }
                }
                for bad in [row(tags, release: revised, team: "Another"), row(tags, release: revised, episode: 3),
                            row(tags, release: revised, title: "Other"), row(tags + ".French", release: revised, episode: 3),
                            row(tags, release: revised, service: "[TB+]"), row(tags, release: common + "|Other"),
                            row(tags, release: common + "|French", team: "Other"), row(tags, release: common + "|English|HDR"),
                            row(tags, release: "different|" + common), row(tags, release: revised + "|"),
                            row("1080p.WEB-DL", release: revised), row("2160p.WEBRip", release: revised)] {
                    check(selected(receipt([bad], from: watched)).isEmpty,
                          "removing a language field cannot override delivery, language, programme or release evidence")
                }
                let conflicts = [row(tags, release: release, team: "Other", episode: 3),
                                 row(tags, release: release, team: "Other", title: "Different"),
                                 row(tags + ".French", release: release, team: "Other"),
                                 row(tags, release: release, team: "Other", service: "[TB+]"),
                                 row("1080p.WEB-DL", release: release, team: "Other"),
                                 row("2160p.WEBRip", release: release, team: "Other")]
                for conflict in conflicts {
                    check(selected(receipt([conflict], from: watched)).isEmpty,
                          "the format group cannot override the requested episode, audio, service, height or grade")
                }
            }
        }
        let live = receipt([fresh])
        let issued = receipt([fresh])
        func issue(_ r: EpisodeSourceReceipt, _ file: CoreStream, destination: PlaybackMeta,
                   prepared: Bool = false, installation: String = base) -> Bool {
            r.admitsMemberForPlayback(file, url: file.playableURL!, base: installation,
                                      meta: destination, choice: choice, resolved: false, prepared: prepared)
        }
        func rankReply(_ ticket: EpisodeSourceReceipt) -> [CoreStream] {
            owner.automaticGroups(ticket.groups ?? [], choice: choice, season: 1, episode: 2,
                                  directOnly: false, cold: ticket, checkingAudioFor: meta.name).flatMap(\.streams)
        }
        let checked = receipt([fresh])
        check(rankReply(checked) == [fresh], "one-use route selected from the original complete reply")
        DiagnosticsLog.lines = []
        check(issue(checked, fresh, destination: meta) && !issue(checked, fresh, destination: meta)
              && !DiagnosticsLog.lines.contains(where: { $0.contains("episode selection directOnly=") }),
              "issuing a still-current selection checks the file without ranking the whole reply twice")
        for expired in [true, false] {
            let changed = receipt([fresh])
            check(rankReply(changed) == [fresh], "rank before replacing the reply")
            changed.acceptWatched(.init(id: base, addon: addon, streams: expired ? [fresh] : [fresh, fresh]),
                seriesID: meta.libraryId, provider: .init(source: .init(base: base, name: addon),
                    videoID: video.id, streamID: video.id, metadataID: nil, matchesWatchedInstallation: true),
                deadline: expired ? 0 : .infinity)
            check(!issue(changed, fresh, destination: meta), "an expired or newly ambiguous reply invalidates prior selection")
        }
        let changedTarget = receipt([fresh])
        check(rankReply(changedTarget) == [fresh], "a selection must belong to the same target")
        changedTarget.directNext?.rejected.append(EpisodeSourceReceipt.DirectNext.refusal(of: fresh))
        check(!issue(changedTarget, fresh, destination: meta), "a new rejection invalidates a selected address")
        check(!issue(issued, fresh, destination: meta, prepared: true)
              && !issue(issued, fresh, destination: meta, installation: "https://retired.example")
              && issue(issued, fresh, destination: meta) && !issue(issued, fresh, destination: meta),
              "both player issue paths require a current, one-use reply on the watched installation")
        check(!issue(receipt([fresh], deadline: 0), fresh, destination: meta),
              "the real player cannot consume a stale resolver selection")
        func admits(_ r: EpisodeSourceReceipt, _ file: CoreStream) -> Bool {
            r.admitsFreshResolution(file, url: file.playableURL!, base: base, meta: meta, choice: choice)
        }
        check(recover(live).isEmpty && live.directNext?.ranked.isEmpty == true, "a resolver cannot enter the media retry list")
        check(admits(live, fresh), "a verified current reply authorizes a one-load resolution address")
        check(!admits(live, fresh), "one live grant cannot be spent twice")
        check(live.confirmsIssuedResolution(fresh, url: fresh.playableURL!, meta: meta),
              "the exact decoder mount can prove its unlabelled member")
        let sibling = opaque("?token=2")
        let origin = PlaybackMeta(libraryId: meta.libraryId, videoId: "first", type: "series", name: meta.name,
                                  poster: nil, season: 1, episode: 1)
        // A viewer selection is scoped to the chosen row, including Previous and
        // jumps across seasons. It cannot authorize a different autoplay target.
        let navigation: [AppleManualEpisodeNavigationCandidate] = [
            .init(id: "first", season: 1, episode: 1), .init(id: "next", season: 1, episode: 2),
            .init(id: "third", season: 1, episode: 3), .init(id: "fourth", season: 1, episode: 4),
            .init(id: "s2", season: 2, episode: 1)
        ]
        func manual(_ id: String, rows: [AppleManualEpisodeNavigationCandidate] = navigation,
                    from: PlaybackMeta = origin, mounted: CoreStream = current, release: Date? = nil,
                    active: EpisodeSourceOwner = owner) -> EpisodeSourceReceipt {
            let r = EpisodeSourceReceipt(videoID: id, owner: active)
            r.expectSelectedEpisode(from: from, rows: rows, current: mounted, url: mounted.playableURL,
                                    exhausted: [], choice: choice, releaseDate: release)
            return r
        }
        let picked = manual(video.id)
        let alreadyPlaying = row("2160p.WEB-DL", release: "watched", episode: 2)
        check(picked.directNext?.selectedByViewer == true &&
              picked.directNext?.current == current && picked.directNext?.episode == 2,
              "selecting the immediate successor keeps the watched file")
        check(manual("first", from: meta, mounted: alreadyPlaying).directNext?.episode == 1,
              "Previous can authorize the earlier file")
        check(manual("fourth").directNext?.episode == 4 && manual("s2").directNext?.season == 2,
              "a viewer can skip episodes and select another season")
        let automatic = EpisodeSourceReceipt(videoID: "fourth", owner: owner)
        automatic.expectDirectNext(from: origin, route: .init(after: 0, rows: navigation), rows: navigation,
                                   current: current, url: current.playableURL, exhausted: [], audio: "en")
        check(automatic.directNext == nil, "manual selection never broadens automatic Next")
        check(manual("missing").directNext == nil && manual("first").directNext == nil &&
              manual("next", rows: navigation + [navigation[1]]).directNext == nil &&
              manual("next", rows: navigation + [.init(id: "another", season: 1, episode: 2)]).directNext == nil &&
              manual("next", release: Date.distantFuture).directNext == nil,
              "a missing, ambiguous, current or unreleased target cannot grant a fresh link")
        check(manual("next", mounted: row("2160p.WEB-DL", release: "other", episode: 1)).directNext == nil &&
              manual("next", active: .init(installed: [(base + "/other", addon)])).directNext == nil,
              "changing the mounted release or installation loses authority")
        let group = CoreStreamSourceGroup(id: base, addon: addon, streams: [fresh])
        picked.acceptWatched(group, seriesID: meta.libraryId, provider: .init(source: .init(base: base, name: addon),
            videoID: video.id, streamID: video.id, metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
        check(!issue(picked, fresh, destination: origin) && issue(picked, fresh, destination: meta) && !issue(picked, fresh, destination: meta), "a viewer-issued resolver link opens exactly once")
        check(!live.confirmsIssuedResolution(sibling, url: sibling.playableURL!, meta: meta)
              && !live.confirmsIssuedResolution(fresh, url: sibling.playableURL!, meta: meta)
              && !live.confirmsIssuedResolution(fresh, url: fresh.playableURL!, meta: origin),
              "a fresh grant cannot confirm a sibling, a different URL or the previous episode")
        let spent = live.audioRetry(after: fresh, url: fresh.playableURL, choice: choice)
        let replacement = EpisodeSourceReceipt(videoID: video.id, owner: owner)
        check(replacement.resumeDirectNext(spent, choice: choice) &&
              replacement.directNext?.permitsRetry(sibling) == false && replacement.groups == nil &&
              !admits(replacement, fresh), "a spent resolver may only exclude a file in a new lookup")
        let dated = opaque("?token=1&exp=4102444800")
        check(admits(receipt([dated]), dated), "a fresh unexpired resolver remains a one-play grant")
        let mismatched = receipt([fresh])
        mismatched.directNext?.ranked = [teamMember]
        check(!admits(mismatched, fresh), "an existing ranked handoff cannot authorize a fresh resolver")
        check(!admits(receipt([fresh], from: row("2160p.WEB-DL", release: "watched", service: "[AD+]", episode: 1)), fresh),
              "a resolver cannot transfer service ownership")
        check(!admits(receipt([fresh], from: row("2160p.WEB-DL", release: "alternate", episode: 1)), fresh),
              "a resolver cannot transfer release ownership")
        check(!WatchedRelease.admitsDirectURL(fresh.playableURL!) &&
              !proof.admitsPrepared(fresh, url: fresh.playableURL!, base: base) &&
              EpisodePreparationSelection(fresh)?.speculativeURL == nil, "no storage or prefetch permission for a fresh resolver")
        check(!admits(receipt([fresh], deadline: 0), fresh) && !admits(receipt([teamMember]), fresh),
              "old and unrelated provider results cannot authorize a resolver")
        check(!admits(receipt([fresh, fresh]), fresh), "a disputed resolver is never issued")
        for bad in [opaque("?token=1&exp=1"), opaque("?token=1&exp=bad"), opaque("?token=1&target=x"),
                    opaque("?token="), opaque("?token=1&token=2"), opaque("?token=1&url=other"),
                    opaque("?token=1#other"), opaque("?token=1&exp="), opaque("?token=1&exp=+4102444800"),
                    opaque("?token=1&redirect=other"), opaque("?token=1&%74arget=x"), opaque("?token=1%0A"),
                    opaque("?token=1", path: "https://cdn.example.org/resolve/abc/+2"),
                    opaque("?token=1", path: "https://cdn.example.org/resolve/abc/2/"),
                    opaque("?token=1", path: "http://cdn.example.org/resolve/abc/2"),
                    opaque("?token=1", path: "https://cdn.example.org/resolve/abc/3"),
                    opaque("?token=1", path: "https://127.0.0.1/resolve/abc/2"),
                    opaque("?token=1", path: "https://cdn.example.org/proxy/abc/2")] {
            check(!admits(receipt([bad]), bad), "reject a stale, malformed, foreign or unrelated resolver")
        }
        let signed = opaque("?token=1", path: "https://cdn.example.org/file.mkv")
        check(admits(receipt([signed]), signed), "a fresh named file plays once from a signed address without a name or an end")
        let replaced = receipt([fresh])
        replaced.accept([.init(id: base, addon: addon, streams: [fresh])], videoID: video.id)
        check(!admits(replaced, fresh), "display inventory cannot replace the original watched resolution receipt")
        // A–K. One installation returns 88 other releases and nine named
        // members. Both the early and end-of-episode paths see the same reply.
        let filler = (0..<88).map { row("2160p.WEB-DL.English.V\($0)", release: "alternative\($0)") }
        for shape in ["A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K"] {
            let audio = shape == "I" ? "ja" : (shape == "J" ? "fr" : "en")
            let service = ["F", "G"].contains(shape) ? "" : "[RD+]"
            let team = shape == "H" ? "" : "Group"
            let language = ["B", "E", "G"].contains(shape) ? ".MULTi" : (shape == "C" ? ".French" : "")
            let quality = shape == "K" ? "WEB-DL" : "2160p.WEB-DL"
            let outgoing = row("2160p.WEB-DL", release: "watched", team: team, service: service, episode: 1)
            let snapshot = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
                bingeGroup: "watched", audioLanguage: audio, resolution: 2160, watchedClass: .instant,
                installation: choice.installation, measuredResolution: 2160, displayedHeight: 2160,
                sourceGrade: choice.sourceGrade, releaseTeamKey: StreamRanking.episodeFile(outgoing).teamKey)
            func variant(_ index: Int, path: String = "media") -> CoreStream {
                row("\(quality)\(language).V\(index)", release: "watched", team: team, service: service, path: path)
            }
            let distinct = (0..<9).map { variant($0) }
            let response = filler + distinct + (["D", "E"].contains(shape) ? [variant(0, path: "mirror")] : [])
            let input = receipt(response, from: outgoing, audio: audio)
            let expected = distinct
            for prepared in [true, false] {
                let groups = owner.automaticGroups(input.groups ?? [], choice: snapshot, season: 1, episode: 2,
                    directOnly: prepared, cold: prepared ? nil : input, watching: outgoing, checkingAudioFor: meta.name)
                let files = StreamRanking.rankedCandidates(groups, continuity: nil, binge: snapshot.bingeGroup,
                    sticky: snapshot.source, stickyAuthoritative: false, preserveChosenRelease: true,
                    desiredAudioLanguage: audio, qualityFloor: snapshot.resolution, keepInstantSource: true, strictEpisode: true)
                check(files.count == expected.count && expected.allSatisfy(files.contains),
                      "shape \(shape), prepared=\(prepared), retain exactly the verified files")
                check(files.allSatisfy {
                    owner.watchedRelease(snapshot)?.admitsRetainedMember($0, url: $0.playableURL!, base: base,
                        watching: outgoing, season: 1, episode: 2, title: meta.name) == true
                }, "shape \(shape) also passes the actual handoff")
            }
            let fallback = recover(input, snapshot: snapshot)
            check(fallback.count == expected.count && expected.allSatisfy(fallback.contains),
                  "shape \(shape) has the same evidence after a refind")
        }
        for tags in ["2160p.WEB-DL.English", "2160p.WEB-DL.MULTi"] {
            let wrongService = row(tags, release: "watched", service: "[AD+]")
            let response = receipt([wrongService])
            let prepared = owner.automaticGroups(response.groups ?? [], choice: choice, season: 1, episode: 2,
                watching: current, checkingAudioFor: meta.name)
            check(prepared.isEmpty, "a prepared member cannot change the service on the watched release")
            let stale = row("2160p.WEB-DL", release: "watched", service: "[AD+]", episode: 1)
            let cold = owner.automaticGroups(response.groups ?? [], choice: choice, season: 1, episode: 2,
                directOnly: false, cold: response, watching: stale, checkingAudioFor: meta.name)
            check(cold.isEmpty, "an armed receipt outranks a different current row from the view")
        }
        let background = (0..<84).map { row("2160p.WEB-DL.English.V\($0)", release: "other\($0)") }
        let sameMixes = (0..<5).map { row("2160p.WEB-DL.MULTi.V\($0)", release: "watched") }
        let complete = background + [row("2160p.WEB-DL.French", release: "watched")] + sameMixes
        let shape = receipt(complete)
        let strictGroups = owner.automaticGroups(shape.groups ?? [], choice: choice, season: 1, episode: 2,
            directOnly: false, cold: shape, checkingAudioFor: meta.name)
        check(strictGroups.flatMap(\.streams) == sameMixes && DiagnosticsLog.lines.last(where: { $0.contains("input=90") })?.hasSuffix("release=84 foreignAudio=1 unprovenAudio=5") == true,
              "the strict pass retains five same-release mixes for decoder verification")
        let kept = recover(shape)
        check(kept.count == 5 && sameMixes.allSatisfy(kept.contains), "prefer the five verified same-release mixes")
        check(DiagnosticsLog.lines.contains("continuing tier=1 rows=5") &&
              DiagnosticsLog.lines.contains("continuation refused release=84 foreign=1") && DiagnosticsLog.lines.count == 2,
              "diagnostics contain only fixed counters and the selected tier")
        let alternatives = (0..<87).map { row("2160p.WEB-DL.English.V\($0)") }
        check(recover(receipt(alternatives)).count == alternatives.count,
              "87 independently named members of one alternative release can be ranked")
        let japanese = SeriesSourceSticky.Snapshot(seriesKey: meta.libraryId, profile: profile, addon: addon,
            bingeGroup: choice.bingeGroup, audioLanguage: "ja", resolution: 2160, watchedClass: .instant,
            installation: choice.installation, measuredResolution: 2160, displayedHeight: 1744,
            sourceGrade: choice.sourceGrade, releaseTeamKey: choice.releaseTeamKey)
        let untagged = row("2160p.WEB-DL")
        check(recover(receipt([untagged], audio: "ja"), snapshot: japanese) == [untagged],
              "the selected Japanese track can be confirmed by the decoder on an unlabelled file")
        check(recover(receipt([row("2160p.WEB-DL.English")], audio: "ja"), snapshot: japanese).isEmpty,
              "an English-only label cannot establish a Japanese session")
        let candidate = row("2160p.WEB-DL.English")
        let second = row("2160p.WEB-DL.HDR", team: "Other")
        let request = receipt([candidate])
        check(recover(request) == [candidate], "recover an exact successor in another release from the same service")
        check(request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "the ranked direct file is revalidated at issue time")
        check(!request.admitsDirectNext(second, url: second.playableURL!, base: base, meta: meta, choice: choice)
              && !request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base + "/new", meta: meta, choice: choice),
              "another file or installation cannot borrow the final receipt")
        check(owner.watchedRelease(choice)?.admitsPrepared(candidate, url: candidate.playableURL!, base: base) == false,
              "a fallback is never a prepared or saved cross-release pick")
        let same = row("2160p.WEB-DL.MULTi", release: "watched")
        let noTeam = row("2160p.WEB-DL", release: "watched", team: "")
        check(recover(receipt([candidate, same])) == [same], "same release with provisional audio has priority")
        check(recover(receipt([candidate, noTeam])) == [noTeam], "a proven release can lack a team name")
        check(recover(receipt([candidate, same]), excluding: same).isEmpty,
              "the strict pass leaves another release to the shared final order")
        for marker in ["French", "VFF", "🇪🇸"] {
            let alternate = row("2160p.WEB-DL." + marker, release: "watched")
            let request = receipt([candidate, alternate])
            check(recover(request) == [alternate] && issue(request, alternate, destination: meta),
                  "only the mounted release can continue in another language \(marker)")
            let unknown = row("2160p.WEB-DL", release: "watched")
            check(rankReply(receipt([alternate, unknown])) == [unknown] && rankReply(receipt([same, alternate])) == [same],
                  "unknown and mixed inside the release beat confirmed other audio \(marker)")
            let warmed = receipt([alternate])
            check(issue(warmed, alternate, destination: meta, prepared: true), "the prepared decision can be issued")
            var limited = StubPrefs()
            limited.preferredAudioOnly = true
            SourcePreferences.$stub.withValue(limited) {
                check(rankReply(receipt([alternate])).isEmpty && !issue(warmed, alternate, destination: meta, prepared: true)
                      && !issue(request, alternate, destination: meta),
                      "My audio wins even when enabled between selection and issue \(marker)")
            }
        }
        for refused in ["1080p.WEB-DL", "1080p.WEBRip"] {
            check(recover(receipt([candidate, row(refused, release: "watched")])).isEmpty,
                  "a same-release refusal must leave other editions unavailable")
        }
        check(recover(receipt([row("2160p.WEBRip")])).isEmpty, "a lower grade cannot replace the release")
        check(recover(receipt([second, candidate])) == [candidate], "prefer the matching release team within the service")
        check(recover(receipt([row("2160p.WEB-DL", service: "[AD+]")])).isEmpty,
              "never move to another service on the same installation")
        check(recover(receipt([candidate], from: row("2160p.WEB-DL", release: "watched", service: "", episode: 1))).isEmpty,
              "a missing mounted service cannot be treated as a match")
        check(recover(receipt([candidate], audio: "fr")).isEmpty && recover(receipt([candidate], source: base + "/other")).isEmpty,
              "the live selected track and exact installation must match")
        let crop = row("2160p.3840x1740.WEB-DL")
        check(recover(receipt([crop])) == [crop], "permit small padding variance within the measured tier")
        let rejected = [
            ("crop below allowance", row("2160p.3840x1720.WEB-DL")), ("different resolution", row("1080p.WEB-DL")),
            ("contradictory height", row("2160p.1712p.WEB-DL")), ("tiny video", row("2160p.WEB-DL", size: 1024)),
            ("missing file height", row("WEB-DL")), ("unconfirmed service", row("2160p.WEB-DL", service: "")),
            ("mixed service", row("2160p.WEB-DL", service: "[RD+] [AD+]")), ("different title", row("2160p.WEB-DL", title: "Other")),
            ("wrong coordinate", row("2160p.WEB-DL", episode: 3)), ("foreign", row("2160p.WEB-DL.French")), ("VFF", row("2160p.WEB-DL.VFF")),
            ("incompatible dual", row("2160p.WEB-DL.French.Japanese.Dual")),
            ("foreign-only field", row("2160p.WEB-DL.English", extra: ["title": "Audio: French"])),
            ("subtitle claim", row("2160p.WEB-DL.ENG.SUBS")), ("uncached", row("2160p.WEB-DL.uncached")),
            ("current hash", row("2160p.WEB-DL", hash: "1111111111111111")), ("sample", row("2160p.WEB-DL.Sample")),
            ("resolver", row("2160p.WEB-DL", path: "resolve")), ("expired", row("2160p.WEB-DL", query: "?exp=1")),
            ("mixed transport", row("2160p.WEB-DL", extra: ["infoHash": String(repeating: "b", count: 40)]))
        ]
        for (reason, bad) in rejected {
            check(recover(receipt([bad])).isEmpty, "reject fallback for \(reason)")
        }
        let hash = "0123456789abcdef"
        let original = row("2160p.WEB-DL", hash: hash)
        let mirror = row("2160p.WEB-DL", path: "mirror", hash: hash)
        check(recover(receipt([mirror, original])) == [mirror], "verified mirrors count as one file")
        check(recover(receipt([original, row("2160p.WEB-DL", path: "mirror", hash: hash, size: 2_000_000_000)])).isEmpty,
              "a size disagreement defeats a mirror claim")
        check(recover(receipt([original, row("2160p.WEB-DL", path: "mirror")])).isEmpty,
              "a second address without a verified hash is ambiguous")
        check(recover(receipt([original, row("2160p.WEB-DL", query: "?exp=4102444800", hash: hash)])).isEmpty,
              "two simultaneous claims for one media path remain ambiguous")
        let distinct = row("2160p.WEB-DL.HDR", release: "watched")
        let repeated = row("2160p.WEB-DL", release: "watched")
        let conflict = row("2160p.WEB-DL", release: "watched", path: "mirror", size: 3_000_000_001)
        check(recover(receipt([distinct, repeated, conflict])) == [distinct],
              "one disputed file cannot remove an independent candidate")
        check(recover(receipt([row("2160p.WEB-DL", release: "watched", service: "[AD+]")])).isEmpty,
              "same release does not override a service contradiction")
        let other = row("2160p.WEB-DL.HDR", release: "competing")
        check(recover(receipt([original, other])).isEmpty, "distinct releases tied on evidence require a picker")
        var prefs = StubPrefs()
        prefs.preferredAudioOnly = true
        SourcePreferences.$stub.withValue(prefs) {
            check(recover(receipt([same])) == [same], "My audio retains an unlabelled multi-language member of the watched release")
            check(recover(receipt([row("2160p.WEB-DL.French", release: "watched")])).isEmpty,
                  "a positively different language still conflicts with the selected track")
        }
        let pin = SourcePin(installation: PlaybackInstallation.pinToken(for: base, profile: profile),
                            addon: addon, quality: "4K", flavor: "", bingeGroup: "watched")
        SourcePinStore.pin = .init(pin: pin, scope: .entry, profile: profile)
        check(recover(receipt([candidate])).isEmpty, "entry pin cannot be crossed by a release fallback")
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "a pin changed before issue must invalidate the candidate")
        SourcePinStore.pin = nil
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: japanese),
              "a changed language cannot reuse an earlier receipt")
        var filtered = StubPrefs()
        filtered.noFiltersActive = false
        filtered.excludeTerms = ["english"]
        SourcePreferences.$stub.withValue(filtered) {
            check(recover(receipt([candidate, second])) == [second], "rank the still eligible tier under live filters")
            check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
                  "a changed user filter blocks issue")
        }
        check(!request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta,
                                        choice: nil), "a missing active snapshot invalidates the old admission")
        check(recover(request, excluding: candidate).isEmpty &&
              !request.admitsDirectNext(candidate, url: candidate.playableURL!, base: base, meta: meta, choice: choice),
              "a new failed pass clears stale ranking authority")
        let interrupted = receipt([candidate, second])
        _ = recover(interrupted)
        if let retryOrigin = interrupted.viewerRetry(from: origin, choice: choice) {
            let restart = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            check(retryOrigin.watchedURL == current.playableURL && retryOrigin.watchedURL != candidate.playableURL &&
                  restart.restartSelection(retryOrigin, from: origin, rows: navigation, choice: japanese, exhausted: []),
                  "the changed audio choice uses the originally watched file")
            check(restart.directNext?.audio == "ja" && restart.directNext?.current == current &&
                  restart.directNext?.ranked.isEmpty == true && restart.directNext?.issuedFreshResolution == nil,
                  "an explicit restart carries neither the rejected fallback nor a stale permission")
            let same = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            check(same.restartSelection(retryOrigin, from: origin, rows: navigation, choice: choice, exhausted: []) &&
                  same.directNext?.watchedURL == current.playableURL && !same.directNext!.excluded.contains(second.playableURL!),
                  "Retry revalidates the same release even if another release failed to open")
            let bad = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            let renumbered = [navigation[0], .init(id: "next", season: 1, episode: 4)]
            var changedInstallation = choice
            changedInstallation.installation = "retired"
            check(!bad.restartSelection(retryOrigin, from: origin, rows: renumbered, choice: choice, exhausted: []) &&
                  !bad.restartSelection(retryOrigin, from: meta, rows: navigation, choice: choice, exhausted: []) &&
                  !bad.restartSelection(retryOrigin, from: origin, rows: navigation, choice: changedInstallation, exhausted: []) &&
                  !bad.restartSelection(retryOrigin, from: origin, rows: navigation, choice: choice,
                                        exhausted: [], releaseDate: .distantFuture),
                  "Retry refuses an ambiguous, stale, retired, renumbered or future selection")
        } else {
            check(false, "the original mounted row must survive until the viewer's decision")
        }
        let first = receipt([original, mirror])
        _ = recover(first)
        check(first.audioRetry(after: candidate, url: candidate.playableURL, choice: choice) == nil,
              "a rejected row must have belonged to this attempt")
        let token = first.audioRetry(after: original, url: original.playableURL, choice: choice)
        let retry = receipt([mirror, row("2160p.WEB-DL", query: "?exp=4102444800", hash: hash), second])
        retry.directNext = nil
        check(retry.resumeDirectNext(token, choice: choice), "carry the verified original mount through an audio retry")
        check(retry.directNext?.current == current && recover(retry) == [second],
              "skip both the refused URL with a rotated signature and a mirror of the refused file")
        let stale = receipt([original])
        stale.directNext = nil
        check(!stale.resumeDirectNext(token, choice: choice), "a retry receipt can only be used once")
        let next = retry.audioRetry(after: second, url: second.playableURL, choice: choice)
        let third = receipt([original, mirror, second, candidate])
        third.directNext = nil
        check(third.resumeDirectNext(next, choice: choice) && recover(third) == [candidate],
              "a second retry retains the full rejection history")
        check(third.audioRetry(after: candidate, url: candidate.playableURL, choice: choice) == nil,
              "the third refusal stops automatic retries")
        let changed = receipt([candidate])
        _ = recover(changed)
        let changedToken = changed.audioRetry(after: candidate, url: candidate.playableURL, choice: choice)
        let wrongVideo = EpisodeSourceReceipt(videoID: "different", owner: owner)
        check(!wrongVideo.resumeDirectNext(changedToken, choice: choice) && !stale.resumeDirectNext(changedToken, choice: choice),
              "a wrong target consumes the stale retry without granting a later attempt")
        let switched = receipt([candidate])
        _ = recover(switched)
        let prior = switched.audioRetry(after: candidate, url: candidate.playableURL, choice: choice)
        var otherProfile = owner
        otherProfile.isCurrent = false
        check(!EpisodeSourceReceipt(videoID: video.id, owner: otherProfile).resumeDirectNext(prior, choice: choice),
              "a changed profile cannot resume another viewer's verified release")
        let held = row("2160p.WEB-DL.English", release: "watched", hash: hash)
        let prepared = receipt([held])
        prepared.accept([.init(id: base, addon: addon, streams: [held])], videoID: video.id)
        let pending = prepared.audioRetry(after: held, url: held.playableURL, choice: choice)
        check(stale.resumeDirectNext(pending, choice: choice), "a verified prepared source can carry its outgoing mount")
        let sameReload = row("2160p.WEB-DL.English", release: "watched", query: "?exp=4102444800")
        let strict = owner.automaticGroups([.init(id: base, addon: addon, streams: [sameReload])], choice: choice,
            season: 1, episode: 2, directOnly: false, cold: stale, checkingAudioFor: meta.name)
        check(strict.isEmpty, "strict re-selection cannot reopen a rejected link after query rotation")
        let renamed = row("2160p.WEB-DL.English.HDR", release: "watched", path: "other", hash: hash)
        let untouched = row("2160p.WEB-DL.SDR", release: "watched")
        let subfolder = row("2160p.WEB-DL.English", release: "watched", path: "mirror", extra: [
            "behaviorHints": ["filename": "collection/" + held.behaviorHints!.filename!, "bingeGroup": "watched"]])
        check(stale.directNext?.permitsRetry(subfolder) == false, "a changed folder cannot revive the refused media member")
        let strictRetry = owner.automaticGroups([.init(id: base, addon: addon, streams: [renamed, untouched])],
            choice: choice, season: 1, episode: 2, directOnly: false, cold: stale, checkingAudioFor: meta.name)
        check(strictRetry.flatMap(\.streams) == [untouched],
              "a refused hash cannot hide an eligible provisional member on the first strict retry")

    }
}

extension EpisodeContinuationTests {
    private static func exerciseReleaseEvidence(_ check: (Bool, String) -> Void) {
        func row(_ file: String, text: String = "", leaf: String? = nil, size: Int64 = 1_500_000_000,
                 release: String = "watched") -> CoreStream {
            let hints: [String: Any] = ["filename": file, "bingeGroup": release, "videoSize": size]
            let data: [String: Any] = ["url": "https://cdn.example.org/debrid/playback/\(leaf ?? file)",
                                       "name": "2160p", "description": text, "behaviorHints": hints]
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: data))
        }
        let tags = ".2160p.WEB-DL.HEVC-Group.mkv"
        func initialWatch(_ file: String, preferred: [String], allowed: Bool, only: Bool = true, displayed: Bool = false) {
            let item = displayed ? row("", text: file, leaf: "media.mkv") : row(file)
            let groups = [CoreStreamSourceGroup(id: "source", addon: "Provider", streams: [item])]
            var prefs = StubPrefs()
            prefs.noFiltersActive = !only
            prefs.preferredAudioOnly = only
            let direct = SourcePreferences.$stub.withValue(prefs) {
                TrackPreferences.$audioLanguagesOverride.withValue(preferred) { StreamRanking.best(groups) }
            }
            let snapshot = StreamRanking.WorkerPreferences(source: prefs, audioLanguages: preferred, isKids: false)
            let shown = StreamRanking.capturedPresentation(groups, preferences: snapshot, continuity: nil, pin: nil,
                sticky: nil, providerPenalty: nil, debridCachedHashes: [])
            let expected: CoreStream? = allowed ? item : nil
            check(direct == expected && shown.1 == expected && shown.0.flatMap(\.streams) == (allowed ? [item] : []),
                  "Watch and displayed sources agree for \(file) with \(preferred), only=\(only) displayed=\(displayed)")
        }
        let beginning = "Harbour.S01E01.2160p.WEB-DL."
        for (code, name) in [("hu", "Hungarian"), ("uk", "Ukr"), ("da", "Danish"), ("el", "Greek"),
                             ("ro", "Romanian"), ("th", "Thai"), ("ta", "Tamil"), ("cs", "CZ"), ("fr", "French")] {
            let file = beginning + name + ".H.264.Subs.English-FLUX.mkv"
            initialWatch(file, preferred: ["en"], allowed: false)
            initialWatch(file, preferred: [code], allowed: true)
            initialWatch(file, preferred: ["en", code], allowed: true)
            initialWatch(file, preferred: ["en"], allowed: true, only: false)
        }
        for text in ["Hungarian.H.264", "Hungarian.H.264.English.Subs", "Hungarian.H.264.SDH.English"] {
            initialWatch(beginning + text + "-FLUX.mkv", preferred: ["en"], allowed: false)
        }
        for text in ["H.264.Subs.Hungarian", "Hungarian.Subs.H.264", "H.264", "MULTi.Hungarian.H.264",
                     "DUAL.Hungarian.H.264", "Hungarian.English.H.264", "English.H.264.Subs.Hungarian"] {
            initialWatch(beginning + text + "-FLUX.mkv", preferred: ["en"], allowed: true)
        }
        initialWatch("The.Hungarian.Harbour.S01E01" + tags, preferred: ["en"], allowed: true)
        initialWatch(beginning + "Hungarian.H.264-FLUX.mkv", preferred: [], allowed: true)
        initialWatch(beginning + "English.H.264.Subs.Hungarian-FLUX.mkv", preferred: ["hu"], allowed: false)
        initialWatch(beginning + "English.Turkish.H.264-FLUX.mkv", preferred: ["tr"], allowed: true)
        initialWatch(beginning + "Hungarian.H.264.Subs.English-FLUX.mkv", preferred: ["en"], allowed: false, displayed: true)
        initialWatch(beginning + "H.264.Subs.Hungarian-FLUX.mkv", preferred: ["en"], allowed: true, displayed: true)
        for marker in ["Half.Loop.FRENCH", "FRENCH.REPACK", "Half.Loop.FRENCH.REPACK", "The.Greek.Wedding.French"] {
            let file = "Example.S01E02." + marker + ".1080p.WEB-DL.H.264-FLUX.mkv"
            initialWatch(file, preferred: ["en"], allowed: false)
            initialWatch(file, preferred: ["fr"], allowed: true)
            check(StreamRanking.episodeAudioPriority(row(file), desired: "en") == -1 &&
                  StreamRanking.episodeAudioPriority(row(file), desired: "fr") == 1,
                  "the last language token adjoining the height describes audio \(marker)")
        }
        for marker in ["Half.Loop.Subs.French", "Half.Loop.French.Subs", "Half.Loop.French.Commentary",
                       "The.French.Harbour", "Half.Loop.MULTi.French", "Half.Loop.English.French", "Half.Loop.French.DUAL"] {
            let file = "Example.S01E02." + marker + tags
            initialWatch(file, preferred: ["en"], allowed: true)
            check(StreamRanking.episodeAudioPriority(row(file), desired: "en") == 0 &&
                  StreamRanking.permitsPerFileAudio(row(file), language: "en", advertised: false,
                      confirmingSelection: true, watchedMember: true),
                  "a title, mix or caption before the height cannot declare a single foreign track \(marker)")
        }
        func continues(_ previous: String, _ next: String, title: String, text: String = "", leaf: String? = nil) -> Bool {
            StreamRanking.witnessedSeries(row(next + tags, text: text, leaf: leaf), watching: row(previous + tags), title: title)
        }
        for (file, title) in [("1923", "1923"), ("Space.1999", "Space: 1999"), ("The.Flash.2014", "The Flash (2014)"),
                              ("The.Office.US.2005", "The Office"), ("SWAT.2017", "S.W.A.T."), ("La.Casa.de.Papel", "Money Heist")] {
            check(continues(file + ".S01E01", file + ".S01E02", title: title),
                  "both numbered members carry the same title including any release year")
        }
        let old = "Doctor.Who.2005.S01E01", next = "Doctor.Who.2005.S01E02", wrong = "Doctor.Who.1963.S01E02"
        check(!continues(old, wrong, title: "Doctor Who") &&
              !continues(old, next, title: "Doctor Who", text: wrong + tags) &&
              !continues(old, next, title: "Doctor Who", leaf: wrong + tags) &&
              !continues(old, "Doctor.Who.S01E02", title: "Doctor Who", leaf: wrong + tags),
              "a named edition cannot change in the file, independent text or the direct address")
        check(!continues("The.Office.US.S01E01", "The.Office.S01E02", title: "The Office") &&
              !continues("1923.S01E01", "1883.S01E02", title: "1923"),
              "a catalogue alias or a numeric title cannot replace the witnessed name")
        check(!continues(old, next, title: "Doctor Who", text: "Doctor.Who.2005.Other.Show.S01E02" + tags),
              "a date is not a reason to ignore extra title words before the episode")
        for heading in ["WEB-DL - 3.1 GB", "Audio - 5.1", "WEB-DL - 12 GB",
                        "Example Complete Series S01-S05 2160p", "Complete Season 1", "www.site.org - Example S01 2160p",
                        "Example Collection 2008-2013", "Example Serie Completa S01-S05"] {
            check(continues("Example.S01E01", "Example.S01E02", title: "Example", text: heading + "\nExample.S01E02" + tags),
                  "pack headings cannot override a verified numbered member")
        }
        check(continues("Trailer.Park.Boys.S01E01", "Trailer.Park.Boys.S01E02", title: "Trailer Park Boys",
                        text: "Trailer Park Boys S01 2160p WEB-DL\nP2P 3 GB"),
              "a show title and a group credit are distinct from an episode supplement")
        for marker in [".S01E02", ".S01.E02", ".S01_E02", ".S01 E02", ".S01EP02", ".S01E02v2", ".1x02", " - 02"] {
            let prior = "Example" + marker.replacingOccurrences(of: "02", with: "01")
            check(continues(prior, "Example" + marker, title: "Example") &&
                  !continues(prior, "Example" + marker, title: "Example", text: "Other.Show" + marker + tags),
                  "a different show with its own episode marker still contradicts an exact file \(marker)")
        }
        func order(_ rows: [CoreStream], audio: String? = "en") -> [CoreStream] {
            StreamRanking.rankedCandidates([.init(id: "source", addon: "Provider", streams: rows)],
                continuity: nil, binge: "watched", sticky: ("Provider", "watched"), stickyAuthoritative: false,
                preserveChosenRelease: true, desiredAudioLanguage: audio, qualityFloor: 2160,
                keepInstantSource: true, strictEpisode: true)
        }
        let chosen = row("Example.S01E02.DDP5.1" + tags, text: "🇬🇧")
        let blank = row("Example.S01E02.Atmos" + tags)
        let mix = row("Example.S01E02.MULTi" + tags)
        for label in ["🇮🇹", "🇪🇸", "🇷🇺", "Czech", "🇨🇿"] {
            let other = row("Example.S01E02.TrueHD.Atmos" + tags, text: label)
            for middle in [blank, mix] {
                check(order([other, middle, chosen]) == [chosen, middle, other],
                      "heard audio outranks unknown or mixed, then other labels without filtering any")
            }
        }
        let spanish = row("Example.S01E02.DDP5.1" + tags, text: "🇪🇸", leaf: "spanish")
        check(order([chosen, blank, spanish], audio: "es") == [spanish, blank, chosen],
              "the heard language controls ordering for a non-English session")
        let sub = row("Example.S01E02.TrueHD.Atmos" + tags, text: "Subtitles: English")
        check(order([sub, chosen]) == [chosen, sub], "subtitle metadata cannot win an audio preference")
        check(StreamRanking.episodeAudioPriority(chosen, desired: "eng") == 1 &&
              StreamRanking.episodeAudioPriority(spanish, desired: "en") == -1 &&
              StreamRanking.episodeAudioPriority(mix, desired: "en") == 0 &&
              StreamRanking.episodeAudioPriority(sub, desired: "en") == 0 &&
              StreamRanking.episodeAudioPriority(chosen, desired: "und") == 0,
              "duplicate selection can use the same language evidence without inventing a desired track")
        for line in ["🇪🇸 Subtitles", "Czech Subs", "Subs: 🇮🇹"] {
            check(StreamRanking.episodeAudioPriority(row("Example.S01E02" + tags, text: line), desired: "en") == 0,
                  "caption-only tags cannot demote a file with unknown sound")
        }
        for (code, token) in [("hu", "HUN"), ("uk", "UKR"), ("da", "DAN"), ("el", "ELL"), ("el", "GRE"),
                              ("ro", "RON"), ("ro", "RUM"), ("th", "THA"), ("ta", "TAM"), ("cs", "CZ")] {
            let labelled = row("Example.S01E02." + token + tags)
            check(StreamRanking.episodeAudioPriority(labelled, desired: code) == 1 &&
                  StreamRanking.episodeAudioPriority(labelled, desired: "en") == -1,
                  "a standalone \(token) audio tag before the height identifies the audio")
        }
        for (code, name) in [("nl", "Dutch"), ("pl", "Polish"), ("tr", "Turkish"), ("sv", "Swedish"),
                             ("no", "Norwegian"), ("fi", "Finnish"), ("he", "Hebrew"), ("vi", "Vietnamese"),
                             ("id", "Indonesian"), ("hr", "Croatian"), ("sr", "Serbian"), ("bg", "Bulgarian"),
                             ("sk", "Slovak"), ("is", "Icelandic"), ("te", "Telugu"), ("ml", "Malayalam"),
                             ("kn", "Kannada"), ("bn", "Bengali"), ("nl", "Flemish"), ("fr", "VF2")] {
            let before = "Example.S01E02." + name + tags
            let after = "Example.S01E02.2160p." + name + ".WEB-DL.HEVC-Group.mkv"
            for file in [before, after] {
                let tagged = row(file)
                check(StreamRanking.episodeAudioPriority(tagged, desired: code) == 1 &&
                      StreamRanking.episodeAudioPriority(tagged, desired: "en") == -1,
                      "the written language in the release is evidence \(file)")
                check(order([tagged, blank]) == [blank, tagged] && order([tagged]) == [tagged] &&
                      order([blank, tagged], audio: code) == [tagged, blank],
                      "prefer the heard language, keep the only matching copy \(file)")
            }
            initialWatch(before, preferred: ["en"], allowed: false)
            initialWatch(before, preferred: [code], allowed: true)
            for neutral in ["The.\(name).Show.S01E02", "Example.S01E02.The.\(name).Wedding",
                            "Example.S01E02.Subs.\(name)", "Example.S01E02.\(name).Subs",
                            "Example.S01E02.MULTi.\(name)", "Example.S01E02.English.\(name)"] {
                check(StreamRanking.episodeAudioPriority(row(neutral + tags), desired: "en") == 0,
                      "preserve titles, captions and multi-language copies \(neutral)")
            }
            let item = row(before)
            let text = StreamRanking.EpisodeAudioText(item, series: "Example", episode: name)
            check(StreamRanking.episodeAudioPriority(item, desired: "en", text: text) == 0,
                  "do not treat a known episode title as audio \(name)")
        }
        // DL by itself after GERMAN marks a dual track release. In WEB-DL it describes the source.
        for tag in ["GERMAN.DL", "GERMAN.WEB-DL", "GERMAN.DL2", "GERMAN"] {
            let file = "Example.S01E02." + tag + tags
            let dual = tag == "GERMAN.DL"
            check(StreamRanking.episodeAudioPriority(row(file), desired: "en") == (dual ? 0 : -1),
                  "German release convention \(tag)")
            initialWatch(file, preferred: ["en"], allowed: dual)
            initialWatch(file, preferred: ["de"], allowed: true)
        }
        let dualFile = "Example.S01E02.2160p.GERMAN.DL.WEB-DL.HEVC-Group.mkv"
        check(StreamRanking.episodeAudioPriority(row(dualFile), desired: "en") == 0,
              "dual track label after the height")
        check(StreamRanking.episodeAudioPriority(row(dualFile, text: "Audio: German"), desired: "en") == -1,
              "an explicit track list still wins")
        for title in ["Going.Dutch", "Double.Dutch", "Good.Dutch", "My.Pol", "My.Tur", "Swe", "Heb", "Pol", "Bul", "Tur"] {
            let file = "Example.S01E02." + title + tags
            check(StreamRanking.episodeAudioPriority(row(file), desired: "en") == 0,
                  "an uncorroborated episode name is not a language claim \(title)")
        }
        for code in ["SWE", "HEB", "POL", "BUL", "TUR"] {
            for file in ["Example.S01E02.1080p." + code + ".WEB-DL.HEVC-Crew.mkv",
                         "Example.S01E02.Audio." + code + tags] {
                check(StreamRanking.episodeAudioPriority(row(file), desired: "en") == -1,
                      "keep ISO codes with a technical marker \(file)")
            }
        }
        for credit in ["Dutch", "Polish", "Turkish"] {
            for prefix in [true, false] {
                func named(_ episode: Int, _ team: String) -> String {
                    let base = "Example.S01E0\(episode).2160p.WEB-DL.HEVC"
                    return prefix ? "[\(team)] \(base).mkv" : "\(base)-\(team).mkv"
                }
                let old = named(1, credit), same = named(2, credit), other = named(2, "FLUX")
                let watchedTeam = StreamRanking.episodeFile(row(old)).teamKey
                for rows in [[other, same], [same, other]] {
                    check(watchedTeam != nil && rows.filter { StreamRanking.episodeFile(row($0)).teamKey == watchedTeam } == [same],
                          "a language-shaped credit stays distinct from other teams \(old)")
                }
                if !prefix {
                    let a = StreamRanking.perFileTags(old.lowercased(), audioOnly: true)
                    let b = StreamRanking.perFileTags(other.lowercased(), audioOnly: true)
                    check(a != b, "fallback endings preserve team identity \(old)")
                }
            }
        }
        for credit in ["Dutch", "TUR", "Flemish", "POL", "Swe", "HEB", "Kannada", "Turkish"] {
            for video in ["H.264", "HEVC", "x265", "AV1"] {
                let release = "Example.S01E02.1080p.WEB-DL." + video + "-" + credit + ".mkv"
                let item = row(release)
                check(StreamRanking.episodeAudioPriority(item, desired: "en") == 0 &&
                      StreamRanking.permitsPerFileAudio(item, language: "en", advertised: false,
                          confirmingSelection: true, watchedMember: true),
                      "a team credit alone cannot change the audio decision \(release)")
                initialWatch(release, preferred: ["en"], allowed: true)
            }
        }
        let taggedCredit = "Example.S01E02.DUTCH.1080p.WEB-DL.HEVC-Polish.mkv"
        check(StreamRanking.episodeAudioPriority(row(taggedCredit), desired: "nl") == 1 &&
              StreamRanking.episodeAudioPriority(row(taggedCredit), desired: "pl") == -1,
              "keep a written dub even when a different language appears as the team")
        initialWatch(taggedCredit, preferred: ["en"], allowed: false)
        initialWatch(taggedCredit, preferred: ["nl"], allowed: true, displayed: true)
        check(StreamRanking.episodeAudioPriority(row("Example.S01E02.1080p.WEB-DL.H.264-Dutch.mkv",
                  text: "Audio: Turkish"), desired: "tr") == 1, "audio track metadata still wins over team names")
        for caption in ["VOSTFR", "NORDiC"] {
            let item = row("Example.S01E02." + caption + tags)
            check(StreamRanking.episodeAudioPriority(item, desired: "fr") == 0 &&
                  StreamRanking.episodeAudioPriority(item, desired: "en") == 0,
                  "a subtitle or region alone is not a spoken language \(caption)")
        }
        for name in ["The.Danish.Girl.S01E02", "Example.S01E02.The.Greek.Wedding", "Thai.Street.Food.S01E02"] {
            let episode = row(name + tags)
            check(StreamRanking.episodeAudioPriority(episode, desired: "en") == 0 &&
                  StreamRanking.permitsPerFileAudio(episode, language: "en", advertised: false,
                      confirmingSelection: true, watchedMember: true),
                  "language words inside titles do not declare audio \(name)")
        }
        for tag in ["Behind.the.Scenes", "Recap", "Promo", "Deleted.Scenes", "Teaser", "Featurette", "Preview"] {
            let extra = row("Example.S01E02." + tag + ".TrueHD.Atmos" + tags, size: 90_000_000)
            check(order([extra, blank]) == [blank, extra] && order([extra]) == [extra],
                  "a small supplemental clip yields to the full episode but remains eligible on its own")
        }
        let another = row("Example.S01E02.TrueHD" + tags, text: "🇬🇧", release: "different")
        check(order([another, blank]).first == blank, "a language annotation cannot replace the watched release")
    }

    private static func exerciseNextFileEvidence(_ check: (Bool, String) -> Void) {
        func row(_ file: String, release: String? = "watched", size: Int64? = 1_500_000_000,
                 path: String? = "media", query: String = "", name: String? = "1080p", description: String? = nil,
                 extra: [String: Any] = [:]) -> CoreStream {
            var hints: [String: Any] = ["filename": file]
            hints["bingeGroup"] = release
            hints["videoSize"] = size
            var data: [String: Any] = ["behaviorHints": hints]
            if let path { data["url"] = "https://cdn.example.org/\(path)/\(file)\(query)" }
            if let name { data["name"] = "[RD+] " + name }
            if let description { data["description"] = description }
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(extra) { _, value in value }))
        }

        // A title on a later line must be removed before its language word is
        // interpreted. Both line endings are seen in provider descriptions.
        for newline in ["\n", "\r\n"] {
            let item = row("The.Office.S02E02.1080p.WEB-DL.HEVC-NTb.mkv",
                description: "WEB-DL 1080p\(newline)Japanese Steakhouse\(newline)2.1 GB")
            let text = StreamRanking.EpisodeAudioText(item, series: "The Office", episode: "Japanese Steakhouse")
            check(StreamRanking.episodeAudioPriority(item, desired: "en", text: text) == 0,
                  "later-line episode title is neutral for \(newline == "\n" ? "LF" : "CRLF")")
        }

        // Ranking must demote a named extra, including one after the height,
        // when a full same-release episode is available.
        func ranked(_ rows: [CoreStream]) -> [CoreStream] {
            StreamRanking.rankedCandidates([.init(id: "clips", addon: "Provider", streams: rows)],
                continuity: nil, binge: "watched", sticky: ("Provider", "watched"),
                stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: "en",
                qualityFloor: 1080, keepInstantSource: true, strictEpisode: true)
        }
        for label in ["Inside.the.Episode.1080p", "1080p.After.The.Episode", "REPACK.About.The.Episode.1080p"] {
            let full = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv")
            let clip = row("Example.S01E02.\(label).WEB-DL.HEVC-NTb.mkv", size: 120_000_000)
            check(ranked([clip, full]).first == full, "\(label) clip loses to the full episode")
        }

        let base = "https://provider.example.org/configuration", addon = "Provider"
        let profile = UUID().uuidString
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        func choice(_ current: CoreStream, release: String?, heard: String? = "en") -> SeriesSourceSticky.Snapshot {
            let file = StreamRanking.episodeFile(current)
            return .init(seriesKey: "series", profile: profile, addon: addon, bingeGroup: release,
                audioLanguage: heard, resolution: 1080, watchedClass: .instant,
                installation: PlaybackInstallation.token(for: base, profile: profile), measuredResolution: 1080,
                displayedHeight: 1080, sourceGrade: file.grade?.rawValue, releaseTeamKey: file.teamKey)
        }
        let origin = PlaybackMeta(libraryId: "series", videoId: "first", type: "series", name: "Example",
                                  poster: nil, season: 1, episode: 1)
        let navigation = [AppleManualEpisodeNavigationCandidate(id: "first", season: 1, episode: 1),
                          AppleManualEpisodeNavigationCandidate(id: "next", season: 1, episode: 2)]
        func receipt(_ current: CoreStream, _ rows: [CoreStream]) -> EpisodeSourceReceipt {
            let r = EpisodeSourceReceipt(videoID: "next", owner: owner)
            r.expectDirectNext(from: origin, route: .init(after: 0, rows: navigation), rows: navigation,
                current: current, url: current.playableURL, exhausted: [], audio: "en")
            r.acceptWatched(.init(id: base, addon: addon, streams: rows), seriesID: "series",
                provider: .init(source: .init(base: base, name: addon), videoID: "next", streamID: "next",
                                metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
            return r
        }

        // A provider uploader tail must not make the full episode look
        // like a different credit from its Recap/Interview sibling.
        let fixedCurrent = row("Example.S01E01.1080p.WEB-DL.HEVC-NTb.mkv")
        let clip = row("Example.S01E02.Recap.1080p.WEB-DL.HEVC-NTb.mkv", size: nil)
        let fullWithUploader = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb-postbot.mkv", size: nil)
        let fixedPick = owner.automaticGroups([.init(id: base, addon: addon, streams: [clip, fullWithUploader])],
            choice: choice(fixedCurrent, release: "watched"), season: 1, episode: 2, directOnly: true,
            watching: fixedCurrent, checkingAudioFor: "Example").flatMap(\.streams)
        check(fixedPick == [fullWithUploader], "uploader tail keeps the full episode over Recap")
        let clipNoLink = row("Example.S01E02.Recap.1080p.WEB-DL.HEVC-NTb.mkv", size: nil, path: nil,
                             extra: ["infoHash": String(repeating: "b", count: 40)])
        let noLinkPick = owner.automaticGroups([.init(id: base, addon: addon, streams: [clipNoLink, fullWithUploader])],
            choice: choice(fixedCurrent, release: "watched"), season: 1, episode: 2,
            cachedHashes: [String(repeating: "b", count: 40)], directOnly: false, watching: fixedCurrent,
            checkingAudioFor: "Example").flatMap(\.streams)
        check(noLinkPick == [fullWithUploader], "cached no-link clip yields to the full episode")

        // One team often posts an episode with and without HDR. The kind being watched comes first and the other copy
        // stays behind it, but the picture never costs the heard language.
        for (watched, other) in [("", "HDR."), ("HDR.", ""), ("", "DV.HDR."), ("HDR.", "DV.HDR."), ("DV.HDR.", "HDR."), ("HLG.", "")] {
            for release in ["watched", nil, "comet|torbox|"] {
                func file(_ episode: Int, _ kind: String, _ language: String = "") -> CoreStream {
                    let own = release.map { $0.hasSuffix("|") ? $0 + String(repeating: kind == watched ? "1" : "2", count: 39) + "\(episode)" : $0 }
                    return row("Example.S01E0\(episode).\(language)2160p.WEB-DL.DDP5.1.\(kind)H.265-NTb.mkv", release: own,
                               size: kind.isEmpty ? 5_000_000_000 : 7_400_000_000)
                }
                func order(_ language: String, _ rows: [CoreStream]) -> [CoreStream] {
                    let current = file(1, watched, language)
                    func rank(_ groups: [CoreStreamSourceGroup]) -> [CoreStream] {
                        StreamRanking.rankedCandidates(groups, continuity: StreamRanking.signature(current), binge: current.behaviorHints?.bingeGroup,
                            sticky: (addon, current.behaviorHints?.bingeGroup), stickyAuthoritative: false, preserveChosenRelease: true,
                            desiredAudioLanguage: "en", qualityFloor: 1080, keepInstantSource: true, strictEpisode: true)
                    }
                    let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
                    let cold = receipt(current, rows), pick = choice(current, release: current.behaviorHints?.bingeGroup)
                    let found = rank(owner.automaticGroups([.init(id: base, addon: addon, streams: rows)], choice: pick, season: 1,
                        episode: 2, directOnly: false, cold: cold, watching: current, checkingAudioFor: "Example"))
                    return found.isEmpty ? cold.recoverDirectNext(video, choice: pick, rank: rank)?.candidates ?? [] : found
                }
                let same = file(2, watched), changed = file(2, other), name = "[\(release ?? "no group")] \(watched)"
                check(order("", [same, changed]) == [same, changed] && order("", [changed, same]) == [same, changed],
                      "\(name) goes on beside \(other) and keeps it as a second try")
                check(order("", [changed]) == [changed], "\(name) plays \(other) when it is the only copy")
                let heard = file(2, other, "ENGLISH.")
                check(order("ENGLISH.", [file(2, watched, "GERMAN."), heard]).first == heard, "\(name) never costs the heard language")
            }
        }

        // A non-playable notice must not turn on per-file proof. The same
        // exact row is otherwise prepared by the instant preload.
        let currentGroup = "comet|torbox|" + String(repeating: "1", count: 40)
        let nextGroup = "comet|torbox|" + String(repeating: "2", count: 40)
        let perFileCurrent = row("Example.S01E01.1080p.WEB-DL.HEVC-NTb.mkv", release: currentGroup)
        let perFileNext = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: currentGroup)
        let notice = row("Stream.statistics.txt", release: nil, size: nil, path: nil,
                         name: "Stream statistics", extra: ["externalUrl": "https://provider.example.org/reasons"])
        let prepared = owner.automaticGroups([.init(id: base, addon: addon, streams: [perFileNext, notice])],
            choice: choice(perFileCurrent, release: currentGroup), season: 1, episode: 2, directOnly: true,
            watching: perFileCurrent, preparingFrom: origin, checkingAudioFor: "Example").flatMap(\.streams)
        check(prepared == [perFileNext], "notice row does not disable a per-file preload")

        // A group-less German/REPACK copy must not beat the same-team
        // English file carrying the watched per-file group.
        let right = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup)
        let wrongCopy = row("Example.S01E02.GERMAN.2160p.REPACK.WEB-DL.HEVC-NTb.mkv", release: nil)
        let cold = receipt(perFileCurrent, [right, wrongCopy])
        let selected = owner.automaticGroups(cold.groups ?? [], choice: choice(perFileCurrent, release: currentGroup),
            season: 1, episode: 2, directOnly: false, cold: cold, watching: perFileCurrent,
            checkingAudioFor: "Example").flatMap(\.streams)
        let video = CoreVideo(id: "next", title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        let recovered = cold.recoverDirectNext(video, choice: choice(perFileCurrent, release: currentGroup),
                                               rank: { $0.flatMap(\.streams) })?.candidates
        check(selected.isEmpty && recovered == [right], "per-file group keeps the verified English copy")

        let backup = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nil, path: "other")
        let high = row("Example.S01E02.2160p.WEB-DL.HEVC-NTb.mkv", release: nextGroup, name: "2160p")
        let meta = PlaybackMeta(libraryId: "series", videoId: "next", type: "series", name: "Example",
                                poster: nil, season: 1, episode: 2)
        let chosen = choice(perFileCurrent, release: currentGroup)
        // Torrentio may assign a new group per video file. Only a direct, persistent
        // member from the same provider, series and edition can be prepared early.
        func rotating(_ rows: [CoreStream], origin meta: PlaybackMeta? = origin,
                      installation: String = base, allow: (CoreStream) -> Bool = { _ in true }) -> [CoreStream] {
            owner.automaticGroups([.init(id: installation, addon: addon, streams: rows)],
                choice: chosen, season: 1, episode: 2, directOnly: true,
                watching: perFileCurrent, preparingFrom: meta, checkingAudioFor: "Example",
                allowing: allow).flatMap(\.streams)
        }
        let secondName = "Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv"
        let replacement = row(secondName, release: nextGroup, path: "next")
        let rival = row("Example.S01E02.1080p.WEB-DL.HEVC-OTHER.mkv", release: nextGroup)
        let competing = row("Example.S01E03.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup, extra: ["url": replacement.url!])
        check(rotating([rival, replacement]) == [replacement] && rotating([replacement, rival]) == [replacement],
              "the same team's numbered direct file is ready before the episode ends")
        check(rotating([replacement, notice]) == [replacement] && rotating([replacement, perFileNext]) == [perFileNext],
              "a notice does not defeat early preparation and an existing same-group offer still wins")
        check(rotating([replacement], origin: nil).isEmpty && rotating([replacement], installation: base + "/other").isEmpty &&
              rotating([replacement], allow: { _ in false }).isEmpty,
              "a missing origin, other installation or applied exclusion prevents early preparation")
        check(rotating([competing, replacement], allow: { $0 == replacement }).isEmpty &&
              rotating([replacement, competing]).isEmpty,
              "a hidden conflicting file cannot authorize an early open on the same URL")
        let mismatches = [
            rival, competing, row(secondName, release: String(nextGroup.dropLast())),
            row(secondName, release: "other|" + String(repeating: "2", count: 40)),
            row(secondName, release: nextGroup, path: "proxy"), row(secondName, release: nextGroup, path: "resolve"),
            row(secondName, release: nextGroup, path: "api/v1/debrid/playback"),
            row(secondName, release: nextGroup, query: "?token=once"), row(secondName, release: nextGroup, query: "?e=1"),
            row("Other.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup),
            row("Example.S01E02.720p.WEB-DL.HEVC-NTb.mkv", release: nextGroup)
        ]
        let held = owner.watchedRelease(chosen, episodeTitle: nil)!
        func retains(_ next: CoreStream) -> Bool {
            held.admitsRetainedMember(next, url: next.playableURL!, base: base, watching: perFileCurrent,
                                      season: 1, episode: 2, title: "Example")
        }
        for (n, wrong) in mismatches.enumerated() {
            check(rotating([wrong]).isEmpty && !retains(wrong), "rotating group is not enough for early admission \(n)")
        }
        // Preparation must prefer the same spelling as a fresh lookup even if
        // the first result has the same team, episode and technical labels.
        for title in ["Example.2019", "The.Example"] {
            let other = row("\(title).S01E02.1080p.WEB-DL.HEVC-NTb.mkv",
                            release: "comet|torbox|" + String(repeating: "3", count: 40))
            check(rotating([other, replacement]) == [replacement], "prefer the original title over \(title) on preload")
        }
        func retained(_ item: CoreStream, watching active: CoreStream, title: String?, heard: String?, manual: Bool) -> Bool {
            let snapshot = choice(active, release: currentGroup, heard: heard)
            let ticket = EpisodeSourceReceipt(videoID: "next", owner: owner)
            if manual {
                ticket.expectSelectedEpisode(from: origin, rows: navigation, current: active, url: active.playableURL,
                                             exhausted: [], choice: snapshot, episodeTitle: title)
            } else {
                ticket.expectDirectNext(from: origin, route: .init(after: 0, rows: navigation), rows: navigation,
                                        current: active, url: active.playableURL, exhausted: [],
                                        audio: snapshot.audioLanguage, episodeTitle: title)
            }
            return ticket.admitsMemberForPlayback(item, url: item.playableURL!, base: base, meta: meta,
                                                   choice: snapshot, resolved: false, prepared: true)
        }
        for manual in [false, true] {
            let named = row("Example.S01E02.Behind.the.Scenes.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup, size: 700_000_000)
            for (scope, trusted) in [(["seriesId": "series"], true), (["seriesId": "foreign"], false),
                                     (["seriesId": "series", "parentId": "another"], false)] {
                var fields: [String: Any] = ["id": "next", "season": 1, "episode": 2, "title": "Behind the Scenes"]
                fields.merge(scope) { _, value in value }
                let scoped = try! JSONDecoder().decode(CoreVideo.self, from: JSONSerialization.data(withJSONObject: fields))
                let title = scoped.episodeSourceTitle(for: "series")
                check((title != nil) == trusted && retained(named, watching: perFileCurrent, title: title, heard: "en", manual: manual) == trusted,
                      "a title from another or contradictory series cannot authorize a clip, manual=\(manual)")
            }
            check(retained(named, watching: perFileCurrent, title: "Behind the Scenes", heard: "en", manual: manual)
                  && !retained(named, watching: perFileCurrent, title: "Another Episode", heard: "en", manual: manual),
                  "only the target's own title can explain an apparent extra, manual=\(manual)")
            check(retained(replacement, watching: perFileCurrent, title: nil, heard: nil, manual: manual),
                  "an untagged watched release stays eligible, manual=\(manual)")
            let first = row("Example.S01E01.FRENCH.1080p.WEB-DL.HEVC-NTb.mkv", release: currentGroup)
            let next = row("Example.S01E02.FRENCH.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup)
            var prefs = StubPrefs()
            prefs.noFiltersActive = false
            prefs.preferredAudioOnly = true
            SourcePreferences.$stub.withValue(prefs) {
                TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                    let fresh = row("Example.S01E02.FRENCH.1080p.WEB-DL.HEVC-NTb.mkv", release: nil)
                    for language in ["fr", nil] as [String?] {
                        let active = choice(first, release: currentGroup, heard: language)
                        let r = EpisodeSourceReceipt(videoID: "next", owner: owner)
                        if manual {
                            r.expectSelectedEpisode(from: origin, rows: navigation, current: first, url: first.playableURL,
                                                     exhausted: [], choice: active)
                        } else {
                            r.expectDirectNext(from: origin, route: .init(after: 0, rows: navigation), rows: navigation,
                                               current: first, url: first.playableURL, exhausted: [], audio: active.audioLanguage)
                        }
                        r.acceptWatched(.init(id: base, addon: addon, streams: [fresh]), seriesID: "series",
                            provider: .init(source: .init(base: base, name: addon), videoID: "next", streamID: "next",
                                            metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
                        check(r.admitsMemberForPlayback(fresh, url: fresh.playableURL!, base: base, meta: meta, choice: active,
                              resolved: false, prepared: false) == (language != nil),
                              "a fresh ungrouped file uses only the confirmed language, manual=\(manual) known=\(language != nil)")
                    }
                    check(retained(next, watching: first, title: nil, heard: "fr", manual: manual)
                          && !retained(next, watching: first, title: nil, heard: nil, manual: manual)
                          && !StreamRanking.passesUserFilters(next),
                          "the heard language is local to this release and this admission, manual=\(manual)")
                }
            }
        }
        let warmed = EpisodeSourceReceipt(videoID: "next", owner: owner)
        warmed.expectDirectNext(from: origin, route: .init(after: 0, rows: navigation), rows: navigation,
            current: perFileCurrent, url: perFileCurrent.playableURL, exhausted: [], audio: "en")
        func openPrepared(_ r: EpisodeSourceReceipt) -> Bool {
            r.admitsMemberForPlayback(replacement, url: replacement.playableURL!, base: base, meta: meta,
                                      choice: chosen, resolved: false, prepared: true)
        }
        check(retains(replacement) && openPrepared(warmed) && !openPrepared(warmed),
              "the live player rechecks and consumes a prepared per-file successor only once")
        check(!openPrepared(receipt(perFileCurrent, [replacement, competing])) &&
              !openPrepared(EpisodeSourceReceipt(videoID: "next", owner: owner)),
              "a stale inventory or a new player cannot claim a prepared per-file handoff")

        let rejected = row("Example.S01E02.German.1080p.WEB-DL.HEVC-NTb.mkv", release: nil, path: "blocked")
        for (otherInputs, rows) in [(false, [high, backup]), (true, [high, backup]), (true, [high, backup, rejected])] {
            let r = receipt(perFileCurrent, rows)
            var groups = r.groups ?? []
            if otherInputs { groups.append(.init(id: base + "/other", addon: "Other", streams: [notice])) }
            let selected = owner.automaticGroups(groups, choice: chosen, season: 1, episode: 2,
                cachedHashes: otherInputs ? [String(repeating: "b", count: 40)] : [], directOnly: false, cold: r,
                watching: perFileCurrent, checkingAudioFor: "Example", allowing: { $0 == backup }).flatMap(\.streams)
            check(selected == [backup], "a filtered file does not suppress the ungrouped episode")
            func issue() -> Bool {
                r.admitsMemberForPlayback(backup, url: backup.playableURL!, base: base, meta: meta, choice: chosen,
                                         resolved: false, prepared: false)
            }
            check(issue() && !issue(), "the ungrouped file can be opened once after the grouped file was rejected")
        }
        // The filter cannot erase a conflicting claim on the very same delivery address.
        let contradiction = row("Example.S01E03.1080p.WEB-DL.HEVC-NTb.mkv", release: nil,
                                extra: ["url": backup.url!])
        let conflicted = receipt(perFileCurrent, [high, backup, contradiction])
        let offered = owner.automaticGroups(conflicted.groups ?? [], choice: chosen, season: 1, episode: 2,
            directOnly: false, cold: conflicted, checkingAudioFor: "Example", allowing: { $0 == backup })
        check(offered.isEmpty && !conflicted.admitsMemberForPlayback(backup, url: backup.playableURL!, base: base,
            meta: meta, choice: chosen, resolved: false, prepared: false),
            "hiding a conflicting episode cannot authorize the same address")
        var limited = StubPrefs()
        limited.noFiltersActive = false
        limited.maxResolution = 1080
        SourcePreferences.$stub.withValue(limited) {
            let r = receipt(perFileCurrent, [high, backup])
            let selected = owner.automaticGroups(r.groups ?? [], choice: chosen, season: 1, episode: 2,
                directOnly: false, cold: r, checkingAudioFor: "Example")
            check(selected.flatMap(\.streams) == [backup] && r.admitsMemberForPlayback(backup, url: backup.playableURL!,
                base: base, meta: meta, choice: chosen, resolved: false, prepared: false),
                "a resolution cap leaves the in-range episode available")
        }
        let named = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nextGroup,
                        description: "1080p WEB-DL\nJapanese Steakhouse")
        let episodeTitle = "Japanese Steakhouse"
        let namedReceipt = receipt(perFileCurrent, [named, wrongCopy])
        let advertised = owner.automaticGroups(namedReceipt.groups ?? [], choice: chosen,
            season: 1, episode: 2, episodeTitle: episodeTitle, directOnly: false, cold: namedReceipt,
            checkingAudioFor: "Example")
        check(advertised.isEmpty && namedReceipt.recoverDirectNext(video, choice: chosen,
            rank: { $0.flatMap(\.streams) })?.candidates == [named],
            "a title on a separate line does not make the watched language foreign")

        // Hiding torrent rows and expiry of the previous link do not change the target file.
        let noGroupCurrent = row("Example.S01E01.1080p.WEB-DL.HEVC-NTb.mkv", release: nil)
        let direct = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nil)
        let torrent = row("Example.S01E02.1080p.WEB-DL.HEVC-NTb.mkv", release: nil, path: nil,
                          extra: ["infoHash": String(repeating: "a", count: 40)])
        PlaybackSettings.$directLinksOnly.withValue(true) {
            let directReceipt = receipt(noGroupCurrent, [direct, torrent])
            let displayed = EpisodeSourceCollection.displayGroups(directReceipt.groups ?? [])
            check(displayed.flatMap(\.streams) == [direct], "the direct-only reply is the displayed subset")
            let directPick = owner.automaticGroups(displayed, choice: choice(noGroupCurrent, release: nil),
                season: 1, episode: 2, directOnly: false, cold: directReceipt, watching: noGroupCurrent,
                checkingAudioFor: "Example").flatMap(\.streams)
            check(directPick == [direct], "direct-only projection keeps the playable row beside a torrent")
        }

        let expiredCurrent = row("Example.S01E01.1080p.WEB-DL.HEVC-NTb.mkv", release: nil,
                                 query: "?exp=1")
        let renewedReceipt = receipt(expiredCurrent, [direct])
        let renewedPick = owner.automaticGroups(renewedReceipt.groups ?? [], choice: choice(expiredCurrent, release: nil),
            season: 1, episode: 2, directOnly: false, cold: renewedReceipt, watching: expiredCurrent,
            checkingAudioFor: "Example").flatMap(\.streams)
        check(renewedPick == [direct], "expired outgoing URL does not block next-file proof")
    }

    /// Aggregate replies only. No provider payload, delivery address or title was retained.
    private static func exerciseMissingAudio(_ check: (Bool, String) -> Void) {
        let profile = UUID().uuidString, addon = "Provider", base = "https://provider.example.org/config"
        let owner = EpisodeSourceOwner(installed: [(base, addon)])
        let token = PlaybackInstallation.token(for: base, profile: profile)
        let origin = PlaybackMeta(libraryId: "series", videoId: "first", type: "series", name: "Example",
                                  poster: nil, season: 1, episode: 1)
        let meta = PlaybackMeta(libraryId: origin.libraryId, videoId: "second", type: "series", name: origin.name,
                                poster: nil, season: 1, episode: 2)
        let route = [AppleManualEpisodeNavigationCandidate(id: origin.videoId, season: 1, episode: 1),
                     AppleManualEpisodeNavigationCandidate(id: meta.videoId, season: 1, episode: 2)]
        let video = CoreVideo(id: meta.videoId, title: nil, released: nil, overview: nil, thumbnail: nil, season: 1, episode: 2)
        func snapshot(_ language: String?) -> SeriesSourceSticky.Snapshot {
            .init(seriesKey: meta.libraryId, profile: profile, addon: addon, bingeGroup: "kept",
                  audioLanguage: language, resolution: 2160, watchedClass: .instant, installation: token,
                  measuredResolution: 2160, displayedHeight: 1744, sourceGrade: "webDL")
        }
        func row(_ tags: String = "", episode: Int = 2, release: String = "kept",
                 host: String = "next.example.org", filename: Bool = true, series: String = "Example",
                 link: String? = nil, fields: [String: Any] = [:]) -> CoreStream {
            let suffix = tags.isEmpty ? "" : "." + tags
            let name = "\(series).S01E0\(episode)\(suffix).mkv"
            var hints = ["bingeGroup": release]
            if filename { hints["filename"] = name }
            let data: [String: Any] = ["url": link ?? "https://\(host)/media/\(name)", "behaviorHints": hints]
            return try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject:
                data.merging(fields) { _, new in new }))
        }
        let playing = row("2160p.WEB-DL", episode: 1, host: "initial.example.org")
        func receipt(_ response: [CoreStream], audio: String?, mounted: CoreStream = playing,
                     source: String = base) -> EpisodeSourceReceipt {
            let r = EpisodeSourceReceipt(videoID: video.id, owner: owner)
            r.expectDirectNext(from: origin, route: .init(after: 0, rows: route), rows: route,
                current: mounted, url: mounted.playableURL, exhausted: [], audio: audio)
            r.acceptWatched(.init(id: source, addon: addon, streams: response), seriesID: meta.libraryId,
                provider: .init(source: .init(base: source, name: addon), videoID: video.id, streamID: video.id,
                                metadataID: nil, matchesWatchedInstallation: true), deadline: .infinity)
            return r
        }
        func rank(_ groups: [CoreStreamSourceGroup], _ choice: SeriesSourceSticky.Snapshot) -> [CoreStream] {
            StreamRanking.rankedCandidates(groups, continuity: nil, binge: choice.bingeGroup, sticky: choice.source,
                stickyAuthoritative: false, preserveChosenRelease: true, desiredAudioLanguage: choice.audioLanguage,
                qualityFloor: choice.resolution, keepInstantSource: true, strictEpisode: true)
        }
        func offered(_ r: EpisodeSourceReceipt, _ choice: SeriesSourceSticky.Snapshot, prepared: Bool,
                     mounted: CoreStream? = playing) -> [CoreStream] {
            let result = owner.automaticGroups(r.groups ?? [], choice: choice, season: 1, episode: 2,
                directOnly: prepared, cold: prepared ? nil : r, watching: mounted, checkingAudioFor: meta.name)
            return rank(result, choice)
        }
        let untagged = row("2160p.WEB-DL")
        for audio: String? in [nil, "", "und", "unknown", "mul", "en"] {
            let choice = snapshot(audio)
            let proof = owner.watchedRelease(choice)
            let r = receipt([untagged], audio: audio)
            check(proof?.language == (audio == "en" ? "en" : "und") &&
                  proof?.confirmedLanguage == (audio == "en" ? "en" : nil), "the active witnessed release may lack audio metadata")
            check(r.directNext?.audio == (audio == "en" ? "en" : "und"), "arm a real immediate successor without inventing a language")
            check(proof?.admitsPrepared(untagged, url: untagged.playableURL!, base: base) == true,
                  "prepared issue does not require a previous language tag")
            for prepared in [true, false] {
                check(offered(r, choice, prepared: prepared) == [untagged], "missing audio is playable on the same release")
            }
            let recovered = r.recoverDirectNext(video, choice: choice) { rank($0, choice) }
            check(recovered?.candidates == [untagged] && r.admitsDirectNext(untagged,
                url: untagged.playableURL!, base: base, meta: meta, choice: choice),
                "cold proof and its issue-time check permit the exact same release")
        }
        for (total, pending) in [(105, 8), (101, 6), (92, 6), (91, 6)] {
            let background = (0..<(total - pending)).map { row("2160p.WEB-DL.Alt\($0)", release: "other\($0)") }
            for tag in ["", "MULTi."] {
                let members = (0..<pending).map { row("2160p.WEB-DL.\(tag)V\($0)") }
                for audio: String? in ["en", nil] {
                    let r = receipt(background + members, audio: audio)
                    for prepared in [true, false] {
                        DiagnosticsLog.lines = []
                        let picked = offered(r, snapshot(audio), prepared: prepared)
                        check(picked.count == pending && members.allSatisfy(picked.contains),
                              "\(total) rows preserve each witnessed member with no team, service or size")
                        check(DiagnosticsLog.lines.first?.hasSuffix("input=\(total) installation=\(total) eligible=0 release=\(total - pending) unprovenAudio=\(pending)") == true,
                              "\(total) candidate distribution matches the observed counts")
                    }
                }
            }
        }
        let unknown = snapshot(nil)
        let basic = row()
        let urlOnly = row(filename: false)
        let explicitUnknown = row("2160p.WEB-DL", fields: ["title": "Audio: unknown"])
        for (label, member) in [("plain", basic), ("URL only", urlOnly), ("unknown audio field", explicitUnknown)] {
            for audio: String? in ["en", nil] {
                let r = receipt([member], audio: audio), choice = snapshot(audio)
                check(offered(r, choice, prepared: true) == [member] && offered(r, choice, prepared: false) == [member],
                      "an exact episode on another delivery host needs no extra labels (\(label))")
                check(owner.watchedRelease(choice)?.admitsPrepared(member, url: member.playableURL!, base: base) == true,
                      "the witnessed member survives the prepared issue check (\(label))")
                check(owner.watchedRelease(choice)?.permitsUnlabelledAudio(member, url: member.playableURL!,
                      base: base, season: 1, episode: 2) == true, "accept the blank selected track on \(label)")
                check(r.recoverDirectNext(video, choice: choice, rank: { rank($0, choice) })?.candidates == [member],
                      "the final provider reply can also serve \(label)")
            }
        }
        let actualProof = owner.watchedRelease(unknown)
        for bad in [row(episode: 3), row(release: "other"), row(host: "127.0.0.1"),
                    row(link: "https://next.example.org/media/ambiguous.mkv", fields: ["behaviorHints": ["bingeGroup": "kept"]])] {
            check(actualProof?.permitsUnlabelledAudio(bad, url: bad.playableURL!, base: base, season: 1, episode: 2) == false,
                  "a blank selected track cannot loosen the release, link or exact member check")
        }
        let french = row("2160p.WEB-DL.French")
        check(owner.watchedRelease(snapshot("en"))?.permitsUnlabelledAudio(
            french, url: french.playableURL!, base: base, season: 1, episode: 2) == false,
            "a known English choice still refuses explicit French-only audio")
        check(actualProof?.permitsUnlabelledAudio(untagged, url: untagged.playableURL!,
            base: base + "/other", season: 1, episode: 2) == false, "a different installation cannot inherit audio permission")
        var unmeasured = unknown
        unmeasured.measuredResolution = nil
        var unowned = unknown
        unowned.installation = nil
        var rawPeer = unknown
        rawPeer.watchedClass = .peerToPeer
        check(owner.watchedRelease(unmeasured) == nil && owner.watchedRelease(unowned) == nil &&
              owner.watchedRelease(rawPeer) == nil, "an unknown label requires the measured, installed instant source")
        let opaque = "https://next.example.org/media/opaque.mkv"
        for candidate in [row(filename: false, link: opaque), row("2160p.WEB-DL", link: untagged.url! + "?sig=test")] {
            let live = receipt([candidate], audio: nil)
            let address = candidate.playableURL!
            check(offered(live, unknown, prepared: true).isEmpty &&
                  live.recoverDirectNext(video, choice: unknown, rank: { rank($0, unknown) }) == nil &&
                  owner.watchedRelease(unknown)?.admitsRetainedMember(candidate, url: address, base: base,
                      watching: playing, season: 1, episode: 2, title: meta.name) == false,
                  "an opaque file or unknown expiry never grants speculative playback")
            let displayOnly = receipt([candidate], audio: nil)
            displayOnly.accept([.init(id: base, addon: addon, streams: [candidate])], videoID: video.id)
            func issue(_ source: EpisodeSourceReceipt, preparing: Bool = false) -> Bool {
                source.admitsMemberForPlayback(candidate, url: address, base: base, meta: meta, choice: unknown,
                                               resolved: false, prepared: preparing)
            }
            check(!issue(displayOnly) && !issue(live, preparing: true)
                  && offered(live, unknown, prepared: false) == [candidate] && issue(live) && !issue(live),
                  "the witnessed installation's fresh reply permits exactly one actual load")
        }
        let duplicate = row("2160p.WEB-DL", host: "second.example.org")
        let candidates = [
            ("another release", row("2160p.WEB-DL", release: "other")),
            ("another series", row("2160p.WEB-DL", series: "Foreign")),
            ("another episode", row("2160p.WEB-DL", episode: 3)),
            ("contradictory member", row("2160p.WEB-DL", link: "https://next.example.org/media/Example.S01E03.mkv")),
            ("lower class", row("720p.WEB-DL")), ("lower resolution WEBRip", row("1080p.WEBRip")),
            ("unverified destination", row("2160p.WEB-DL", host: "127.0.0.1")),
            ("expired address", row("2160p.WEB-DL", link: untagged.url! + "?exp=1")),
            ("mixed torrent", row("2160p.WEB-DL", fields: ["infoHash": String(repeating: "a", count: 40)]))
        ]
        for (reason, candidate) in candidates {
            let r = receipt([candidate], audio: nil)
            check(offered(r, unknown, prepared: true).isEmpty && offered(r, unknown, prepared: false).isEmpty
                && r.recoverDirectNext(video, choice: unknown, rank: { rank($0, unknown) }) == nil,
                "missing audio cannot admit \(reason)")
        }
        check(offered(receipt([untagged, duplicate], audio: nil), unknown, prepared: true).isEmpty,
              "two unverified addresses cannot disambiguate a file")
        let sameAddress = row("2160p.WEB-DL", link: opaque)
        let oldAddress = row("2160p.WEB-DL", episode: 1, link: opaque)
        let identical = receipt([sameAddress], audio: nil, mounted: oldAddress)
        check(offered(identical, unknown, prepared: true, mounted: oldAddress).isEmpty
              && offered(identical, unknown, prepared: false, mounted: oldAddress).isEmpty,
              "a different filename alone cannot turn the outgoing URL into another episode")
        let otherProvider = receipt([untagged], audio: nil, source: base + "/another")
        check(offered(otherProvider, unknown, prepared: true).isEmpty &&
              otherProvider.recoverDirectNext(video, choice: unknown, rank: { rank($0, unknown) }) == nil,
              "missing language cannot grant another provider")
        let only = receipt([untagged], audio: nil)
        check(offered(only, unknown, prepared: true, mounted: nil) == [untagged],
              "a measured live installation can prepare before receiving a current row")
        check(offered(only, unknown, prepared: true, mounted: row(episode: 1, release: "different")).isEmpty,
              "a contradictory active member cannot vouch for a missing language")
        var filtered = StubPrefs()
        filtered.preferredAudioOnly = true
        SourcePreferences.$stub.withValue(filtered) {
            check(actualProof?.permitsUnlabelledAudio(untagged, url: untagged.playableURL!,
                  base: base, season: 1, episode: 2) == true, "My audio accepts the unlabelled decoder member")
            check(offered(only, unknown, prepared: true) == [untagged] &&
                  only.recoverDirectNext(video, choice: unknown, rank: { rank($0, unknown) })?.candidates == [untagged],
                  "My audio keeps the witnessed member through preparation and cold recovery")
        }
    }
}
