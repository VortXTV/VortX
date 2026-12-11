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
//   4. the memory carries the owner it belongs to: an adoption purges unless that account adopts;
//   5. a published sign-out forgets the account's memory and records the device as signed out;
//   6. a launch reconciles the memory with the saved session, so a sign-out or an adoption that was cut
//      short never leaves one account's memory waiting for whoever uses the device next, while what a
//      signed-out device remembers stays its own across launches.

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
        UsenetReleaseMemory.shared.recordDead(nzbURLs: [releaseLink], postHash: nil)
        for (key, value) in unrelated { defaults.set(value, forKey: key) }
        // Read once so the per-profile memo of the last stream store is populated, as it is in a running app.
        for profile in [owner, second] { _ = LastStreamStore.entry(for: "tt0001", profileID: profile) }
    }

    /// A usenet release this device remembers as missing on every provider.
    static let releaseLink = "https://indexer.example/api?t=get&id=1&apikey=KEY"

    static func savedKeys(ofClass prefixes: [String]) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
    }

    /// True when nothing of the class is left for any profile, in the saved values or the in-memory view. The
    /// release memory saves from its own queue, so its saved value is checked after its saves are written (1).
    static func isEmpty() -> Bool {
        savedKeys(ofClass: [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]).isEmpty
            && defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil
            && UsenetReleaseMemory.shared.verdict(forNZBURLs: [releaseLink]) == nil
            && LastStreamStore.entry(for: "tt0001", profileID: owner) == nil
    }

    /// True when the owner profile still reads everything `populate()` wrote.
    static func isIntact() -> Bool {
        LastStreamStore.entry(for: "tt0001", profileID: owner) == entry("first")
            && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults) == pick("tt0001")
            && defaults.data(forKey: InfuseReturnPolicy.storeKey) == handoffs
            && UsenetReleaseMemory.shared.verdict(forNZBURLs: [releaseLink]) == .dead
    }

    static var stamp: String? { defaults.string(forKey: DevicePlaybackMemory.ownerKey) }

    static func removeEverything() {
        let prefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix]
        for key in savedKeys(ofClass: prefixes) { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: InfuseReturnPolicy.storeKey)
        UsenetReleaseMemory.shared.forgetAll()
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        for key in unrelated.keys { defaults.removeObject(forKey: key) }
        LastStreamStore.invalidateCache()
    }
}

