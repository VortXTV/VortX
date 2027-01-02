// Standalone executable for the decode-failure quarantine shared by the three profile-scoped source stores,
// and for the sealed link that lets Continue Watching reopen what was playing.
// Run scripts/test-apple-last-stream-store.sh. It compiles the REAL production store files with minimal stubs.
//
// Source pins and saved links preserve a one-time quarantine copy. Last-stream records may
// contain obsolete authenticated playback requests, so they preserve only a diagnostic marker.
// Empty stores do not quarantine. A later genuine write must still survive a restart.

import Foundation
import Combine
import CryptoKit

// MARK: - Minimal dependency stubs (the real symbols live in other files not compiled into this test)

/// The device key. Nil is a device whose Keychain cannot answer.
@MainActor enum SavedLinkKey {
    static var value: SymmetricKey?
    static func current() -> SymmetricKey? { value }
}

/// Records every durable line so the test can assert exactly one line per quarantine and that it names no id.
enum DiagnosticsLog {
    nonisolated(unsafe) static var lines: [String] = []
    static func log(_ category: String, _ message: String) { lines.append("[\(category)] \(message)") }
    static func reset() { lines = [] }
}

/// Only `LastStreamStore.logResume` touches this; the quarantine path never calls it, but the file must link.
enum VXProbeRedaction {
    static func identityToken(_ raw: String) -> String { "tok" }
}

/// `SourcePin.activeProfileKey` reads `ProfileStore.shared.activeID?.uuidString`.
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    var activeID: UUID?
}

/// `SourcePinStore` calls these three; none touch persistence, so no-op / empty is faithful for this test.
enum StreamRanking {
    static func invalidateCaches() {}
    static func qualityLabel(_ stream: CoreStream) -> String { "" }
    static func releaseFlavor(_ stream: CoreStream) -> String { "" }
}

/// `SourcePinStore.makePin` reads `stream.behaviorHints?.bingeGroup`; the quarantine test never builds one.
struct CoreStream {
    struct BehaviorHints { var bingeGroup: String? }
    struct Archive {}
    var archive: Archive? = nil
    var behaviorHints: BehaviorHints?
}

// Only the two fixture installations have a usable identity in this store harness.
struct SourceOrigin { let id: String; let addon: String }
enum PlaybackInstallation {
    static func pinToken(for base: String, profile: String) -> String? {
        guard profile != "default", ["one", "two"].contains(base) else { return nil }
        return profile + "-" + base
    }
}
@MainActor struct EpisodeSourceOwner {
    static var sources: [(base: String, name: String)] = []
    static var current = false
    let installed = Self.sources
    let isCurrent = Self.current
    init(legacySources: [String], legacyIsCurrent: () -> Bool) {}
}

// MARK: - Harness

nonisolated(unsafe) var passed = 0
nonisolated(unsafe) var failed = 0

func expect(_ condition: Bool, _ what: String) {
    if condition { passed += 1; print("PASS  \(what)") }
    else { failed += 1; print("FAIL  \(what)") }
}

let corruptA = Data("this is not a valid store blob {{{".utf8)
let corruptB = Data("a different unreadable blob ]]]".utf8)

func defaults() -> UserDefaults { UserDefaults.standard }

