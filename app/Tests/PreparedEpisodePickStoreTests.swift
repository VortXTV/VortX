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
            after age: TimeInterval = 60
        ) -> PreparedEpisodePickPolicy.Decision {
            PreparedEpisodePickPolicy.upNextDecision(
                pick: value, seriesID: seriesID, finishedVideoID: finished,
                stickyMatches: stickyMatches, torrentsDisabled: torrentsDisabled,
                now: preparedAt.addingTimeInterval(age)
            )
        }

        // Persisted choices must describe the supplied row, not just the requested one.
        var fresh = pick()
        expect(!fresh.matchesSource(addon: "Addon", release: "group-a", sourceClass: "instant"),
               "a legacy pick cannot prove the watched source")
        fresh.supplyingAddon = "addon"
        fresh.watchedClass = "instant"
        expect(fresh.matchesSource(addon: "Addon", release: "group-a", sourceClass: "instant"),
               "the watched supplier, release and class survived")
        expect(!fresh.matchesSource(addon: "Other", release: "group-a", sourceClass: "instant")
               && !fresh.matchesSource(addon: "Addon", release: "group-b", sourceClass: "instant")
               && !fresh.matchesSource(addon: "Addon", release: "group-a", sourceClass: "peerToPeer"),
               "a changed supplier, release or class disallows the cached pick")
        fresh.torrent = true
        expect(!fresh.matchesSource(addon: "Addon", release: "group-a", sourceClass: "instant"),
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
