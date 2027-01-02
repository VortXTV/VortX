// Standalone strict-concurrency contract for the one purge of device-local playback memory: the stream each
// title last played, the prepared next-episode pick, the per-series subtitle on and off choices, the source list
// chips Remember filters keeps, the Live TV favourites, recent channels and reminders, the pending external
// player handoffs, the remembered usenet releases and the verified track facts. Compiles the real stores with
// minimal dependency stubs. Run through
// scripts/test-device-playback-memory.sh.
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
//      signed-out device remembers stays its own across launches;
//   7. memory a build that recorded no owner wrote (no owner record at all) is the saved session's, as
//      that build treated it: the first launch after the update claims it and forgets nothing. A purge
//      records the memory as nobody's, so a missing record can only mean that build wrote it;
//   8. a purge records the memory as nobody's before it forgets anything and never removes that record, so
//      a purge that stops part way, as a process that dies in it does, is never taken for memory from
//      before the update: the next launch forgets what it left, whichever session it restores.

import CryptoKit
import Foundation

// MARK: - Minimal dependency stubs (the real symbols live in files not compiled into this test)

enum DiagnosticsLog {
    static func log(_ category: String, _ message: String) {}
}

enum VXProbeRedaction {
    static func identityToken(_ raw: String) -> String { "tok" }
}

/// The guide's schedule request signs through the edge (the Live TV memory compiles beside it, unused here).
enum VortXEdgeAuth { static func sign(_ request: inout URLRequest) {} }

/// The device key that seals the links Continue Watching reopens (the Keychain is not compiled into this test).
@MainActor enum SavedLinkKey {
    static let value = SymmetricKey(size: .bits256)
    static func current() -> SymmetricKey? { value }
}

/// The active profile the per-series subtitle memory reads and writes under (the real store lives in a file
/// not compiled into this test).
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID?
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

/// This process's standard defaults, except that writes stop after `budget` of them: what a process that
/// dies part way through a purge leaves behind for the next launch.
private final class StoppingDefaults: UserDefaults, @unchecked Sendable {
    private var budget: Int
    private(set) var writes = 0

    init(budget: Int) {
        self.budget = budget
        super.init(suiteName: nil)!
    }

