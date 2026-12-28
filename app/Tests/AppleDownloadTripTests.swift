import Foundation

extension AppleWatchTimeTests {
    static func testTrip() throws {
        typealias Trip = DownloadTrip
        let profile = UUID()
        let owner = Trip.Owner(profile: profile, account: "account", stamp: "stamp")
        let other = Trip.Owner(profile: profile, account: "account", stamp: "replacement")
        let guest = Trip.Owner(profile: profile, account: nil, stamp: "guest")
        func owned(_ id: String, state: DownloadState = .completed) -> DownloadRecord {
            var record = download(id, state: state)
            record.originProfileID = profile
            record.originViewerStamp = owner.stamp
            record.ownerAccountID = owner.account
            return record
        }
        var preferences = Trip.Preferences()
        precondition(preferences.consent == nil && preferences.quality == .all && preferences.keep.isEmpty)
        precondition(preferences.budget == .minutes(180))
        preferences.useTime = false
        preferences.megabytes = 3_500
        preferences.quality = .fullHD
        precondition(preferences.budget == .megabytes(3_500))
        let token = String(repeating: "a", count: 64)
        preferences.keep[token] = 4
        let persisted = try JSONEncoder().encode(preferences)
        precondition(Trip.Preferences.restore(persisted) == preferences)
        precondition(Trip.Preferences.restore(Data("bad".utf8)) == nil)
        preferences.keep["bad"] = 2
        let untrusted = try JSONEncoder().encode(preferences)
        precondition(Trip.Preferences.restore(untrusted) == nil)
        preferences.keep = [token: 21]
        let excessive = try JSONEncoder().encode(preferences)
        precondition(Trip.Preferences.restore(excessive) == nil)
        print("PASS download preferences remain independent and malformed local choices fail closed")
        let original = owned("movie")
        precondition(original.ownedForTrip(by: owner) && !original.ownedForTrip(by: other))
        let legacy = try JSONDecoder().decode(DownloadRecord.self, from: JSONEncoder().encode(download("legacy")))
        precondition(!legacy.ownedForTrip(by: owner) && legacy.originProfileID == nil)
        for edit: (inout DownloadRecord) -> Void in [
            { $0.originProfileID = UUID() }, { $0.ownerAccountID = "different" },
            { $0.originViewerStamp = nil }, { $0.ownerUnknown = true }, { $0.heldForOwner = true },
            { $0.queuedSignedOut = true }, { $0.peerProfileID = UUID() }
        ] {
            var changed = original
            edit(&changed)
            precondition(!changed.ownedForTrip(by: owner))
        }
        var local = owned("guest")
        local.ownerAccountID = nil
        local.queuedSignedOut = true
        local.originViewerStamp = guest.stamp
        precondition(local.ownedForTrip(by: guest) && !local.ownedForTrip(by: owner))
        print("PASS trip ownership rejects unclaimed, legacy, conflicting, held and replaced viewers")

        let movie = row("movie", "movie", 7_200_000, 7_100)
        let time = WatchTimePlan(playback: state([movie]))
        let exact = time.times(for: original)
        precondition(exact?.runtime == 7_200_000 && exact?.left == 7_192_900)
        precondition(time.times(for: download("movie", video: "movie:1:1", episode: 1)) == nil)
        let orphan = WatchTimePlan(playback: state([], points: [
            "movie": .object(["updatedAt": .integer(1), "durationMs": .integer(120_000), "offsetMs": .integer(60_000)])
        ]))
        precondition(orphan.times(for: original)?.runtime == 120_000 && orphan.times(for: original)?.left == 60_000)
        let ready = DownloadGroup(id: "m", title: "m", poster: nil, type: "movie",
                                  records: [original, owned("movie"), owned("unknown")])
        let overview = time.offline(ready: [ready], serverCount: 1)
        precondition(overview.knownMS == 7_192_900 && overview.playableMS == 7_200_000 && overview.unknownCount == 2)
        let unplayed = WatchTimePlan(playback: state([]))
        precondition(unplayed.times(for: original, measured: 90_000)?.left == 90_000)
        precondition(time.times(for: original, measured: 7_200_200)?.left == 7_193_100)
        precondition(time.times(for: original, measured: 8_000_000) == nil)
        precondition(WatchTimePlan(playback: nil).times(for: original, measured: 90_000) == nil)
        let invalid = WatchTimePlan(playback: state([], points: ["movie": .object(["offsetMs": .integer(1)])]))
        precondition(invalid.times(for: original, measured: 90_000) == nil)
        print("PASS exact runtime and remaining time, measured local copy, retained points, deduplication and unknowns")

        let waiting = owned("queue", state: .queued)
        var hidden = owned("held", state: .paused)
        hidden.heldForOwner = true
        let unavailable = owned("missing")
        let alternate = owned("movie", state: .downloading)
        let index = Trip.Inventory(records: [waiting, hidden, unavailable, alternate, original],
            ready: [original.id], server: [], owner: owner, time: time, measured: [:],
            sizes: [original.id: 123], space: [waiting.id])
        precondition(index.items.map(\.id) == [waiting.id, original.id])
        precondition(index.match(.movie("movie")) == .ready(original.id))
        precondition(index.match(.movie("missing")) == .checkDownloads)
        precondition(index.match(.movie("held")) == .checkDownloads)
        precondition(index.match(.movie("queue")) == .pending(waiting.id))
        precondition(index.match(.movie("new")) == .chooseSource)
        precondition(index.match(.movie("alias"), aliases: ["movie"]) == .ready(original.id))
        precondition(index.match(.episode("movie", 1, 1)) == .chooseSource)
        precondition(index.items.last?.bytes == 123 && index.items.last?.left == 7_192_900)
        let foreign = Trip.Inventory(records: [waiting], ready: [], server: [], owner: other, time: time,
                                     measured: [:], sizes: [:], space: [waiting.id])
        precondition(foreign.items.isEmpty && foreign.match(.movie("queue")) == .checkDownloads)
        print("PASS verified completed and owned pending inventory, unavailable copies, aliases and private transfer exclusion")

        let saved = download("movie")
        let receipt = Trip.PlayingCopy(record: saved, bytes: 10, duration: 7_200)
        precondition(Trip.PlayingCopy(record: saved, bytes: 11, duration: 7_200) == nil)
        precondition(Trip.PlayingCopy(record: saved, bytes: 10, duration: .infinity) == nil)
        precondition(Trip.PlayingCopy(record: waiting, bytes: 10, duration: 90) == nil)
        precondition(Trip.PlayingCopy(record: original, bytes: 10, duration: 90) == nil)
        let savedIndex = Trip.Inventory(records: [], ready: [], server: [], owner: owner, time: time, measured: [:],
                                        sizes: [:], space: [], fromPlayer: [receipt!])
        precondition(savedIndex.items.first?.left == 7_192_900 && savedIndex.items.first?.bytes == 10)
        let collision = Trip.Inventory(records: [saved], ready: [saved.id], server: [], owner: owner,
            time: time, measured: [:], sizes: [:], space: [], fromPlayer: [receipt!])
        precondition(collision.items.isEmpty && collision.match(.movie("movie")) == .checkDownloads)
        print("PASS verified player copies preserve the exact playhead and reject collisions or mismatched receipts")

        let typed = owned("tmdb:movie:123")
        let bare = owned("tmdb:123", state: .downloading)
        let sameMovie = Trip.Inventory(records: [bare, typed], ready: [typed.id], server: [], owner: owner,
            time: unplayed, measured: [:], sizes: [typed.id: 1], space: [bare.id])
        precondition(sameMovie.items.map(\.id) == [typed.id])
        precondition(sameMovie.match(.movie("tmdb:123")) == .ready(typed.id))
        precondition(sameMovie.match(.movie("tmdb:movie:123")) == .ready(typed.id))
        precondition(sameMovie.match(.movie("tmdb:show:123")) == .chooseSource)
        print("PASS typed movie aliases share a single slot without conflating show or watch identities")

        func slot(_ title: String, _ left: UInt64?, _ bytes: Int64?, pending: Bool = false,
                  storage: Bool = true) -> Trip.Item {
            Trip.Item(id: UUID(), key: .movie(title), ready: !pending, runtime: left, left: left,
                      bytes: bytes, storage: storage)
        }
        let a = slot("A", 30_001, 700_000_000)
        let b = slot("B", 29_999, 300_000_000)
        let duplicate = slot("A", 1, 1, pending: true)
        let unknown = slot("unknown", nil, 1)
        let unmeasured = slot("unmeasured", 1, nil)
        let pending = slot("waiting", 120_000, 10_000_000, pending: true)
        let full = slot("full", 1, 1, pending: true, storage: false)
        let all = [pending, duplicate, full, a, b, unknown, unmeasured]
        let reviews = Set([pending.id, full.id, duplicate.id])
        let one = Trip.plan(all, budget: .minutes(1), reviewed: reviews)
        precondition(one.chosen == [a.id, b.id] && one.left == 60_000 && one.minutes == 1)
        precondition(one.items.count == 6 && one.reason[full.id] == .space)
        precondition(one.playable == 60_001 && one.remaining == 60_001 && one.unknownReady == 1)
        let single = Trip.plan(index.items, budget: .minutes(1))
        precondition(single.playable == 7_200_000 && single.remaining == 7_192_900 && single.chosen.isEmpty)
        precondition(one.reason[unknown.id] == .unknown && one.reason[unmeasured.id] == .over)
        let more = Trip.plan(all, budget: .minutes(4))
        precondition(more.chosen == [a.id, b.id, unmeasured.id] && more.reason[pending.id] == .review)
        let withPending = Trip.plan(all, budget: .minutes(4), reviewed: reviews)
        precondition(withPending.chosen == [a.id, b.id, unmeasured.id, pending.id])
        precondition(withPending.pending == 1 && withPending.minutes == 4 && withPending.unknownSize == 1)
        let bySize = Trip.plan(all, budget: .megabytes(1_000), reviewed: reviews)
        precondition(bySize.chosen == [a.id, b.id] && bySize.reason[unmeasured.id] == .unknown)
        let swapped = Trip.plan(all, budget: .megabytes(1_000), reviewed: reviews, excluded: [a.id])
        precondition(swapped.chosen == [b.id, unknown.id, pending.id] && swapped.unknownTime == 1)
        precondition(swapped.reason[a.id] == .excluded && swapped.bytes == 310_000_001)
        let bad = [slot("huge", .max, .max), slot("zero", 0, 0), slot("bad", nil, -1)]
        precondition(Trip.plan(bad, budget: .minutes(30)).chosen.isEmpty)
        precondition(Trip.plan(bad, budget: .megabytes(100)).chosen.isEmpty)
        precondition(Trip.plan([a], budget: .minutes(0)).chosen.isEmpty)
        print("PASS exact minute and decimal size limits, explicit pending review, deduplication and exclusions")

        let spare: Int64 = 200 * 1024 * 1024
        precondition(Trip.space(free: spare + 70, pending: [(100, 30)]))
        precondition(!Trip.space(free: spare + 69, pending: [(100, 30)]))
        precondition(!Trip.space(free: spare + 70, pending: [(100, 30), (12, 0)]))
        precondition(!Trip.space(free: nil, pending: [(100, 0)]))
        for invalid: (Int64, Int64) in [(0, 0), (1, 2), (1, -1), (-1, 0)] {
            precondition(!Trip.space(free: .max, pending: [invalid]))
        }
        precondition(!Trip.space(free: .max, pending: [(.max, 0)]))
        precondition(Trip.Quality.all.accepts(100) && !Trip.Quality.hd.accepts(100))
        precondition(!Trip.Quality.fullHD.accepts(720) && Trip.Quality.hd.accepts(1080))
        precondition(Trip.Quality.ultraHD.accepts(4000) && Trip.Quality.ultraHD.accepts(2160))
        precondition(!Trip.Quality.ultraHD.accepts(1080))
        print("PASS storage reservations and download-only quality floors")

        let now = Date()
        let old = now.addingTimeInterval(-500)
        func video(_ id: String, season: Int = 1, episode: Int, release: Date? = old,
                   allowed: Bool = true) -> Trip.Episode {
            .init(id: id, season: season, episode: episode, release: release, allowed: allowed)
        }
        let series = [video("special", season: 0, episode: 1), video("one", episode: 1),
                      video("three", episode: 3), video("two", episode: 2), video("later", episode: 4, release: .distantFuture),
                      video("refused", episode: 5, allowed: false), video("duplicate", episode: 6),
                      video("other", episode: 6), video("collision", episode: 7), video("collision", episode: 8),
                      video("undated", episode: 9, release: nil), video("season", season: 2, episode: 1)]
        let reviewed = Trip.episodes(series, watched: ["one"], omit: [], keep: 2, now: now)
        precondition(reviewed.map(\.id) == ["two", "three"])
        precondition(Trip.episodes(series, watched: ["one", "two"], omit: [], keep: 2, now: now).map(\.id) == ["three", "season"])
        precondition(Trip.episodes(series, watched: [], omit: ["one", "two"], keep: 0, now: now).map(\.id) == ["three", "season"])
        precondition(Trip.episodes(series, watched: [], omit: [], keep: 1, now: old.addingTimeInterval(-1)).isEmpty)
        print("PASS exact ordered unwatched inventory, release vetoes, collisions, exclusions and keep-next refresh")

        let stamp = UInt64(now.timeIntervalSince1970)
        func history(_ watched: Bool, playing: Bool = false, malformed: Bool = false, resume: UInt64? = nil) -> Trip.History? {
            let playback = VortxJSON.object([
                "history": .array([]), "continueWatching": .array([]),
                "watchedTitles": .object(["movie": .integer(watched ? 1 : 0)]),
                "watchedVideoIdsByTitle": .object(["show": malformed ? .null : .array([.string("show:1:1")])]),
                "resumeById": .object(playing ? ["movie": .object(["offsetMs": .integer(1)])] : [:])
            ])
            let signal = VortxJSON.object(["watched_at": .unsigned(stamp),
                "resume_at": resume.map(VortxJSON.unsigned) ?? .null, "resume_ms": .unsigned(6_999_000)])
            let library = VortxJSON.object(["watchLog": .object(["movie": signal, "show:1:1": signal])])
            return Trip.History(playback: playback, library: library)
        }
        var episode = download("show", video: "show:1:1", episode: 1)
        episode.originProfileID = profile
        episode.ownerAccountID = owner.account
        episode.originViewerStamp = owner.stamp
        let completed = history(true)!
        precondition(completed.watchedEpisodes("show") == ["show:1:1"])
        precondition(!completed.finished(download("show", video: "show:1:2", episode: 2)))
        precondition(completed.finished(episode) && completed.finished(original))
        precondition(history(true, malformed: true) == nil)
        precondition(history(false)?.finished(original) == false && history(true, playing: true)?.finished(original) == false)
        let before = Date(timeIntervalSince1970: Double(stamp) - 5)
        let eligible = DownloadRecord(contentId: "movie", videoId: "movie", type: "movie", name: "M",
            poster: nil, season: nil, episode: nil, sourceName: nil, qualityText: nil, isTorrent: false,
            headers: nil, remoteURL: "", localFilename: "movie.mp4", state: .completed, addedAt: before)
        var ownedMovie = eligible
        ownedMovie.originProfileID = profile
        ownedMovie.originViewerStamp = owner.stamp
        ownedMovie.ownerAccountID = owner.account
        precondition(completed.mayDelete(ownedMovie, owner: owner, consent: before, now: now))
        precondition(!completed.mayDelete(ownedMovie, owner: owner, consent: nil, now: now))
        precondition(!completed.mayDelete(ownedMovie, owner: other, consent: before, now: now))
        precondition(!completed.mayDelete(ownedMovie, owner: owner, consent: now, now: now))
        precondition(!completed.mayDelete(ownedMovie, owner: owner, consent: before, now: before))
        precondition(!completed.mayDelete(original, owner: owner, consent: before, now: now))
        precondition(history(true, resume: stamp)?.mayDelete(ownedMovie, owner: owner, consent: before, now: now) == true)
        precondition(history(true, resume: stamp + 1)?.mayDelete(ownedMovie, owner: owner, consent: before, now: now) == false)
        precondition(history(true, playing: true, resume: stamp)?.mayDelete(ownedMovie, owner: owner, consent: before, now: now) == false)
        print("PASS completed playhead has equal clocks while a later resume or active rewatch vetoes deletion")
        var peer = original
        peer.peerProfileID = UUID()
        let privateCopies = Trip.Inventory(records: [original, peer], ready: [original.id, peer.id], server: [],
            owner: guest, time: time, measured: [:], sizes: [:], space: [])
        precondition(privateCopies.items.isEmpty)
        let peerCopies = Trip.Inventory(records: [peer], ready: [peer.id], server: [],
            owner: owner, time: time, measured: [:], sizes: [:], space: [])
        precondition(peerCopies.items.isEmpty)
        print("PASS completed files must belong to the current account and peer")
        ownedMovie.state = .downloading
        precondition(!completed.mayDelete(ownedMovie, owner: owner, consent: before, now: now))
        print("PASS separate local consent and acknowledged watched proof exclude old, borrowed and active files")
    }
}
