// Standalone strict-concurrency contract for the one purge of device-local playback memory: the stream each
// title last played, the prepared next-episode pick and the pending external player handoffs. Compiles the
// real stores with minimal dependency stubs. Run through scripts/test-device-playback-memory.sh.
//
// The owner profile id is the same fixed value in every account, so a per-profile key alone does not keep
// two accounts on one device apart. What is proven here, against the production store files:
//   1. the account purge leaves nothing of the class behind for any profile, in the saved values or in the
//      in-memory view, and leaves every other preference alone;
//   2. a write after the purge starts from an empty store, so nothing returns through a stale memo;
//   3. the per-profile purge of a deleted profile takes only that profile's entries;
//   4. an adoption purges unless the same account is still signed in.

import Foundation

// MARK: - Minimal dependency stubs (the real symbols live in files not compiled into this test)

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {}
}

enum VXProbeRedaction {
    static func identityToken(_ raw: String) -> String { "tok" }
}

struct PlaybackMeta: Hashable {
    let libraryId: String
    let videoId: String
    let type: String
    let name: String
    let poster: String?
    let season: Int?
    let episode: Int?
}

// MARK: - Fixtures

/// `LastStreamStore` persists through the standard defaults, so the whole test runs on this process's own
/// standard defaults with profile ids of its own and removes every value it wrote.
@MainActor
private enum Fixture {
    static let defaults = UserDefaults.standard
    /// The fixed owner profile id every account shares (`UserProfile.ownerID`).
    static let owner = UUID(uuidString: "00000000-0000-0000-0000-00000000A11C")!
    static let second = UUID()
    static let corrupt = UUID()

    static let preparedAt = Date(timeIntervalSinceReferenceDate: 2_000_000)

    /// Preferences that are not resolved playback material and must survive every purge.
    static var unrelated: [String: String] {
        [
            "stremiox.seriesSourceSticky.\(owner.uuidString)": "manual source choice",
            "stremiox.sourcePins.\(owner.uuidString)": "pinned sources",
            "stremiox.savedLinks.\(owner.uuidString)": "saved links",
            "stremiox.seriesSubtitleMemory.\(owner.uuidString)": "subtitle memory",
            "vortx.streaming.autoPickBest": "a setting"
        ]
    }

    static func lastStreamKey(_ profile: UUID) -> String { LastStreamStore.keyPrefix + profile.uuidString }

    static func entry(_ title: String) -> LastStreamStore.Entry {
        LastStreamStore.Entry(
            videoId: "tt0001:2:10", url: "https://cdn.example.invalid/\(title).mkv?token=signed",
            title: title, season: 2, episode: 10, name: "Show", poster: nil, type: "series",
            qualityText: "1080p", bingeGroup: "group-a", torrent: false, savedAt: preparedAt,
            headers: ["Referer": "https://addon.example.invalid/"], debridService: "service",
            infoHash: "0123456789abcdef0123456789abcdef01234567", debridFileId: 7, debridTorrentId: 11,
            fileIdx: 3, linkSavedAt: preparedAt)
    }

    static func pick(_ seriesID: String) -> PreparedEpisodePick {
        PreparedEpisodePick(
            seriesID: seriesID, originVideoID: "\(seriesID):2:10", videoID: "\(seriesID):2:11",
            url: "https://cdn.example.invalid/e11.mkv?token=signed", title: "Episode 11", name: "Show",
            type: "series", season: 2, episode: 11, poster: nil, qualityText: "1080p", bingeGroup: "group-a",
            headers: ["Referer": "https://addon.example.invalid/"], torrent: false,
            infoHash: "0123456789abcdef0123456789abcdef01234567", fileIdx: 3, debridService: "service",
            debridFileId: 7, debridTorrentId: 11, preparedAt: preparedAt,
            stickyAddon: "Addon", stickyBingeGroup: "group-a", stickyAudioLanguage: "en", stickyResolution: 1080)
    }

    /// Encoded once: two encodings of the same value need not be byte-identical.
    static let handoffs: Data = {
        let meta = PlaybackMeta(libraryId: "tt0001", videoId: "tt0001:2:10", type: "series", name: "Show",
                                poster: nil, season: 2, episode: 10)
        let handoff = InfuseReturnPolicy.makeHandoff(
            token: "0123456789abcdef0123456789abcdef",
            stream: URL(string: "https://cdn.example.invalid/e10.mkv?token=signed")!, meta: meta,
            profileID: owner.uuidString, durationSeconds: 1_800, now: preparedAt)
        return (try? JSONEncoder().encode([handoff])) ?? Data()
    }()

    /// What one account leaves behind: both stores for two profiles, a quarantined undecodable last-stream
    /// blob for a third, a pending handoff, and unrelated preferences.
    static func populate() {
        for profile in [owner, second] {
            LastStreamStore.record(libraryId: "tt0001", entry: entry("first"), profileID: profile)
            LastStreamStore.record(libraryId: "tt0002", entry: entry("second"), profileID: profile)
            PreparedEpisodePickStore.record(pick("tt0001"), profileID: profile, defaults: defaults)
        }
        defaults.set(Data("not a store blob {{{".utf8), forKey: lastStreamKey(corrupt))
        LastStreamStore.invalidateCache()
        _ = LastStreamStore.entry(for: "tt0001", profileID: corrupt)   // keeps the raw bytes aside
        defaults.set(handoffs, forKey: InfuseReturnPolicy.storeKey)
        for (key, value) in unrelated { defaults.set(value, forKey: key) }
        // Read once so the per-profile memo of the last stream store is populated, as it is in a running app.
        for profile in [owner, second] { _ = LastStreamStore.entry(for: "tt0001", profileID: profile) }
    }