/// The readable record and the short in-memory window, on a device whose Keychain gives no key.
@MainActor
func lastStreamPrivacy() {
    let profile = UUID()
    let key = LastStreamStore.keyPrefix + profile.uuidString
    let sidecar = key + ".undecodable"
    defer {
        for name in [key, sidecar] { defaults().removeObject(forKey: name) }
        LastStreamStore.invalidateCache()
    }
    let signed = "https://cdn.example.invalid/title.mp4?token=fixture-secret"
    let hash = String(repeating: "a", count: 40)
    let live = LastStreamStore.Entry(
        videoId: "tt0001:2:3", url: signed, title: "S02E03", season: 2, episode: 3,
        name: "Series", poster: signed, type: "series", qualityText: "English 1080p",
        bingeGroup: "release-a", savedAt: Date(), headers: ["Authorization": "Bearer fixture-key"],
        debridService: "torbox", infoHash: hash, debridFileId: 17, debridTorrentId: 8,
        fileIdx: 3, linkSavedAt: Date()
    )
    func bytes(_ name: String) -> String {
        String(decoding: defaults().data(forKey: name) ?? Data(), as: UTF8.self)
    }
    func coldRead() -> LastStreamStore.Entry? {
        LastStreamStore.invalidateCache()
        return LastStreamStore.entry(for: "tt0001", profileID: profile)
    }
    DiagnosticsLog.reset()
    LastStreamStore.record(libraryId: "tt0001", entry: live, profileID: profile)
    expect(LastStreamStore.entry(for: "tt0001", profileID: profile) == live,
           "A short pause can resume the same active release without another provider request")
    expect(!bytes(key).contains("fixture-") && !bytes(key).contains("Authorization"),
           "A live request and its artwork credentials stay out of defaults")
    let cold = coldRead()
    expect(cold?.url == "" && cold?.headers == nil && cold?.linkSavedAt == nil,
           "A relaunch cannot replay a private request")
    expect(cold?.videoId == live.videoId && cold?.season == 2 && cold?.episode == 3 &&
           cold?.bingeGroup == "release-a" && cold?.qualityText == "English 1080p" &&
           cold?.infoHash == hash && cold?.fileIdx == 3 && cold?.debridFileId == 17 &&
           cold?.debridTorrentId == 8, "Relaunch retains episode, language and same-file renewal identity")

    final class Provider {
        var current = true
    }
    let provider = Provider()
    LastStreamStore.record(libraryId: "tt0001", entry: live, profileID: profile) { provider.current }
    expect(LastStreamStore.entry(for: "tt0001", profileID: profile) == live,
           "The verified installation can resume a recent private request in memory")
    provider.current = false
    expect(LastStreamStore.entry(for: "tt0001", profileID: profile) == cold,
           "Relinking retires hot request authority while preserving the same file reference")
    provider.current = true
    expect(LastStreamStore.entry(for: "tt0001", profileID: profile) == cold,
           "A later relink cannot revive a discarded request")

    // A 27-minute viewing session followed by four minutes on Home should
    // resume the exact stream, even though the first frame is over 20 minutes old.
    let began = Date()
    var playing = live
    playing.savedAt = began
    playing.linkSavedAt = nil
    playing.debridService = nil
    playing.infoHash = nil
    let address = URL(string: playing.url)!
    func active(_ minute: Int, _ video: String? = nil, _ request: URL? = nil, owner: Bool = true) {
        LastStreamStore.notePlayback(libraryId: "tt0001", videoId: video ?? playing.videoId,
                                     url: request ?? address, profileID: profile,
                                     at: began.addingTimeInterval(Double(minute * 60))) { owner }
    }
    func state(_ minute: Int) -> LastStreamStore.Entry? {
        LastStreamStore.entry(for: "tt0001", profileID: profile, at: began.addingTimeInterval(Double(minute * 60)))
    }
    LastStreamStore.record(libraryId: "tt0001", entry: playing, profileID: profile)
    active(14)
    active(27)
    expect(state(31) == playing, "Playing a long episode keeps this exact request available in memory")
    expect(!bytes(key).contains("fixture-"), "Progress never writes the live address or its headers")
    active(40, "tt0001:2:4")
    active(42, nil, URL(string: "https://other.example.invalid/episode.mkv"))
    active(45, owner: false)
    expect(state(47)?.url == "", "Another episode, source or retired viewer cannot extend the request")
    active(48)
    expect(state(49)?.url == "", "A late playback callback cannot resurrect a stale request")
    LastStreamStore.record(libraryId: "tt0001", entry: playing, profileID: profile)
    active(23)
    expect(state(24)?.url == "", "A pause that outlasts the window needs fresh authority")
    LastStreamStore.record(libraryId: "tt0001", entry: playing, profileID: profile) { provider.current }
    provider.current = false
    active(10)
    provider.current = true
    expect(state(11)?.url == "", "A changed installation retires the request even during playback")
    LastStreamStore.record(libraryId: "tt0001", entry: live, profileID: profile)
    active(15)
    expect(state(22)?.url == "" && state(22)?.canRenew == true, "Native renewal still uses the original link age")

    let install = Data(repeating: 1, count: 32).base64EncodedString()
    let different = Data(repeating: 2, count: 32).base64EncodedString()
    func evidence(_ locator: String, installID: String = install, file: String = "Example.S02E03.2160p-Team.mkv",
                  group: String = "fixture-release", size: Int64 = 456_789_123) -> CWPlayedRelease {
        CWPlayedRelease(installation: installID, kind: .direct, address: locator, content: nil,
                        fileIndex: nil, filename: file, group: group, size: size)!
    }
    let original = evidence(signed)
    var missingOrigin = playing
    missingOrigin.bingeGroup = "fixture-release"
    LastStreamStore.record(libraryId: "tt0001", entry: missingOrigin, profileID: profile)
    func complete(_ record: LastStreamStore.Entry, _ target: URL, owner: UUID? = nil) -> Bool {
        LastStreamStore.completeRelease(original, libraryId: "tt0001", videoId: record.videoId,
                                        profileID: owner ?? profile, url: target, presentedAt: record.savedAt)
    }
    var old = missingOrigin
    old.savedAt = began.addingTimeInterval(-1)
    expect(!complete(old, address) && !complete(missingOrigin, address, owner: UUID()) &&
           !complete(missingOrigin, URL(string: "https://other.invalid/movie.mp4")!),
           "An older frame, other profile or changed source cannot repair the active presentation")
    expect(complete(missingOrigin, address) && !complete(missingOrigin, address),
           "One exact release receipt can complete the missing first-frame origin only once")
    expect(state(1)?.playedRelease == original && state(1)?.savedAt == began && state(21)?.url == "",
           "Origin repair preserves the original address lifetime")
    expect(coldRead()?.playedRelease == original && !bytes(key).contains("fixture-secret"),
           "A later provider reply survives restart without the private link")
    LastStreamStore.forget(["tt0001"], profileID: profile)
    expect(!complete(missingOrigin, address) && coldRead() == nil, "A delayed reply cannot revive forgotten playback")
    let replacement = evidence("https://new.invalid/changed?token=fixture-rotated")
    let alternate = evidence("https://new.invalid/different", file: "Example.S02E03.2160p-Other.mkv")
    let blocked = [alternate, evidence(signed, installID: different), evidence(signed, size: 123),
                   evidence(signed, group: "different")]
    expect(original.uniqueMatch(in: blocked) { $0 } == nil, "Different provider, release, member and size never match")
    expect(original.uniqueMatch(in: blocked + [replacement]) { $0 } == replacement,
           "A newly signed link from the same release wins even when another source ranks first")
    expect(original.uniqueMatch(in: [replacement, original]) { $0 } == original, "Prefer the original link if still offered")
    expect(original.uniqueMatch(in: [replacement, replacement]) { $0 } == nil, "No arbitrary choice on duplicate evidence")
    func nzb(_ index: Int?, _ selector: String?) -> CWPlayedRelease {
        CWPlayedRelease(installation: install, kind: .usenet, address: signed, content: nil,
                        fileIndex: index, filename: nil, group: nil, size: nil, selector: selector)!
    }
    let firstNZB = nzb(1, "season-A")
    expect(firstNZB.confirms(nzb(1, "season-A")), "Same NZB and selector can be replayed")
    expect(!firstNZB.confirms(nzb(2, "season-A")) && !firstNZB.confirms(nzb(nil, "season-A"))
           && !firstNZB.confirms(nzb(1, "season-B")) && !firstNZB.confirms(nzb(1, nil)),
           "An NZB link alone never proves a different member, missing index or changed selector")
    var stored = playing
    stored.playedRelease = original
    LastStreamStore.record(libraryId: "tt0001", entry: stored, profileID: profile)
    var linkOnly = stored
    linkOnly.playedRelease = CWPlayedRelease(installation: install, kind: .direct, address: signed,
                                             content: nil, fileIndex: nil, filename: nil, group: nil, size: nil)
    LastStreamStore.record(libraryId: "tt0001", entry: linkOnly, profileID: profile, resumingInstallation: install)
    expect(state(1)?.playedRelease == original, "A resumed link keeps its stronger original file evidence")
    linkOnly.playedRelease = nil
    LastStreamStore.record(libraryId: "tt0001", entry: linkOnly, profileID: profile, resumingInstallation: different)
    expect(state(1)?.playedRelease == nil, "An identical URL on a different installation cannot inherit evidence")
    LastStreamStore.record(libraryId: "tt0001", entry: stored, profileID: profile)
    LastStreamStore.record(libraryId: "tt0001", entry: linkOnly, profileID: profile)
    expect(state(1)?.playedRelease == nil, "An unrelated first frame cannot borrow a previous selection")
    LastStreamStore.record(libraryId: "tt0001", entry: stored, profileID: profile)
    var otherPlay = stored
    otherPlay.playedRelease = nil
    let extras = (0..<65).map { "fixture-id-\($0)" }
    for id in extras {
        otherPlay.videoId = id
        otherPlay.savedAt = began.addingTimeInterval(1)
        LastStreamStore.record(libraryId: id, entry: otherPlay, profileID: profile)
    }
    let remembered = coldRead()
    expect(remembered?.playedRelease == original && remembered?.url.isEmpty == true,
           "Release survives a restart and more than sixty other titles without saving a private link")
    expect(!bytes(key).contains("fixture-secret") && !bytes(key).contains("fixture-release")
           && !bytes(key).contains("2160p-Team"), "Private URL, source label and release name are not in the comparison record")
    LastStreamStore.forget(extras, profileID: profile)
    expect(state(80)?.playedRelease == original, "Clearing unrelated titles does not forget this release")
    LastStreamStore.record(libraryId: "tt0001", entry: stored, profileID: profile)
    var next = stored
    next.videoId = "tt0001:2:4"
    next.episode = 4
    next.url = "https://cdn.example.invalid/next.mp4?token=fixture-rotated"
    next.playedRelease = evidence(next.url, file: "Example.S02E04.2160p-Team.mkv")
    LastStreamStore.record(libraryId: "tt0001", entry: next, profileID: profile)
    func exact(_ video: String, _ pid: UUID? = nil, at date: Date = Date()) -> LastStreamStore.Entry? {
        LastStreamStore.entry(for: "tt0001", videoID: video, profileID: pid ?? profile, at: date)
    }
    expect(exact(stored.videoId) == stored && exact(next.videoId) == next && state(1) == next,
           "Both live requests are episode-specific while the title still follows the latest play")
    expect(exact("tt0001:2:5") == nil && exact(stored.videoId, UUID()) == nil,
           "No other video or profile can borrow either request")
    let yearsLater = began.addingTimeInterval(365 * 24 * 3600 * 10)
    expect(exact(stored.videoId, at: yearsLater)?.url == "" && exact(stored.videoId)?.playedRelease == original,
           "An archived link expires independently of its durable release evidence")
    expect(coldRead()?.playedRelease == next.playedRelease && exact(stored.videoId)?.playedRelease == original &&
           exact(stored.videoId)?.headers == nil && exact(stored.videoId)?.url.isEmpty == true,
           "An older episode survives cold launch without persisting its private request")
    let keys = defaults().dictionaryRepresentation().keys.filter { $0.hasPrefix(key) }
    expect(keys.allSatisfy { !bytes($0).contains("fixture-") && !bytes($0).contains("Authorization") },
           "The whole episode history is free of raw URL credentials and headers")
    LastStreamStore.record(libraryId: "tt0001", entry: stored, profileID: profile)
    expect(coldRead()?.playedRelease == original && exact(next.videoId)?.playedRelease == next.playedRelease,
           "Revisiting an earlier episode preserves its successor's release")
    LastStreamStore.forget(["tt0001"], profileID: profile)
    expect(coldRead() == nil && exact(next.videoId) == nil && keys.allSatisfy { $0 == key || bytes($0).isEmpty },
           "Removing the CW title retires all episode release preferences")
    DiagnosticsLog.reset()
    LastStreamStore.logResume("upNext:noPick", libraryId: "tt0001", profileID: profile)
    LastStreamStore.logResume("upNext:stickyChanged", libraryId: "tt0001", profileID: profile)
    LastStreamStore.logResume("upNext:fixture-secret", libraryId: "tt0001", profileID: profile)
    LastStreamStore.logResume("episodeMoved:tt0001:2:3|tt0001:2:4", libraryId: "tt0001", profileID: profile)
    let trace = DiagnosticsLog.lines.joined()
    expect(trace.contains("upNext:noPick") && trace.contains("upNext:stickyChanged")
           && !trace.contains("fixture") && !trace.contains("tt0001"), "Log only known Up Next rejection reasons")

    var direct = LastStreamStore.Entry(videoId: "tt0002", url: "https://cdn.example.com/movie.mp4",
        title: "Movie", season: nil, episode: nil, name: "Movie", poster: nil, type: "movie",
        qualityText: "720p", savedAt: Date())
    direct.approvedPublicFile = true
    LastStreamStore.record(libraryId: "tt0002", entry: direct, profileID: profile)
    _ = coldRead()
    expect(LastStreamStore.entry(for: "tt0002", profileID: profile)?.url == direct.url,
           "A plain public media link still resumes after relaunch")
    // A resumed movie can present its first frame before any background source rows arrive.
    // Its new playback record has no row to vouch for the URL a second time.
    func coldMovie(_ id: String = "tt0002", _ owner: UUID? = nil) -> LastStreamStore.Entry? {
        LastStreamStore.invalidateCache()
        return LastStreamStore.entry(for: id, profileID: owner ?? profile)
    }
    var resumed = direct
    resumed.approvedPublicFile = nil
    resumed.savedAt = direct.savedAt.addingTimeInterval(10)
    resumed.torrent = false
    resumed.qualityText = "English 720p"
    LastStreamStore.record(libraryId: "tt0002", entry: resumed, profileID: profile)
    let again = coldMovie()
    expect(again?.approvedPublicFile == true && again?.url == direct.url && again?.qualityText == resumed.qualityText,
           "A second cold movie launch keeps the exact approved file after a source-less first frame")
    let other = UUID()
    defer { defaults().removeObject(forKey: LastStreamStore.keyPrefix + other.uuidString) }
    LastStreamStore.record(libraryId: "tt0002", entry: resumed, profileID: other)
    LastStreamStore.record(libraryId: "tt0003", entry: resumed, profileID: profile)
    expect(coldMovie("tt0002", other)?.url.isEmpty == true && coldMovie("tt0003")?.url.isEmpty == true,
           "A different profile or library title cannot inherit another movie's approval")
    func reject(_ reason: String, _ change: (inout LastStreamStore.Entry) -> Void) {
        LastStreamStore.record(libraryId: "tt0002", entry: direct, profileID: profile)
        _ = coldMovie()
        var changed = resumed
        change(&changed)
        LastStreamStore.record(libraryId: "tt0002", entry: changed, profileID: profile)
        let saved = coldMovie()
        expect(saved?.url.isEmpty == true && saved?.approvedPublicFile != true, reason)
    }
    reject("A different public URL requires its own source proof") { $0.url = "https://cdn.example.com/other.mp4" }
    reject("A changed video never inherits approval") { $0.videoId = "tt0003" }
    reject("A changed episode never inherits approval") { $0.episode = 1 }
    reject("A stale presentation cannot inherit a newer approval") { $0.savedAt = direct.savedAt.addingTimeInterval(-1) }
    reject("An unapproved source row overrides an earlier approval") { $0.approvedPublicFile = false }
    reject("New headers cancel prior approval") { $0.headers = ["Cookie": "fixture-key"] }
    reject("A torrent selector cannot reuse approval") { $0.fileIdx = 3 }
    reject("A new debrid selector cannot reuse approval") { $0.debridFileId = 2 }
    reject("A freshly minted provider link cannot reuse approval") { $0.linkSavedAt = Date() }
    LastStreamStore.record(libraryId: "tt0002", entry: resumed, profileID: profile)
    expect(coldMovie()?.url.isEmpty == true, "A later identical URL cannot restore a superseded approval")

    for address in [signed, "https://user:fixture-key@example.invalid/video.mp4",
                    "http://127.0.0.1/fixture-key.mp4", "https://media.local/fixture-key.mp4",
                    "https://cdn.example.invalid/token/fixture-key/video.mp4",
                    "https://cdn.example.com/movie.mp4#fixture-key", "vortx-server://media/fixture-key"] {
        direct.approvedPublicFile = true
        direct.url = address
        direct.savedAt = Date(timeIntervalSinceNow: -3600)
        LastStreamStore.record(libraryId: "tt0001", entry: direct, profileID: profile)
        expect(LastStreamStore.entry(for: "tt0001", profileID: profile)?.url.isEmpty == true,
               "An expired private address cannot be revived from the warm cache")
        expect(coldRead()?.url.isEmpty == true && !bytes(key).contains("fixture-"),
               "A protected or private address is never a durable replay handle")
    }

    // Simulate a legacy record independently of the new persistence format.
    let legacy: [String: Any] = [
        "tt0001": ["videoId": "tt0001:2:3", "url": signed, "headers": ["Cookie": "fixture-key"],
                   "title": "S02E03", "season": 2, "episode": 3, "name": "Series", "type": "series",
                   "qualityText": "French 720p", "bingeGroup": "release-b", "savedAt": 1234],
        "unreadable": ["url": signed]
    ]
    defaults().set(try! JSONSerialization.data(withJSONObject: legacy), forKey: key)
    defaults().set(Data(signed.utf8), forKey: sidecar)
    let migrated = coldRead()
    expect(migrated?.url.isEmpty == true && migrated?.episode == 3 && migrated?.qualityText == "French 720p" &&
           migrated?.bingeGroup == "release-b", "Migration salvages valid entries beside a malformed record")
    expect(!bytes(key).contains("fixture-") && !bytes(sidecar).contains("fixture-") &&
           !DiagnosticsLog.lines.joined().contains("fixture-"), "Migration scrubs the original and legacy quarantine")
    expect(coldRead() == migrated, "Migration is stable across another restart")
}