    private func spend() -> Bool {
        guard budget > 0 else { return false }
        budget -= 1
        writes += 1
        return true
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        guard spend() else { return }
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        guard spend() else { return }
        super.removeObject(forKey: defaultName)
    }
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
            "vortx.streaming.autoPickBest": "a setting",
            // The Remember filters setting is how this device works: it stays when the chips it kept go.
            SourceQuickFilterMemoryKeys.enabled: "a device setting"
        ]
    }

    static let captionPrefix = "vortx.preferAddonSDH."
    static let skipPrefixes = ["vortx.autoSkipIntro.", "vortx.autoSkipRecap.", "vortx.wholeEpisodes."]
    static func captionKey(_ profile: UUID) -> String { captionPrefix + profile.uuidString }

    static func soundKey(_ profile: UUID) -> String { DeviceAudioPresetSlot.audioPresetPrefix + profile.uuidString }

    /// The source list chips Remember filters keeps for `profile`, saved as the memory saves them.
    static func chipsKey(_ profile: UUID) -> String { SourceQuickFilterMemoryKeys.savedPrefix + profile.uuidString }
    static let chips = #"{"cache":true,"range":"DV"}"#

    static func lastStreamKey(_ profile: UUID) -> String { LastStreamStore.keyPrefix + profile.uuidString }

    /// The Live TV memory's key families, `<base>.<profile id>`: favourite channels, recent channels, reminders.
    static let liveLists = [LiveTVPreferences.favouritesKey, LiveTVPreferences.recentsKey,
                            LiveTVPreferences.remindersKey, LiveTVPreferences.numbersKey].map { $0 + "." }
    static let livePrefixes = liveLists + [LiveTVPreferences.layoutKey + "."]
    /// A reminder for a programme a day ahead, on whole seconds as the store saves it.
    static let liveReminder: LiveReminder = {
        let start = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 + 86_400).rounded())
        return LiveReminder(channelKey: "tv|news", channelName: "News", title: "Headlines",
                            start: start, end: start.addingTimeInterval(3_600))
    }()

    /// Marks a favourite, opens two channels and sets a reminder for `profile` through the real store, the way
    /// the Live screens do. Safe to repeat: what is already there is left as it is.
    static func useLiveTV(profile: UUID) {
        let live = LiveTVPreferences.shared
        live.bind(profileID: profile.uuidString)
        let channel = LiveGuideChannel(id: "news", type: "tv", name: "News", logo: nil,
                                       addonBase: "https://example.invalid/manifest.json", providerNumbers: [701])
        _ = live.numbering(for: [channel], binding: live.binding)
        let scope = LiveChannelLayout.Scope(binding: live.binding, viewer: profile, owner: "test",
                                            playlist: LiveGuideChannel.digest(channel.addonBase))
        var layout = LiveChannelLayout()
        layout.toggleChannel(channel.key)
        _ = live.save(layout, replacing: LiveChannelLayout(), for: scope, current: { true })
        if !live.isFavourite("tv|news") { live.toggleFavourite("tv|news") }
        live.recordOpened("tv|sport")
        live.recordOpened("tv|news")
        if !live.hasReminder(channelKey: liveReminder.channelKey, start: liveReminder.start) {
            live.toggleReminder(liveReminder)
        }
    }

    /// The owner profile's Live TV memory as the store reads it back, in memory.
    static var liveIntact: Bool {
        let live = LiveTVPreferences.shared
        let scope = LiveChannelLayout.Scope(binding: live.binding, viewer: owner, owner: "test",
                                            playlist: LiveGuideChannel.digest("https://example.invalid/manifest.json"))
        let channel = LiveGuideChannel(id: "news", type: "tv", name: "News", logo: nil,
                                       addonBase: "https://example.invalid/manifest.json")
        return live.layout(for: scope, current: { true })?.hidesChannel(channel.key) == true
            && live.profileID == owner.uuidString && live.favourites == ["tv|news"]
            && live.recents == ["tv|news", "tv|sport"] && live.reminders == [liveReminder]
    }

    /// No Live TV memory left: no saved key for any profile, and nothing in the store's in-memory view.
    static var liveEmpty: Bool {
        let live = LiveTVPreferences.shared
        return savedKeys(ofClass: livePrefixes).isEmpty
            && live.favourites.isEmpty && live.recents.isEmpty && live.reminders.isEmpty
    }

    /// The per-series subtitle memory's own key form, with no profile id: the family a purge must cover.
    static let subtitleMemoryPrefix = SeriesSubtitleMemory.storageKey("")
    static let subtitledSeries = "tt0001"

    /// Records an explicit subtitle choice for `profile` through the real store, the way the player does.
    static func chooseSubtitle(on: Bool, profile: UUID) {
        ProfileStore.shared.activeID = profile
        if on {
            SeriesSubtitleMemory.recordOn(seriesKey: subtitledSeries, language: "eng", kind: .embedded, forced: false)
        } else {
            SeriesSubtitleMemory.recordOn(seriesKey: subtitledSeries, language: "jpn", kind: .addon, forced: false)
            SeriesSubtitleMemory.recordOff(seriesKey: subtitledSeries)
        }
    }

    /// The subtitle choice `profile` reads for the fixture series, through the store's in-memory view.
    static func subtitleChoice(_ profile: UUID) -> SeriesSubtitleChoice? {
        ProfileStore.shared.activeID = profile
        return SeriesSubtitleMemory.choice(for: subtitledSeries)
    }

    static func entry(_ title: String) -> LastStreamStore.Entry {
        LastStreamStore.Entry(
            videoId: "tt0001:2:10", url: "https://cdn.example.invalid/\(title).mkv?token=signed",
            title: title, season: 2, episode: 10, name: "Show", poster: nil, type: "series",
            qualityText: "1080p", bingeGroup: "group-a", torrent: false, savedAt: preparedAt,
            headers: ["Referer": "https://addon.example.invalid/"], debridService: "service",
            infoHash: "0123456789abcdef0123456789abcdef01234567", debridFileId: 7, debridTorrentId: 11,
            fileIdx: 3, linkSavedAt: preparedAt)
    }

    /// A direct add-on link, the one kind whose address outlives the launch (sealed).
    static var linkedEntry: LastStreamStore.Entry {
        var linked = entry("linked")
        linked.debridService = nil
        linked.infoHash = nil
        linked.debridFileId = nil
        linked.debridTorrentId = nil
        linked.fileIdx = nil
        linked.linkSavedAt = nil
        return linked
    }

    /// The link another launch would reopen.
    static func reopenedLink(_ profile: UUID) -> String? {
        LastStreamStore.invalidateCache()
        return LastStreamStore.entry(for: "tt0009", profileID: profile, at: preparedAt)?.url
    }

    static func savedEntry(_ title: String) -> LastStreamStore.Entry {
        var saved = entry(title)
        saved.url = ""
        saved.headers = nil
        saved.linkSavedAt = nil
        return saved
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
            LastStreamStore.record(libraryId: "tt0009", entry: linkedEntry, profileID: profile)
            PreparedEpisodePickStore.record(pick("tt0001"), profileID: profile, defaults: defaults)
            defaults.set(chips, forKey: chipsKey(profile))
            defaults.set("night", forKey: soundKey(profile))
            defaults.set(true, forKey: captionKey(profile))
            for prefix in skipPrefixes { defaults.set(false, forKey: prefix + profile.uuidString) }
        }
        defaults.set(Data("not a store blob {{{".utf8), forKey: lastStreamKey(corrupt))
        LastStreamStore.invalidateCache()
        _ = LastStreamStore.entry(for: "tt0001", profileID: corrupt)   // stores a diagnostic marker
        defaults.set(handoffs, forKey: InfuseReturnPolicy.storeKey)
        UsenetReleaseMemory.shared.recordDead(nzbURLs: [releaseLink], postHash: nil)
        VerifiedTrackFactsStore.shared.record(verifiedReading, for: verifiedFile)
        chooseSubtitle(on: true, profile: second)
        chooseSubtitle(on: false, profile: owner)
        // The owner profile last, so the Live TV store holds the owner's memory as a Live screen does.
        useLiveTV(profile: second)
        useLiveTV(profile: owner)
        for (key, value) in unrelated { defaults.set(value, forKey: key) }
        // Read once so the per-profile memo of the last stream store is populated, as it is in a running app.
        for profile in [owner, second] { _ = LastStreamStore.entry(for: "tt0001", profileID: profile) }
        // The subtitle memory keeps the owner profile's choices in memory, as it does while the owner plays.
        _ = subtitleChoice(owner)
    }

    /// A usenet release this device remembers as missing on every provider.
    static let releaseLink = "https://indexer.example/api?t=get&id=1&apikey=KEY"

    /// A file whose tracks a player on this device read.
    static let verifiedFile = VerifiedTrackFacts.FileKey.torrent(
        infoHash: "0123456789abcdef0123456789abcdef01234567", fileIndex: 3)!
    static let verifiedReading = VerifiedTrackFacts.Reading(
        audio: [.init(language: "eng", channels: 6, immersive: .atmos)], subtitleLanguages: ["eng"],
        dolbyVisionProfile: 8)
    static var hasVerifiedFacts: Bool { VerifiedTrackFactsStore.shared.facts(for: verifiedFile) != nil }

    static func savedKeys(ofClass prefixes: [String]) -> [String] {
        defaults.dictionaryRepresentation().keys.filter { key in prefixes.contains { key.hasPrefix($0) } }
    }

    /// True when nothing of the class is left for any profile, in the saved values or the in-memory view. The
    /// release memory and the verified track facts save from their own queues, so their saved values are checked
    /// after their saves are written (1). `sharedStores` false leaves both out: a purge through a stand-in for the
    /// standard defaults (8) does not reach them, because their forget goes through their shared stores, not
    /// `defaults`.
    static func isEmpty(sharedStores: Bool = true) -> Bool {
        savedKeys(ofClass: [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix, subtitleMemoryPrefix,
                            SourceQuickFilterMemoryKeys.savedPrefix, DeviceAudioPresetSlot.audioPresetPrefix, captionPrefix]).isEmpty
            && defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil
            && (!sharedStores || UsenetReleaseMemory.shared.verdict(forNZBURLs: [releaseLink]) == nil)
            && (!sharedStores || !hasVerifiedFacts)
            && LastStreamStore.entry(for: "tt0001", profileID: owner) == nil
            && SavedLinkVault.link(title: "tt0009", video: linkedEntry.videoId, presentedAt: preparedAt,
                                   profile: owner, at: preparedAt) == nil
            && subtitleChoice(owner) == nil && subtitleChoice(second) == nil
            && liveEmpty
    }

    /// True when the owner profile still reads everything `populate()` wrote.
    static func isIntact(afterRestart: Bool = false) -> Bool {
        let next = PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults)
        let expected = pick("tt0001")
        let kept = afterRestart ? (next?.videoID == expected.videoID && next?.originVideoID == expected.originVideoID
            && next?.preparedAt == expected.preparedAt && next?.url == "" && next?.headers == nil) : next == expected
        return LastStreamStore.entry(for: "tt0001", profileID: owner) == savedEntry("first")
            && reopenedLink(owner) == linkedEntry.url
            && kept
            && defaults.data(forKey: InfuseReturnPolicy.storeKey) == handoffs
            && UsenetReleaseMemory.shared.verdict(forNZBURLs: [releaseLink]) == .dead
            && VerifiedTrackFactsStore.shared.facts(for: verifiedFile)?.hasAtmos == true
            && subtitleChoice(owner)?.enabled == false && subtitleChoice(owner)?.language == "ja"
            && defaults.string(forKey: chipsKey(owner)) == chips
            && defaults.string(forKey: soundKey(owner)) == "night"
            && defaults.bool(forKey: captionKey(owner))
            && liveIntact
    }

    static var stamp: String? { defaults.string(forKey: DevicePlaybackMemory.ownerKey) }

    static func removeEverything() {
        let prefixes = [LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix, subtitleMemoryPrefix,
                        SourceQuickFilterMemoryKeys.savedPrefix, DeviceAudioPresetSlot.audioPresetPrefix, captionPrefix] + skipPrefixes + livePrefixes
        for key in savedKeys(ofClass: prefixes) { defaults.removeObject(forKey: key) }
        defaults.removeObject(forKey: InfuseReturnPolicy.storeKey)
        UsenetReleaseMemory.shared.forgetAll()
        VerifiedTrackFactsStore.shared.forgetAll()
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        for key in unrelated.keys { defaults.removeObject(forKey: key) }
        LastStreamStore.invalidateCache()
        // Point the subtitle memory's in-memory view at a profile with nothing saved, so no fixture starts from
        // what an earlier one left in memory.
        ProfileStore.shared.activeID = nil
        _ = SeriesSubtitleMemory.choice(for: subtitledSeries)
        // And the Live TV store at a profile with nothing saved, for the same reason.
        LiveTVPreferences.shared.bind(profileID: UUID().uuidString)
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
        let account = UUID()
        func previewScope(_ unrestricted: Bool = true) -> String? {
            DevicePreviewSlot.namespace(for: account, unrestricted: unrestricted, defaults: defaults)
        }
        Fixture.removeEverything()
        expect(previewScope() == nil, "an unclaimed installation has no account picture namespace")
        DevicePlaybackMemory.claim(accountID: account.uuidString.lowercased(), defaults: defaults)
        let scope = previewScope()
        expect(scope != nil && previewScope(false) == nil, "PIN and restricted viewers cannot use account pictures")
        expect(DevicePreviewSlot.namespace(for: UUID(), unrestricted: true, defaults: defaults) == nil,
               "another account cannot consult this installation")
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(previewScope() == scope, "a roster edit does not retire the account picture namespace")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(previewScope() == nil && defaults.object(forKey: DevicePreviewSlot.generationKey) == nil,
               "sign-out retires the local picture namespace")
        DevicePlaybackMemory.claim(accountID: account.uuidString.lowercased(), defaults: defaults)
        expect(previewScope() != scope, "signing in again cannot resurrect retired pictures")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        Fixture.removeEverything()
        let classPrefixes = [
            LastStreamStore.keyPrefix, PreparedEpisodePickStore.keyPrefix, SubtitleTimingContract.MEMORY_KEY_PREFIX,
            Fixture.subtitleMemoryPrefix, SourceQuickFilterMemoryKeys.savedPrefix, DeviceAudioPresetSlot.audioPresetPrefix,
            "vortx.streams.shortlist.v1.", "vortx.streams.sourceLimits.patternSync.", Fixture.captionPrefix, "vortx.local.trackOptions.v1.",
            "vortx.local.movieWatchCounts.v1.", "vortx.local.cinemaIntro.v1.", "vortx.local.sceneCare.v1.", "vortx.local.readingGlossary.v1.",
        ] + Fixture.skipPrefixes + ["vortx.local.episodeEnd.v1.", "vortx.local.episodeLinks.v1.", "vortx.local.videoShelf.v1.", "vortx.local.hiddenRecommendations.v1.", "vortx.local.contentAdvisories.v1.", "vortx.local.discoverDraws.v1.", "vortx.local.postPlay.v1.", "vortx.local.seekPreviews.v1.", "vortx.local.rewindCaptions.v1.", "vortx.local.downloadTrips.v1.", "vortx.local.detailPresentation.v1."] + Fixture.livePrefixes
        Fixture.removeEverything()

        let looks = "stremiox.profile.subtitleLooks.v1.synthetic." + owner.uuidString
        let secondLooks = "stremiox.profile.subtitleLooks.v1.synthetic." + second.uuidString
        defaults.set(Data([1]), forKey: looks)
        defaults.set(Data([2]), forKey: secondLooks)
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(defaults.data(forKey: looks) == Data([1]) && defaults.data(forKey: secondLooks) == nil,
               "deletion removes only the selected profile's caption looks")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(defaults.data(forKey: looks) == nil, "account purge forgets viewer-named caption presets")

        let shelf = "vortx.local.videoShelf.v1." + owner.uuidString + ".binding"
        let otherShelf = "vortx.local.videoShelf.v1." + second.uuidString + ".binding"
        defaults.set(Data([1]), forKey: shelf)
        defaults.set(Data([2]), forKey: otherShelf)
        DevicePlaybackMemory.purge(profileID: owner, defaults: defaults)
        expect(defaults.data(forKey: shelf) == nil && defaults.data(forKey: otherShelf) == Data([2]),
               "deletion removes only the selected profile's video shelf")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(defaults.data(forKey: otherShelf) == nil, "sign-out forgets every local video shelf")

        let trips = "vortx.local.downloadTrips.v1." + owner.uuidString + ".binding"
        let otherTrips = "vortx.local.downloadTrips.v1." + second.uuidString + ".binding"
        defaults.set(Data([1]), forKey: trips)
        defaults.set(Data([2]), forKey: otherTrips)
        DevicePlaybackMemory.purge(profileID: owner, defaults: defaults)
        expect(defaults.data(forKey: trips) == nil && defaults.data(forKey: otherTrips) == Data([2]),
               "deleting one viewer removes only their trip preferences and deletion consent")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(defaults.data(forKey: otherTrips) == nil, "sign-out forgets local trip preferences and consent")

        let counts = "vortx.local.movieWatchCounts.v1." + owner.uuidString
        let secondCounts = "vortx.local.movieWatchCounts.v1." + second.uuidString
        defaults.set(Data([1]), forKey: counts)
        defaults.set(Data([2]), forKey: secondCounts)
        DevicePlaybackMemory.purge(profileID: owner, defaults: defaults)
        expect(defaults.data(forKey: counts) == nil && defaults.data(forKey: secondCounts) == Data([2]),
               "profile deletion removes its own movie counts and consent")
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(defaults.data(forKey: secondCounts) == nil, "sign-out forgets local movie counts and consent")

        let shortlistKey = "vortx.streams.shortlist.v1." + owner.uuidString + ".viewer."
        let otherShortlistKey = "vortx.streams.shortlist.v1." + second.uuidString + ".viewer."
        defaults.set(Data([1]), forKey: shortlistKey)
        defaults.set(Data([2]), forKey: otherShortlistKey)

        let patternKey = "vortx.streams.sourceLimits.patternSync." + owner.uuidString + ".viewer"
        let otherPatternKey = "vortx.streams.sourceLimits.patternSync." + second.uuidString + ".viewer"
        let hiddenKey = "vortx.local.hiddenRecommendations.v1." + owner.uuidString
        let otherHiddenKey = "vortx.local.hiddenRecommendations.v1." + second.uuidString
        let guideKey = "vortx.local.contentAdvisories.v1." + owner.uuidString + ".account"
        let otherGuideKey = "vortx.local.contentAdvisories.v1." + second.uuidString + ".account"
        defaults.set("one", forKey: guideKey)
        defaults.set("two", forKey: otherGuideKey)
        let drawKey = "vortx.local.discoverDraws.v1." + owner.uuidString + ".slot"
        let otherDrawKey = "vortx.local.discoverDraws.v1." + second.uuidString + ".slot"
        defaults.set("one", forKey: drawKey)
        defaults.set("two", forKey: otherDrawKey)
        let sceneKey = "vortx.local.sceneCare.v1." + owner.uuidString
        let otherSceneKey = "vortx.local.sceneCare.v1." + second.uuidString
        defaults.set("one", forKey: sceneKey)
        defaults.set("two", forKey: otherSceneKey)
        let postPlayKey = "vortx.local.postPlay.v1." + owner.uuidString
        let otherPostPlayKey = "vortx.local.postPlay.v1." + second.uuidString
        defaults.set(true, forKey: postPlayKey)
        defaults.set(true, forKey: otherPostPlayKey)
        let rewindKey = "vortx.local.rewindCaptions.v1." + owner.uuidString
        let otherRewindKey = "vortx.local.rewindCaptions.v1." + second.uuidString
        defaults.set("one", forKey: rewindKey)
        defaults.set("two", forKey: otherRewindKey)
        let previewKey = "vortx.local.seekPreviews.v1." + owner.uuidString
        let otherPreviewKey = "vortx.local.seekPreviews.v1." + second.uuidString
        defaults.set(Data([1]), forKey: previewKey)
        defaults.set(Data([2]), forKey: otherPreviewKey)
        defaults.set("one", forKey: hiddenKey)
        defaults.set("two", forKey: otherHiddenKey)
        defaults.set(true, forKey: patternKey)
        defaults.set("v1\nremux", forKey: patternKey + ".except")
        defaults.set(true, forKey: otherPatternKey)
        DevicePlaybackMemory.purge(profileID: owner, defaults: defaults)
        expect(defaults.object(forKey: guideKey) == nil && defaults.string(forKey: otherGuideKey) == "two",
               "deleting a profile purges only its local content advisories")
        expect(defaults.object(forKey: drawKey) == nil && defaults.string(forKey: otherDrawKey) == "two",
               "deleting a profile purges its own Discover draws")
        expect(defaults.object(forKey: sceneKey) == nil && defaults.string(forKey: otherSceneKey) == "two",
               "only the deleted viewer loses their personal scene rules")
        expect(defaults.object(forKey: rewindKey) == nil && defaults.string(forKey: otherRewindKey) == "two",
               "only the deleted viewer loses their rewind caption preference")
        expect(defaults.object(forKey: previewKey) == nil && defaults.data(forKey: otherPreviewKey) == Data([2]),
               "only the deleted viewer loses seek preview choices")
        expect(defaults.object(forKey: postPlayKey) == nil && defaults.bool(forKey: otherPostPlayKey),
               "post-play opt-in is removed for the deleted profile alone")
        expect(defaults.object(forKey: shortlistKey) == nil && defaults.data(forKey: otherShortlistKey) == Data([2]),
               "deleting a profile forgets only its own shortlist")
        expect(defaults.object(forKey: hiddenKey) == nil && defaults.string(forKey: otherHiddenKey) == "two",
               "deleting a profile purges its hidden recommendation labels alone")
        expect(defaults.object(forKey: patternKey) == nil && defaults.object(forKey: patternKey + ".except") == nil
               && defaults.bool(forKey: otherPatternKey), "deleting a profile forgets only its own consent and source exceptions")
        let playbackUndo = "vortx.playbackCheck.undo.v1"
        defaults.set(Data([1, 2, 3]), forKey: playbackUndo)
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(defaults.object(forKey: otherGuideKey) == nil, "sign-out purges local content advisories")
        expect(defaults.object(forKey: otherDrawKey) == nil, "sign-out purges local Discover draws")
        expect(defaults.object(forKey: otherSceneKey) == nil, "account sign-out forgets scene and word choices")
        expect(defaults.object(forKey: otherRewindKey) == nil, "sign-out forgets local rewind captions")
        expect(defaults.object(forKey: otherPreviewKey) == nil, "sign-out removes all remaining seek preview choices")
        expect(defaults.object(forKey: otherPostPlayKey) == nil, "sign-out forgets post-play opt-ins")
        expect(defaults.object(forKey: otherShortlistKey) == nil, "sign-out forgets every profile’s shortlist")
        expect(defaults.object(forKey: otherHiddenKey) == nil, "sign-out purges hidden recommendation labels")
        expect(defaults.object(forKey: playbackUndo) == nil, "sign-out forgets local playback check undo")
        defaults.removeObject(forKey: playbackUndo)
        expect(defaults.object(forKey: otherPatternKey) == nil, "sign-out forgets all local source pattern choices")
        Fixture.removeEverything()

        // The class this purge covers is exactly the stores' own keys.
        expect(DevicePlaybackMemory.profileKeyPrefixes == classPrefixes,
               "the per-profile families are the last stream, the prepared pick, the saved subtitle timings, the per-series subtitle choices, the remembered source list chips, the local audio preset, shortlist, source pattern choices, add-on caption preference, regional tracks, skip and episode end choices, hidden recommendations, content advisories and the Live TV favourites, recent channels and reminders")
        expect(DevicePlaybackMemory.deviceKeys
                == [InfuseReturnPolicy.storeKey, UsenetReleaseMemory.storeKey, VerifiedTrackFactsStore.storeKey, playbackUndo],
               "the device-wide family is the pending external player handoffs, the remembered usenet releases, the verified track facts and playback check undo")

        // 1. The account purge.
        Fixture.populate()
        expect(!Fixture.handoffs.isEmpty
                && LastStreamStore.entry(for: "tt0001", profileID: owner) != nil
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults) != nil
                && defaults.data(forKey: Fixture.lastStreamKey(Fixture.corrupt) + ".undecodable") != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) != nil
                && Fixture.subtitleChoice(owner)?.enabled == false && Fixture.subtitleChoice(second)?.enabled == true
                && defaults.string(forKey: Fixture.chipsKey(second)) == Fixture.chips
                && defaults.string(forKey: Fixture.soundKey(second)) == "night"
                && Fixture.liveIntact && Fixture.hasVerifiedFacts
                && defaults.data(forKey: LiveTVPreferences.favouritesKey + "." + second.uuidString) != nil,
               "the fixture holds a last stream, a prepared pick, a kept-aside blob, a handoff, per-series subtitle choices, remembered source list chips, Live TV memory and verified track facts")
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
        // A previous launch left a playback checkpoint. No player or Tools screen opened on this launch.
        let checkpoint = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: checkpoint) }
        let previous = RecentPlayback(file: checkpoint)
        previous.record(.begin, screen: UUID())
        let stored = await previous.read()
        expect(stored?.value.stage == .opening, "the prior launch left a playback checkpoint")
        DevicePlaybackMemory.purge(defaults: defaults, recentPlayback: RecentPlayback(file: checkpoint))
        expect(!FileManager.default.fileExists(atPath: checkpoint.path),
               "a cold account purge removes the prior playback summary before the next account claim")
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
            expect(Fixture.reopenedLink(profile) == nil
                    && defaults.object(forKey: SavedLinkVault.storageKey(profile)) == nil,
                   "the account purge forgets the sealed links of \(name)")
            expect(PreparedEpisodePickStore.pick(for: "tt0001", profileID: profile, defaults: defaults) == nil,
                   "the account purge forgets the prepared pick of \(name)")
            expect(Fixture.subtitleChoice(profile) == nil,
                   "the account purge forgets the per-series subtitle choice of \(name), saved and in memory")
            expect(defaults.object(forKey: Fixture.soundKey(profile)) == nil,
                   "the account purge forgets the saved audio preset")
            expect(Fixture.skipPrefixes.allSatisfy { defaults.object(forKey: $0 + profile.uuidString) == nil },
                   "the account purge forgets the viewer's intro and recap choices")
            expect(defaults.object(forKey: Fixture.captionKey(profile)) == nil,
                   "the account purge forgets this profile’s add-on caption preference")
            expect(defaults.object(forKey: Fixture.chipsKey(profile)) == nil,
                   "the account purge forgets the source list chips Remember filters kept for \(name)")
            expect(Fixture.savedKeys(ofClass: Fixture.livePrefixes).allSatisfy { !$0.contains(profile.uuidString) },
                   "the account purge forgets the Live TV favourites, recent channels and reminders of \(name)")
        }
        expect(Fixture.liveEmpty,
               "the next account's owner profile sees no favourite, recent channel, previous channel or reminder, saved or in memory")
        expect(Fixture.savedKeys(ofClass: classPrefixes).isEmpty,
               "no saved value of the class is left for any profile, kept-aside copies included")
        expect(defaults.object(forKey: InfuseReturnPolicy.storeKey) == nil,
               "the account purge forgets the pending external player handoffs")
        await UsenetReleaseMemory.shared.savesWritten()
        expect(defaults.object(forKey: UsenetReleaseMemory.storeKey) == nil
                && UsenetReleaseMemory.shared.verdict(forNZBURLs: [Fixture.releaseLink]) == nil,
               "the account purge forgets the remembered usenet releases, saved and in memory")
        await VerifiedTrackFactsStore.shared.savesWritten()
        expect(defaults.object(forKey: VerifiedTrackFactsStore.storeKey) == nil && !Fixture.hasVerifiedFacts,
               "the account purge forgets the verified track facts, saved and in memory")
        let otherFile = VerifiedTrackFacts.FileKey.nzb(hash: "d41d8cd98f00b204e9800998ecf8427e")!
        VerifiedTrackFactsStore.shared.record(Fixture.verifiedReading, for: otherFile)
        expect(VerifiedTrackFactsStore.shared.snapshot().keys == [otherFile.rawValue],
               "a file verified after the purge does not bring back what the purge forgot")
        VerifiedTrackFactsStore.shared.forgetAll()
        UsenetReleaseMemory.shared.recordPlayed(nzbURLs: ["https://indexer.example/nzb/after"], postHash: nil)
        expect(UsenetReleaseMemory.shared.verdict(forNZBURLs: [Fixture.releaseLink]) == nil,
               "a release remembered after the purge does not bring back what the purge forgot")
        UsenetReleaseMemory.shared.forgetAll()
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "source choices, pins, saved links and settings survive the account purge")

        // 2. Nothing returns through a stale memo.
        LastStreamStore.record(libraryId: "tt0003", entry: Fixture.entry("third"), profileID: owner)
        let rewritten = defaults.data(forKey: Fixture.lastStreamKey(owner))
            .flatMap { try? JSONDecoder().decode([String: LastStreamStore.Entry].self, from: $0) }
        expect(rewritten.map { Set($0.keys) } == ["tt0003"],
               "a write after the purge starts from an empty store")
        ProfileStore.shared.activeID = owner
        SeriesSubtitleMemory.recordOn(seriesKey: "tt0003", language: "en", kind: .embedded, forced: false)
        let subtitlesRewritten = defaults.data(forKey: SeriesSubtitleMemory.storageKey(owner.uuidString))
            .flatMap { try? JSONDecoder().decode([String: SeriesSubtitleChoice].self, from: $0) }
        expect(subtitlesRewritten.map { Set($0.keys) } == ["tt0003"],
               "a subtitle choice after the purge starts from an empty memory, not from the in-memory view")
        LiveTVPreferences.shared.recordOpened("tv|after")
        let recentsRewritten = defaults.data(forKey: LiveTVPreferences.recentsKey + "." + owner.uuidString)
            .flatMap { try? JSONDecoder().decode([String].self, from: $0) }
        expect(recentsRewritten == ["tv|after"] && LiveTVPreferences.shared.previousKey == nil,
               "a channel opened after the purge starts the recent channels afresh, with no previous channel")

        // 3. The per-profile purge of a deleted profile.
        Fixture.removeEverything()
        Fixture.populate()
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(LastStreamStore.entry(for: "tt0001", profileID: second) == nil
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: second, defaults: defaults) == nil
                && Fixture.subtitleChoice(second) == nil
                && Fixture.savedKeys(ofClass: classPrefixes).allSatisfy { !$0.contains(second.uuidString) },
               "a deleted profile's last streams, prepared pick, per-series subtitle choices and Live TV memory are forgotten")
        expect(Fixture.skipPrefixes.allSatisfy {
            defaults.object(forKey: $0 + owner.uuidString) as? Bool == false &&
                defaults.object(forKey: $0 + second.uuidString) == nil
        }, "deleting a profile removes only that viewer's intro and recap choices")
        expect(Fixture.liveIntact
                && Fixture.liveLists.allSatisfy { defaults.data(forKey: $0 + owner.uuidString) != nil },
               "deleting one profile keeps every other profile's Live TV memory")
        expect(LastStreamStore.entry(for: "tt0001", profileID: owner) == Fixture.savedEntry("first")
                && LastStreamStore.entry(for: "tt0002", profileID: owner) == Fixture.savedEntry("second")
                && PreparedEpisodePickStore.pick(for: "tt0001", profileID: owner, defaults: defaults)
                    == Fixture.pick("tt0001")
                && Fixture.subtitleChoice(owner)?.enabled == false
                && defaults.string(forKey: Fixture.chipsKey(owner)) == Fixture.chips
                && defaults.string(forKey: Fixture.soundKey(owner)) == "night"
                && defaults.bool(forKey: Fixture.captionKey(owner)) && defaults.object(forKey: Fixture.captionKey(second)) == nil,
               "deleting one profile keeps every other profile's memory")
        expect(defaults.data(forKey: Fixture.lastStreamKey(Fixture.corrupt) + ".undecodable") != nil
                && defaults.data(forKey: InfuseReturnPolicy.storeKey) == Fixture.handoffs
                && Fixture.hasVerifiedFacts
                && Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "deleting one profile leaves other profiles' copies, handoffs, the account's verified track facts and preferences alone")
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
                && Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.unclaimedOwner,
               "another account adopting the device inherits nothing, and the memory is recorded as nobody's")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "an adoption leaves every other preference alone")
        Fixture.populate()
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty(),
               "an account adopting a device whose memory is recorded as nobody's inherits nothing left on it")
        Fixture.populate()
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty(),
               "an account adopting a device whose memory has no owner record at all inherits nothing left on it")
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: nil, defaults: defaults)
        expect(DevicePlaybackMemory.purgeForAdoption(adoptingAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.unclaimedOwner,
               "an account adopting a signed-out device inherits nothing the signed-out device remembered")
        DevicePlaybackMemory.claim(accountID: "account-b", defaults: defaults)
        Fixture.populate()
        DevicePlaybackMemory.purge(profileID: second, defaults: defaults)
        expect(Fixture.stamp == "account-b" && Fixture.isIntact(),
               "deleting a profile keeps the account's claim on the rest")
        DevicePlaybackMemory.purge(defaults: defaults)
        expect(Fixture.stamp == DevicePlaybackMemory.unclaimedOwner && Fixture.isEmpty(),
               "the account purge drops the claim with the memory and records the memory as nobody's")

        // 5. The published sign-out. The account's memory goes, and the device is recorded as signed out,
        // so what it remembers from then on is its own.
        Fixture.populate()
        DevicePlaybackMemory.claim(accountID: "account-b", defaults: defaults)
        DevicePlaybackMemory.purgeForSignOut(defaults: defaults)
        expect(Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a published sign-out forgets the account's memory and records the device as signed out")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "a published sign-out leaves every other preference alone")
        expect(UUID(uuidString: DevicePlaybackMemory.signedOutOwner) == nil
                && UUID(uuidString: DevicePlaybackMemory.unclaimedOwner) == nil
                && DevicePlaybackMemory.unclaimedOwner != DevicePlaybackMemory.signedOutOwner,
               "neither the signed-out owner nor nobody can ever be an account id, which is always a UUID")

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
        // 7. Memory a build that recorded no owner wrote: that build kept it for the saved session.
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        expect(!DevicePlaybackMemory.reconcile(savedAccountID: nil, defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "the first signed-out launch after the update keeps what the device remembered and records it as the signed-out device's")
        // Memory a purge recorded as nobody's, written to afterwards, is not the saved session's.
        DevicePlaybackMemory.purge(defaults: defaults)
        Fixture.populate()
        expect(DevicePlaybackMemory.reconcile(savedAccountID: nil, defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == DevicePlaybackMemory.signedOutOwner,
               "a signed-out launch that finds memory recorded as nobody's forgets it")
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
        // 7. The first launch after the update with a saved account.
        defaults.removeObject(forKey: DevicePlaybackMemory.ownerKey)
        expect(!DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == "account-b",
               "the first launch after the update keeps the saved account's memory and records it as that account's")
        expect(!DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isIntact() && Fixture.stamp == "account-b",
               "and the next launch keeps it as that account's")
        DevicePlaybackMemory.purge(defaults: defaults)
        Fixture.populate()
        expect(DevicePlaybackMemory.reconcile(savedAccountID: "account-b", defaults: defaults)
                && Fixture.isEmpty() && Fixture.stamp == "account-b",
               "a launch that finds memory recorded as nobody's forgets it and claims the device")
        expect(Fixture.unrelated.allSatisfy { defaults.string(forKey: $0.key) == $0.value },
               "a launch leaves every other preference alone")
        expect(!DevicePlaybackMemory.profileKeyPrefixes.contains { DevicePlaybackMemory.ownerKey.hasPrefix($0) }
                && !DevicePlaybackMemory.deviceKeys.contains(DevicePlaybackMemory.ownerKey),
               "the owner record is not one of the purged families' own keys")

        // 8. A purge that stops part way, as a process that dies in it does.
        func accountMemory() {
            Fixture.removeEverything()
            Fixture.populate()
            DevicePlaybackMemory.claim(accountID: "account-a", defaults: defaults)
        }
        accountMemory()
        let whole = StoppingDefaults(budget: .max)
        DevicePlaybackMemory.purge(defaults: whole)
        let writes = whole.writes
        // The stand-in counts and stops the writes through `defaults`. The release memory and the verified track
        // facts forget through their own shared stores, only on a purge of the standard defaults themselves (1); the
        // next launch's reconcile below is one, so every stopped purge still ends with both forgotten too.
        expect(writes > 2 && Fixture.isEmpty(sharedStores: false) && Fixture.stamp == DevicePlaybackMemory.unclaimedOwner,
               "a purge that runs to the end forgets the memory and records it as nobody's")
        accountMemory()
        DevicePlaybackMemory.purge(defaults: StoppingDefaults(budget: 1))
        LastStreamStore.invalidateCache()
        expect(Fixture.stamp == DevicePlaybackMemory.unclaimedOwner && Fixture.isIntact(afterRestart: true),
               "the first thing a purge writes is the memory recorded as nobody's, before it forgets anything")
        // Stopped after the owner write and after each removal, the next launch restores no session, the account
        // the memory was purged for, or another account. Whatever is left is never adopted as that session's.
        for saved in [nil, "account-a", "account-b"] as [String?] {
            var adopted: [Int] = []
            for stop in 1..<writes {
                accountMemory()
                DevicePlaybackMemory.purge(defaults: StoppingDefaults(budget: stop))
                // The next launch is a new process: nothing of this one's in-memory view is left.
                LastStreamStore.invalidateCache()
                let forgot = DevicePlaybackMemory.reconcile(savedAccountID: saved, defaults: defaults)
                if !forgot || !Fixture.isEmpty() || Fixture.stamp != (saved ?? DevicePlaybackMemory.signedOutOwner) {
                    adopted.append(stop)
                }
            }
            expect(adopted.isEmpty,
                   "a purge stopped after any of its first \(writes - 1) writes is forgotten by the next launch, never adopted (saved session: \(saved ?? "none"), adopted after: \(adopted))")
        }

        // `exit` skips deferred work, so the values this run wrote are removed here on both outcomes.
        Fixture.removeEverything()
        await UsenetReleaseMemory.shared.savesWritten()
        await VerifiedTrackFactsStore.shared.savesWritten()
        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        if failed != 0 { exit(1) }
    }
}