    static func savedKeys(ofClass prefixes: [String]) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
    }

    static func removeEverything() {
        let prefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]
        for key in savedKeys(ofClass: prefixes) { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: InfuseReturnPolicy.storeKey)
        for key in unrelated.keys { defaults.removeObject(forKey: key) }
        LastStreamStore.invalidateCache()
    }
}

@main
struct DevicePlaybackMemoryTests {
    @MainActor
    static func main() {
        var passed = 0
        var failed = 0
        func expect(_ condition: Bool, _ message: String) {
            if condition {
                passed += 1
                print("PASS  \(message)")
            } else {
                failed += 1
                print("FAIL  \(message)")
            }
        }
        let defaults = Fixture.defaults
        let owner = Fixture.owner
        let second = Fixture.second
        let classPrefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]
        Fixture.removeEverything()

        // The class this purge covers is exactly the stores' own keys.
        expect(DevicePlaybackMemory.profileKeyPrefixes == classPrefixes,
               "the per-profile families are the last stream and the prepared pick")
        expect(DevicePlaybackMemory.deviceKeys == [InfuseReturnPolicy.storeKey],
               "the device-wide family is the pending external player handoffs")

        // 1. The account purge.
        Fixture.populate()
        expect(!Fixture.handoffs.isEmpty
                && LastStreamStore.entry(for: "tt0001", profileID: owner) != nil
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults) != nil
                && defaults.data(forKey: Fixture.lastStreamKey(Fixture.corrupt) + ".undecodable") != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) != nil,
               "the fixture holds a last stream, a prepared pick, a kept-aside blob and a handoff")
        DevicePlaybackMemory.purge(defaults: defaults)
        for (name, profile) in [("the owner profile", owner), ("another profile", second)] {
            expect(LastStreamStore.entry(for: "tt0001", profileID: profile) == nil
                    && LastStreamStore.entry(for: "tt0002", profileID: profile) == nil,
                   "the account purge forgets every last stream of \(name)")
            expect(PreparedEpisodePickStore.pick(for: "tt0001", profileID: profile, defaults: defaults) == nil,
                   "the account purge forgets the prepared pick of \(name)")
        }
        expect(Fixture.savedKeys(ofClass: classPrefixes).isEmpty,
               "no saved value of the class is left for any profile, kept-aside copies included")
        expect(defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil,
               "the account purge forgets the pending external player handoffs")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "source choices, pins, saved links, subtitle memory and settings survive the account purge")

        // 2. Nothing returns through a stale memo.
        LastStreamStore.record(libraryId: "tt0003", entry: Fixture.entry("third"), profileID: owner)
        let rewritten = defaults.data(forKey: Fixture.lastStreamKey(owner))
            .flatMap { try? JSONDecoder().decode([String: LastStreamStore.Entry].self, from: $0) }
        expect(rewritten.map { Set($0.keys) } == ["tt0003"],
               "a write after the purge starts from an empty store")

        // 3. The per-profile purge of a deleted profile.
        Fixture.removeEverything()
        Fixture.populate()
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(LastStreamStore.entry(for: "tt0001", profileID: second) == nil
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: second, defaults: defaults) == nil
                && Fixture.savedKeys(ofClass: classPrefixes).allSatisfy { !$0.contains(second.uuidString) },
               "a deleted profile's last streams and prepared pick are forgotten")
        expect(LastStreamStore.entry(for: "tt0001", profileID: owner) == Fixture.entry("first")
                && LastStreamStore.entry(for: "tt0002", profileID: owner) == Fixture.entry("second")
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults)
                    == Fixture.pick("tt0001"),
               "deleting one profile keeps every other profile's memory")
        expect(defaults.data(forKey: Fixture.lastStreamKey(Fixture.corrupt) + ".undecodable") != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) == Fixture.handoffs
                && Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "deleting one profile leaves other profiles' copies, handoffs and preferences alone")
        Fixture.removeEverything()
        Fixture.populate()
        DevicePlaybackMemory.purge(profileID: Fixture.corrupt, defaults: defaults)
        expect(Fixture.savedKeys(ofClass: classPrefixes).allSatisfy { !$0.contains(Fixture.corrupt.uuidString) },
               "a deleted profile's kept-aside copy goes with it")

        // 4. Adoption.
        Fixture.removeEverything()
        Fixture.populate()
        expect(!DevicePlaybackMemory.purgeForAdoption(
                    signedInAccountID: "account-a", adoptingAccountID: "account-a", defaults: defaults)
                && LastStreamStore.entry(for: "tt0001", profileID: owner) == Fixture.entry("first")
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults) != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) != nil,
               "the same account signing in again while still signed in keeps its memory")
        expect(DevicePlaybackMemory.purgeForAdoption(
                    signedInAccountID: "account-a", adoptingAccountID: "account-b", defaults: defaults)
                && LastStreamStore.entry(for: "tt0001", profileID: owner) == nil
                && Fixture.savedKeys(ofClass: classPrefixes).isEmpty
                && defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil,
               "another account adopting the device inherits nothing")
        Fixture.populate()
        expect(DevicePlaybackMemory.purgeForAdoption(
                    signedInAccountID: nil, adoptingAccountID: "account-b", defaults: defaults)
                && LastStreamStore.entry(for: "tt0001", profileID: owner) == nil
                && Fixture.savedKeys(ofClass: classPrefixes).isEmpty
                && defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil,
               "an account adopting a signed-out device inherits nothing left on it")

        // `exit` skips deferred work, so the values this run wrote are removed here on both outcomes.
        Fixture.removeEverything()
        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