// MARK: - The link Continue Watching reopens

@MainActor
func savedLinkContract() {
    let profile = UUID(), other = UUID()
    let title = "tt0001", video = "tt0001:2:3"
    let prefixes = [profile, other].map { LastStreamStore.keyPrefix + $0.uuidString }
    SavedLinkKey.value = SymmetricKey(size: .bits256)
    func stored() -> [String] {
        defaults().dictionaryRepresentation().keys.filter { key in prefixes.contains(where: key.hasPrefix) }
    }
    defer {
        stored().forEach { defaults().removeObject(forKey: $0) }
        LastStreamStore.invalidateCache()
        SavedLinkKey.value = nil
    }
    let began = Date()
    let signed = "https://cdn.example.invalid/fixture/title.mkv?token=fixture-secret"
    let played = LastStreamStore.Entry(
        videoId: video, url: signed, title: "S02E03", season: 2, episode: 3, name: "Series", poster: nil,
        type: "series", qualityText: "2160p", bingeGroup: "release-a", torrent: false, savedAt: began,
        headers: ["Authorization": "Bearer fixture-key"])
    func cold(_ id: String = title, _ episode: String? = video, _ viewer: UUID? = nil,
              after seconds: TimeInterval = 0) -> LastStreamStore.Entry? {
        LastStreamStore.invalidateCache()
        return LastStreamStore.entry(for: id, videoID: episode, profileID: viewer ?? profile,
                                     at: began.addingTimeInterval(seconds))
    }
    func record(_ entry: LastStreamStore.Entry, _ id: String = title, _ viewer: UUID? = nil,
                isCurrent: @escaping @MainActor () -> Bool = { true }) {
        LastStreamStore.record(libraryId: id, entry: entry, profileID: viewer ?? profile, isCurrent: isCurrent)
    }

    record(played)
    expect(cold()?.url == signed && cold()?.headers == played.headers && cold()?.playedRelease == played.playedRelease,
           "A press after a relaunch gets the exact link and headers that were playing")
    record(played)
    expect(LastStreamStore.entry(for: title, videoID: video, profileID: profile,
                                 at: began.addingTimeInterval(3 * 24 * 3600))?.url == signed,
           "A press days later in the same launch still gets the exact link")
    let raw = stored().map { String(decoding: defaults().data(forKey: $0) ?? Data(), as: UTF8.self) }.joined()
    expect(!raw.contains("fixture") && !raw.contains("cdn.example") && !raw.contains("Authorization"),
           "Saved preferences never hold a readable address or header")
    expect(cold(after: 31 * 24 * 3600)?.url == "" && cold()?.url == signed, "A link no one opened for a month is not tried")
    expect(cold(title, "tt0001:2:4") == nil && cold(title, video, other) == nil,
           "No other episode or profile gets the link")
    record(played, title, other)
    defaults().set(defaults().data(forKey: SavedLinkVault.storageKey(profile)), forKey: SavedLinkVault.storageKey(other))
    expect(cold(title, video, other)?.url == "", "A sealed record moved to another profile does not open")

    var next = played
    next.videoId = "tt0001:2:4"
    next.episode = 4
    next.url = "https://cdn.example.invalid/fixture/next.mkv?token=fixture-next"
    next.savedAt = began.addingTimeInterval(5)
    record(played)
    record(next)
    expect(cold(title, video)?.url == signed && cold(title, next.videoId)?.url == next.url,
           "Each episode keeps its own link")

    // A later play whose address cannot last must not leave the older address behind.
    func replaces(_ what: String, _ change: (inout LastStreamStore.Entry) -> Void) {
        record(played)
        var later = played
        later.savedAt = began.addingTimeInterval(10)
        change(&later)
        record(later)
        expect(cold()?.url == "" && SavedLinkVault.link(title: title, video: video, presentedAt: played.savedAt,
                                                        profile: profile, at: began) == nil, what)
    }
    let hash = String(repeating: "a", count: 40)
    replaces("A service link is renewed, not kept") { $0.debridService = "torbox"; $0.infoHash = hash; $0.linkSavedAt = began }
    replaces("A torrent is mounted again, not kept") { $0.torrent = true; $0.infoHash = hash; $0.fileIdx = 1 }
    replaces("This device's own server address is not kept") { $0.url = "http://127.0.0.1:11470/fixture/1" }
    replaces("An address with a password in it is not kept") { $0.url = "https://user:fixture-key@cdn.example.invalid/a.mkv" }
    replaces("An address without a web scheme is not kept") { $0.url = "vortx-server://media/fixture-key" }
    replaces("An oversized address is not kept") { $0.url = signed + String(repeating: "x", count: 9_000) }

    // Permission lost while the app runs removes the link for good.
    final class Viewer { var present = true }
    let viewer = Viewer()
    record(played) { viewer.present }
    viewer.present = false
    expect(LastStreamStore.entry(for: title, videoID: video, profileID: profile)?.url == "", "A changed viewer cannot reopen it")
    viewer.present = true
    expect(cold()?.url == "", "The removed link does not come back after a relaunch")

    record(played)
    LastStreamStore.forget([title], profileID: profile)
    expect(cold() == nil && defaults().data(forKey: SavedLinkVault.storageKey(profile)) == nil,
           "Removing the title from Continue Watching removes its link")
    record(played)
    stored().filter { $0.hasPrefix(prefixes[0]) }.forEach { defaults().removeObject(forKey: $0) }
    expect(cold() == nil && SavedLinkVault.link(title: title, video: video, presentedAt: began,
                                                profile: profile, at: began) == nil,
           "The sign-out purge of the profile's record takes the sealed link with it")

    record(played)
    let key = SavedLinkKey.value
    SavedLinkKey.value = nil
    expect(cold()?.url == "", "A locked Keychain gives no link")
    var meanwhile = played
    meanwhile.url = signed + "2"
    record(meanwhile, "tt0002")
    SavedLinkKey.value = key
    expect(cold()?.url == signed, "The link is still there once the Keychain answers, whatever played meanwhile")
    record(meanwhile, "tt0002")
    expect(cold()?.url == signed && cold("tt0002")?.url == meanwhile.url, "Both are kept from then on")
    // Removing one title while the Keychain is locked must not cost the other titles their links.
    let linkOf = { (id: String, at: Date) in
        SavedLinkVault.link(title: id, video: video, presentedAt: at, profile: profile, at: began)
    }
    LastStreamStore.invalidateCache()
    SavedLinkKey.value = nil
    LastStreamStore.forget(["tt0002"], profileID: profile)
    LastStreamStore.invalidateCache()
    LastStreamStore.forget(["tt0003"], profileID: profile)
    expect(cold()?.url == "" && linkOf("tt0002", meanwhile.savedAt) == nil, "Nothing opens before the first unlock")
    SavedLinkKey.value = key
    expect(cold()?.url == signed, "Removing one title while the Keychain is locked keeps the links of the others")
    expect(cold("tt0002") == nil && linkOf("tt0002", meanwhile.savedAt) == nil,
           "A title removed while the Keychain is locked leaves no link behind")
    LastStreamStore.invalidateCache()
    expect(linkOf("tt0002", meanwhile.savedAt) == nil && !stored().contains { $0.hasSuffix(".removed") },
           "The removal is carried out once and for good")
    record(meanwhile, "tt0002")
    expect(cold("tt0002")?.url == meanwhile.url && cold()?.url == signed, "Played again later, its new link is kept")
    LastStreamStore.invalidateCache()
    SavedLinkKey.value = nil
    LastStreamStore.forget([title, "tt0002"], profileID: profile)
    expect(stored().contains { $0.hasSuffix(".removed") && $0.hasPrefix(prefixes[0]) },
           "What waits to be removed is purged at sign-out and never leaves the device, like the record itself")
    SavedLinkKey.value = key
    expect(linkOf(title, played.savedAt) == nil && !stored().contains { $0.hasPrefix(SavedLinkVault.storageKey(profile)) },
           "Removing the last titles leaves nothing at all")
    record(played)
    SavedLinkKey.value = SymmetricKey(size: .bits256)
    expect(cold()?.url == "", "A replaced device key opens nothing")
    record(played)
    expect(cold()?.url == signed, "The next play is kept under the new key")

    // Resuming the same link keeps the proof of what it is, also after a relaunch.
    let install = Data(repeating: 1, count: 32).base64EncodedString()
    var proven = played
    proven.playedRelease = CWPlayedRelease(installation: install, kind: .direct, address: signed, content: nil,
        fileIndex: nil, filename: "Example.S02E03.2160p-Team.mkv", group: "release-a", size: 456)
    record(proven)
    _ = cold()
    var again = proven
    again.playedRelease = nil
    again.savedAt = began.addingTimeInterval(60)
    LastStreamStore.record(libraryId: title, entry: again, profileID: profile, resumingInstallation: install)
    expect(cold(after: 60)?.playedRelease == proven.playedRelease && cold(after: 60)?.url == signed,
           "A resumed link keeps its release proof after a relaunch")

    // The add-on's own row comes back with the file, also when the link itself is renewed or mounted again.
    let row = LastStreamStore.Entry.SourceRow(name: "Service 4K", description: "fixture row\nExample.S02E03.2160p-Team",
        filename: "Example.S02E03.2160p-Team.mkv", bingeGroup: "release-a", videoHash: "8e245d9679d31e12", videoSize: 456)
    func returns(_ what: String, link: String, _ change: (inout LastStreamStore.Entry) -> Void = { _ in }) {
        var described = played
        described.sourceRow = row
        described.savedAt = began.addingTimeInterval(20)
        change(&described)
        record(described)
        let saved = defaults().data(forKey: prefixes[0]).map { String(decoding: $0, as: UTF8.self) } ?? ""
        expect(cold(after: 20)?.sourceRow == row && cold(after: 20)?.url == link && !saved.contains("Example.S02E03"), what)
    }
    returns("A saved link comes back with the row the add-on wrote", link: signed)
    returns("A renewed service link comes back with its row", link: "") {
        $0.debridService = "torbox"; $0.infoHash = hash; $0.linkSavedAt = began
    }
    returns("A torrent comes back with its row", link: "") { $0.torrent = true; $0.infoHash = hash; $0.fileIdx = 1 }
    let open = "https://media.example.org/videos/example.mkv"
    returns("A public file comes back with its row", link: open) {
        $0.url = open; $0.headers = nil; $0.approvedPublicFile = true
    }
    var refused = played
    refused.sourceRow = row
    refused.savedAt = began.addingTimeInterval(30)
    refused.url = "http://127.0.0.1:11470/fixture/1"
    record(refused)
    expect(cold(after: 30)?.sourceRow == nil && cold(after: 30)?.url == "", "A row without a link to reopen is not kept")
    var plain = proven
    plain.sourceRow = row
    record(plain)
    _ = cold()
    again.sourceRow = nil
    LastStreamStore.record(libraryId: title, entry: again, profileID: profile, resumingInstallation: install)
    expect(cold(after: 60)?.sourceRow == row, "A link reopened before the list arrives keeps its row")
    var wordy = played
    wordy.sourceRow = row
    wordy.sourceRow?.description = String(repeating: "x", count: 9_000)
    record(wordy)
    expect(cold()?.url == signed && cold()?.sourceRow == nil, "An endless description never costs the link")

    let hidden: Set<String> = ["https://a.invalid/key-one", "https://b.invalid/key-two"]
    let mark = LastStreamStore.hiddenAddonsMark(hidden)
    expect(LastStreamStore.hiddenAddonsMark([]) == nil && mark == LastStreamStore.hiddenAddonsMark(Set(hidden.reversed()))
           && mark != LastStreamStore.hiddenAddonsMark(["https://a.invalid/key-one"]) && mark?.contains("invalid") == false,
           "Hidden add-ons are compared without naming them")
    var unattributed = played
    unattributed.hiddenAddons = mark
    record(unattributed)
    expect(cold()?.hiddenAddons == mark, "The hidden add-ons at that play survive a relaunch")

    for index in 0..<55 {
        var film = played
        film.videoId = "fixture-\(index)"
        film.type = "movie"
        film.savedAt = began.addingTimeInterval(Double(100 + index))
        film.url = signed + String(repeating: "p", count: 1_500)
        record(film, film.videoId)
    }
    let kept = (0..<55).filter { cold("fixture-\($0)", nil, after: 200)?.url.isEmpty == false }
    let size = defaults().data(forKey: SavedLinkVault.storageKey(profile))?.count ?? .max
    expect(kept.contains(54) && !kept.contains(0) && kept.count >= 30 && kept.count <= SavedLinkVault.maximumLinks
           && size <= SavedLinkVault.maximumBytes + 64, "The newest links are kept within a small, fixed size")
    for index in 0..<55 {
        var film = played
        film.videoId = "fixture-\(index)"
        film.type = "movie"
        film.savedAt = began.addingTimeInterval(Double(300 + index))
        film.url = signed + String(repeating: "p", count: 1_000)
        film.sourceRow = row
        film.sourceRow?.description = String(repeating: "d", count: 1_000)
        record(film, film.videoId)
    }
    let films = (0..<55).map { cold("fixture-\($0)", nil, after: 400) }
    let links = films.indices.filter { films[$0]?.url.isEmpty == false }, rows = films.indices.filter { films[$0]?.sourceRow != nil }
    expect(links.count == SavedLinkVault.maximumLinks && Array(rows.suffix(10)) == Array(45..<55) && rows.count < links.count,
           "An older title gives up its row before any title gives up its link")
    expect((defaults().data(forKey: SavedLinkVault.storageKey(profile))?.count ?? .max) <= SavedLinkVault.maximumBytes + 64,
           "The rows stay within the same fixed size")

    // Torrents and service files keep only their description here, so they never push out a link that still opens.
    for index in 0..<55 {
        var film = played
        film.videoId = "fixture-\(index)"
        film.type = "movie"
        film.savedAt = began.addingTimeInterval(Double(500 + index))
        film.sourceRow = row
        if index >= 30 { film.torrent = true; film.infoHash = hash; film.fileIdx = 1 }
        record(film, film.videoId)
    }
    let mixed = (0..<55).map { cold("fixture-\($0)", nil, after: 600) }
    expect((0..<30).allSatisfy { mixed[$0]?.url.isEmpty == false }, "Later torrents leave every working link in place")
    expect((45..<55).allSatisfy { mixed[$0]?.sourceRow == row }, "The newest torrents keep their description")
}

