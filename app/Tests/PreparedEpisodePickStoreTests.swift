// Standalone strict-concurrency contract for the per-series prepared next-episode pick and the Continue
// Watching "Up next" direct-start decision. Run through scripts/test-prepared-episode-retention.sh.

import Foundation

@main
struct PreparedEpisodePickStoreTests {
    @MainActor
    static func main() {
        var passed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                print("FAIL  \(message)")
                exit(1)
            }
        }

        let preparedAt = Date(timeIntervalSinceReferenceDate: 2_000_000)
        func pick(
            seriesID: String = "tt0001",
            origin: String = "tt0001:2:10",
            next: String = "tt0001:2:11",
            url: String = "https://cdn.example.invalid/e11.mkv",
            torrent: Bool = false,
            debridService: String? = nil,
            infoHash: String? = nil,
            preparedAt: Date = preparedAt
        ) -> PreparedEpisodePick {
            PreparedEpisodePick(
                seriesID: seriesID, originVideoID: origin, videoID: next, url: url,
                title: "Episode 11", name: "Show", type: "series", season: 2, episode: 11,
                poster: nil, qualityText: "1080p", bingeGroup: "group-a", headers: nil,
                torrent: torrent, infoHash: infoHash, fileIdx: torrent ? 3 : nil,
                debridService: debridService, debridFileId: nil, debridTorrentId: nil,
                preparedAt: preparedAt,
                stickyAddon: "Addon", stickyBingeGroup: "group-a",
                stickyAudioLanguage: "en", stickyResolution: 1080
            )
        }
        func decide(
            _ value: PreparedEpisodePick?,
            seriesID: String = "tt0001",
            finished: String? = "tt0001:2:10",
            stickyMatches: Bool = true,
            torrentsDisabled: Bool = false,
            after age: TimeInterval = 60,
            activeIsKids: Bool = false
        ) -> PreparedEpisodePickPolicy.Decision {
            PreparedEpisodePickPolicy.upNextDecision(
                pick: value, seriesID: seriesID, finishedVideoID: finished,
                stickyMatches: stickyMatches, torrentsDisabled: torrentsDisabled,
                now: preparedAt.addingTimeInterval(age), activeIsKids: activeIsKids
            )
        }

        // Persisted choices must describe the supplied row, not just the requested one.
        var fresh = pick()
        expect(!fresh.matchesSource(sourceClass: "instant"), "a legacy pick cannot prove the watched source")
        fresh.supplyingAddon = "addon"
        fresh.watchedClass = "instant"
        expect(fresh.matchesSource(sourceClass: "instant"), "the watched supplier, release and class survived")
        var fallback = fresh
        fallback.supplyingAddon = "Other"
        fallback.bingeGroup = "group-b"
        expect(!fallback.matchesSource(sourceClass: "instant"),
               "a pick from another installation or release cannot use the watched anchor")
        expect(!fresh.matchesSource(sourceClass: "peerToPeer"), "a changed class disallows the cached pick")
        fresh.torrent = true
        expect(!fresh.matchesSource(sourceClass: "instant"),
               "an instant series cannot resume an Up next torrent")

        // Up next direct-start decision.
        expect(decide(pick()) == .startDirectly, "a fresh pick for the finished episode's successor starts directly")
        expect(decide(nil) == .fallback("noPick"), "no pick keeps today's detail-page path")
        expect(
            decide(pick(), seriesID: "tt0002") == .fallback("series"),
            "another series' pick is never started"
        )
        expect(
            decide(pick(), finished: "tt0001:2:9") == .fallback("episodeMoved"),
            "a pick prepared from another episode cannot answer this Up next"
        )
        expect(
            decide(pick(), finished: nil) == .fallback("episodeMoved"),
            "an Up next row with no finished episode cannot be matched"
        )
        expect(
            decide(pick(next: "tt0001:2:10")) == .fallback("episodeMoved"),
            "a pick that names its own origin is malformed"
        )
        expect(
            decide(pick(url: "file:///tmp/e11.mkv")) == .fallback("badURL")
                && decide(pick(url: "")) == .fallback("badURL"),
            "only a remote link can start directly"
        )
        expect(
            decide(pick(torrent: true), torrentsDisabled: true) == .fallback("torrentDisabled"),
            "a torrent pick respects the torrents-disabled setting"
        )
        expect(
            decide(pick(), stickyMatches: false) == .fallback("stickyChanged"),
            "a pick ranked under an older manual source choice is retired"
        )
        expect(
            decide(pick(), after: 31 * 60) == .fallback("stale"),
            "a plain link older than thirty minutes falls back"
        )
        expect(
            decide(pick(), after: -300) == .fallback("stale"),
            "a wall clock that moved backwards cannot vouch for a pick"
        )
        let debrid = pick(debridService: "realdebrid", infoHash: String(repeating: "a", count: 40))
        expect(
            decide(debrid, after: 26 * 3_600) == .startDirectly,
            "a debrid pick whose link Continue Watching can re-mint stays usable after the thirty minutes"
        )
        expect(
            decide(debrid, after: PreparedEpisodePickPolicy.regenerableMaxAge + 1) == .fallback("stale"),
            "a re-mintable pick still has an upper age bound"
        )
        expect(
            decide(pick(debridService: "realdebrid", infoHash: nil), after: 26 * 3_600) == .fallback("stale"),
            "debrid provenance without the file hash cannot be re-minted"
        )

        // Kids: a pick is started only on a profile with the Kids setting it was ranked under, because the Kids
        // content guard runs inside the ranking.
        expect(
            decide(pick(), activeIsKids: true) == .fallback("kids"),
            "a pick ranked without the Kids guard never starts on a Kids profile"
        )
        var kidsPick = pick()
        kidsPick.preparedForKids = true
        expect(decide(kidsPick, activeIsKids: true) == .startDirectly,
               "a pick ranked on the Kids profile starts on it")
        expect(decide(kidsPick, activeIsKids: false) == .fallback("kids"),
               "a pick ranked under another Kids setting is retired the other way too")
        expect(decide(pick(), activeIsKids: false) == .startDirectly,
               "an older pick with no Kids record still starts on an ordinary profile")
        expect(decide(kidsPick) == .fallback("kids") && decide(pick()) == .startDirectly,
               "only ordinary picks start under an ordinary profile")
        expect(
            decide(pick(), seriesID: "tt0002", activeIsKids: true) == .fallback("series"),
            "the identity checks still come first"
        )

        // The manual source choice a pick was ranked under, read through one helper on every Apple device.
        var anchored = pick()
        anchored.supplyingAddon = "Addon"
        anchored.watchedClass = "instant"
        expect(
            anchored.matchesChoice(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en", resolution: 1080,
                                   watchedClass: "instant"),
            "the same add-on, release, language, resolution floor and class match"
        )
        expect(
            !anchored.matchesChoice(addon: "Other", bingeGroup: "group-a", audioLanguage: "en", resolution: 1080,
                                    watchedClass: "instant")
                && !anchored.matchesChoice(addon: "Addon", bingeGroup: "group-b", audioLanguage: "en",
                                           resolution: 1080, watchedClass: "instant")
                && !anchored.matchesChoice(addon: "Addon", bingeGroup: "group-a", audioLanguage: "de",
                                           resolution: 1080, watchedClass: "instant"),
            "a changed add-on, release or language retires the pick"
        )
        expect(
            !anchored.matchesChoice(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en", resolution: 2160,
                                    watchedClass: "instant"),
            "a raised resolution floor retires a pick ranked under the lower one"
        )
        var instantTorrent = anchored
        instantTorrent.torrent = true
        expect(
            !instantTorrent.matchesChoice(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en",
                                          resolution: 1080, watchedClass: "instant"),
            "the binge keep-source rule holds: an instant series never starts a torrent pick"
        )
        expect(
            !pick().matchesChoice(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en", resolution: 1080,
                                  watchedClass: "instant"),
            "a pick with no recorded supplier proves nothing about the watched source"
        )

        // The press decision: the keep-source check and the Kids check both run inside the shared policy, from
        // the series' current choice and the active profile's Kids setting, so no caller can leave either out.
        let watched = PreparedEpisodePickPolicy.KeepSourceChoice(
            addon: "Addon", bingeGroup: "group-a", audioLanguage: "en", resolution: 1080, watchedClass: "instant"
        )
        func press(
            _ value: PreparedEpisodePick?,
            choice: PreparedEpisodePickPolicy.KeepSourceChoice = watched,
            activeIsKids: Bool = false
        ) -> PreparedEpisodePickPolicy.Decision {
            PreparedEpisodePickPolicy.upNextDecision(
                pick: value, seriesID: "tt0001", finishedVideoID: "tt0001:2:10", choice: choice,
                torrentsDisabled: false, now: preparedAt.addingTimeInterval(60), activeIsKids: activeIsKids
            )
        }
        expect(press(anchored) == .startDirectly, "a pick ranked under the current choice and Kids setting starts")
        expect(press(nil) == .fallback("noPick"), "a press with no pick opens the detail page")
        expect(press(anchored, activeIsKids: true) == .fallback("kids"),
               "a press on a Kids profile never starts a pick ranked without the Kids guard")
        var ordinary = anchored
        ordinary.preparedForKids = false
        expect(press(ordinary, activeIsKids: true) == .fallback("kids"),
               "the iOS Up next press cannot reuse an ordinary pick after Kids is switched on")
        var kidsAnchored = anchored
        kidsAnchored.preparedForKids = true
        expect(press(kidsAnchored, activeIsKids: true) == .startDirectly
                   && press(kidsAnchored) == .fallback("kids"),
               "a press checks the Kids setting both ways")
        expect(
            press(anchored, choice: .init(addon: "Other", bingeGroup: "group-a", audioLanguage: "en",
                                          resolution: 1080, watchedClass: "instant")) == .fallback("stickyChanged")
                && press(anchored, choice: .init(addon: "Addon", bingeGroup: "group-b", audioLanguage: "en",
                                                 resolution: 1080, watchedClass: "instant")) == .fallback("stickyChanged")
                && press(anchored, choice: .init(addon: "Addon", bingeGroup: "group-a", audioLanguage: "de",
                                                 resolution: 1080, watchedClass: "instant")) == .fallback("stickyChanged"),
            "a press after the add-on, release or language changed opens the detail page"
        )
        expect(
            press(anchored, choice: .init(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en",
                                          resolution: 2160, watchedClass: "instant")) == .fallback("stickyChanged"),
            "a press never starts a pick ranked under a lower resolution floor"
        )
        expect(
            press(anchored, choice: .init(addon: "Addon", bingeGroup: "group-a", audioLanguage: "en",
                                          resolution: 1080, watchedClass: "peerToPeer")) == .fallback("stickyChanged")
                && press(instantTorrent) == .fallback("stickyChanged"),
            "a press keeps the watched class: an instant series never starts a torrent pick"
        )
        expect(press(pick()) == .fallback("stickyChanged"),
               "a press never starts a pick that cannot prove its supplier")

        // Only a link that outlives the player is kept for Up next.
        expect(
            PreparedEpisodePickPolicy.isPersistable(
                url: URL(string: "https://cdn.example.invalid/e11.mkv")!, processOwnedLink: false
            ),
            "a remote link is kept"
        )
        expect(
            PreparedEpisodePickPolicy.isPersistable(
                url: URL(string: "http://127.0.0.1:11470/abc/3")!, processOwnedLink: false
            ),
            "the local engine's torrent link is kept, as Continue Watching keeps it"
        )
        expect(
            !PreparedEpisodePickPolicy.isPersistable(
                url: URL(string: "http://127.0.0.1:8090/nzb/stream")!, processOwnedLink: true
            ),
            "a link owned by this player's own lease dies at exit and is never kept"
        )
        expect(
            !PreparedEpisodePickPolicy.isPersistable(url: URL(fileURLWithPath: "/tmp/e11.mkv"), processOwnedLink: false)
                && !PreparedEpisodePickPolicy.isPersistable(
                    url: URL(string: "magnet:?xt=urn:btih:abc")!, processOwnedLink: false
                ),
            "a file or a non web link is never kept"
        )

        // The start itself: the profile it was pressed under, no picker or PIN owed, and one start at a time.
        let lockID = UUID()
        let lock = PreparedEpisodePickPolicy.ProfileLock(profileID: lockID, pin: "1234", isKids: false)
        func admits(
            _ current: PreparedEpisodePickPolicy.ProfileLock?,
            captured: PreparedEpisodePickPolicy.ProfileLock? = lock,
            pickerOwed: Bool = false,
            playerPresented: Bool = false
        ) -> Bool {
            PreparedEpisodePickPolicy.admitsUpNextStart(
                captured: captured, current: current, pickerOwed: pickerOwed, playerPresented: playerPresented
            )
        }
        expect(!Mirror(reflecting: lock).children.contains { type(of: $0.value) == String?.self },
               "the captured lock never holds the profile PIN string")
        expect(admits(.init(profileID: lockID, pin: "1234", isKids: false)),
               "a fresh capture of the same profile and PIN still matches")
        expect(admits(lock), "the same profile with nothing owed starts")
        expect(!admits(.init(profileID: UUID(), pin: "1234", isKids: false)), "another profile never starts it")
        expect(!admits(.init(profileID: lockID, pin: "9999", isKids: false))
                   && !admits(.init(profileID: lockID, pin: nil, isKids: false)),
               "a PIN added, changed or removed since the press stops the start")
        expect(!admits(.init(profileID: lockID, pin: "1234", isKids: true)),
               "a profile made Kids since the press stops the start")
        expect(!admits(lock, pickerOwed: true), "an owed profile picker or PIN comes first")
        expect(!admits(lock, playerPresented: true),
               "a second start never runs while a player is up, keeping Apple TV to one start's memory")
        expect(!admits(nil) && !admits(lock, captured: nil), "an unsettled profile never starts")
        expect(PreparedEpisodePickPolicy.maxConcurrentStarts == 1, "Up next starts one player at a time")

        // An older device-local blob, written before the Kids record existed, still decodes.
        let legacyJSON = """
        {"tt0001":{"seriesID":"tt0001","originVideoID":"tt0001:2:10","videoID":"tt0001:2:11",
        "url":"https://cdn.example.invalid/e11.mkv","title":"Episode 11","name":"Show","type":"series",
        "torrent":false,"preparedAt":0}}
        """
        let legacy = try? JSONDecoder().decode([String: PreparedEpisodePick].self, from: Data(legacyJSON.utf8))
        expect(legacy?["tt0001"]?.preparedForKids == nil && legacy?["tt0001"]?.videoID == "tt0001:2:11",
               "a pick saved before the Kids record decodes with no Kids record")

        var namedPick = pick()
        namedPick.fileEvidence = .init(height: 720, sourceGrade: "webDL", releaseTeamKey: "team")
        let restored = (try? JSONEncoder().encode(namedPick)).flatMap { try? JSONDecoder().decode(PreparedEpisodePick.self, from: $0) }
        expect(restored?.fileEvidence == namedPick.fileEvidence && legacy?["tt0001"]?.fileEvidence == nil,
               "saved file evidence stays separate from the higher quality label and old picks decode without it")

        // Per-profile, per-series persistence across player exit.
        let suite = "vortx.test.preparedEpisodePick.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let profileA = UUID(), profileB = UUID()
        PreparedEpisodePickStore.record(pick(), profileID: profileA, defaults: defaults)
        expect(
            PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults) == pick(),
            "the recorded pick round-trips for its profile and series"
        )
        expect(
            PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileB, defaults: defaults) == nil,
            "another profile never sees the pick"
        )
        expect(
            PreparedEpisodePickStore.pick(for: "tt0001", profileID: nil, defaults: defaults) == nil,
            "no active profile reads nothing"
        )
        var signed = pick(url: "https://cdn.example.invalid/e11.mkv?token=private-ticket")
        signed.headers = ["Authorization": "Bearer private-ticket"]
        signed.poster = "https://art.example.invalid/?token=private-ticket"
        signed.installation = Data(repeating: 7, count: 32).base64EncodedString()
        PreparedEpisodePickStore.record(signed, profileID: profileA, defaults: defaults)
        let key = PreparedEpisodePickStore.key(profileA)
        func persistedText() -> String { String(decoding: defaults.data(forKey: key) ?? Data(), as: UTF8.self) }
        expect(PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults) == signed,
               "a live pick still carries its exact request for current-row verification")
        expect(!persistedText().contains("private-ticket") && !persistedText().contains("Authorization"),
               "a prepared request never writes the URL, artwork credentials or headers")
        PreparedEpisodePickStore.invalidateCache { $0 == key }
        let cold = PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults)
        expect(cold?.videoID == signed.videoID && cold?.installation == signed.installation &&
               cold?.url.isEmpty == true && cold?.headers == nil && cold?.matchesAddress(signed.url) == true &&
               cold?.matchesAddress("https://cdn.example.invalid/another.mkv") == false,
               "a cold pick can recognise a fresh reply without retaining a request")
        expect(decide(cold) == .fallback("refresh"), "a cold pick requires renewed provider authority")
        defaults.set(try! JSONEncoder().encode(["tt0001": signed]), forKey: key)
        expect(PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults)?.url == ""
               && !persistedText().contains("private-ticket"), "legacy picks are scrubbed before use")
        let replacement = pick(origin: "tt0001:2:11", next: "tt0001:2:12")
        PreparedEpisodePickStore.record(replacement, profileID: profileA, defaults: defaults)
        expect(
            PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults) == replacement,
            "one pick per series: the newer preparation replaces the older"
        )
        PreparedEpisodePickStore.record(pick(seriesID: "tt0009"), profileID: profileA, defaults: defaults)
        PreparedEpisodePickStore.remove(seriesID: "tt0001", profileID: profileA, defaults: defaults)
        expect(
            PreparedEpisodePickStore.pick(for: "tt0001", profileID: profileA, defaults: defaults) == nil
                && PreparedEpisodePickStore.pick(for: "tt0009", profileID: profileA, defaults: defaults) != nil,
            "removing one series leaves the others"
        )
        for index in 0 ..< (PreparedEpisodePickStore.maxSeries + 5) {
            PreparedEpisodePickStore.record(
                pick(seriesID: "cap\(index)", preparedAt: preparedAt.addingTimeInterval(Double(index))),
                profileID: profileB, defaults: defaults
            )
        }
        expect(
            PreparedEpisodePickStore.pick(for: "cap0", profileID: profileB, defaults: defaults) == nil
                && PreparedEpisodePickStore.pick(
                    for: "cap\(PreparedEpisodePickStore.maxSeries + 4)", profileID: profileB, defaults: defaults
                ) != nil,
            "the store is capped per profile and evicts the oldest preparation"
        )
        defaults.set(Data("not json".utf8), forKey: PreparedEpisodePickStore.key(profileA))
        expect(
            PreparedEpisodePickStore.pick(for: "tt0009", profileID: profileA, defaults: defaults) == nil,
            "an undecodable store reads empty (a cache miss costs only the cold path)"
        )
        expect(
            PreparedEpisodePickStore.key(profileA).hasPrefix(PreparedEpisodePickStore.keyPrefix),
            "every per-profile key shares the device-local prefix settings sync excludes"
        )

        print("ALL PASS (\(passed) checks)")
    }
}