@main
struct DevicePlaybackMemoryTests {
    @MainActor
    static func main() async {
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
        expect(DevicePlaybackMemory.deviceKeys == [InfuseReturnPolicy.storeKey, UsenetReleaseMemory.storeKey],
               "the device-wide family is the pending external player handoffs and the remembered usenet releases")

        // 1. The account purge.
        Fixture.populate()
        expect(!Fixture.handoffs.isEmpty
                && LastStreamStore.entry(for: "tt0001", profileID: owner) != nil
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults) != nil
                && defaults.data(forKey: Fixture.lastStreamKey(Fixture.corrupt) + ".undecodable") != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) != nil,
               "the fixture holds a last stream, a prepared pick, a kept-aside blob and a handoff")
        final class EngineForgets: @unchecked Sendable {
            let lock = NSLock()
            var count = 0
            var owedWhenAsked = 0
            var confirms = true
            func add(owed: Bool) { lock.withLock { count += 1; if owed { owedWhenAsked += 1 } } }
            var current: Int { lock.withLock { count } }
            var owed: Int { lock.withLock { owedWhenAsked } }
            var confirming: Bool {
                get { lock.withLock { confirms } }
                set { lock.withLock { confirms = newValue } }
            }
        }
        let engineForgets = EngineForgets()
        UsenetReleaseMemory.installEngineForget {
            // A quit right now must still owe the forget: the purge saves it before the engine is asked.
            engineForgets.add(owed: UsenetReleaseMemory(defaults: .standard).engineForgetOwed)
            return engineForgets.confirming
        }
        DevicePlaybackMemory.purge(defaults: defaults)
        for _ in 0..<200 where engineForgets.current == 0 { try? await Task.sleep(for: .milliseconds(10)) }
        expect(engineForgets.current == 1,
               "the account purge asks the local engine to forget its device-wide book of releases")
        expect(engineForgets.owed == 1, "the account purge saves the engine forget as owed before it asks the engine")
        for _ in 0..<200 where UsenetReleaseMemory.shared.engineForgetOwed { try? await Task.sleep(for: .milliseconds(10)) }
        expect(!UsenetReleaseMemory.shared.engineForgetOwed && !UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
               "a forget the engine confirmed is owed no more, after a restart too")
        engineForgets.confirming = false
        DevicePlaybackMemory.purge(defaults: defaults)
        for _ in 0..<200 where engineForgets.current == 1 { try? await Task.sleep(for: .milliseconds(10)) }
        DevicePlaybackMemory.purge(defaults: defaults)
        for _ in 0..<200 where engineForgets.current == 2 { try? await Task.sleep(for: .milliseconds(10)) }
        expect(engineForgets.current == 3 && UsenetReleaseMemory(defaults: defaults).engineForgetOwed,
               "a forget no engine took survives the next purge and a restart")
        engineForgets.confirming = true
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
        await UsenetReleaseMemory.shared.savesWritten()
        expect(defaults.object(forKey: UsenetReleaseMemory.storeKey) == nil
                && UsenetReleaseMemory.shared.verdict(forNZBURLs: [Fixture.releaseLink]) == nil,
               "the account purge forgets the remembered usenet releases, saved and in memory")
        UsenetReleaseMemory.shared.recordPlayed(nzbURLs: ["https://indexer.example/nzb/after"], postHash: nil)
        expect(UsenetReleaseMemory.shared.verdict(forNZBURLs: [Fixture.releaseLink]) == nil,
               "a release remembered after the purge does not bring back what the purge forgot")
        UsenetReleaseMemory.shared.forgetAll()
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

        // 4. Adoption. The memory carries the owner it belongs to.
        Fixture.removeEverything()
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: "account-a", defaults: defaults)
        expect(Fixture.stamp == "account-a" && Fixture.isIntact(),
               "claiming the memory for an account records the account and forgets nothing")
        expect(!DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-a", defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == "account-a",
               "the account that owns the memory adopting again keeps it")
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == nil,
               "another account adopting the device inherits nothing, and the memory is left unowned")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "an adoption leaves every other preference alone")
        Fixture.populate()
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty(),
               "an account adopting a device whose memory has no recorded owner inherits nothing left on it")
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: nil, defaults: defaults)
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == nil,
               "an account adopting a signed-out device inherits nothing the signed-out device remembered")
        DevicePlaybackMemory.claim(accountID: "account-b", defaults: defaults)
        Fixture.populate()
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(Fixture.stamp == "account-b" && Fixture.isIntact(),
               "deleting a profile keeps the account's claim on the rest")
        DevicePlaybackMemory.purge(defaults: defaults)
        expect(Fixture.stamp == nil && Fixture.isEmpty(),
               "the account purge drops the claim with the memory")

        // 5. The published sign-out. The account's memory goes, and the device is recorded as signed out,
        // so what it remembers from then on is its own.
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: "account-b", defaults: defaults)
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a published sign-out forgets the account's memory and records the device as signed out")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "a published sign-out leaves every other preference alone")
        expect(UUID(uuidString: DevicePlaybackMemory.signedOutOwner) == nil,
               "the signed-out owner can never be an account id, which is always a UUID")

        // 6. Launch. The saved session decides, not what the last run managed to publish.
        // A sign-out that deleted the saved session and never published: the next launch has no session.
        Fixture.removeEverything()
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: "account-a", defaults: defaults)
        expect(DevicePlaybackMemory.reconcile(savedAccountID: nil, defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a launch with no saved session forgets what the last account left and records the device as signed out")
        // What a signed-out device remembers is its own, across launches.
        Fixture.populate()
        expect(!DevicePlaybackMemory.reconcile(savedAccountID: nil, defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a signed-out launch keeps what the signed-out device remembered")
        // Memory from before owners were recorded proves nothing about who wrote it.
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        expect(DevicePlaybackMemory.reconcile(savedAccountID: nil, defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a signed-out launch that finds memory with no recorded owner forgets it")
        // An adoption cut short after the new session was saved: the saved account is not the owner.
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: "account-a", defaults: defaults)
        expect(DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == "account-b",
               "a launch that restores another account forgets the previous account's memory and claims it")
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: nil, defaults: defaults)
        expect(DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == "account-b",
               "a launch that restores an account forgets what the signed-out device remembered")
        // The ordinary relaunch.
        Fixture.populate()
        expect(!DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == "account-b",
               "a launch that restores the account that owns the memory keeps it")
        // Memory with no recorded owner proves nothing about who wrote it.
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        expect(DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == "account-b",
               "a launch that finds memory with no recorded owner forgets it and claims the device")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "a launch leaves every other preference alone")
        expect(!DevicePlaybackMemory.profileKeyPrefixes.contains { DevicePlaybackMemory.ownerKey.hasPrefix($0) }
                && !DevicePlaybackMemory.deviceKeys.contains(DevicePlaybackMemory.ownerKey),
               "the owner record is not one of the purged families' own keys")

        // `exit` skips deferred work, so the values this run wrote are removed here on both outcomes.
        Fixture.removeEverything()
        await UsenetReleaseMemory.shared.savesWritten()
        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
