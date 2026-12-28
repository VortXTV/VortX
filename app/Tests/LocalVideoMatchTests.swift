import Foundation

/// Generated regular files only. No user directory, provider, media, account or network.
@main @MainActor
enum LocalVideoMatchTests {
    typealias Match = LocalVideoMatch
    static func rejects(_ name: String, _ body: () throws -> Void) {
        do { try body(); preconditionFailure(name) } catch { print("PASS", name) }
    }

    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("private-choice.mp4")
        let bytes = Data([0, 0, 0, 20]) + Data("ftypisom".utf8) + Data(repeating: 7, count: 1_024)
        try bytes.write(to: file)
        let picked = try DownloadDiskCopy.Source(file)
        let pin = Match.Pin(picked: picked.handle)
        func target(_ name: String, _ id: String, _ s: Int? = nil, _ e: Int? = nil,
                    video: String? = nil) -> Match.Target? {
            Match.Target(PlaybackMeta(libraryId: id, videoId: video ?? (s != nil && e != nil ? "\(id):\(s!):\(e!)" : id),
                type: s == nil ? "movie" : "series", name: name, poster: "https://private.invalid",
                season: s, episode: e))
        }
        let movie = target("Harbour", "tt1234567")!
        let other = target("Harbour", "tt7654321")!
        let episode = target("Winter", "tmdb:42", 2, 4)!
        let changed = target("Different", "tmdb:42", 2, 4)!
        let next = target("Winter", "tmdb:42", 2, 5)!
        let choices = Match.choices([movie, movie, episode, next])
        precondition(choices.count == 3 && choices.contains(episode) && choices.contains(next))
        precondition(!Match.choices([episode, changed]).contains(episode))
        precondition(target("Bogus", "tmdb:42", 2, 4, video: "tmdb:42:2:7") == nil)
        precondition(target("https://private.invalid", "tt1234567") == nil)
        precondition(target("Token=123", "tt1234567") == nil)
        precondition(Match.suggestion("Harbour", in: [movie,other]) == nil)
        precondition(Match.suggestion("Winter", in: choices) == nil)
        precondition(Match.suggestion("Winter.S02E04-E05", in: choices) == nil)
        precondition(Match.suggestion("Winter.S02E04", in: choices) == episode)
        precondition(Match.suggestion("Harbour", in: choices) == movie)
        let duplicates = Match.choices([movie, other])
        let rawID = target("tt1234567", "tt1234567")
        let filenameID = target(UUID().uuidString + ".mp4", "tt1234567")
        guard duplicates.isEmpty, rawID == nil, filenameID == nil else {
            print("FAIL indistinguishable target labels or local IDs reached the manual picker")
            exit(1)
        }
        print("PASS exact episode, conflicting metadata, duplicate names, multi-episode ambiguity and no locator titles")

        let viewer = String(repeating: "1", count: 64)
        let store = Match.Store(directory: root, viewer: viewer)
        let before = try store.read()
        let one = try before.setting(movie, on: pin, in: choices)
        try store.commit(one, replacing: before, current: { true })
        let reopened = try Match.Store(directory: root, viewer: viewer).read()
        precondition(reopened == one && reopened.links[pin.id]?.target == movie)
        let encoded = String(decoding: try JSONEncoder().encode(reopened), as: UTF8.self)
        for secret in ["private-choice", root.path, "tt1234567", "https://", "tmdb:42", "file://"] {
            precondition(!encoded.contains(secret))
        }
        let two = try reopened.setting(episode, on: pin, in: choices)
        precondition(two.links[pin.id]?.target == episode)
        rejects("stale title evidence") { _ = try two.setting(episode, on: pin, in: [changed]) }
        rejects("cancelled or revoked confirmation") { try store.commit(two, replacing: one, current: { false }) }
        rejects("stale parallel edit") { try store.commit(two, replacing: before, current: { true }) }
        let otherViewer = Match.Store(directory: root, viewer: String(repeating: "2", count: 64))
        rejects("another viewer cannot read an index at the same path") { _ = try otherViewer.read() }
        try store.commit(two, replacing: one, current: { true })
        let undone = try store.read().undoing(pin, in: choices)
        precondition(undone.links[pin.id]?.target == movie)
        let restored = try undone.undoing(pin, in: choices)
        precondition(restored.links.isEmpty)
        print("PASS local-only persistence, relaunch, profile separation, undo and original restoration")

        let id = UUID()
        let row = DownloadRecord(id: id, contentId: "tt1234567", videoId: "tt1234567", type: "movie", name: "Harbour",
            poster: nil, season: nil, episode: nil, sourceName: nil, qualityText: nil, isTorrent: false, headers: nil,
            remoteURL: "", localFilename: id.uuidString + ".mp4", bytesTotal: Int64(bytes.count), state: .completed)
        let identity = DownloadDisk.Identity(picked.handle.info)
        let original = Match.Pin(record: row, player: false, identity: identity)
        let withBoth = try one.setting(next, on: original, in: choices)
        precondition(withBoth.links.count == 2 && withBoth.links[pin.id]?.target == movie)
        precondition(Match.state(saved: withBoth.links[original.id], live: original, removed: false, known: [next]) == .ready)
        precondition(Match.state(saved: withBoth.links[original.id], live: original, removed: true, known: choices) == .retired)
        precondition(Match.state(saved: withBoth.links[original.id], live: nil, removed: false, known: choices) == .unavailable)
        precondition(Match.state(saved: withBoth.links[original.id], live: original, removed: false, known: [movie]) == .unknown)
        let newURL = root.appendingPathComponent("renamed.mp4")
        try fm.moveItem(at: file, to: newURL)
        let returned = try DownloadDiskCopy.Source(newURL)
        precondition(Match.Pin(picked: returned.handle) == pin && !picked.handle.current)
        let session = PrivatePlaybackSession(localFile: newURL, current: { returned.handle.current })!
        precondition(session.claim(routeCurrent: true) && !session.claim(routeCurrent: true) && session.isCurrent)
        precondition(PrivatePlaybackSession(localFile: URL(string: "https://private.invalid")!, current: { true }) == nil)
        precondition(PrivatePlaybackSession(localFile: newURL, current: { false }) == nil)
        try bytes.write(to: newURL, options: .atomic)
        let replacement = try DownloadDiskCopy.Source(newURL)
        precondition(Match.Pin(picked: replacement.handle) != pin && !session.isCurrent)
        let newPin = Match.Pin(record: row, player: false, identity: DownloadDisk.Identity(replacement.handle.info))
        precondition(Match.state(saved: withBoth.links[original.id], live: newPin, removed: false, known: choices) == .replaced)
        rejects("new file with same name and size cannot inherit a match") { _ = try withBoth.setting(movie, on: newPin, in: choices) }
        rejects("no undo onto replaced file") { _ = try withBoth.undoing(newPin, in: choices) }
        let link = root.appendingPathComponent("alias.mp4")
        try fm.createSymbolicLink(at: link, withDestinationURL: newURL)
        rejects("symbolic link cannot reconnect a local video") { _ = try DownloadDiskCopy.Source(link) }
        let unchanged = try Data(contentsOf: newURL)
        precondition(unchanged == bytes)
        try await RepairFixture.run(root: root, row: row, bytes: bytes)
        print("PASS retired, missing, stale metadata, distinct copies, exact reconnection, private lifetime and replacement")
    }
}