// MARK: - LastStreamStore contract

@MainActor
func lastStreamContract() {
    let profileID = UUID()   // fresh per run: keys never collide across runs, so the one-time guard is clean
    let primaryKey = "stremiox.lastStream.\(profileID.uuidString)"
    let sidecarKey = primaryKey + ".undecodable"

    // Playback blobs may contain credentials. Only a failure marker can safely survive.
    defaults().set(corruptA, forKey: primaryKey)
    defaults().removeObject(forKey: sidecarKey)
    LastStreamStore.invalidateCache()
    DiagnosticsLog.reset()

    let read = LastStreamStore.entry(for: "any-library-id", profileID: profileID)
    expect(read == nil, "LSS-1a: a corrupt store reads as empty for the session (no crash, no entry)")
    let marker = defaults().data(forKey: sidecarKey)
    expect(marker != nil && marker != corruptA,
           "LSS-1b: the store marks the failure without copying unknown request material")
    expect(defaults().data(forKey: primaryKey) != corruptA,
           "LSS-1c: an undecodable request cannot survive a relaunch")
    expect(DiagnosticsLog.lines.count == 1, "LSS-1d: exactly one diagnostic line is emitted")
    let line = DiagnosticsLog.lines.first ?? ""
    expect(line.contains("did not decode") && !line.contains("valid store blob"),
           "LSS-1e: the diagnostic reports the failure without the request")
    expect(!line.contains(profileID.uuidString),
           "LSS-1f: the line carries no profile id (identifier-free)")

    // (2) A new recording still works after migration.
    let entry = LastStreamStore.Entry(videoId: "v", url: "u", title: "t", season: nil, episode: nil,
                                      name: "n", poster: nil, type: "movie", qualityText: nil, savedAt: Date())
    LastStreamStore.record(libraryId: "x", entry: entry, profileID: profileID)
    let afterWrite = defaults().data(forKey: primaryKey)
    let reDecoded = afterWrite.flatMap { try? JSONDecoder().decode([String: LastStreamStore.Entry].self, from: $0) }
    expect(reDecoded?["x"] != nil, "LSS-2a: a genuine record write persists a valid, decodable store")
    expect(afterWrite != corruptA, "LSS-2b: the corrupt bytes are gone from the primary key after a real write")
    expect(defaults().data(forKey: sidecarKey) == marker,
           "LSS-2c: the diagnostic marker survives the next write")

    // (3) Subsequent failures never replace the marker with raw bytes.
    defaults().set(corruptB, forKey: primaryKey)
    LastStreamStore.invalidateCache()
    DiagnosticsLog.reset()
    _ = LastStreamStore.entry(for: "any", profileID: profileID)
    expect(defaults().data(forKey: sidecarKey) == marker,
           "LSS-3a: a second decode failure retains the same marker")
    expect(DiagnosticsLog.lines.isEmpty, "LSS-3b: the one-time guard also suppresses a duplicate line")

    // (4) A genuinely empty store reads empty WITHOUT quarantining.
    let emptyID = UUID()
    let emptyPrimary = "stremiox.lastStream.\(emptyID.uuidString)"
    let emptySidecar = emptyPrimary + ".undecodable"
    defaults().removeObject(forKey: emptyPrimary)
    defaults().removeObject(forKey: emptySidecar)
    LastStreamStore.invalidateCache()
    DiagnosticsLog.reset()
    expect(LastStreamStore.entry(for: "any", profileID: emptyID) == nil,
           "LSS-4a: an empty store reads empty")
    expect(defaults().data(forKey: emptySidecar) == nil,
           "LSS-4b: an empty store writes NO sidecar (empty is not a decode failure)")
    expect(DiagnosticsLog.lines.isEmpty, "LSS-4c: an empty store emits no line")

    // Cleanup this run's keys.
    for k in [primaryKey, sidecarKey, emptyPrimary, emptySidecar] { defaults().removeObject(forKey: k) }
}

