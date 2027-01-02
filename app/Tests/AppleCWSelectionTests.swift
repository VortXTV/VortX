import Foundation

// Run with bash scripts/test-apple-cw-selection.sh. All provider responses are local fixtures.
@main
enum AppleCWSelectionTests {
    @MainActor static func main() async {
        UserDefaults.standard.register(defaults: ["vortx.devicePlaybackMemory.owner": "cw-fixture"])
        let profileID = UUID()
        let viewer = profileID.uuidString, primary = "https://addon.invalid/a", other = "https://addon.invalid/b"
        let token = PlaybackInstallation.token(for: primary, profile: viewer)!
        let episode = AppleCWSeriesEpisode(id: "episode-two", season: 1, episode: 2)
        func stream(_ fields: [String: Any]) -> CoreStream {
            try! JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: fields))
        }
        func link(_ query: String, name: String = "1080p", file: String = "Example.S01E02.1080p.English.mkv") -> CoreStream {
            stream(["url": "https://cdn.invalid/video.mkv?" + query, "name": name,
                    "behaviorHints": ["filename": file, "bingeGroup": "fixture", "videoSize": 123456789]])
        }
        func group(_ base: String, _ rows: [CoreStream]) -> CoreStreamSourceGroup {
            CoreStreamSourceGroup(id: base, addon: "Same name", streams: rows)
        }
        func pick(_ played: CoreStream, _ groups: [CoreStreamSourceGroup], pin: ResolvedPin? = nil,
                  profile: String? = nil) -> (stream: CoreStream, origin: SourceOrigin)? {
            CWPlayedRelease(stream: played, installation: token)?.preferred(
                in: groups, profile: profile ?? viewer, pin: pin, episode: episode, cached: [])
        }
        var checks = 0, failures = 0
        func check(_ condition: Bool, _ message: String) {
            checks += 1
            if !condition { failures += 1; print("FAIL  " + message) }
        }
        // These tests turn the main run loop themselves. That only works before the first suspension of this function.
        AppleCWSourceChoiceTests.run(check)

        let expired = link("exp=1"), fresh = link("sig=new&exp=4102444800"), rotated = link("sig=next&exp=4102444800")
        let better = link("quality=high", name: "2160p", file: "Example.S01E02.2160p.English.mkv")
        let groups = [group(other, [better]), group(primary, [expired, fresh])]
        check(StreamRanking.best(groups, continuity: nil) == better, "fixture has a higher-ranked alternative")
        check(pick(expired, groups)?.stream == fresh, "expired exact address cannot hide a valid rotation")
        check(pick(expired, [group(primary, [fresh, expired])])?.stream == fresh, "response order is immaterial")
        check(pick(expired, [group(primary, [expired])]) == nil, "expired link alone")
        check(pick(link("e=1"), [group(primary, [link("e=1"), fresh])])?.stream == fresh, "short expiry key")
        check(pick(fresh, [group(primary, [rotated, fresh])])?.stream == fresh, "prefer a valid exact address")
        check(pick(expired, [group(primary, [fresh, rotated])]) == nil, "ambiguous rotated addresses")
        check(pick(fresh, [group(primary, [better])]) == nil, "different member in the same release")
        check(pick(fresh, [group(primary, [link("episode=2&file=Example.S01E03.mkv")])]) == nil,
              "contradictory episode in URL metadata")
        check(pick(fresh, [group(other, [fresh])]) == nil, "same display name on another installation")
        check(pick(fresh, groups, profile: "someone-else") == nil, "other viewer")
        check(pick(fresh, [group(primary, [fresh]), group(primary + "/manifest.json", [fresh])]) == nil,
              "two groups claim the same installation")
        let duplicate = [group(other, [fresh]), group(primary, [fresh])]
        let match = pick(fresh, duplicate)
        check(match?.origin.id == primary && match?.stream == fresh, "preserve exact origin across equal streams")
        check(SourceOrigin.current(for: fresh, clicked: match?.origin, groups: duplicate)?.id == primary,
              "the selected origin survives playback revalidation")

        // While a movie or episode is already mounted, an unchanged link is a failed link.
        func refresh(_ played: CoreStream, id: String = "tt100:1:2") -> AppleDirectSourceRefresh? {
            AppleDirectSourceRefresh(type: "series", libraryID: "tt100", videoID: id, season: 1, episode: 2,
                                     profile: viewer, installation: token, stream: played, failedURL: URL(string: played.url!)!)
        }
        let request = refresh(fresh)!
        func replacement(_ rows: [CoreStream], base: String = primary, excluding: Set<URL> = []) -> CoreStream? {
            guard let allowed = request.candidates(in: group(base, rows), excluding: excluding) else { return nil }
            return request.select(in: allowed, pin: nil)
        }
        check(replacement([better, fresh, rotated]) == rotated, "rotate one failed link without hopping to the top result")
        check(replacement([rotated, fresh]) == rotated, "fresh response order is immaterial")
        check(replacement([expired, better, fresh]) == nil, "failed, expired and unrelated links cannot restart playback")
        check(replacement([rotated, link("sig=other")]) == nil, "ambiguous replacements fail closed")
        check(replacement([rotated], base: other) == nil, "wrong add-on cannot replace a failed link")
        check(replacement([rotated], excluding: [URL(string: rotated.url!)!]) == nil, "do not revisit an exhausted source")
        check(replacement([link("file=Example.S01E03.mkv")]) == nil, "replacement filename cannot contradict the episode")
        check(refresh(fresh, id: "tt101:1:2") == nil && refresh(fresh, id: "tt100:1:3") == nil,
              "reject cross-title and cross-episode identity")
        check(refresh(stream(["url": "https://cdn.invalid/file.mp4"])) == nil, "no release witness for an address alone")
        check(refresh(stream(["url": "https://cdn.invalid/Example.S01E02.1080p.mkv", "requiresAuth": true])) == nil,
              "do not renew protected media")
        // Fix 5 renewed a playing release while Details still held its expired address.
        let beforeRotation = [group(primary, [fresh])]
        let rotatedURL = URL(string: rotated.url!)!
        let installedMounts = [(base: primary, name: "Same name"), (base: other, name: "Same name")]
        func rotatedProof(_ row: CoreStream, base: String = primary, url: URL? = nil,
                          mounts: [(base: String, name: String)]? = nil) -> WatchedRelease.Panel? {
            request.episodeEvidence(for: row, url: url ?? URL(string: row.url!)!, base: base,
                                    installed: mounts ?? installedMounts)
        }
        let rotatedEvidence = rotatedProof(rotated)
        let sourceID = AppleDirectSourceRefresh.MountedSource(episode: 2, source: 4, stream: rotated, url: rotatedURL)
        for _ in 1...2 {
            check(sourceID.matches(episode: 2, source: 4, stream: rotated, url: rotatedURL),
                  "reloads of the same renewed URL retain episode proof independently of the decoder token")
        }
        check(!sourceID.matches(episode: 3, source: 4, stream: rotated, url: rotatedURL)
              && !sourceID.matches(episode: 2, source: 5, stream: rotated, url: rotatedURL)
              && !sourceID.matches(episode: 2, source: 4, stream: fresh, url: rotatedURL)
              && !sourceID.matches(episode: 2, source: 4, stream: rotated, url: URL(string: fresh.url!)),
              "an episode change, source switch, different stream or different link invalidates renewed proof")
        check(rotatedProof(rotated, mounts: [(primary + "/manifest.json", "Same name")])?.resumeInstallation == token,
              "the registry holds the manifest while the player holds its stream base")
        check(rotatedProof(rotated, mounts: [(primary + "/manifest.json", "Other name"), (primary, "Same name")]) == nil,
              "two aliases of one install must not bypass registry ambiguity")
        // A file with its own count started under that label, so its renewed link is the same file.
        for file in ["Example.S07E143.1080p.WEB-DL.x265-Team.mkv", "Example.S01E143.1080p.WEB-DL.x265-Team.mkv",
                     "Example.S08E20.1080p.WEB-DL.x265-Team.mkv", "Example.S07E01.1080p.WEB-DL.x265-Team.mkv",
                     "Example.S07E02.1080p.WEB-DL.x265-Team.mkv"] {
            func row(_ name: String, token: String) -> CoreStream {
                stream(["name": "1080p", "url": "https://cdn.invalid/play/\(token)/\(name)",
                        "behaviorHints": ["filename": name, "bingeGroup": "team", "videoSize": 711_482_194]])
            }
            let played = row(file, token: "first"), renewed = row(file, token: "second")
            let numbered = AppleDirectSourceRefresh(type: "series", libraryID: "tt100", videoID: "tt100:7:1", season: 7, episode: 1,
                profile: viewer, installation: token, stream: played, failedURL: URL(string: played.url!)!)
            func answer(_ rows: [CoreStream]) -> CoreStream? {
                numbered?.candidates(in: group(primary, rows), excluding: []).flatMap { numbered?.select(in: $0, pin: nil) }
            }
            if file.contains("S07E02") {
                check(answer([renewed]) == nil, "an adjacent file cannot renew the current episode")
                continue
            }
            let following = row(file.replacingOccurrences(of: "143", with: "144").replacingOccurrences(of: "E20", with: "E21")
                .replacingOccurrences(of: "E01", with: "E02"), token: "third")
            check(answer([following, renewed]) == renewed, "renew \(file)")
            check(answer([following, played]) == nil, "the following episode never stands in for \(file)")
            check(numbered?.episodeEvidence(for: renewed, url: URL(string: renewed.url!)!, base: primary,
                                            installed: installedMounts)?.resumeInstallation == token, "keep the proof of \(file)")
        }
        // The provider route identifies the episode in the guide. The member has its own count.
        do {
            let file = "Example.S07E143.1080p.WEB-DL.x265-Team.mkv"
            func member(_ slot: String, _ path: String, filename: String? = nil) -> CoreStream {
                let address = "https://cdn.invalid/streaming_provider/\(slot)/playback/torbox/" +
                    String(repeating: "a", count: 40) + "/\(path)/" + (filename ?? file)
                return stream(["name": "1080p", "url": address,
                               "behaviorHints": ["filename": file, "bingeGroup": "team", "videoSize": 711_482_194]])
            }
            let first = member("old", "7/1"), renewed = member("new", "7/1")
            let request = AppleDirectSourceRefresh(type: "series", libraryID: "tt100", videoID: "tt100:7:1", season: 7, episode: 1,
                profile: viewer, installation: token, stream: first, failedURL: URL(string: first.url!)!)
            func accepts(_ other: CoreStream) -> Bool {
                guard let request, let group = request.candidates(in: group(primary, [other]), excluding: []),
                      let url = URL(string: other.url!), request.select(in: group, pin: nil) == other else { return false }
                return request.episodeEvidence(for: other, url: url, base: primary,
                                               installed: installedMounts)?.resumeInstallation == token
            }
            check(accepts(renewed), "the same catalogue slot and numbered file renew together")
            check(!accepts(member("new", "7/2")) && !accepts(member("new", "8/1")), "another catalogue slot cannot renew the file")
            check(!accepts(member("new", "7/1", filename: "Other.S07E143.mkv")), "the path must name the same member")
            let receipt = WatchedRelease.resumeEvidence(titleID: "tt100", videoID: "tt100:7:1", scopedGroups: [],
                stream: first, url: URL(string: first.url!), resolvedHash: nil, profile: viewer,
                installation: token, installed: installedMounts, suppliedBy: installedMounts[0].1, season: 7, episode: 1)
            check(receipt?.resumeInstallation == token, "a mounted named route keeps evidence before its listing arrives")
        }
        check(rotatedEvidence?.groups.isEmpty == true && rotatedEvidence?.titleID == "tt100" && rotatedEvidence?.videoID == "tt100:1:2",
              "keep a receipt for this episode only, outside the source picker")
        check(rotatedProof(fresh) == nil && rotatedProof(rotated, url: URL(string: fresh.url!)) == nil,
              "neither a failed nor a mismatched address is a refreshed row")
        check(rotatedProof(better) == nil && rotatedProof(rotated, base: other) == nil
              && rotatedProof(rotated, mounts: []) == nil && rotatedProof(rotated, mounts: installedMounts + installedMounts) == nil,
              "never attribute another file, different add-on, removed or ambiguous install")
        let afterRotation = WatchedRelease.refreshingPanel(beforeRotation, previous: rotatedEvidence?.evidence ?? [],
            stream: rotated, url: rotatedURL, resolvedHash: nil, profile: viewer, installation: token)
        let relabelled = stream(["url": rotated.url!, "name": "Example S01E03 1080p"])
        let collision = WatchedRelease.refreshingPanel([group(primary, [rotated, relabelled])],
            previous: rotatedEvidence?.evidence ?? [], stream: rotated, url: rotatedURL, resolvedHash: nil,
            profile: viewer, installation: token)
        check(WatchedRelease.mountedOrigin(stream: rotated, url: rotatedURL, resolvedHash: nil,
              groups: collision, profile: viewer, selectedInstallation: token) == nil,
              "a rotation receipt cannot resolve conflicting current replies")
        check(WatchedRelease.mountedOrigin(stream: rotated, url: rotatedURL, resolvedHash: nil,
              groups: afterRotation, profile: viewer, selectedInstallation: token)?.installation == token,
              "a verified link rotation must keep the watched installation for Next")

        let movie = link("v=1", file: "Example.2025.1080p.mkv")
        let nextMovie = link("v=2", file: "Example.2025.1080p.mkv")
        let movieRefresh = AppleDirectSourceRefresh(type: "movie", libraryID: "tt100", videoID: "tt100", season: nil,
            episode: nil, profile: viewer, installation: token, stream: movie, failedURL: URL(string: movie.url!)!)!
        check(movieRefresh.episodeEvidence(for: nextMovie, url: URL(string: nextMovie.url!)!, base: primary,
              installed: installedMounts) == nil, "movie renewal cannot seed episode history")
        let movieMatches = movieRefresh.candidates(in: group(primary, [movie, rotated, nextMovie]), excluding: [])
        check(movieMatches.flatMap { movieRefresh.select(in: $0, pin: nil) } == nextMovie, "movie-specific replacement")
        check(["HTTP 403 Forbidden", "HTTP 401", "permission denied", "NSURLErrorDomain -1013"].allSatisfy(AppleDirectSourceRefresh.denied)
              && !AppleDirectSourceRefresh.denied("loading failed code=-13"), "distinguish denied access from a broken link")
        var budget = AppleDirectSourceRefresh.Budget()
        let originalLoad = PlayerLoadToken(), replacementLoad = PlayerLoadToken()
        check(budget.begin(episode: 1, load: originalLoad) == .start &&
              budget.begin(episode: 1, load: originalLoad) == .joined, "duplicate callbacks share one lookup")
        check(budget.isAvailable(episode: 1, load: originalLoad) && !budget.isAvailable(episode: 1, load: replacementLoad) &&
              budget.isAvailable(episode: 2, load: replacementLoad), "an expired saved link gets one lookup")
        budget.finish(originalLoad)
        check(!budget.isAvailable(episode: 1, load: originalLoad), "a second refusal is final")
        var silent = AppleDirectSourceRefresh.Budget()
        silent.missed(originalLoad)
        check(!silent.isAvailable(episode: 1, load: originalLoad) && silent.begin(episode: 1, load: originalLoad) == .spent,
              "an add-on that had nothing fresh is not asked again when the same start fails")
        check(silent.isAvailable(episode: 1, load: replacementLoad), "another load may still ask")
        silent.started()
        check(silent.begin(episode: 1, load: originalLoad) == .start, "a link that played may be renewed when it expires")
        check(budget.begin(episode: 1, load: replacementLoad) == .spent, "replacement cannot start another lookup")
        check(budget.begin(episode: 2, load: replacementLoad) == .start, "new episode gets a fresh budget")
        budget.finish(originalLoad)
        check(budget.begin(episode: 2, load: replacementLoad) == .joined, "retired load cannot finish another lookup")
        budget = .init() // manual source switch
        check(budget.begin(episode: 2, load: PlayerLoadToken()) == .start, "new manual source gets a fresh budget")
        check(AppleDirectSourceRefresh.transportFailure("HTTP 410") && !AppleDirectSourceRefresh.transportFailure("unsupported codec"),
              "decoder errors keep their engine fallback")

        let saved = CWPlayedRelease(stream: fresh, installation: token)!
        check(saved.origin(in: duplicate, profile: viewer)?.id == primary, "recover the original installation")
        check(saved.confirms(CWPlayedRelease(stream: rotated, installation: token)!), "same release after rotation")
        check(saved.confirms(CWPlayedRelease(stream: stream(["url": fresh.url!]), installation: token)!),
              "same link before the provider list arrives")
        let changed = link("sig=new&exp=4102444800", file: "Example.S01E02.1080p.Other.mkv")
        check(!saved.confirms(CWPlayedRelease(stream: changed, installation: token)!), "same URL with a conflicting member")
        var entry = LastStreamStore.Entry(videoId: episode.id, url: fresh.url!, title: "Example", season: 1,
            episode: 2, name: "Example", poster: nil, type: "series", qualityText: "1080p",
            savedAt: Date(), playedRelease: saved)
        func fromRemembered(_ url: String, id: String = episode.id) -> AppleDirectSourceRefresh? {
            AppleDirectSourceRefresh(type: "series", libraryID: "tt100", videoID: id, season: 1, episode: 2,
                profile: viewer, installation: token, stream: stream(["url": url]),
                failedURL: URL(string: url)!, remembered: entry)
        }
        check(fromRemembered(fresh.url!)?.release == saved, "bare CW launch keeps its original proven release")
        check(fromRemembered(rotated.url!) == nil && fromRemembered(fresh.url!, id: "other-id") == nil,
              "bare launch cannot borrow another address or episode's evidence")
        let resume = AppleCWCard(id: "fixture", type: "series", videoID: episode.id, seconds: 30, upNext: false)
        let next = AppleCWCard(id: "fixture", type: "series", videoID: episode.id, seconds: 0, upNext: true)
        let sameEpisode = AppleCWCard.Target(id: episode.id, seconds: 30, episode: episode)
        let noOffset = AppleCWCard.Target(id: episode.id, seconds: nil, episode: episode)
        let received = link("sig=renewed&exp=4102444800", name: "WEB", file: "Example.S01E02.Collection.mkv")
        let firstPlay = link("sig=old&exp=1", name: "English 1080p WEB", file: "Example.S01E02.Collection.mkv")
        var known = entry
        known.playedRelease = CWPlayedRelease(stream: firstPlay, installation: token)
        let replies = [group(other, [better]), group(primary, [firstPlay, received])]
        func resumeSource(_ card: AppleCWCard, _ target: AppleCWCard.Target) -> CoreStream? {
            known.resumeMatch(for: card, target: target, in: replies, profile: viewer, pin: nil, cached: [])?.stream
        }
        check(resumeSource(resume, sameEpisode) == received, "exact episode after advertised language and resolution disappear")
        for (query, accepted) in [("s=1&e=2", true), ("s=1&e=3", false), ("season=1&episode=3", false),
                                  ("s=1&e=2&episode=2", false)] {
            let offer = link("sig=renewed&exp=4102444800&" + query, name: "WEB", file: "Example.S01E02.Collection.mkv")
            let rotatedGroup = [group(primary, [offer])]
            let result = known.resumeMatch(for: resume, target: sameEpisode, in: rotatedGroup,
                                           profile: viewer, pin: nil, cached: [])?.stream
            check((result == offer) == accepted, "URL coordinates must agree with the remembered release: " + query)
        }
        let source = SourceOrigin(id: primary, addon: replies[1].addon)
        func fast(_ offer: CoreStream, _ origin: SourceOrigin, target: AppleCWCard.Target? = nil) -> Bool {
            known.immediateResume(for: resume, target: target ?? sameEpisode, in: replies, profile: viewer,
                                  pin: nil, cached: [], requiring: (offer, origin)) != nil
        }
        check(fast(received, source), "current direct release needs no secondary cache check")
        check(!fast(better, source), "an early winner from another file cannot replace the saved release")
        check(!fast(received, SourceOrigin(id: other, addon: replies[0].addon)), "the other installation cannot win")
        check(!fast(received, source, target: noOffset), "an Up Next selection cannot reuse a release")
        check(known.immediateResume(for: resume, target: sameEpisode, in: replies, profile: viewer,
                                    pin: nil, cached: [], requiring: nil)?.stream == received,
              "a settled match is independent of unrelated pending cache checks")
        check(AppleCWCard.meetsHistoryFloor(received, floor: 1080, remembered: true), "missing tags on the same file")
        check(!AppleCWCard.meetsHistoryFloor(received, floor: 1080, remembered: false), "no proof for an unlabelled alternative")
        check(!AppleCWCard.meetsHistoryFloor(fresh, floor: 2160, remembered: true), "explicit resolution downgrade")
        check(AppleCWCard.meetsHistoryFloor(better, floor: 2160, remembered: false), "an eligible labelled alternative")
        let inventory = [primary + "/manifest.json"] + (1...38).map { other + String($0) }
        func installed(_ urls: [String], disabled: Set<String> = [], name: String = "Same name") -> CWInstalledSource? {
            let providers = urls.map { base in
                EpisodeSourceProvider(source: .init(base: base.replacingOccurrences(of: "/manifest.json", with: ""),
                                                     name: name), videoID: episode.id, streamID: episode.id,
                                      metadataID: nil)
            }
            return CWInstalledSource(installation: token, profile: viewer, type: "series", titleID: resume.id,
                                     videoID: episode.id, installed: urls.map { ($0, name) },
                                     providers: providers, disabled: disabled)
        }
        let lookup = installed(inventory)!
        var contacted: [String] = []
        let isolated = await lookup.fetch { provider, type in
            contacted.append(provider.source.base)
            check(provider.streamID == episode.id && type == "series", "the one request is for the exact episode")
            return group(provider.source.base, [better, firstPlay, received])
        }
        check(contacted == [primary], "the installed source answers without starting the other 38 providers")
        check(installed([other]) == nil && installed([primary, primary + "/manifest.json"]) == nil &&
              installed(inventory, disabled: [primary + "/manifest.json"]) == nil &&
              installed(inventory, disabled: [primary]) == nil, "missing, duplicate or disabled installations are ineligible")
        func present(_ urls: [String], disabled: Set<String> = []) -> Bool {
            CWInstalledSource.isInstalled(token, profile: viewer, installed: urls.map { (base: $0, name: "Same name") },
                                          disabled: disabled)
        }
        check(present(inventory) && present(inventory + inventory) && !present(inventory, disabled: [primary]) && !present([]),
              "only a removed or disabled add-on makes room for another one")
        let falseOrigin = await lookup.fetch { _, _ in group(other, [received]) }
        check(falseOrigin == nil, "an answer from a different installation cannot be relabelled")
        let title = SourceTitleMatch.Target(title: "Example", season: 1, episode: 2)
        func limited(_ raw: CoreStreamSourceGroup, _ card: AppleCWCard, _ target: AppleCWCard.Target,
                     _ saved: LastStreamStore.Entry?, _ proof: WatchedRelease? = nil,
                     pin: ResolvedPin? = nil, floor: Int = 1080, cached: Set<String> = [],
                     continuing: CWInstalledSource.Continuity? = nil,
                     edition: CWInstalledSource.Continuity? = nil) -> CoreStream? {
            lookup.select(in: raw, card: card, target: target, saved: saved, watched: proof, prepared: nil,
                          pin: pin, cached: cached, title: title, threshold: 0, floor: floor, continuing: continuing,
                          edition: edition)
        }
        check(limited(isolated!, resume, sameEpisode, known) == received,
              "a rotating saved release starts without winning the all-provider rank")
        check(limited(group(lookup.transport, [better]), resume, sameEpisode, known) == nil,
              "a missing saved release cannot silently select a different edition")
        // The file is gone in the middle of an episode. Its add-on goes on at the saved spot instead of opening a list.
        do {
            let family = "addon|1080p|WEB-DL|English"
            func file(_ name: String, in release: String = "addon|1080p|WEB-DL|English", label: String = "[RD+] 1080p",
                      size: Int64? = nil, path: String = "x") -> CoreStream {
                var hints: [String: Any] = ["filename": name, "bingeGroup": release]
                hints["videoSize"] = size
                return stream(["url": "https://cdn.invalid/\(path)/\(name.hashValue).mkv", "name": label, "behaviorHints": hints])
            }
            func item(_ name: String, hash: Character) -> CoreStream {
                stream(["infoHash": String(repeating: hash, count: 40), "fileIdx": 1, "name": "1080p",
                        "behaviorHints": ["filename": name, "bingeGroup": family]])
            }
            func replaced(_ played: String, _ rows: [CoreStream], heard: String? = "en", floor: Int = 1080, size: Int64? = nil,
                          cached: Set<String> = [], refused: Set<String> = [], at spot: AppleCWCard.Target? = nil,
                          from base: String? = nil, film: Bool = false) async -> CoreStream? {
                let old = file(played, size: size, path: "old")
                var last = LastStreamStore.Entry(videoId: film ? "fixture" : episode.id, url: old.url!, title: "Example",
                    season: film ? nil : 1, episode: film ? nil : 2, name: "Example", type: film ? "movie" : "series",
                    bingeGroup: family, savedAt: Date(), playedRelease: CWPlayedRelease(stream: old, installation: token))
                last.sourceRow = .init(old)
                let target = spot ?? (film ? .init(id: "fixture", seconds: 30, episode: nil) : sameEpisode)
                let card = film ? AppleCWCard(id: "fixture", type: "movie", videoID: "fixture", seconds: 30, upNext: false) : resume
                let provider = EpisodeSourceProvider(source: .init(base: primary, name: "Same name"), videoID: target.id,
                                                     streamID: target.id, metadataID: nil)
                let mounted = CWInstalledSource(installation: token, profile: viewer, type: card.type, titleID: card.id,
                    videoID: target.id, installed: [(primary, "Same name")], providers: [provider], disabled: [])!
                let named = StreamRanking.episodeFile(old)
                let wanted = SourceTitleMatch.Target(title: "Example", year: film ? 2020 : nil, season: film ? nil : 1, episode: film ? nil : 2)
                let answer = group(base ?? mounted.transport, rows)
                check(mounted.select(in: answer, card: card, target: target, saved: last, watched: nil, prepared: nil, pin: nil,
                                     cached: cached, title: wanted, threshold: 0, floor: floor) == nil, "the played file is gone: " + played)
                return await mounted.replacement(in: answer, card: card, target: target, saved: last,
                    watched: .init(release: family, language: heard, team: named.teamKey, grade: named.grade?.rawValue,
                                   titles: ["Example", "The Second One"]),
                    pin: nil, cached: cached, title: wanted, threshold: 0, floor: floor, refused: refused)
            }
            let gone = "Example.S01E02.1080p.WEB-DL.AV1.10bit.Opus.2.0-TeamOne.mkv"
            let second = file("Example.S01E02.1080p.WEB-DL.H.264-TeamTwo.mkv")
            let own = file("Example.S01E02.1080p.WEB-DL.H.265-TeamOne.mkv")
            let sharp = file("Example.S01E02.2160p.WEB-DL.H.265-TeamTwo.mkv", in: "addon|2160p|WEB-DL|English", label: "[RD+] 2160p")
            let small = file("Example.S01E02.720p.WEB-DL.H.264-TeamOne.mkv", in: "addon|720p|WEB-DL|English", label: "[RD+] 720p")
            let later = file("Example.S01E03.1080p.WEB-DL.H.264-TeamOne.mkv")
            let silent = file("Example.S01E02.1080p.WEB-DL.H.264-TeamTwo.mkv", in: "addon|1080p|WEB-DL", path: "silent")
            let italian = file("Example.S01E02.iTALiAN.1080p.WEB-DL.H.264-TeamTwo.mkv", in: "addon|1080p|WEB-DL|Italian")
            let ownDub = file("Example.S01E02.iTALiAN.1080p.WEB-DL.H.265-TeamOne.mkv", in: "addon|1080p|WEB-DL|Italian")
            check(await replaced(gone, [sharp, second, own]) == own, "the watched team goes on before another one")
            check(await replaced(gone, [sharp, second]) == second, "another team of the watched group before another height")
            check(await replaced(gone, [later, small, sharp]) == sharp, "a higher picture when the watched height has none left")
            check(await replaced(gone, [later, small]) == nil, "never another episode or a smaller picture")
            check(await replaced(gone, [italian, silent]) == silent, "a file without a label before another language")
            check(await replaced("Example.S01E02.1080p.WEB-DL.AV1-TeamOne.mkv", [italian, ownDub]) == ownDub, "the watched team in another language is the last choice")
            check(await replaced(gone, [italian]) == nil, "another team in another language stays refused")
            check(await replaced(gone, [second], heard: nil) == second, "an unknown heard language refuses nothing")
            let copies = [file(gone, size: 711_000_000, path: "a"), file(gone, size: 712_000_000, path: "b")]
            check(copies.contains(await replaced(gone, [second] + copies, size: 900_000_000) ?? second), "a file of the same name goes first")
            let peer = item(gone, hash: "a"), held = item("Example.S01E02.1080p.WEB-DL.H.264-TeamTwo.mkv", hash: "b")
            check(await replaced(gone, [peer, held]) == nil, "never a torrent after a direct link")
            check(await replaced(gone, [peer, held], cached: [String(repeating: "b", count: 40)]) == held, "a torrent that the service holds")
            let fetches = file("Example.S01E02.1080p.WEB-DL.H.264-TeamTwo.mkv", label: "[RD download] 1080p")
            check(await replaced(gone, [fetches]) == nil, "nothing is fetched into an account for the press")
            check(await replaced(gone, [own, second], refused: [AppleCWSourceChoice.request(own)]) == second, "a file that did not open is not tried twice")
            check(await replaced(gone, [own], at: noOffset) == nil, "only for a saved spot")
            check(await replaced(gone, [own], from: other) == nil, "only from the add-on that played")
            let counted = file("[TeamTwo] Example - 02 (1080p).mkv"), ahead = file("[TeamOne] Example - 03 (1080p).mkv")
            check(await replaced("[TeamOne] Example - 02 (1080p) [AV1].mkv", [ahead, counted]) == counted, "a running number stays at the saved episode")
            var onlyHeard = StubPrefs()
            onlyHeard.preferredAudioOnly = true
            onlyHeard.noFiltersActive = false
            await SourcePreferences.$stub.withValue(onlyHeard) {
                await TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                    check(await replaced(gone, [ownDub]) == nil, "only the viewer's own audio language stays a limit")
                    check(await replaced(gone, [ownDub, silent]) == silent, "and a file without a label still plays")
                }
            }
            let movie = "Example.2020.1080p.WEB-DL.AV1.Opus-TeamOne.mkv"
            let print = file("Example.2020.1080p.WEB-DL.H.264-TeamTwo.mkv"), other = file("Another.Story.2020.1080p.WEB-DL.H.264-TeamOne.mkv")
            let trailer = file("Example.2020.Trailer.1080p.WEB-DL.H.264-TeamOne.mkv")
            check(await replaced(movie, [other, trailer, print], film: true) == print, "a film goes on with the same film")
            check(await replaced(movie, [other, trailer], film: true) == nil, "never another film or its trailer")
        }
        let previous = AppleCWCard(id: "fixture", type: "series", videoID: "episode-one", seconds: 0, upNext: true)
        let proof = WatchedRelease(installed: [(primary, "Same name")], profile: viewer, installation: token,
                                   addon: "Same name", release: "fixture", language: "en", resolution: 1080,
                                   measured: 1080, instant: true)!
        let prior = link("sig=old&exp=4102444800", name: "English 1080p", file: "Example.S01E01.1080p.mkv")
        // The watched file had English audio. The provider omitted language labels on all
        // matching 4K members of the next episode. Keep the actual track check at first frame.
        func member(_ n: Int, team: String = "TeamOne", language: String = "", series: String = "Example",
                    path: String = "member", release: String = "fixture") -> CoreStream {
            let filename = "\(series).S01E0\(n).2160p.WEB-DL.\(language)HEVC-\(team).mkv"
            return stream(["url": "https://cdn.invalid/\(path)\(n).mkv", "name": "4K",
                           "behaviorHints": ["filename": filename, "bingeGroup": release]])
        }
        let watchedFile = StreamRanking.episodeFile(member(1))
        let selectedEdition = WatchedRelease(installed: [(primary, "Same name")], profile: viewer,
            installation: token, addon: "Same name", release: "fixture", language: "en", resolution: 2160,
            measured: 2160, instant: true, sourceGrade: watchedFile.grade?.rawValue, releaseTeamKey: watchedFile.teamKey)!
        let expectedMember = member(2)
        let newer = SourceTitleMatch.Target(title: "Example", season: 1, episode: 2)
        func following(_ rows: [CoreStream]) -> [CoreStream] {
            selectedEdition.groups([group(primary, rows)], directOnly: true, advancing: true, audioCheck: newer)
                .flatMap(\.streams)
        }
        let others = (0..<13).map { member(2, path: "alt\($0)", release: "other") }
        let unlabelled = (0..<7).map { member(2, team: "Elsewhere", path: "silent\($0)") }
        let unsuitable = link("token=expired", name: "English 2160p", file: "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv")
        check(following(others + unlabelled + [expectedMember, unsuitable]) == [expectedMember],
              "the matching edition survives 22 rows with 8 missing language labels")
        check(selectedEdition.admitsPrepared(expectedMember, url: expectedMember.playableURL!, base: primary),
              "matching same-release row can reach the actual audio inventory check")
        check(following([member(2, language: "French.")]).isEmpty && following([member(3)]).isEmpty &&
              following([member(2, series: "AnotherSeries")]).isEmpty && following([member(2, team: "Elsewhere")]).isEmpty,
              "a different dub, episode, title or release team never gets the unlabelled exception")
        check(following([expectedMember, member(2, path: "another")]).isEmpty &&
              following([expectedMember, expectedMember]).isEmpty,
              "an ambiguous or duplicated unlabelled edition does not advance")
        check(selectedEdition.groups([group(primary, [expectedMember])], advancing: true).isEmpty &&
              !selectedEdition.admits(expectedMember), "generic ranking still requires affirmative language proof")
        let preparedGroups = selectedEdition.groups([group(primary, others + unlabelled + [expectedMember, unsuitable])],
            directOnly: true, advancing: true, audioCheck: newer)
        check(StreamRanking.rankedCandidates(preparedGroups, continuity: nil, binge: "fixture",
            sticky: ("Same name", "fixture"), preserveChosenRelease: true, desiredAudioLanguage: "en",
            qualityFloor: 2160, keepInstantSource: true, strictEpisode: true) == [expectedMember],
            "the player ranking and filters preserve the candidate for track confirmation")
        check(following([expectedMember, member(2, language: "English.", path: "selected")])
            == [member(2, language: "English.", path: "selected")], "prefer an affirmatively labelled match")
        check(following([member(2, language: "MULTI.")]).isEmpty &&
              following([member(2, language: "ENG.SUBS.")]).isEmpty, "ambiguous language claims cannot supply proof")
        let failedDub = member(2, language: "English.", path: "failed")
        let recovered = selectedEdition.groups([group(primary, [failedDub, expectedMember])],
            directOnly: true, advancing: true, audioCheck: newer, matchesTarget: { $0.id != failedDub.id })
        check(recovered.flatMap(\.streams) == [expectedMember],
              "an already rejected labelled dub cannot hide the sole matching unlabelled release")
        let conflict = member(2, language: "English.", path: "member")
        let disputed = selectedEdition.groups([group(primary, [conflict, expectedMember])],
            directOnly: true, advancing: true, audioCheck: newer, matchesTarget: { $0 != conflict })
        check(disputed.isEmpty, "rejection cannot remove conflicting evidence for the same media URL")
        var exactLanguage = StubPrefs()
        exactLanguage.preferredAudioOnly = true
        SourcePreferences.$stub.withValue(exactLanguage) {
            check(following([expectedMember]).isEmpty, "explicit language-only filters exclude unlabelled rows")
        }
        var previousEntry = known
        previousEntry.videoId = "episode-one"
        previousEntry.episode = 1
        previousEntry.playedRelease = CWPlayedRelease(stream: prior, installation: token)
        let successor = link("sig=next&exp=4102444800", name: "English 1080p")
        check(limited(group(lookup.transport, [prior, successor]), previous, noOffset, previousEntry, proof) == successor,
              "a missing prepared pick renews the confirmed successor from the watched release")
        check(limited(group(lookup.transport, [prior]), previous, noOffset, previousEntry, proof) == nil &&
              limited(group(lookup.transport, [successor]), previous, noOffset, previousEntry) == nil &&
              limited(group(lookup.transport, [successor]), previous, noOffset, previousEntry, proof, floor: 2160) == nil,
              "Up Next requires proof and cannot replay its predecessor or drop resolution")
        // Part of the release proof is gone, for example after an update. The add-on is still known.
        let watching = CWInstalledSource.Continuity(release: "fixture", language: "en")
        func carryOn(_ rows: [CoreStream], floor: Int = 1080, cached: Set<String> = [],
                     _ known: CWInstalledSource.Continuity? = nil) -> CoreStream? {
            limited(group(lookup.transport, rows), previous, noOffset, previousEntry, floor: floor,
                    cached: cached, continuing: known ?? watching)
        }
        let another = stream(["url": "https://cdn.invalid/another.mkv?sig=a&exp=4102444800", "name": "English 2160p REMUX",
                              "behaviorHints": ["filename": "Example.S01E02.2160p.REMUX.mkv", "bingeGroup": "elsewhere"]])
        let quiet = stream(["url": "https://cdn.invalid/quiet.mkv?sig=q&exp=4102444800", "name": "1080p",
                            "behaviorHints": ["filename": "Example.S01E02.1080p.mkv", "bingeGroup": "fixture"]])
        check(carryOn([another, successor]) == successor, "the next episode keeps the watched release over a higher-ranked one")
        check(carryOn([quiet]) == quiet, "a missing language label does not refuse the next episode")
        check(carryOn([another]) == another, "the same add-on's other release plays when the watched one has no next episode")
        check(carryOn([another], .init(release: nil, language: nil)) == another, "an unnamed release still continues")
        let lower = link("sig=low&exp=4102444800", name: "English 720p", file: "Example.S01E02.720p.mkv")
        let dub = link("sig=fr&exp=4102444800", name: "French 1080p", file: "Example.S01E02.1080p.French.mkv")
        check(carryOn([lower]) == nil && carryOn([successor], floor: 2160) == nil, "never a lower resolution")
        // The watched release in another language plays when nothing else is left, and only then.
        check(carryOn([dub]) == dub, "the watched release plays in another language rather than not at all")
        check(carryOn([dub, quiet]) == quiet && carryOn([dub, successor]) == successor,
              "a file in the heard language or without a label comes before another language")
        check(carryOn([dub, another]) == another, "another release in the heard language comes before another language")
        check(carryOn([dub], floor: 2160) == nil, "another language never lowers the resolution")
        // The add-on's own label says English, the file itself says something else.
        let conflicts = ["French", "VFF", "Français", "German", "🇫🇷", "Czech", "🇮🇹"].map { word in
            (word, link("sig=c&exp=4102444800", name: "[RD+] 1080p English", file: "Example.S01E02.1080p.WEB-DL.\(word).HEVC-Group.mkv"))
        }
        for (word, row) in conflicts {
            check(carryOn([row, quiet]) == quiet, "a file named \(word) under an English label comes after a file without a label")
            check(carryOn([row]) == row, "a file named \(word) under an English label is still the last choice")
        }
        let mixed = link("sig=m&exp=4102444800", name: "[RD+] 1080p", file: "Example.S01E02.1080p.WEB-DL.MULTi.French.HEVC-Group.mkv")
        exactLanguage.noFiltersActive = false   // as the app reports it while this setting is on
        TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
            SourcePreferences.$stub.withValue(exactLanguage) {
                check(carryOn([dub]) == nil && carryOn([quiet]) == quiet,
                      "the language-only setting still refuses another language, and only that")
                for (word, row) in conflicts {
                    check(carryOn([row]) == nil, "the language-only setting refuses a file named \(word) under an English label")
                }
                check(carryOn([mixed]) == mixed, "the language-only setting keeps a file with several languages")
            }
        }
        // An add-on that has one release name for every team and puts the language in it.
        func fixed(_ tag: String, team: String = "TeamOne", words: String = "", episode: Int = 2, height: Int = 2160) -> CoreStream {
            stream(["url": "https://cdn.invalid/\(team)\(tag)\(episode)\(height).mkv", "name": "\(height)p",
                    "behaviorHints": ["filename": "Example.S01E0\(episode).\(height)p.WEB-DL.\(words)HEVC-\(team).mkv",
                                      "bingeGroup": "addon|\(height)p|WEB-DL\(tag)"]])
        }
        let heard = StreamRanking.episodeFile(fixed("|English", words: "English.", episode: 1))
        check(heard.teamKey != nil && heard.grade != nil, "the watched file names its team and source")
        let perLanguage = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL|English", language: "en",
                                                       team: heard.teamKey, grade: heard.grade?.rawValue)
        // One release name for every team: the watched team comes first, also beside a name the app cannot read.
        func file(_ name: String, size: Int = 4_000_000_000, path: String = "x", label: String = "2160p", release: String = "addon|2160p|WEB-DL",
                  about: String? = nil) -> CoreStream {
            var data: [String: Any] = ["url": "https://cdn.invalid/\(path)/\(name.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!)?sig=\(size)&exp=4102444800",
                                       "name": label, "behaviorHints": ["filename": name, "bingeGroup": release, "videoSize": size]]
            data["description"] = about
            return stream(data)
        }
        let oneName = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL", language: "en", team: heard.teamKey, grade: heard.grade?.rawValue)
        let own = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv")
        for (reason, name, size) in [("a site mark", "Example.S01E02.2160p.ATVP.WEB-DL.DDP5.1.H.265-CAKES[TGx].mkv", 5_000_000_000),
                                     ("the sound last", "Example.S01E02.2160p.ATVP.WEB-DL.H.265.DDP5.1.Atmos.DV-NTb.mkv", 5_000_000_000),
                                     ("four times the size", "Example.S01E02.2160p.ATVP.WEB-DL.DV.H.265.DDP5.1.Atmos-DEFLATE.mkv", 39_000_000_000)] {
            let other = file(name, size: size)
            check(carryOn([other, own], floor: 2160, oneName) == own && carryOn([own, other], floor: 2160, oneName) == own,
                  "the watched team comes before a file with " + reason)
        }
        let twice = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_010_000_000, path: "y")
        check([own, twice].contains(carryOn([own, twice], floor: 2160, oneName)), "the same file listed twice with two sizes plays")
        // The watched file had 4 GB. An add-on can round a size, or report that of the whole pack.
        do {
            let old = previousEntry
            defer { previousEntry = old }
            previousEntry.sourceRow = .init(filename: "Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", videoSize: 4_000_000_000)
            let name = "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv"
            for size in [4_100_000_000, 14_000_000_000] {
                let copy = file(name, size: size, path: "z"), near = file(name, size: 4_000_000_000)
                check(carryOn([copy, near], floor: 2160, oneName) == near && carryOn([near, copy], floor: 2160, oneName) == near,
                      "the copy nearest to the watched size goes first, not \(size)")
                check(carryOn([copy], floor: 2160, oneName) == copy, "a copy of \(size) alone still plays")
            }
            // The other rows can report the pack while the right one reports itself.
            previousEntry.sourceRow = .init(filename: "Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", videoSize: 40_000_000_000)
            let real = file(name, size: 4_000_000_000), clip = file("Example.S01E02.Interview.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 300_000_000)
            for wrong in ["Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", "Example.S01E02.FRENCH.2160p.WEB-DL.HEVC-TeamOne.mkv"] {
                let pack = file(wrong, size: 40_000_000_000)
                check(carryOn([pack, clip, real], floor: 2160, oneName) == real && carryOn([real, clip, pack], floor: 2160, oneName) == real,
                      "a pack size on another row cannot turn the right file into a clip " + wrong)
            }
            previousEntry.sourceRow = .init(filename: "Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", videoSize: 4_000_000_000)
            let junk = file(name, size: 60_000_000), full = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", size: 4_000_000_000)
            check(carryOn([junk, full], floor: 2160, oneName) == full && carryOn([full, junk], floor: 2160, oneName) == full,
                  "a tiny file with the right name does not replace a full episode")
            let near = file(name, size: 4_000_000_000), loading = file(name, size: 4_000_000_000, path: "z", label: "[TB download] 2160p")
            let ready = file(name, size: 4_100_000_000, label: "[TB+] 2160p")
            check(carryOn([loading, ready], floor: 2160, oneName) == ready && carryOn([ready, loading], floor: 2160, oneName) == ready,
                  "a nearer size never prefers a copy the service still has to load")
            let other = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", size: 4_000_000_000)
            let own = file(name, size: 9_000_000_000)
            check(carryOn([other, own], floor: 2160, oneName) == own && near != own, "a nearer size never beats the watched team")
        }
        // A line above the file name can name another show. The same line above the watched file makes it right.
        do {
            let old = previousEntry
            defer { previousEntry = old }
            let name = "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv", first = "Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv"
            let plainRow = file(name)
            func headed(_ line: String) -> CoreStream { file(name, path: "h", about: line + "\n" + name) }
            previousEntry.sourceRow = .init(description: first, filename: first, videoSize: 4_000_000_000)
            for line in ["Example UK S01 COMPLETE", "Example (UK) (2001) S01 2160p", "Other Show S01", "Title: Other Show"] {
                // Another country or year of this show is refused. Any other line is weaker than the file's own name.
                check(carryOn([headed(line)], floor: 2160, oneName) == (line.contains("UK") ? nil : headed(line)),
                      "a file alone under the heading " + line)
                check(carryOn([headed(line), plainRow], floor: 2160, oneName) == plainRow, "the right file plays beside " + line)
                previousEntry.sourceRow = .init(description: line + "\n" + first, filename: first, videoSize: 4_000_000_000)
                check(carryOn([headed(line)], floor: 2160, oneName) == headed(line), "the watched heading goes on: " + line)
                previousEntry.sourceRow = nil
                check(carryOn([headed(line)], floor: 2160, oneName) == headed(line)
                        && carryOn([headed(line), plainRow], floor: 2160, oneName) == plainRow,
                      "an older record only puts the plain file first: " + line)
                let spoken = file(name, path: "h", label: "2160p English", about: line + "\n" + name)
                check(carryOn([spoken, plainRow], floor: 2160, oneName) == plainRow
                        && carryOn([plainRow, spoken], floor: 2160, oneName) == plainRow
                        && carryOn([spoken], floor: 2160, oneName) == spoken,
                      "a language label does not lift a foreign heading: " + line)
                previousEntry.sourceRow = .init(description: first, filename: first, videoSize: 4_000_000_000)
            }
            for line in ["Example S01 COMPLETE 2160p", "4 GB", "34 seeders", "DDP 5.1 | HDR", "Provider"] {
                check(carryOn([headed(line)], floor: 2160, oneName) == headed(line), "a neutral line never refuses: " + line)
            }
            // Words above the file say less than its team.
            let otherTeam = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", path: "other")
            for line in ["1.44 GB (S01 pack)", "42 min | S01 | 1080p", "Half Loop - Season 1, Episode 2", "Title: Half Loop",
                         "Example The Complete Season 1", "Example MULTi S01", "[ Site.net ] Example S01"] {
                check(carryOn([headed(line)], floor: 2160, oneName) == headed(line)
                        && carryOn([otherTeam, headed(line)], floor: 2160, oneName) == headed(line)
                        && carryOn([headed(line), plainRow, otherTeam], floor: 2160, oneName) == plainRow,
                      "the watched team goes first, and its plain row before one under " + line)
            }
            // The heard language comes first, no label second, whether the file or the label names it.
            let spoken = file("Example.S01E02.2160p.WEB-DL.English.HEVC-TeamOne.mkv"), labelled = file(name, path: "h", label: "2160p English")
            for row in [spoken, labelled] {
                check(carryOn([plainRow, row], floor: 2160, oneName) == row && carryOn([row, plainRow], floor: 2160, oneName) == row,
                      "the watched team in the heard language comes before the same file without a label")
            }
            let foreignTeam = file("Example.S01E02.2160p.WEB-DL.English.HEVC-TeamTwo.mkv")
            check(carryOn([foreignTeam, plainRow], floor: 2160, oneName) == plainRow, "a label never beats the watched team")
            let year = file("Example.1978.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv", path: "h")
            check(carryOn([year, plainRow], floor: 2160, oneName) == plainRow, "the watched spelling of the show goes first")
        }
        // One release name per file, and the watched team has nothing: the heard language, then no label, then the rest.
        do {
            let old = previousEntry
            defer { previousEntry = old }
            previousEntry.sourceRow = .init(filename: "Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", videoSize: 4_000_000_000)
            let perFile = CWInstalledSource.Continuity(release: "one|1", language: "en", team: heard.teamKey, grade: heard.grade?.rawValue)
            func other(_ words: String, _ team: String, grade: String = "WEB-DL") -> CoreStream {
                file("Example.S01E02.2160p.\(grade).\(words)HEVC-\(team).mkv", path: team, release: "one|" + team)
            }
            let silent = other("", "TeamTwo"), english = other("English.", "TeamThree"), french = other("French.", "TeamFour")
            let mine = other("", "TeamOne"), rip = other("English.", "TeamFive", grade: "WEBRip")
            for rows in [[silent, french, english], [english, silent, french], [french, english, silent]] {
                check(carryOn(rows, floor: 2160, perFile) == english, "another team in the heard language comes before one without a label")
                check(carryOn(rows + [mine], floor: 2160, perFile) == mine, "the watched team comes before both")
            }
            check(carryOn([rip, silent], floor: 2160, perFile) == silent && carryOn([silent, rip], floor: 2160, perFile) == silent,
                  "a language label does not lift a weaker source")
            check(carryOn([rip], floor: 2160, perFile) == rip, "a press still plays the weaker source when nothing else is there")
            check(carryOn([french], floor: 2160, perFile) == nil, "another team in another language stays out")
            // No team in any name: the same words after the episode number are the best proof of the release.
            previousEntry.sourceRow = .init(filename: "Example.S01E01.2160p.WEB-DL.mkv", videoSize: 4_000_000_000)
            for language in ["en", nil] {
                let bare = CWInstalledSource.Continuity(release: "one|1", language: language, grade: heard.grade?.rawValue)
                let same = file("Example.S01E02.2160p.WEB-DL.mkv", release: "one|2")
                let spoken = file("Example.S01E02.2160p.WEB-DL.English.mkv", path: "y", release: "one|3")
                check(carryOn([same], floor: 2160, bare) == same && carryOn([spoken], floor: 2160, bare) == spoken
                        && carryOn([spoken, same], floor: 2160, bare) == same && carryOn([same, spoken], floor: 2160, bare) == same,
                      "a file without a team goes on, heard language \(language ?? "unknown")")
            }
        }
        // Findings of the last review. Each one opened a wrong file, or none.
        do {
            let old = previousEntry
            defer { previousEntry = old }
            func watchedFile(_ name: String, size: Int64) { previousEntry.sourceRow = .init(filename: name, videoSize: size) }
            // Sizes only compare within one picture and source. A long pilot does not make the next episode a bonus clip.
            for (first, next, big) in [(5_200_000_000, 2_400_000_000, 11_000_000_000), (5_200_000_000, 2_400_000_000, 30_000_000_000),
                                       (750_000_000, 350_000_000, 4_000_000_000), (40_000_000_000, 4_000_000_000, 60_000_000_000)] {
                watchedFile("Example.S01E01.1080p.WEB-DL.HEVC-TeamOne.mkv", size: Int64(first))
                let mine = file("Example.S01E02.1080p.WEB-DL.HEVC-TeamOne.mkv", size: next, label: "1080p", release: "addon|1080p|WEB-DL")
                let huge = file("Example.S01E02.2160p.REMUX.HEVC-TeamTwo.mkv", size: big, path: "big", release: "addon|2160p|REMUX")
                let known = CWInstalledSource.Continuity(release: "addon|1080p|WEB-DL", language: "en", team: heard.teamKey, grade: heard.grade?.rawValue)
                check(carryOn([huge, mine], known) == mine && carryOn([mine, huge], known) == mine,
                      "a \(next) byte episode after \(first) stays the episode beside \(big)")
            }
            watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
            for name in ["Recap", "Sneak.Peek", "Bloopers", "Making.Of"] {
                let clip = file("Example.S01E02.\(name).2160p.WEB-DL.HEVC-TeamOne.mkv", size: 1_500_000_000, path: "clip")
                let full = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000, path: "full")
                let known = previousEntry
                watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
                check(carryOn([clip, full], floor: 2160, oneName) == full && carryOn([full, clip], floor: 2160, oneName) == full,
                      "a \(name) of more than a quarter of the episode is still a clip")
                previousEntry.sourceRow = nil
                check(carryOn([clip, full], floor: 2160, oneName) == full, "a \(name) is a clip without the watched size too")
                previousEntry = known
            }
            for name in ["Recap", "The.Trailer", "The.Promo", "Preview", "Teaser"] {
                let mine = file("Example.S01E02.\(name).2160p.WEB-DL.HEVC-TeamOne.mkv")
                let other = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", path: "y")
                check(carryOn([other, mine], floor: 2160, oneName) == mine, "an episode named \(name) is the episode at its full size")
            }
            // A long bonus clip is still one, unless the episode is called that. A clip never stands for the episode.
            func named(_ episode: String?) -> CWInstalledSource.Continuity {
                .init(release: "addon|2160p|WEB-DL", language: "en", team: heard.teamKey, grade: heard.grade?.rawValue,
                      titles: ["Example"] + (episode.map { [$0] } ?? []))
            }
            let long = file("Example.S01E02.Behind.the.Scenes.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 2_400_000_000)
            let short = file("Example.S01E02.Behind.the.Scenes.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 300_000_000)
            let whole = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", path: "y")
            check(carryOn([long, whole], floor: 2160, named("Two")) == whole && carryOn([long, whole], floor: 2160, named(nil)) == whole,
                  "a long bonus clip of the watched team is not the episode")
            check(carryOn([long, whole], floor: 2160, named("Behind the Scenes")) == long, "an episode called that is")
            let dubbed = file("Example.S01E02.2160p.WEB-DL.French.HEVC-TeamOne.mkv", path: "z")
            check(carryOn([short, dubbed], floor: 2160, named("Two")) == dubbed, "the episode in another language comes before a bonus clip")
            let smaller = file("Example.S01E02.1080p.WEB-DL.HEVC-TeamOne.mkv", path: "z", label: "1080p", release: "addon|1080p|WEB-DL")
            check(carryOn([short, smaller], floor: 2160, named("Two")) == nil && carryOn([short], floor: 2160, named("Two")) == nil,
                  "a bonus clip alone never plays as the episode")
            // The release name can be the only place that tells the language.
            func grouped(_ language: String, team: String) -> CoreStream {
                file("Example.S01E02.2160p.WEB-DL.HEVC-\(team).mkv", path: language + team, release: "addon|2160p|WEB-DL" + language)
            }
            let inEnglish = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL|English", language: "en",
                                                         team: heard.teamKey, grade: heard.grade?.rawValue)
            for language in ["|French", "|Hungarian", "|French|German", "|French, German", "|Hungarian / French"] {
                let mine = grouped(language, team: "TeamOne")
                for other in [grouped("|English", team: "TeamTwo"), grouped("", team: "TeamTwo"), grouped("|Unknown", team: "TeamTwo")] {
                    check(carryOn([mine, other], floor: 2160, inEnglish) == other && carryOn([other, mine], floor: 2160, inEnglish) == other,
                          "a release name that says \(language) comes after another team in the heard language or without a label")
                }
                check(carryOn([mine], floor: 2160, inEnglish) == mine, "it still plays when nothing else is there")
                check(carryOn([grouped(language, team: "TeamTwo")], floor: 2160, inEnglish) == nil, "another team in \(language) stays out")
            }
            for language in ["|Multi", "|Dual Audio", "|English|French", "|French, English", "|French / English", "|Hungarian, English", "|French|Hungarian + English", "|Unknown", ""] {
                let mine = grouped(language, team: "TeamOne")
                check(carryOn([grouped("|English", team: "TeamTwo"), mine], floor: 2160, inEnglish) == mine,
                      "the watched team stays first when its release name says \(language)")
            }
            watchedFile("Example.S01E01.2160p.WEB-DL.mkv", size: 4_000_000_000)
            let unnamed = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL|English", language: "en", grade: heard.grade?.rawValue)
            let onlyFrench = file("Example.S01E02.2160p.WEB-DL.mkv", release: "addon|2160p|WEB-DL|French")
            check(carryOn([onlyFrench], floor: 2160, unnamed) == onlyFrench, "the same file ending without a team plays in another language as the last choice")
            // A language in the name of the show or the episode is no audio label.
            func titled(_ show: String, _ episode: String, _ text: String, team: String = "TeamTwo") -> Bool {
                let words = show.split(separator: " ").joined(separator: ".")
                watchedFile(words + ".S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
                let known = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL", language: "en", team: heard.teamKey,
                                                         grade: heard.grade?.rawValue, titles: [show, episode])
                let row = file(words + ".S01E02.2160p.WEB-DL.HEVC-\(team).mkv", about: text)
                return lookup.select(in: group(lookup.transport, [row]), card: previous, target: noOffset, saved: previousEntry, watched: nil,
                                     prepared: nil, pin: nil, cached: [], title: .init(title: show, season: 1, episode: 2), threshold: 0,
                                     floor: 2160, continuing: known) == row
            }
            for show in ["Russian Doll", "German Doctors", "The Spanish Princess"] {
                check(titled(show, "Two", show + "\nEnglish") && titled(show, "Two", "🎬 " + show), "the show name \(show) is no language")
                check(!titled(show, "Two", show + "\nFrench"), "a real label below \(show) still counts")
            }
            for show in ["Example", "Russian Doll", "The Spanish Princess"] {
                let name = show.split(separator: " ").joined(separator: ".") + ".S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv"
                for text in [show + " (2019)", "🎬 " + show + " (2019)\n🎥 WEB-DL 🎞 HEVC", name + "\n" + show, "📁 " + show + "\n" + name] {
                    check(titled(show, "Two", text), "the text \(text.replacingOccurrences(of: "\n", with: " / ")) names no language")
                }
            }
            check(titled("Example", "Pt 2", "Example S01E02 - Pt 2") && titled("Example", "The French Mistake", "Example S01E02 The French Mistake")
                    && titled("Example", "Hi", "Example S01E02 - Hi"), "the episode name is no language")
            // The link repeats the file name, so the episode name stands there as well.
            for episode in ["Pardon My French", "The German", "Speaking German"] {
                func linked(_ team: String, _ words: String = "") -> CoreStream {
                    file("Example.S01E02.\(episode.replacingOccurrences(of: " ", with: ".")).2160p.WEB-DL.\(words)HEVC-\(team).mkv")
                }
                watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
                let known = named(episode), silent = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", path: "y")
                check(carryOn([linked("TeamTwo")], floor: 2160, known) == linked("TeamTwo"), "the episode \(episode) opens")
                check(carryOn([silent, linked("TeamOne")], floor: 2160, known) == linked("TeamOne"), "the watched team keeps \(episode)")
                check(carryOn([linked("TeamTwo", "French.")], floor: 2160, known) == nil, "a language after the picture still counts in \(episode)")
                var onlyMine = StubPrefs()
                onlyMine.preferredAudioOnly = true
                SourcePreferences.$stub.withValue(onlyMine) { TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                    check(carryOn([silent, linked("TeamOne")], floor: 2160, known) == linked("TeamOne"), "the audio filter knows the episode name \(episode)")
                    check(carryOn([linked("TeamOne", "French.")], floor: 2160, known) == nil, "the audio filter still refuses a dub of \(episode)")
                } }
            }
            let french = file("Russian.Doll.S01E02.2160p.WEB-DL.French.HEVC-TeamTwo.mkv", about: "Russian Doll (2019)")
            let anyDoll = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL", language: "en", titles: ["Russian Doll", "Two"])
            check(!anyDoll.admits(french, cached: []) && anyDoll.admits(french, cached: [], inAnyLanguage: true),
                  "a language in the file name itself still counts beside the show name")
            check(!titled("Example", "Two", "Example S01E02 French") && !titled("Example", "Hi", "Audio: Hindi"), "a label beside the episode still counts")
            // A plain running number has to follow the watched one.
            func running(_ number: String) -> CoreStream {
                file("[SubGroup] Example - \(number) (1080p).mkv", path: number, label: "1080p", release: "addon|1080p|WEB-DL")
            }
            let numbered = CWInstalledSource.Continuity(release: "addon|1080p|WEB-DL", language: nil)
            watchedFile("[SubGroup] Example - 01 (1080p).mkv", size: 4_000_000_000)
            check(carryOn([running("03"), running("02")], numbered) == running("02"), "episode 2 comes after episode 1")
            check(carryOn([running("03")], numbered) == nil, "episode 3 is not the next one")
            watchedFile("[SubGroup] Example - 25 (1080p).mkv", size: 4_000_000_000)
            check(carryOn([running("27"), running("26")], numbered) == running("26") && carryOn([running("02")], numbered) == nil,
                  "a number over all seasons goes on by one, and its own second episode is not the next one")
            func marked(_ name: String) -> CoreStream { file(name, path: "marked", label: "1080p", release: "addon|1080p|WEB-DL") }
            check(carryOn([marked("[SubGroup] Example S1 - 02 (1080p).mkv")], numbered) != nil, "the season in the name confirms the episode number")
            check(carryOn([marked("[SubGroup] Example S2 - 02 (1080p).mkv")], numbered) == nil
                    && carryOn([marked("[SubGroup] Example 2nd Season - 26 (1080p).mkv")], numbered) == nil, "another season in the name does not")
            watchedFile("[SubGroup] Example S2 - 01 (1080p).mkv", size: 4_000_000_000)
            check(carryOn([marked("[SubGroup] Example S2 - 02 (1080p).mkv")], numbered) != nil, "files can count their seasons differently from the catalogue")
            // The number can stand without a dash, and the episode name can follow it.
            for form in ["Example S2 - %@ - Some Title.mkv", "Example S2 - %@ Some Title.mkv", "Example S2 %@.mkv"] {
                func numberedFile(_ number: String) -> CoreStream { marked(form.replacingOccurrences(of: "%@", with: number)) }
                watchedFile(form.replacingOccurrences(of: "%@", with: "01"), size: 4_000_000_000)
                check(carryOn([numberedFile("03"), numberedFile("02")], numbered) == numberedFile("02")
                        && carryOn([numberedFile("03")], numbered) == nil, "episode 3 is not the next one in " + form)
            }
            // The last file was named another way. The season in the name then says which number is right.
            let secondSeason = AppleCWCard.Target(id: noOffset.id, seconds: nil, episode: .init(id: noOffset.id, season: 2, episode: 2))
            func inSeasonTwo(_ rows: [CoreStream]) -> CoreStream? {
                let old = previousEntry
                defer { previousEntry = old }
                previousEntry.season = 2
                watchedFile("Example.S02E01.1080p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
                return lookup.select(in: group(lookup.transport, rows), card: previous, target: secondSeason, saved: previousEntry,
                                     watched: nil, prepared: nil, pin: nil, cached: [], title: .init(title: "Example", season: 2, episode: 2),
                                     threshold: 0, floor: 1080, continuing: numbered)
            }
            let second = marked("[SubGroup] Example S2 - 02 [1080p].mkv"), third = marked("[SubGroup] Example S2 - 03 [1080p].mkv")
            let overall = marked("[SubGroup] Example S2 - 14 [1080p].mkv")
            check(inSeasonTwo([third, second]) == second && inSeasonTwo([third]) == nil, "episode 3 of the named season is not the next one")
            check(inSeasonTwo([overall]) == overall && inSeasonTwo([overall, second]) == second, "a number over all seasons still counts")
            // The watched file had numbers of its own. The add-on's file with exactly the wanted episode still opens, last.
            func following(_ watched: String, _ from: (Int, Int), _ to: (Int, Int), _ names: [String]) -> String? {
                let old = previousEntry
                defer { previousEntry = old }
                (previousEntry.season, previousEntry.episode) = from
                watchedFile(watched, size: 4_000_000_000)
                return lookup.select(in: group(lookup.transport, names.map(marked)), card: previous,
                                     target: .init(id: noOffset.id, seconds: nil, episode: .init(id: noOffset.id, season: to.0, episode: to.1)),
                                     saved: previousEntry, watched: nil, prepared: nil, pin: nil, cached: [],
                                     title: .init(title: "Example", season: to.0, episode: to.1), threshold: 0, floor: 1080,
                                     continuing: numbered)?.behaviorHints?.filename
            }
            let web = ".1080p.WEB-DL.H264-"
            for (label, from, to, right, own) in [
                ("S08E20", (7, 1), (7, 2), "S07E02", "S08E21"), ("S01E143", (7, 1), (7, 2), "S07E02", "S01E144"),
                ("S01E13", (2, 1), (2, 2), "S02E02", "S01E14"), ("S01E24", (2, 12), (3, 1), "S03E01", "S01E25"),
                ("S2004E05", (2, 5), (2, 6), "S02E06", "S2004E06"), ("S01E13", (0, 1), (0, 2), "S00E02", "S01E14"),
                ("S01E04", (1, 5), (1, 6), "S01E06", "S01E05")
            ] {
                let watched = "Example." + label + web + "TeamOne.mkv"
                for team in ["TeamOne", "TeamTwo"] {
                    let plain = "Example." + right + web + team + ".mkv", counted = "Example." + own + web + team + ".mkv"
                    check(following(watched, from, to, [plain]) == plain, "only \(right) of \(team) is there after \(label)")
                    check(following(watched, from, to, [plain, counted]) == counted, "the numbers of \(label) go on first")
                }
                let wrong = "Example.S0\(to.0)E0\(to.1 + 1)" + web + "TeamOne.mkv"
                check(following(watched, from, to, [wrong]) == nil, "the episode after the wanted one stays out after \(label)")
            }
            // A bare number says less than the exact label. "112" is season 1, episode 12 and counts nothing over all seasons.
            let exact = "Example.S02E02" + web + "TeamTwo.mkv"
            for loose in ["Example.102" + web + "TeamThree.mkv", "Example.E13" + web + "TeamThree.mkv"] {
                check(following("Example.S02E01" + web + "TeamOne.mkv", (2, 1), (2, 2), [loose, exact]) == exact, loose + " comes after the exact label")
            }
            let fourth = "[TeamTwo] Example - 04 (1080p).mkv", first = "Example.S02E01" + web + "TeamTwo.mkv"
            check(following("Example.103" + web + "TeamOne.mkv", (1, 3), (1, 4), [fourth]) == fourth, "103 is season 1, episode 3")
            check(following("example.112" + web + "TeamOne.mkv", (1, 12), (2, 1), ["example.113" + web + "TeamOne.mkv", first]) == first,
                  "113 does not open season 2")
            // A new season can start its numbers again in a folder of its own.
            func afterwards(_ season: Int, _ episode: Int, _ last: (season: Int, number: Int), _ rows: [CoreStream]) -> CoreStream? {
                let old = previousEntry
                defer { previousEntry = old }
                previousEntry.season = last.season
                previousEntry.episode = last.season == season ? episode - 1 : 12
                watchedFile("[SubGroup] Example - \(last.number) (1080p).mkv", size: 4_000_000_000)
                return lookup.select(in: group(lookup.transport, rows), card: previous,
                                     target: .init(id: noOffset.id, seconds: nil, episode: .init(id: noOffset.id, season: season, episode: episode)),
                                     saved: previousEntry, watched: nil, prepared: nil, pin: nil, cached: [],
                                     title: .init(title: "Example", season: season, episode: episode), threshold: 0, floor: 1080,
                                     continuing: numbered)
            }
            func filed(_ folder: String, _ number: String) -> CoreStream {
                let name = "[SubGroup] Example - \(number) (1080p).mkv"
                return file(name, path: number, label: "1080p", release: "addon|1080p|WEB-DL", about: folder + "\n" + name)
            }
            for folder in ["Example Seasons 2 and 3", "Example Seasons 2 through 4", "Example Season 2 to 4", "Example Seasons 2, 3", "Example S2 3 4",
                           "Example Season 2-4", "Example S2, S3", "Example S1 + S2", "Example Seasons 2 & 3"] {
                check(afterwards(2, 1, (1, 12), [filed(folder, "01")]) == nil, "file 01 can belong to another season in " + folder)
            }
            for folder in ["Example Season 2", "Example S2", "Example 2nd Season", "Example Season 2 - 2025", "Example Season 2 (2025) 1080p",
                           "Example S2 - 12 episodes", "Example.S2.1080p.WEB-DL.DDP5.1.H.264-SubGroup", "Example S2 [1080p]\n👤 12 💾 1.4 GB",
                           "Example S02 (01-12) [1080p]", "Example Season 2 12 Episodes", "Example Season 2 Part 1", "Example Season 2 (Part 1 + Part 2)",
                           "Example Season 2 (Parts 1-2)", "Example S2 Part 1, Part 2", "Example (Season 2 + OVA) [1080p]", "Example Season 2 [BD] + Specials",
                           "Example Season 2 and OVA", "Example Season 2 (w/ Extras)", "Example Season 2, Movie", "Example S2 [DV P8] (2025-10-12)",
                           "Example Season 2 (12 + 1 OVA)", "Example Season 2 (13 Episodes + 3 Specials)", "Example Season 2 + All Extras",
                           "Example Season 2 (w/OVA)", "Example Season 2 plus OVA", "Example Season 2 with 2 OVAs", "Example S2 [H 265 - 10 bit]",
                           "Example S2 [8-10 Mbps]", "Example S2 [DCI-P3]", "Example Season 2 (24-25 min)", "Example Season 2 (Part 1 + Part 2)/Part 1"] {
                let first = filed(folder, "01")
                check(afterwards(2, 1, (1, 12), [first]) == first, "the first file in \(folder) opens after the last one of season 1")
                check(afterwards(2, 1, (1, 12), [filed(folder, "02")]) == nil && afterwards(2, 1, (1, 12), [filed("Example Season 1", "01")]) == nil
                        && afterwards(2, 1, (1, 12), [running("01")]) == nil, "no other first file opens after season 1")
                let next = filed(folder, "25"), again = filed(folder, "13")
                check(afterwards(2, 13, (2, 24), [again]) == nil && afterwards(2, 13, (2, 24), [again, next]) == next,
                      "inside a season the running number goes on in " + folder)
            }
            // A later part, an OVA and episodes 13 to 24 can start at 01 too, so there it is not the first file of the season.
            let labelledFirst = marked("Example.S02E01.1080p.WEB-DL.HEVC-TeamTwo.mkv")
            func opensOnlyLabelled(_ other: CoreStream) -> Bool {
                afterwards(2, 1, (1, 12), [other]) == nil && afterwards(2, 1, (1, 12), [other, labelledFirst]) == labelledFirst
                    && afterwards(2, 1, (1, 12), [labelledFirst, other]) == labelledFirst
            }
            for folder in ["Example Season 2 Part 2", "Example (Season 2 Part II) [1080p]", "Example S02 [1080p] Pt. 2", "Example S2 P2", "Example Season 2, Part Two",
                           "Example 2nd Season Second Cour", "Example Season 2 Second Half", "Example Season 2 Vol. 3", "Example Season 2 Part 2 + OVA",
                           "Example Season 2 (13-24)", "Example S2 [1080p][E13-E24]", "Example Season 2 [13 ~ 24]", "Example Season 2 OVA", "Example S2 [1080p] (OVAs)",
                           "Example 2nd Season Specials", "Example Season 2/Extras", "Example Season 2 - Movie", "Example Season 2 Recap", "Example Season 2 Mini Anime",
                           "Example Season 2 OVA Part 1", "Example OVA Season 2", "Example Season 2 (Part 1 + Part 2)/Part 2",
                           "Example Season 2 (Part 1 + Part 2) \u{2508}\u{27A4} Part 2", "Example Season 2 (Part 1 + Part 2)/OVA", "Example S02 Parte 2",
                           "Example S02 Partie 2", "Example S02 Teil 2", "Example Season 2 [13-24END]", "Example Season 2 (13 to 24)", "Example Season 2 (Ep 13 - Ep 24)",
                           "Example Season 2 (5-8)", "Example Season 2 Part 2 Vol. 1", "Example Season 2 Latter Half", "Example 2nd Cour [Season 2]",
                           "Example Part 2 (S2)", "Example Season 2 Omake"] {
                check(opensOnlyLabelled(filed(folder, "01")), "file 01 is not the first of season 2 in " + folder)
            }
            for name in ["[SubGroup] Example Season 2 Part 2 - 01 (1080p).mkv", "[SubGroup] Example S2 OVA - 01 (1080p).mkv",
                         "[SubGroup] Example - 01 [OVA].mkv", "[SubGroup] Example - 01 (Part 2).mkv"] {
                check(opensOnlyLabelled(file(name, path: "part", label: "1080p", release: "addon|1080p|WEB-DL", about: "Example Season 2\n" + name)),
                      "the season folder does not make this the first file of season 2: " + name)
            }
            // The season in the name of the file, with words that change nothing, does not stand in the way of its folder.
            for name in ["[SubGroup] Example S2 (2025) - 01.mkv", "[SubGroup] Example S2 [1080p] - 01.mkv", "[SubGroup] Example Season 2 Dual Audio - 01.mkv",
                         "[SubGroup] Example Season 2 Part 1 - 01.mkv", "[SubGroup] Example S2 v2 - 01.mkv"] {
                let first = file(name, path: "named", label: "1080p", release: "addon|1080p|WEB-DL", about: "Example (Season 2)\n" + name)
                check(afterwards(2, 1, (1, 12), [first]) == first, "the first file of its season folder opens: " + name)
            }
            // However the name joins the season and the number, they belong together, and later numbers do not count.
            for form in ["Example.S02.%@.1080p.mkv", "Example.S02.-.%@.1080p.mkv", "Example S02-%@ 1080p.mkv", "Example_S02_%@_1080p.mkv",
                         "Example S2   %@ 1080p.mkv", "Example S02 %@ - 2024 [1080p].mkv", "Example S02 - %@ - Part 2 - 45 (1080p).mkv",
                         "Example S2 - %@ - 03 - War (1080p).mkv", "Example (S2) - %@ [1080p].mkv", "Example [S02] %@ [1080p].mkv",
                         "Example.S02.%@.DDP.5.1.1080p.mkv", "Example.S02.%@.5.1.1080p.mkv", "Example.S02.%@v2.1080p.mkv",
                         "Example Season 2 - %@ - 45 (1080p).mkv", "Example.Season.2.%@.1080p.mkv", "Example-S02-%@-1080p.mkv",
                         "Example S02 [%@] [1080p].mkv", "Example S02 (%@v2) [1080p].mkv", "Example S2 #%@ [1080p].mkv",
                         "Example S2 · %@ [1080p].mkv", "Example.S02.%@of12.1080p.mkv", "Example S2 - %@ - 02 [1080p].mkv"] {
                let right = marked(form.replacingOccurrences(of: "%@", with: "02")), wrong = marked(form.replacingOccurrences(of: "%@", with: "03"))
                check(inSeasonTwo([wrong]) == nil && inSeasonTwo([wrong, second]) == second, "episode 3 is not the next one in " + form)
                check(inSeasonTwo([right]) == right && inSeasonTwo([wrong, right]) == right, "episode 2 opens in " + form)
            }
            // Words between the season and the number: it can start again there, so it only loses to the same name with the right one.
            for form in ["Example Season 2 Part 2 - %@ (1080p).mkv", "Example S02 Vol. 1 - %@ [1080p].mkv", "Example S2 Chapter %@ [1080p].mkv"] {
                let right = marked(form.replacingOccurrences(of: "%@", with: "02")), wrong = marked(form.replacingOccurrences(of: "%@", with: "03"))
                check(inSeasonTwo([wrong, right]) == right && inSeasonTwo([right, wrong]) == right, "episode 2 comes before episode 3 in " + form)
                check(inSeasonTwo([wrong]) == wrong, "alone it still opens: " + form)
                let labelled = marked("Example.S02E02.1080p.WEB-DL.HEVC-TeamTwo.mkv")
                check(inSeasonTwo([wrong, second]) == second && inSeasonTwo([wrong, labelled]) == labelled
                        && inSeasonTwo([labelled, wrong]) == labelled, "a file that names the episode comes before " + form)
                // Next to the watched file of the same name the number is clear again.
                watchedFile(form.replacingOccurrences(of: "%@", with: "01"), size: 4_000_000_000)
                check(carryOn([wrong, right], numbered) == right && carryOn([wrong], numbered) == nil, "it counts on from the watched " + form)
            }
            let plainThird = marked("[SubGroup] Example - 03 (1080p).mkv")
            check(inSeasonTwo([plainThird, second]) == second && inSeasonTwo([plainThird]) == plainThird,
                  "a number without a season comes after the file that names season and episode")
            let label = marked("Example.S02E02.Part.1.-.Chapter.3.1080p.mkv")
            check(inSeasonTwo([label, marked("[OtherGroup] Example - 04 (1080p).mkv")]) == label, "the label counts before a chapter number")
            for form in ["Example.S02E02.Part.1.-.Chapter.3.1080p.mkv", "Example S02E02 - 45 - Title [1080p].mkv",
                         "Example Season 2 Episode 02 - 45 [1080p].mkv", "Example 2x02 - 45 (1080p).mkv"] {
                check(CWInstalledSource.runningNumber(form) == nil && CWInstalledSource.looseNumber(form) == nil, "no other number in " + form)
            }
            // These numbers are no episode: sound, a range, a half episode, the year, the picture.
            for name in ["Example.S02.5.1.1080p.mkv", "Example S02 - 01-12 (1080p).mkv", "Example S02 03.5 [1080p].mkv",
                         "Example.S02.2019.1080p.mkv", "Example.S02.720p.mkv", "Example S02 10bit 1080p.mkv", "Example S01-03 COMPLETE 1080p", "Example S02 720 x265.mkv",
                         "Example S02 [5.1] 1080p.mkv", "Example S2.5 - 03 [1080p].mkv", "Example S01+02 1080p.mkv", "Example S02 (2019) 1080p.mkv"] {
                check(CWInstalledSource.seasonNumber(name) == nil, "no episode number in " + name)
            }
            // A folder of another season above a file that names none comes after every other file.
            for folder in ["Example Season 2", "Example S2", "Example 2nd Season", "Example OVA", "Season 2"] {
                for form in ["%@\n%@", "📁 %@\n📄 %@", "%@ | %@"] {
                    func inFolder(_ folder: String, _ name: String) -> CoreStream {
                        file(name, path: "folder", label: "1080p", release: "addon|1080p|WEB-DL",
                             about: String(format: form, folder, name))
                    }
                    let name = "[SubGroup] Example - 02 (1080p).mkv"
                    watchedFile("[SubGroup] Example - 01 (1080p).mkv", size: 4_000_000_000)
                    let elsewhere = inFolder(folder, name), plain = running("02")
                    let otherTeam = marked("[OtherGroup] Example - 02 [1080p].mkv")
                    check(carryOn([elsewhere, plain], numbered) == plain && carryOn([elsewhere, otherTeam], numbered) == otherTeam,
                          "a file under \(folder) comes after the file of this season")
                    for fine in ["Example Season 1", "Example S01-S03", "Example Season 1-3", "Example Season 1 + OVA"] {
                        let mine = inFolder(fine, name)
                        check(carryOn([mine], numbered) == mine && carryOn([elsewhere, mine], numbered) == mine,
                              "a folder \(fine) holds this season, \(folder) does not")
                    }
                }
            }
            watchedFile("[SubGroup] Example S2 - 01 (1080p).mkv", size: 4_000_000_000)
            previousEntry.sourceRow = nil
            check(carryOn([running("03"), running("02")], numbered) == running("02") && carryOn([running("03")], numbered) == nil,
                  "without the watched file's name the first season still goes by its number")
            // The row that shows the name of the series comes before one under another heading.
            watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
            func headed(_ line: String, _ path: String) -> CoreStream {
                let name = "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv"
                return file(name, path: path, about: "\(line)\n\(name)")
            }
            let abroad = headed("Example UK S01E02", "abroad"), home = headed("Example S01E02", "home")
            check(carryOn([abroad, home], floor: 2160, oneName) == home && carryOn([home, abroad], floor: 2160, oneName) == home,
                  "the show's own row comes before one that names another country")
            // An upscaled picture and another year are not the watched release.
            watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
            let real = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", path: "real")
            for word in ["AI.Upscaled", "Upscaled", "AI.Enhanced"] {
                let scaled = file("Example.S01E02.2160p.\(word).WEB-DL.HEVC-TeamOne.mkv")
                check(carryOn([scaled, real], floor: 2160, oneName) == real && carryOn([scaled], floor: 2160, oneName) == scaled,
                      "a real picture comes before one marked \(word)")
            }
            watchedFile("Example.2004.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
            let remade = file("Example.1978.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv")
            let right = file("Example.2004.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv")
            let yearless = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv")
            check(carryOn([remade], floor: 2160, oneName) == nil && carryOn([remade, right], floor: 2160, oneName) == right
                    && carryOn([yearless], floor: 2160, oneName) == yearless, "a file of another year is another show")
            // With full proof only a bonus clip of the watched team is left. The whole answer has the episode.
            watchedFile("Example.S01E01.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 4_000_000_000)
            let sure = WatchedRelease(installed: [(primary, "Same name")], profile: viewer, installation: token, addon: "Same name",
                                      release: "fixture", language: "en", resolution: 2160, measured: 2160, instant: true,
                                      sourceGrade: heard.grade?.rawValue)!
            let mark = CWInstalledSource.Continuity(release: "fixture", language: "en", team: heard.teamKey, grade: heard.grade?.rawValue)
            let clip = file("Example.S01E02.Behind.the.Scenes.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 300_000_000, label: "2160p English", release: "fixture")
            let full = file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv", label: "2160p English", release: "other")
            check(limited(group(lookup.transport, [clip, full]), previous, noOffset, previousEntry, sure, floor: 2160, edition: mark) == nil
                    && carryOn([clip, full], floor: 2160, mark) == full, "a bonus clip does not stand for the episode, with full proof either")
        }
        // A pack folder holds the episode when its range does. The file still has to name the right one.
        func located(_ folder: String, _ name: String) -> Bool {
            AppleCWCard.permitsMediaLocation(URL(string: "https://cdn.invalid/")!.appendingPathComponent(folder)
                .appendingPathComponent(name), season: 1, episode: 2, filename: name)
        }
        let packed = "Example.S01E02.2160p.WEB-DL.HEVC-Group.mkv"
        for folder in ["Example S01 EP01-08", "Example S01 EP01-EP08", "Example S01E01-E08", "Example S01 E01-E08 2160p",
                       "Example S01 EP01 to EP08", "Example S01"] {
            check(located(folder, packed), "the episode plays from the folder " + folder)
            check(!located(folder, "Example.S01E03.2160p.WEB-DL.HEVC-Group.mkv") && !located(folder, "Example.EP03.mkv"),
                  "another episode does not play from the folder " + folder)
        }
        for folder in ["Example S01 EP03-08", "Example S02 EP01-08", "Example S01 EP01", "Example S01E01", "Example S01 EP08-01"] {
            check(!located(folder, packed), "the folder " + folder + " does not hold the episode")
        }
        check(carryOn([file("Example.S01E02.Behind.the.Scenes.2160p.WEB-DL.HEVC-TeamOne.mkv", size: 300_000_000),
                       file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv")], floor: 2160, oneName)
                == file("Example.S01E02.2160p.WEB-DL.HEVC-TeamTwo.mkv"), "an extra of the watched team is not the episode")
        // The watched file shows no team the app can read, for example because the sound comes last.
        let plain = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL", language: "en", grade: heard.grade?.rawValue)
        for ending in ["2160p.WEB-DL.x265.10bit.HDR.DDP5.1-NTb.mkv", "2160p.WEB-DL.H265-ETHEL[EZTVx.to].mkv"] {
            previousEntry.sourceRow = .init(filename: "Example.S01E01.Arrival." + ending, videoSize: 4_000_000_000)
            let next = file("Example.S01E02.Departure." + ending)
            let other = file("Example.S01E02.2160p.WEB-DL.DV.HDR.H.265.DDP5.1.Atmos-Others.mkv", size: 5_000_000_000)
            check(carryOn([other, next], floor: 2160, plain) == next && carryOn([next, other], floor: 2160, plain) == next,
                  "the same ending comes first: " + ending)
            check(carryOn([other], floor: 2160, plain) == other, "another ending of the release still plays")
            let known = WatchedRelease(installed: [(primary, "Same name")], profile: viewer, installation: token, addon: "Same name",
                                       release: "fixture", language: "en", resolution: 2160, measured: 2160, instant: true,
                                       sourceGrade: heard.grade?.rawValue)!
            let fixture = CWInstalledSource.Continuity(release: "fixture", language: "en", grade: heard.grade?.rawValue)
            func proven(_ rows: [CoreStream]) -> CoreStream? {
                limited(group(lookup.transport, rows), previous, noOffset, previousEntry, known, floor: 2160, edition: fixture)
            }
            let labelled = [other, next].map {
                file($0.behaviorHints?.filename ?? "", size: Int($0.behaviorHints?.videoSize ?? 0), label: "2160p English", release: "fixture")
            }
            check(proven(labelled) == labelled[1] && proven(labelled.reversed()) == labelled[1] && proven([labelled[0]]) == labelled[0],
                  "with full proof the same ending comes first too")
        }
        previousEntry.sourceRow = nil
        // The add-on puts the language in the release name: the watched team without a label comes before another team.
        let englishName = CWInstalledSource.Continuity(release: "addon|2160p|WEB-DL|English", language: "en",
                                                       team: heard.teamKey, grade: heard.grade?.rawValue)
        check(carryOn([fixed("|English", team: "TeamTwo", words: "English."), fixed("")], floor: 2160, englishName) == fixed(""),
              "the watched team without a label comes before another team in the heard language")
        let french = fixed("|French", words: "French.")
        check(carryOn([french], floor: 2160, perLanguage) == french, "the watched team plays in another language")
        check(carryOn([french, fixed("", team: "TeamTwo")], floor: 2160, perLanguage) == fixed("", team: "TeamTwo"),
              "another team without a language label comes before another language")
        for (reason, row) in [("another team", fixed("|French", team: "TeamTwo", words: "French.")),
                              ("another episode", fixed("|French", words: "French.", episode: 3)),
                              ("a lower resolution", fixed("|French", words: "French.", height: 1080))] {
            check(carryOn([row], floor: 2160, perLanguage) == nil, "another language never brings " + reason)
        }
        check(carryOn([fixed("|English", team: "TeamTwo", words: "French.")], floor: 2160, perLanguage) == nil,
              "the shared release name alone does not make another team the watched one")
        // A complete record must not refuse what an incomplete one plays. The add-on answers the exact episode with
        // 85 other releases and six files of the watched one that name no language.
        let crowd = (0..<85).map { member(2, language: "English.", path: "crowd\($0)", release: "elsewhere\($0)") }
        let six = (0..<6).map { member(2, team: "TeamOne", path: "six\($0)") }
        let reply = group(lookup.transport, crowd + six)
        check(limited(reply, previous, noOffset, previousEntry, selectedEdition, floor: 2160) == nil,
              "six unlabelled files prove nothing, so the strict choice stays open")
        for record in [selectedEdition, nil] {
            let played = limited(reply, previous, noOffset, previousEntry, record, floor: 2160, continuing: watching)
            check(played.map(six.contains) == true, "a press on Up Next plays a file of the watched release")
        }
        func offer(_ link: String, name: String = "4K", file: String? = "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv",
                   release: String = "fixture", about: String? = nil) -> CoreStream {
            var hints: [String: Any] = ["bingeGroup": release]
            hints["filename"] = file
            var row: [String: Any] = ["url": link, "name": name, "behaviorHints": hints]
            row["description"] = about
            return stream(row)
        }
        let usual = "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv"
        for (shape, row) in [
            ("a text that repeats the release name", offer("https://cdn.invalid/a.mkv", about: "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne\n3 GB")),
            ("a link without a file name", offer("https://addon.invalid/playback/a1b2c3d4e2f")),
            ("a long resolve link", offer("https://addon.invalid/resolve/service/KEY/abc/null/0/" + usual)),
            ("another port", offer("https://cdn.invalid:8443/m/" + usual)),
            ("a server at home", offer("http://192.168.1.5:3000/m/" + usual)),
            ("a link with its own keys", offer("https://cdn.invalid/m/" + usual + "?key=abc123&d=77")),
            ("no resolution anywhere", offer("https://cdn.invalid/a.mkv", name: "WEB", file: "Example.S01E02.WEB-DL.mkv")),
            ("a file name without its ending", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne")),
            ("the file name only in the text", offer("https://cdn.invalid/d/abc2.mkv", file: nil, about: usual)),
            ("a link that spells the name differently", offer("https://cdn.invalid/m/Example.S01E02.2160p.WEB-DL.x265.TeamOne.mkv", file: "Example S01E02 (2160p WEB-DL x265 TeamOne).mkv")),
            ("another container", offer("https://cdn.invalid/m/Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mp4")),
            ("another rip", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p.WEBRip.HEVC-TeamOne.mkv")),
            ("high definition sound", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p.REMUX.DTS-HD.MA.5.1-TeamOne.mkv")),
            ("a frame rate behind the watched height", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p60.WEB-DL.mkv")),
            ("a season folder and its own episode file", offer("https://cdn.invalid/S01/E02.mkv")),
            ("a storage key that looks like an episode", offer("https://cdn.invalid/s01/e9f3/" + usual)),
            ("a spaced episode label", offer("https://cdn.invalid/a.mkv", file: "Example.S01.E02.2160p.WEB-DL.mkv")),
            ("the list of its season pack", offer("https://cdn.invalid/a.mkv", about: "Example S01 E01-E10 2160p")),
            ("a mixed language label", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p.WEB-DL.MULTi.TRUEFRENCH.mkv")),
        ] {
            check(limited(group(lookup.transport, crowd + [row]), previous, noOffset, previousEntry, selectedEdition,
                          floor: 2160, continuing: watching) == row, "the watched release plays with " + shape)
        }
        // A series that its files spell differently from the catalogue. The last file is the witness.
        for (watchedName, nextName, accepted) in [
            ("The.Example.US.S01E01.2160p.WEB-DL.mkv", "The.Example.US.S01E02.2160p.WEB-DL.mkv", true),
            ("Das.Beispiel.S01E01.2160p.WEB-DL.mkv", "Das.Beispiel.S01E02.2160p.WEB-DL.mkv", true),
            ("Das.Beispiel.S01E01.2160p.WEB-DL.mkv", "Beispielhaft.S01E02.2160p.WEB-DL.mkv", false),
            ("Example.S01E01.2160p.WEB-DL.mkv", "Different.Show.S01E02.2160p.WEB-DL.mkv", false),
            ("The.Dark.Woods.S01E01.2160p.WEB-DL.mkv", "Woods.S01E02.2160p.WEB-DL.mkv", false),
            ("Snow.House.Stories.S01E01.2160p.WEB-DL.mkv", "Snow.House.S01E02.2160p.WEB-DL.mkv", false),
            ("[Team] Das Beispiel S01E01 [2160p].mkv", "[Team] Das Beispiel S01E02 [2160p].mkv", true),
            ("Das Beispiel (2019) - S01E01 - Anfang.2160p.mkv", "Das Beispiel (2019) - S01E02 - Weiter.2160p.mkv", true),
        ] {
            let last = offer("https://cdn.invalid/b.mkv", file: watchedName)
            let row = offer("https://cdn.invalid/a.mkv", file: nextName)
            var entry = previousEntry
            entry.qualityText = StreamRanking.signature(last)
            entry.playedRelease = CWPlayedRelease(stream: last, installation: token)
            func plays(_ entry: LastStreamStore.Entry) -> Bool {
                limited(group(lookup.transport, crowd + [row]), previous, noOffset, entry, selectedEdition,
                        floor: 2160, continuing: .init(release: "fixture", language: "en")) == row
            }
            check(plays(entry) == accepted, "the last file names the series: " + nextName)
            // A record from an earlier version kept the text alone. A name with spaces has no certain start there.
            entry.playedRelease = nil
            check(plays(entry) == (accepted && !nextName.contains(" ")), "an older record names the series: " + nextName)
            entry.qualityText = "4k\n" + watchedName.lowercased()
            check(plays(entry) == accepted, "an older record with the name on its own line: " + nextName)
        }
        // The same file listed twice is still one file to play.
        for twins in [
            [offer("https://cdn.invalid/a.mkv", file: usual), offer("https://cdn.invalid/a.mkv", name: "4K WEB", file: usual)],
            [offer("https://cdn.invalid/m/" + usual + "?sig=a"), offer("https://cdn.invalid/m/" + usual + "?sig=b")],
        ] {
            check(limited(group(lookup.transport, crowd + twins), previous, noOffset, previousEntry, selectedEdition,
                          floor: 2160, continuing: watching).map(twins.contains) == true, "a file listed twice plays once")
        }
        for (reason, row) in [
            ("another episode", offer("https://cdn.invalid/a.mkv", file: "Example.S01E03.2160p.WEB-DL.mkv")),
            ("a lower resolution", offer("https://cdn.invalid/a.mkv", name: "1080p", file: "Example.S01E02.1080p.WEB-DL.mkv")),
            ("another release in another language", offer("https://cdn.invalid/a.mkv", file: "Example.S01E02.2160p.WEB-DL.French.mkv", release: "elsewhere")),
            ("a sample", offer("https://cdn.invalid/sample.mkv", file: "Example.S01E02.2160p.sample.mkv")),
            ("a file the service has yet to download", offer("https://cdn.invalid/a.mkv", name: "[RD download] 4K")),
            ("a season folder with another episode file", offer("https://cdn.invalid/S01/E03.mkv")),
            ("a spelled out folder with another episode file", offer("https://cdn.invalid/Season%201/Episode%203.mkv")),
            ("a lower height with a frame rate", offer("https://cdn.invalid/a.mkv", name: "WEB", file: "Example.S01E02.1080p60.WEB-DL.mkv")),
            ("another episode with a separated label", offer("https://cdn.invalid/a.mkv", file: "Example.S01.E03.2160p.mkv")),
            ("another season with a separated label", offer("https://cdn.invalid/a.mkv", file: "Example.S02 E02.2160p.mkv")),
            ("another series from another release", offer("https://cdn.invalid/a.mkv", file: "Elsewhere.S01E02.2160p.WEB-DL.mkv", release: "elsewhere")),
        ] {
            check(limited(group(lookup.transport, [row]), previous, noOffset, previousEntry, selectedEdition,
                          floor: 2160, continuing: watching) == nil, "Up Next never plays " + reason)
        }
        let swarmHash = String(repeating: "c", count: 40)
        let swarm = stream(["infoHash": swarmHash, "fileIdx": 0, "name": "English 1080p",
                            "behaviorHints": ["filename": "Example.S01E02.1080p.English.mkv", "bingeGroup": "fixture"]])
        check(carryOn([swarm]) == nil && carryOn([swarm], cached: [swarmHash]) == swarm,
              "a peer transfer only when the service already holds it")
        check(carryOn([prior]) == nil && carryOn([link("sig=next&exp=4102444800", name: "English 1080p",
                                                      file: "Different.Show.S01E02.1080p.mkv")]) == nil,
              "never the finished episode or another title")
        check(limited(group(lookup.transport, [better]), resume, sameEpisode, known, continuing: watching) == nil,
              "a press in the middle of an episode still needs its own file")
        let pinned = SourcePin(installation: PlaybackInstallation.pinToken(for: primary, profile: viewer),
                               addon: "Same name", quality: "1080p", flavor: "", bingeGroup: "fixture")
        func keeps(_ pin: SourcePin, _ scope: SourcePinScope, base: String? = primary, release: String? = "fixture") -> Bool {
            AppleCWCard.keepsPin(.init(pin: pin, scope: scope, profile: viewer), base: base, release: release)
        }
        check(keeps(pinned, .entry) && keeps(pinned, .global, release: nil), "a pin on what was playing keeps its link")
        check(!keeps(pinned, .entry, release: "other") && !keeps(pinned, .entry, release: nil) &&
              !keeps(pinned, .global, base: other) && !keeps(pinned, .global, base: nil),
              "a pin on something else needs a fresh choice")
        let reused = link("sig=old&exp=4102444800", name: "English 1080p")
        check(limited(group(lookup.transport, [reused]), previous, noOffset, previousEntry, proof) == nil,
              "a new episode label cannot make the previous episode's exact address safe")
        let wrong = link("sig=next&exp=4102444800", name: "English 1080p", file: "Different.Show.S01E02.1080p.mkv")
        check(limited(group(lookup.transport, [wrong]), previous, noOffset, previousEntry, proof) == nil,
              "an explicit title contradiction overrides matching release and episode numbers")
        func panel(_ scoped: [CoreStreamSourceGroup] = [], episode: Int = 2, service: String = "Same name",
                   owner: String? = token, address: String? = nil) -> WatchedRelease.Panel? {
            WatchedRelease.resumeEvidence(titleID: "fixture", videoID: "episode-two", scopedGroups: scoped,
                stream: successor, url: URL(string: address ?? successor.url!), resolvedHash: nil, profile: viewer,
                installation: owner, installed: [(primary, "Same name")], suppliedBy: service, season: 1, episode: episode)
        }
        check(panel()?.groups.isEmpty == true && panel()?.evidence == [group(primary, [successor])],
              "the player retains the verified one-provider row before its panel arrives")
        check(panel(episode: 3) == nil && panel(service: "Other") == nil && panel(owner: nil) == nil &&
              panel(address: prior.url) == nil && panel([group(primary, [prior])]) == nil,
              "a missing installation, changed URL, wrong episode or conflicting panel cannot create proof")
        for (file, proven) in [("S07E143", true), ("S01E143", true), ("S08E20", true), ("S07E01", true), ("S07E02", false), ("S07E03", false)] {
            let row = link("sig=own&exp=4102444800", file: "Example.\(file).1080p.English.mkv")
            let proof = WatchedRelease.resumeEvidence(titleID: "fixture", videoID: "episode", scopedGroups: [],
                stream: row, url: URL(string: row.url!), resolvedHash: nil, profile: viewer, installation: token,
                installed: [(primary, "Same name")], suppliedBy: "Same name", season: 7, episode: 1)
            check((proof?.resumeInstallation == token) == proven, "proof of a running \(file) for the first episode of season 7")
        }
        let mountedGroup = [group(primary, [successor])]
        check(panel(mountedGroup, owner: nil)?.resumeInstallation == token &&
              panel(mountedGroup + [group(other, [successor])], owner: nil) == nil,
              "an unattributed launch can use one exact installed row but cannot choose between matching mounts")
        var immediateEpisode = known
        immediateEpisode.url = successor.url!
        immediateEpisode.bingeGroup = "fixture"
        immediateEpisode.playedRelease = CWPlayedRelease(stream: successor, installation: token)
        func replay(_ row: LastStreamStore.Entry, groups: [CoreStreamSourceGroup] = [],
                    viewerID: UUID = profileID, url: String? = nil) -> CoreStream? {
            row.directEpisodeOrigin(url: URL(string: url ?? row.url)!, profileID: viewerID, groups: groups,
                                    installed: [(primary, "Same name")])?.stream
        }
        check(replay(immediateEpisode)?.behaviorHints?.bingeGroup == "fixture" && replay(immediateEpisode)?.url == successor.url,
              "the same live link recovers its verified group before the list arrives")
        check(replay(immediateEpisode, groups: mountedGroup) == nil && replay(immediateEpisode, viewerID: UUID()) == nil &&
              replay(immediateEpisode, url: prior.url) == nil, "a live panel, different viewer or changed link cannot reuse a synthetic row")
        // The row that played, exactly as the add-on wrote it. Next Episode, the saved subtitle timing and the
        // subtitle search compare its text, so a reopened link must give the same one.
        let listed = stream(["url": successor.url!, "name": "[RD+] 4K", "title": "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne\n3 GB",
            "behaviorHints": ["filename": "Example.S01E02.2160p.WEB-DL.HEVC-TeamOne.mkv", "bingeGroup": "fixture",
                              "videoHash": "8e245d9679d31e12", "videoSize": 3_000_000_000]])
        func same(_ row: CoreStream?) -> Bool {
            guard let row else { return false }
            return row.url == listed.url && StreamRanking.signature(row) == StreamRanking.signature(listed)
                && row.behaviorHints == listed.behaviorHints
                && StreamRanking.episodeFile(row).teamKey == StreamRanking.episodeFile(listed).teamKey
        }
        let address = URL(string: listed.url!)!
        immediateEpisode.sourceRow = .init(listed)
        check(same(replay(immediateEpisode)) && same(immediateEpisode.replayRow(url: address)),
              "a reopened link carries the add-on's own row, so binge, timing and subtitles see the same file")
        check(panel(address: listed.url)?.groups.isEmpty == true, "the bare row still proves its launch")
        var contradicting = immediateEpisode
        contradicting.sourceRow?.filename = "Example.S01E07.2160p.WEB-DL.HEVC-TeamOne.mkv"
        check(replay(contradicting)?.url == listed.url && replay(contradicting)?.behaviorHints?.filename == nil,
              "a row that names another episode adds nothing, and the link still opens")
        contradicting = immediateEpisode
        contradicting.sourceRow?.bingeGroup = "elsewhere"
        check(replay(contradicting)?.behaviorHints?.bingeGroup == "fixture" && replay(contradicting)?.name == nil,
              "a row of another release is not attached to the verified one")
        let peerHash = String(repeating: "c", count: 40)
        var peer = immediateEpisode
        peer.torrent = true; peer.infoHash = peerHash; peer.fileIdx = 3
        let mountedPeer = peer.replayRow(url: nil)
        check(mountedPeer?.url == nil && mountedPeer?.infoHash == peerHash && mountedPeer?.fileIdx == 3 &&
              mountedPeer?.behaviorHints?.filename == listed.behaviorHints?.filename, "a torrent is mounted again with its own row")
        peer.fileIdx = nil
        check(peer.replayRow(url: nil) == nil, "a torrent without its file is not guessed")
        var older = immediateEpisode
        older.sourceRow = nil
        older.qualityText = StreamRanking.signature(listed)
        let reopened = older.replayRow(url: address)
        func timingKey(_ row: CoreStream?) -> String? {
            row.map { SubtitleReleaseFingerprint.releaseFingerprint(releaseName: StreamRanking.signature($0)) }
        }
        check(reopened?.url == listed.url && reopened?.name == nil && timingKey(reopened) == timingKey(listed),
              "a record from an earlier version opens its link and finds its saved timing")
        older.qualityText = nil
        check(older.replayRow(url: address).map(StreamRanking.signature) == "",
              "without any description there is no timing key, never one from the title")
        let replayedAgain = immediateEpisode
        immediateEpisode.bingeGroup = "other"
        check(replay(immediateEpisode) == nil, "a mismatched stored group cannot create a synthetic row")
        let partial = [group(other, [better])]
        check(panel(partial)?.evidence == [group(primary, [successor])],
              "a faster unrelated provider cannot displace the launch row before first frame")
        // Issue 372: the add-on lists the resumed link again, but never as the row that was saved.
        func repeated(_ change: [String: Any], hints: [String: Any] = [:]) -> CoreStream {
            var row: [String: Any] = ["url": successor.url!]
            row["name"] = successor.name
            row["description"] = successor.description
            var kept: [String: Any] = [:]
            kept["filename"] = successor.behaviorHints?.filename
            kept["bingeGroup"] = successor.behaviorHints?.bingeGroup
            row["behaviorHints"] = kept.merging(hints) { $1 }
            return stream(row.merging(change) { $1 })
        }
        func resumed(_ rows: [CoreStream], opened: WatchedRelease.Panel? = panel()) -> String? {
            let after = WatchedRelease.episodePanel(titleID: "fixture", videoID: "episode-two", groups: [group(primary, rows)],
                previous: opened, stream: successor, url: URL(string: successor.url!), resolvedHash: nil,
                profile: viewer, installation: token)
            return WatchedRelease.mountedOrigin(stream: successor, url: URL(string: successor.url!), resolvedHash: nil,
                groups: after.evidence, profile: viewer, selectedInstallation: token)?.installation
        }
        let seeded = repeated(["description": "1080p\n31 seeders"]), flagged = repeated([:], hints: ["notWebReady": true])
        check(resumed([seeded]) == token && resumed([flagged]) == token && resumed([successor, seeded]) == token,
              "a resumed link keeps its add-on when the list repeats it with other seeders or flags")
        check(panel([group(primary, [seeded])])?.resumeInstallation == token
              && panel([group(primary, [seeded])], owner: nil)?.resumeInstallation == token
              && panel([group(primary, [successor, successor])])?.resumeInstallation == token,
              "a list that arrived before the press proves the same link, listed once or twice")
        // Issue 372, the other order: the add-on signs every answer and had answered before the press.
        let signed = repeated(["url": "https://cdn.example/signed-again/Example.S01E02.mkv"])
        let signedList = [group(primary, [signed])]
        check(replay(replayedAgain, groups: signedList)?.url == successor.url
              && panel(signedList)?.evidence == [group(primary, [successor])],
              "a list that only holds the same release under a new address leaves the opened link its add-on")
        check(resumed([signed], opened: panel(signedList)) == token, "and the live list keeps it after the first frame")
        for silent in [[prior], [prior, signed].map { row in
                           stream(["url": row.url!, "name": "Example S01E02", "behaviorHints": ["bingeGroup": "elsewhere"]])
                       }, [signed, successor], [stream(["url": signed.url!, "name": "Example S01E02"])]] {
            let answer = [group(primary, silent)]
            check(replay(replayedAgain, groups: answer) == nil,
                  "another episode, another release, the address itself or a row without a release proves nothing")
        }
        var opened = replayedAgain
        opened.debridService = "realdebrid"; opened.infoHash = peerHash; opened.fileIdx = 3
        let fileInPack = stream(["infoHash": peerHash, "fileIdx": 3, "name": "Example S01E02 1080p",
                             "behaviorHints": ["bingeGroup": "fixture"]])
        let nextInPack = stream(["infoHash": peerHash, "fileIdx": 4, "name": "Example S01E03 1080p",
                              "behaviorHints": ["bingeGroup": "fixture"]])
        func credited(_ row: CoreStream?, _ rows: [CoreStream]) -> String? {
            row.flatMap { WatchedRelease.mountedOrigin(stream: $0, url: URL(string: opened.url), resolvedHash: peerHash,
                groups: [group(primary, rows)], profile: viewer, selectedInstallation: token, season: 1, episode: 2)?.installation }
        }
        let reopenedFile = opened.replayRow(url: URL(string: opened.url), resolved: true)
        check(reopenedFile?.infoHash == peerHash && reopenedFile?.fileIdx == 3 && credited(reopenedFile, [fileInPack]) == token
              && credited(reopenedFile, [nextInPack, fileInPack]) == token && credited(reopenedFile, [nextInPack]) == nil,
              "a link opened through a debrid key keeps the file its add-on lists, never the next one of the pack")
        opened.fileIdx = nil
        check(opened.replayRow(url: URL(string: opened.url), resolved: true)?.url == opened.url,
              "without a file number the opened link still plays")
        for wrong in [repeated(["name": "Example S01E03 1080p", "description": ""], hints: ["filename": ""]),
                      repeated([:], hints: ["filename": "Example.S01E03.1080p.mkv"]), repeated([:], hints: ["filename": "Example.S01E02.720p.Other.mkv"]),
                      repeated([:], hints: ["bingeGroup": "other"])] {
            check(resumed([wrong]) == nil && resumed([successor, wrong]) == nil && resumed([wrong, successor]) == nil
                  && panel([group(primary, [wrong])]) == nil && panel([group(primary, [successor, wrong])]) == nil,
                  "another episode, file or release on the same address still withdraws the proof")
        }
        let minimal = stream(["url": successor.url!, "behaviorHints": ["bingeGroup": "fixture"]])
        func restored(_ rows: [CoreStream]) -> String? {
            WatchedRelease.resumeEvidence(titleID: "fixture", videoID: "episode-two",
                scopedGroups: [group(primary, rows)], stream: minimal, url: URL(string: successor.url!),
                resolvedHash: nil, profile: viewer, installation: nil, installed: [(primary, "Same name")],
                season: 1, episode: 2)?.resumeInstallation
        }
        check(restored([seeded, flagged]) == token && restored([minimal, seeded, flagged]) == token,
              "a bare saved link can be corroborated by compatible repeated replies")
        for (first, second) in [
            (seeded, repeated([:], hints: ["filename": "Example.S01E02.1080p.Rival.mkv"])),
            (repeated([:], hints: ["videoHash": "aaaaaaaaaaaaaaaa"]), repeated([:], hints: ["videoHash": "bbbbbbbbbbbbbbbb"])),
            (repeated(["fileIdx": 0]), repeated(["fileIdx": 1]))
        ] {
            check(restored([first, second]) == nil && restored([second, first]) == nil &&
                  restored([minimal, first, minimal, second]) == nil,
                  "an omitted field on a saved link cannot hide contradictory fresh rows")
        }
        for mismatch in [
            repeated([:], hints: ["filename": "Example.S01E03.1080p.English.mkv"]),
            repeated(["name": "Example S01E03"], hints: ["filename": ""]),
            repeated(["description": "S01E02\nExample.S01E03.1080p.mkv"]),
            repeated(["description": "Season 1 Episode 3"], hints: ["filename": ""])
        ] {
            check(restored([mismatch]) == nil && restored([seeded, mismatch]) == nil,
                  "the fresh listing cannot borrow a saved link's different episode")
        }
        var oldLinkEntry = entry
        oldLinkEntry.url = successor.url!
        oldLinkEntry.bingeGroup = "fixture"
        oldLinkEntry.sourceRow = nil
        oldLinkEntry.playedRelease = nil
        func warm(_ listings: [CoreStream]) -> Bool {
            !oldLinkEntry.resumeGroups([group(primary, listings)], profileID: profileID).isEmpty
        }
        let nextOnOldLink = repeated([:], hints: ["filename": "Example.S01E03.1080p.English.mkv"])
        let otherOnOldLink = repeated([:], hints: ["bingeGroup": "different"])
        let original = WatchedRelease.Panel(titleID: "fixture", videoID: "episode-two", groups: [],
            evidence: [group(primary, [minimal])], resumeInstallation: token)
        func panelReply(_ listings: [CoreStream], previous: WatchedRelease.Panel = original) -> WatchedRelease.Panel {
            WatchedRelease.episodePanel(titleID: original.titleID, videoID: original.videoID,
                groups: [group(primary, listings)], previous: previous, stream: minimal,
                url: URL(string: successor.url!), resolvedHash: nil, profile: viewer, installation: nil, season: 1, episode: 2)
        }
        let lateValid = panelReply([seeded, flagged])
        check(lateValid.resumeInstallation == token && lateValid.groups == lateValid.evidence,
              "the panel can confirm a late repeated E2 from a sparse launch")
        for wrongRows in [[nextOnOldLink], [minimal, nextOnOldLink], [nextOnOldLink, minimal],
                          [seeded, otherOnOldLink], [seeded, nextOnOldLink]] {
            let conflict = panelReply(wrongRows)
            check(conflict.groups == [group(primary, wrongRows)] && conflict.evidence.isEmpty &&
                  conflict.resumeInstallation == nil && panelReply([better], previous: conflict).resumeInstallation == nil,
                  "the current picker keeps its listings but an ambiguous same-address reply cannot supply launch evidence")
        }
        check(warm([seeded, flagged]) && !warm([nextOnOldLink]) && !warm([otherOnOldLink]) &&
              !warm([nextOnOldLink, seeded]) && !warm([seeded, nextOnOldLink]),
              "a reply already on screen cannot replace an older card's episode or release before attribution")
        check(oldLinkEntry.resumeGroups([group(primary, [seeded]), group(other, [flagged])], profileID: profileID).isEmpty,
              "a card without an installation cannot borrow the first of two identical addresses")
        check(panel(partial, episode: 1) == nil && panel(partial, owner: nil) == nil,
              "a partial list must not admit a mismatched episode or an unowned row")
        let hydrated = WatchedRelease.episodePanel(titleID: "fixture", videoID: "episode-two",
            groups: [group(other, [better])], previous: panel(), stream: successor, url: URL(string: successor.url!),
            resolvedHash: nil, profile: viewer, installation: token)
        check(hydrated.groups == [group(other, [better])] && hydrated.evidence.contains(group(primary, [successor])),
              "a later partial panel leaves exact source attribution intact and exposes only current alternatives")
        let originalGroup = "torrentio|" + String(repeating: "a", count: 40)
        let changedGroup = "torrentio|" + String(repeating: "b", count: 40)
        let direct = WatchedRelease(installed: [(primary, "Torrentio")], profile: viewer, installation: token,
                                    addon: "Torrentio", release: originalGroup, language: "en",
                                    resolution: 1080, measured: 2160, instant: true)!
        func variant(_ number: Int, service: String = "RD", team: String = "Joy", path: String = "play",
                     name: String = "Test Series") -> CoreStream {
            stream(["url": "https://cdn.invalid/" + path + ".mkv?sig=private&exp=4102444800",
                    "name": "[" + service + "+] Torrentio 4K",
                    "title": name + " S01E0\(number) (2160p x265 10bit " + team + ").mkv",
                    "behaviorHints": ["bingeGroup": number == 1 ? originalGroup : changedGroup]])
        }
        let mounted = variant(1, path: "previous")
        var witness = CWPlayedRelease(stream: mounted, installation: token)!
        witness.nextEpisode = witness.episodeWitness(mounted, title: "Test Series", addon: direct.addon,
                                                    language: direct.language, release: direct.release)
        let bytes = try! JSONEncoder().encode(witness)
        previousEntry.playedRelease = try! JSONDecoder().decode(CWPlayedRelease.self, from: bytes)
        check(witness.nextEpisode != nil && !String(decoding: bytes, as: UTF8.self).contains("private"),
              "per-file recovery persists only the verified comparison")
        let perFile = installed(inventory, name: "Torrentio")!
        func advance(_ rows: [CoreStream]) -> CoreStream? {
            perFile.select(in: .init(id: perFile.transport, addon: "Torrentio", streams: rows), card: previous,
                          target: noOffset, saved: previousEntry, watched: direct, prepared: nil, pin: nil, cached: [],
                          title: .init(title: "Test Series", season: 1, episode: 2), threshold: 0, floor: 2160)
        }
        check(advance([variant(2)]) == variant(2), "a changed per-file release token can recover the same service and team")
        check(advance([variant(2, service: "AD")]) == nil && advance([variant(2, team: "Other")]) == nil &&
              advance([variant(2, path: "previous")]) == nil && advance([variant(2, name: "Wrong Show")]) == nil &&
              advance([variant(3)]) == nil && advance([variant(2), variant(3)]) == nil,
              "per-file recovery rejects another service, team, path collision, title or episode")
        check(resumeSource(next, sameEpisode) == nil && resumeSource(resume, noOffset) == nil, "Up Next cannot reuse the old file")
        known.episode = 3
        check(resumeSource(resume, sameEpisode) == nil, "different episode with the same opaque id")
        let hot = [group(other, [fresh]), group(primary, [better, rotated])]
        check(entry.resumeGroups(hot, profileID: profileID) == [group(primary, [rotated])], "scope hot attribution")
        check(entry.resumeGroups(hot, profileID: nil).isEmpty, "no owner")
        check(entry.resumeGroups(hot, profileID: UUID()).isEmpty, "changed owner")
        check(entry.resumeGroups([group(other, [fresh])], profileID: profileID).isEmpty, "removed installation")
        check(entry.resumeGroups([group(primary, [rotated, rotated])], profileID: profileID).isEmpty, "ambiguous member")
        entry.playedRelease = nil
        check(entry.resumeGroups(hot, profileID: profileID) == hot, "legacy entries keep their existing path")

        func pin(_ base: String, release: String = "fixture") -> ResolvedPin {
            let pin = SourcePin(installation: PlaybackInstallation.pinToken(for: base, profile: viewer),
                                addon: "Same name", quality: "1080p", flavor: "", bingeGroup: release)
            return ResolvedPin(pin: pin, scope: .entry, profile: viewer)
        }
        check(pick(expired, groups, pin: pin(primary))?.stream == fresh, "matching pin")
        check(pick(expired, groups, pin: pin(other)) == nil, "pin for another installation")
        check(pick(expired, groups, pin: pin(primary, release: "different")) == nil, "different pinned release")
        var filters = StubPrefs()
        filters.noFiltersActive = false
        filters.excludeTerms = ["forbidden"]
        SourcePreferences.$stub.withValue(filters) {
            let hidden = link("sig=old&exp=4102444800", name: "Forbidden 1080p")
            check(pick(hidden, [group(primary, [hidden])]) == nil, "excluded exact row")
            check(pick(hidden, [group(primary, [hidden, fresh])])?.stream == fresh, "filter before comparing links")
        }

        func nzb(_ index: Int, _ pattern: String) -> CoreStream {
            stream(["nzbUrl": "https://usenet.invalid/pack.nzb", "fileIdx": index, "fileMustInclude": pattern])
        }
        let pack = nzb(2, "E02")
        check(pick(pack, [group(primary, [pack])])?.stream == pack, "same NZB and selectors")
        check(pick(pack, [group(primary, [nzb(3, "E02")])]) == nil, "different NZB file index")
        check(pick(pack, [group(primary, [nzb(2, "E03")])]) == nil, "different NZB member pattern")
        let missing = stream(["nzbUrl": "https://usenet.invalid/pack.nzb", "fileIdx": 2])
        check(pick(pack, [group(primary, [missing])]) == nil, "missing NZB selector")
        let hash = String(repeating: "a", count: 40)
        let member = stream(["infoHash": hash, "fileIdx": 2])
        check(pick(member, [group(primary, [member])])?.stream == member, "same torrent member")
        check(pick(member, [group(primary, [stream(["infoHash": hash, "fileIdx": 3])])]) == nil,
              "different member of the same torrent")
        check(CWPlayedRelease(stream: stream(["infoHash": hash]), installation: token) == nil, "unnumbered torrent")
        // A series never played on this device: nothing is remembered and some add-ons are still silent.
        do {
            check(AppleCWCard.listWait(left: .seconds(9.6)) > 6.5 && AppleCWCard.listWait(left: .seconds(9.6)) < 6.7,
                  "the list decides before the press ends")
            check(AppleCWCard.listWait(left: .seconds(2)) == 0 && AppleCWCard.listWait(left: .seconds(-1)) == 0, "no time left is no wait")
            check(AppleCWCard.listWait(left: .seconds(90)) == SourceSettlementPolicy.maximumWait, "never longer than usual")
            let peer = stream(["infoHash": hash, "name": "2160p REMUX", "behaviorHints": ["filename": "Example.S01E02.2160p.REMUX.mkv"]])
            let post = nzb(2, "E02"), ready = link("sig=ready&exp=4102444800", name: "[RD+] 1080p")
            let waiting = link("sig=wait&exp=4102444800", name: "[RD download] 2160p Uncached", file: "Example.S01E02.2160p.WEB-DL.mkv")
            let wrong = link("sig=wrong&exp=4102444800", name: "[RD+] 2160p", file: "Example.S01E03.2160p.WEB-DL.mkv")
            func unremembered(_ rows: [CoreStream], waits: Bool) -> CoreStream? {
                var choice = AppleCWSourceChoice(episode: episode, resumes: false, saved: nil, watched: .init(release: nil, language: nil),
                                                 remembers: false, floor: 0, pin: nil)
                return AppleCWSourceChoiceTests.pick(&choice, from: .init(groups: [group(other, rows)], waits: waits))
            }
            func first(_ rows: [CoreStream]) -> CoreStream? { unremembered(rows, waits: true) }
            check(first([peer, post, waiting, wrong, ready]) == ready, "a ready link of the right episode, whatever ranks above it")
            check(first([peer, post, waiting, wrong]) == nil, "nothing ready opens the sources")
            check(first([ready, better]) == better, "the better ready link first")
            let italian = link("sig=it&exp=4102444800", name: "[RD+] 1080p", file: "Example.S01E02.1080p.WEB-DL.iTALiAN.mkv")
            let unlabelled = link("sig=un&exp=4102444800", name: "[RD+] 1080p", file: "Example.S01E02.1080p.WEB-DL.mkv")
            let both = link("sig=mu&exp=4102444800", name: "[RD+] 1080p", file: "Example.S01E02.1080p.WEB-DL.MULTi.iTALiAN.ENGLiSH.mkv")
            TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                check(AppleCWCard.namesOnlyOtherLanguages(italian), "another language waits for the add-ons that are still silent")
                check(![ready, unlabelled, both].contains { AppleCWCard.namesOnlyOtherLanguages($0) }, "own, unknown and mixed languages start")
            }
            TrackPreferences.$audioLanguagesOverride.withValue(["en", "it"]) {
                check(!AppleCWCard.namesOnlyOtherLanguages(italian), "a second chosen language counts")
            }
            TrackPreferences.$audioLanguagesOverride.withValue([]) {
                check(!AppleCWCard.namesOnlyOtherLanguages(italian), "no chosen language refuses nothing")
            }
            check(AppleCWCard.namesOnlyOtherLanguages(ready, heard: "it") && !AppleCWCard.namesOnlyOtherLanguages(italian, heard: "it"),
                  "the language that was heard decides, when it is known")
            // Something is remembered, but not which add-on it came from.
            func ofTeam(_ team: String, _ heading: String = " 1080p", group: String = "own") -> CoreStream {
                let height = heading.contains("2160p") ? "2160p" : "1080p"
                return stream(["url": "https://cdn.invalid/\(group.hashValue)\(team)\(height).mkv", "name": "[RD+]" + heading,
                               "behaviorHints": ["filename": "Example.S01E02.\(height).WEB-DL.H.264" + (team.isEmpty ? "" : (team.contains("-") ? "." : "-") + team) + ".mkv",
                                                 "bingeGroup": group]])
            }
            let follows = stream(["url": "https://cdn.invalid/own.mkv", "name": "[RD+] 1080p",
                                  "behaviorHints": ["filename": "Example.S01E02.1080p.WEB-DL.mkv", "bingeGroup": "own"]])
            func known(_ rows: [CoreStream], binge: String? = "own", team: String? = nil, floor: Int = 0, waits: Bool = true) -> CoreStream? {
                let file = team.flatMap { team in
                    rows.first { StreamRanking.episodeFile($0).teamKey == StreamRanking.episodeFile(ofTeam(team)).teamKey }
                } ?? ofTeam(team ?? "")
                let key = team == nil ? nil : StreamRanking.episodeFile(ofTeam(team!)).teamKey
                var last = LastStreamStore.Entry(videoId: "tt1:1:1", url: "https://old.invalid/file.mkv", title: "Example", season: 1,
                                                 episode: 1, name: "Example", type: "series", savedAt: Date())
                last.sourceRow = .init(filename: "Example.S01E01.1080p.WEB-DL.H.264-TeamOne.mkv")
                var choice = AppleCWSourceChoice(episode: episode, resumes: false, saved: last,
                    watched: .init(release: binge, language: "en", team: key, grade: StreamRanking.episodeFile(file).grade?.rawValue),
                    remembers: true, floor: floor, pin: nil)
                return AppleCWSourceChoiceTests.pick(&choice, from: .init(groups: [group(other, rows)], waits: waits))
            }
            let dubbed = stream(["url": "https://cdn.invalid/dub.mkv", "name": "[RD+] 1080p",
                                 "behaviorHints": ["filename": "Example.S01E02.1080p.WEB-DL.iTALiAN.mkv", "bingeGroup": "own"]])
            check(known([dubbed, ready], waits: false) == ready, "another team in the heard language before the own team in another one")
            check(known([dubbed, italian]) == nil && known([dubbed, italian], waits: false) == dubbed,
                  "the own group in another language plays when nothing better came")
            check(known([italian], waits: false) == nil && known([italian], binge: nil, waits: false) == nil,
                  "another team in another language stays refused")
            let only = [peer, italian]
            TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                check(unremembered(only, waits: true) == nil && unremembered(only, waits: false) == italian,
                      "with nothing remembered the only ready file plays at the end")
            }
            check(known([better, ready, follows]) == follows, "the remembered group comes before a better picture")
            check(known([better, ready]) == better, "without it the best ready link")
            // One group for every team, as some add-ons send it. The name of the team in the file tells them apart.
            let mine = ofTeam("TeamOne"), theirs = ofTeam("TeamTwo", " 2160p"), moved = ofTeam("TeamOne", group: "elsewhere")
            let mineDub = ofTeam("iTALiAN-TeamOne"), theirsDub = ofTeam("iTALiAN-TeamTwo")
            check(known([theirs, mine], team: "TeamOne") == mine, "the watched team before another one of the same group")
            check(known([theirs, moved], team: "TeamOne") == moved, "the watched team also from an add-on with other groups")
            check(known([theirs, mineDub], team: "TeamOne", waits: false) == theirs, "another team in the heard language before the own dub")
            check(known([mineDub, theirsDub], team: "TeamOne") == nil && known([theirsDub, mineDub], team: "TeamOne", waits: false) == mineDub,
                  "the watched team in another language plays at the end")
            check(known([theirsDub], team: "TeamOne", waits: false) == nil, "another team in another language stays refused, same group or not")
            var onlyHeard = StubPrefs()
            onlyHeard.preferredAudioOnly = true
            onlyHeard.noFiltersActive = false
            SourcePreferences.$stub.withValue(onlyHeard) {
                TrackPreferences.$audioLanguagesOverride.withValue(["en"]) {
                    check(known([mineDub], team: "TeamOne", waits: false) == nil && known([mineDub, mine], team: "TeamOne") == mine,
                          "only the viewer's own audio language stays a limit")
                }
            }
            let listed = ofTeam("TeamTwo", group: "addon|1080p|WEB-DL|Italian")
            check(known([listed], binge: "addon|1080p|WEB-DL|English", team: "TeamOne", waits: false) == nil,
                  "a language named only in the group counts")
            // The proof reads one add-on and wants the language named. What it refuses still plays when nothing else came.
            let proof = WatchedRelease(installed: [(primary, "Same name")], profile: viewer, installation: nil, addon: "Same name",
                                       release: "own", language: "en", resolution: 1080, measured: 1080, instant: true)
            for (base, row) in [(primary, mine), (other, mine), (primary, mineDub)] {
                check(proof?.groups([group(base, [row])]).isEmpty == true && known([row], team: "TeamOne", waits: false) == row,
                      "the watched release without the proof's label or add-on still plays")
            }
            check(known([ready, follows], floor: 2160) == nil && known([ready, better], floor: 2160) == better,
                  "never below the height that was watched")
        }
        guard failures == 0 else { exit(1) }
        print("PASS  \(checks) Continue Watching release selection checks")
    }
}