// MARK: - SourcePinStore contract

@MainActor
func sourcePinContract() {
    let profileID = UUID()
    ProfileStore.shared.activeID = profileID
    let primaryKey = "stremiox.sourcePins.\(profileID.uuidString)"
    let sidecarKey = primaryKey + ".undecodable"
    let store = SourcePinStore.shared

    // (1) A corrupt blob must NOT be wiped by reload().
    defaults().set(corruptA, forKey: primaryKey)
    defaults().removeObject(forKey: sidecarKey)
    DiagnosticsLog.reset()

    store.reload()
    expect(store.entry.isEmpty && store.global == nil,
           "SPS-1a: a corrupt store reloads as empty for the session")
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SPS-1b: the raw undecodable bytes are copied to the sidecar")
    expect(defaults().data(forKey: primaryKey) == corruptA,
           "SPS-1c: the ORIGINAL bytes are still at the primary key - reload never overwrote them")
    expect(DiagnosticsLog.lines.count == 1, "SPS-1d: exactly one diagnostic line is emitted")
    let line = DiagnosticsLog.lines.first ?? ""
    expect(line.contains("did not decode") && line.contains("raw bytes kept aside"),
           "SPS-1e: the line says the store did not decode and bytes were kept aside")
    expect(!line.contains(profileID.uuidString),
           "SPS-1f: the line carries no profile id (identifier-free)")

    // (2) A genuine write (unpin -> persist) overwrites the primary key, sidecar survives.
    store.unpin(scope: .global, context: SourcePinContext(metaId: "m", isSeries: false))
    let afterWrite = defaults().data(forKey: primaryKey)
    let reDecoded = afterWrite.flatMap { try? JSONDecoder().decode(SourcePinBlobProbe.self, from: $0) }
    expect(reDecoded != nil, "SPS-2a: a genuine pin write persists a valid, decodable store")
    expect(afterWrite != corruptA, "SPS-2b: the corrupt bytes are gone from the primary key after a real write")
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SPS-2c: the sidecar STILL holds the original bytes - the wipe left a recoverable copy")

    // (3) One-time: a second decode failure must not overwrite the still-original sidecar copy.
    defaults().set(corruptB, forKey: primaryKey)
    DiagnosticsLog.reset()
    store.reload()
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SPS-3a: the sidecar is one-time - the second failure did NOT overwrite the first copy")
    expect(DiagnosticsLog.lines.isEmpty, "SPS-3b: the one-time guard also suppresses a duplicate line")

    // (4) A genuinely empty store reloads empty WITHOUT quarantining.
    let emptyID = UUID()
    ProfileStore.shared.activeID = emptyID
    let emptyPrimary = "stremiox.sourcePins.\(emptyID.uuidString)"
    let emptySidecar = emptyPrimary + ".undecodable"
    defaults().removeObject(forKey: emptyPrimary)
    defaults().removeObject(forKey: emptySidecar)
    DiagnosticsLog.reset()
    store.reload()
    expect(store.entry.isEmpty && store.global == nil, "SPS-4a: an empty store reloads empty")
    expect(defaults().data(forKey: emptySidecar) == nil,
           "SPS-4b: an empty store writes NO sidecar (empty is not a decode failure)")
    expect(DiagnosticsLog.lines.isEmpty, "SPS-4c: an empty store emits no line")

    for k in [primaryKey, sidecarKey, emptyPrimary, emptySidecar] { defaults().removeObject(forKey: k) }
}

@MainActor
private func legacyPinChoices() {
    let profile = UUID(), ctx = SourcePinContext(metaId: "show", isSeries: true)
    let store = SourcePinStore.shared
    let key = "stremiox.sourcePins." + profile.uuidString
    let previous = ProfileStore.shared.activeID
    defer {
        defaults().removeObject(forKey: key)
        EpisodeSourceOwner.sources = []
        EpisodeSourceOwner.current = false
        ProfileStore.shared.activeID = previous
        store.reload()
    }
    ProfileStore.shared.activeID = profile
    let legacy = SourcePin(addon: "SAME", quality: "1080p", flavor: "", bingeGroup: "release")
    let saved = try! JSONEncoder().encode(SourcePinBlobProbe(entry: [ctx.metaId: legacy], global: legacy))
    defaults().set(saved, forKey: key)
    store.reload()
    EpisodeSourceOwner.current = true
    EpisodeSourceOwner.sources = [("one", "Same Plus")]
    expect(store.effectivePin(ctx) == nil && store.repinAction(ctx) == nil, "missing is not ambiguous")
    EpisodeSourceOwner.sources.append(("two", "Same"))
    expect(store.effectivePin(ctx)?.pin.installation == profile.uuidString + "-two" &&
           store.repinAction(ctx) == nil, "a similar name does not hide the unique exact match")
    EpisodeSourceOwner.sources = [("one", "Same"), ("two", "same")]
    expect(store.effectivePin(ctx) == nil && store.repinAction(ctx) == "Pin for this show",
           "duplicate names have no ranking match and offer the entry action")
    let movie = SourcePinContext(metaId: "movie", isSeries: false)
    expect(store.repinAction(movie) == "Pin everywhere", "only the effective scope is suggested")
    expect(store.repinAction(ctx, offersPinAt: { _ in false }) == nil,
           "no actionable rows means no instruction to open a menu")
    expect(store.repinAction(ctx, offersPinAt: { $0 == "unrelated" }) == nil,
           "a visible menu for an unrelated installation cannot explain this collision")
    expect(store.repinAction(ctx, offersPinAt: { $0 == "two" }) == "Pin for this show",
           "one visible matching menu is enough when another installation is filtered")
    EpisodeSourceOwner.sources = [("one", "Same"), ("retired", "same")]
    expect(store.repinAction(movie, offersPinAt: { $0 == "retired" }) == nil,
           "a row without pin permission cannot offer the action")
    EpisodeSourceOwner.sources = [("one", "Same"), ("two", "same")]
    expect(defaults().data(forKey: key) == saved, "reading and explaining a collision cannot bind a source")
    EpisodeSourceOwner.current = false
    expect(store.repinAction(ctx) == nil, "a stale provider list cannot request a new choice")
    EpisodeSourceOwner.current = true
    ProfileStore.shared.activeID = UUID()
    expect(store.repinAction(ctx) == nil, "a different viewer cannot inherit a prompt")
    ProfileStore.shared.activeID = profile
    let stream = CoreStream(behaviorHints: .init(bingeGroup: "release"))
    store.pin(stream, origin: SourceOrigin(id: "two", addon: "Same"), scope: .entry, context: ctx)
    store.reload()
    EpisodeSourceOwner.sources = [("one", "Same"), ("two", "Renamed")]
    let pin = store.effectivePin(ctx)!
    expect(pin.pin.installation == profile.uuidString + "-two" && store.repinAction(ctx) == nil,
           "a manual pin survives a rename without binding to the remaining name")
    expect(SourcePinStore.matches(stream, addon: "Renamed", groupID: "two", pin: pin) &&
           !SourcePinStore.matches(stream, addon: "Same", groupID: "one", pin: pin) &&
           !SourcePinStore.matches(CoreStream(behaviorHints: .init(bingeGroup: "other")),
                                   addon: "Renamed", groupID: "two", pin: pin),
           "a deliberate replacement still requires the chosen installation and release")
    EpisodeSourceOwner.sources = [("one", "Same"), ("two", "same")]
    expect(store.repinAction(ctx) == nil && store.repinAction(movie) == "Pin everywhere",
           "replacing the entry neither rebinds nor hides the global collision elsewhere")
}

/// A structural probe matching `SourcePinStore.Blob`, to assert the persisted bytes decode as the real shape.
private struct SourcePinBlobProbe: Codable {
    var entry: [String: SourcePin]
    var global: SourcePin?
}

// MARK: - SavedLinksStore contract

/// The third store shares the silent-wipe shape, but its persisted value is a bare `[Entry]` ARRAY (not a
/// dict or a struct), so the quarantine wraps the array decode. The genuine-write probe re-decodes the same
/// array shape to prove `save` persisted valid, recoverable bytes.
@MainActor
func savedLinksContract() {
    let profileID = UUID()   // fresh per run: keys never collide across runs, so the one-time guard is clean
    let primaryKey = "stremiox.savedLinks.\(profileID.uuidString)"
    let sidecarKey = primaryKey + ".undecodable"

    // (1) A corrupt blob must NOT be wiped by the mere act of reading it.
    defaults().set(corruptA, forKey: primaryKey)
    defaults().removeObject(forKey: sidecarKey)
    SavedLinksStore.invalidate(profileID)
    DiagnosticsLog.reset()

    let read = SavedLinksStore.all(profileID: profileID)
    expect(read.isEmpty, "SLS-1a: a corrupt store reads as empty for the session (no crash, no entries)")
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SLS-1b: the raw undecodable bytes are copied to the sidecar")
    expect(defaults().data(forKey: primaryKey) == corruptA,
           "SLS-1c: the ORIGINAL bytes are still at the primary key - a read never overwrote them")
    expect(DiagnosticsLog.lines.count == 1, "SLS-1d: exactly one diagnostic line is emitted")
    let line = DiagnosticsLog.lines.first ?? ""
    expect(line.contains("did not decode") && line.contains("raw bytes kept aside"),
           "SLS-1e: the line says the store did not decode and bytes were kept aside")
    expect(!line.contains(profileID.uuidString),
           "SLS-1f: the line carries no profile id (identifier-free)")

    // (2) A genuine save write overwrites the primary key, but the sidecar copy survives.
    let entry = SavedLinksStore.Entry(id: "magnet:?xt=urn:btih:abc", link: "magnet:?xt=urn:btih:abc",
                                      name: "n", poster: nil, isMagnet: true, savedAt: Date())
    SavedLinksStore.save(entry, profileID: profileID)
    let afterWrite = defaults().data(forKey: primaryKey)
    let reDecoded = afterWrite.flatMap { try? JSONDecoder().decode([SavedLinksStore.Entry].self, from: $0) }
    expect(reDecoded?.contains { $0.id == "magnet:?xt=urn:btih:abc" } == true,
           "SLS-2a: a genuine save write persists a valid, decodable [Entry] array")
    expect(afterWrite != corruptA, "SLS-2b: the corrupt bytes are gone from the primary key after a real write")
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SLS-2c: the sidecar STILL holds the original bytes - the wipe left a recoverable copy")

    // (3) One-time: a second decode failure must not overwrite the still-original sidecar copy.
    defaults().set(corruptB, forKey: primaryKey)
    SavedLinksStore.invalidate(profileID)
    DiagnosticsLog.reset()
    _ = SavedLinksStore.all(profileID: profileID)
    expect(defaults().data(forKey: sidecarKey) == corruptA,
           "SLS-3a: the sidecar is one-time - the second failure did NOT overwrite the first copy")
    expect(DiagnosticsLog.lines.isEmpty, "SLS-3b: the one-time guard also suppresses a duplicate line")

    // (4) A genuinely empty store reads empty WITHOUT quarantining.
    let emptyID = UUID()
    let emptyPrimary = "stremiox.savedLinks.\(emptyID.uuidString)"
    let emptySidecar = emptyPrimary + ".undecodable"
    defaults().removeObject(forKey: emptyPrimary)
    defaults().removeObject(forKey: emptySidecar)
    SavedLinksStore.invalidate(emptyID)
    DiagnosticsLog.reset()
    expect(SavedLinksStore.all(profileID: emptyID).isEmpty,
           "SLS-4a: an empty store reads empty")
    expect(defaults().data(forKey: emptySidecar) == nil,
           "SLS-4b: an empty store writes NO sidecar (empty is not a decode failure)")
    expect(DiagnosticsLog.lines.isEmpty, "SLS-4c: an empty store emits no line")

    // Cleanup this run's keys.
    for k in [primaryKey, sidecarKey, emptyPrimary, emptySidecar] { defaults().removeObject(forKey: k) }
}

// MARK: - Run

@main
struct StoreDecodeQuarantineContract {
    @MainActor
    static func main() {
        lastStreamContract()
        lastStreamPrivacy()
        savedLinkContract()
        sourcePinContract()
        legacyPinChoices()
        savedLinksContract()
        print("")
        print(failed == 0 ? "ALL PASS (\(passed) checks)" : "FAILURES: \(failed) of \(passed + failed) checks")
        exit(failed == 0 ? 0 : 1)
    }
}
