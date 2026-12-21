// Companion for ServerOriginalTests. Compile with -D SERVER_ORIGINAL_APP_FIXTURES and production
// DownloadModels, ServerEditionHistory, ServerOriginalStore and ServerOriginalControls.
#if SERVER_ORIGINAL_APP_FIXTURES
import Foundation
import SwiftUI
extension PlaybackMutationTarget.Binding {
    struct Credential { let namespace = "fixture-owner" }
    var credential: Credential { Credential() }
}
extension CoreStream: Equatable {
    var mediaServerEditionDigest: String? { requestHeaders?["fixture"] }
    static func ==(a: Self, b: Self) -> Bool { a.mediaServerEditionDigest == b.mediaServerEditionDigest }
}
enum SourceIndexIdentity { struct MediaServerTarget: Equatable {} }
@MainActor final class MediaServerSource {
    struct Group { let streams: [CoreStream] }
    static let staleSelectionMessage = "Stale"
    var groups: [Group] = []
    var original: MediaServerHit?
    func originalHit(_ stream: CoreStream, for target: SourceIndexIdentity.MediaServerTarget?) -> MediaServerHit? {
        guard target != nil, stream.mediaServerEditionDigest == original?.editionDigest else { return nil }
        return original
    }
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
struct AppleDownloadedPlayback {
    let record: DownloadRecord
    let url: URL
}
struct CoreCWItem {
    struct State { var videoId: String? }
    let isFinished, isUpNext: Bool
    let id, type: String
    let resumeSeconds: Double?
    let progress: Double
    let state: State
}
enum EpisodePlaybackIdentity {
    static func usesSeriesLifecycle(type: String) -> Bool { type == "series" }
    static func isEpisodicContext(type: String, season: Int?, episode: Int?, videoID: String) -> Bool { false }
    static func provenEpisodeNumbers(season: Int?, episode: Int?) -> (season: Int, episode: Int)? { nil }
}
extension PlaybackMeta { var usesSeriesLifecycle: Bool { type == "series" } }

@MainActor enum ServerOriginalAppTests {
    static func run(root: URL, base: String, user: String, parent: String, child: String) async throws {
        let registry = MediaServerStore.shared
        let record = MediaServerRecord(name: "Fixture", kind: .jellyfin, urls: [base], userId: user)
        _ = registry.add(record, token: ServerFixture.token)
        let payload = parent.replacingOccurrences(of: #""Type":"Movie""#,
            with: #""Type":"Movie","ProviderIds":{"Imdb":"tt1234567"}"#)
        ServerFixture.reset()
        ServerFixture.edit { $0.payload = payload }
        let hits = await MediaServerCoordinator.shared.find(imdb: "tt1234567", season: nil, episode: nil,
                                                             title: "Test", year: nil)
        precondition(hits.count == 2)
        let source = MediaServerSource()
        let selected = hits[1]
        let streams = hits.map { hit in
            CoreStream(isCommunityJavaScriptProvider: false, requestHeaders: ["fixture": hit.editionDigest!],
                       vortxProvider: hit.serverId.uuidString)
        }
        source.groups = [.init(streams: streams)]
        source.original = selected
        let target = SourceIndexIdentity.MediaServerTarget()
        let meta = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567", type: "movie",
                                name: "Fixture", poster: nil, season: nil, episode: nil)
        let archive = ServerOriginalArchive(root: root.appendingPathComponent("Managed", isDirectory: true))
        let store = ServerOriginalStore(archive: archive)
        func prompt() -> ServerOriginalOffer {
            ServerOriginalOffer(source: source, stream: streams[1], target: target, meta: meta)!
        }
        precondition(ServerOriginalOffer(source: source, stream: streams[0], target: target, meta: meta) == nil)
        let stale = prompt()
        ServerOriginalFixture.load([])
        source.original = nil
        store.save(stale)
        precondition(store.transfer == nil && ServerOriginalFixture.requests.isEmpty)
        source.original = selected
        store.save(prompt())
        registry.grantRevision = UUID()
        try await MediaServerAuthorizationTests.wait { store.transfer == nil }
        precondition(store.copies.isEmpty && ServerOriginalFixture.requests.isEmpty)
        typealias Reply = ServerOriginalFixture.Reply
        let video = "video/x-matroska", strong = #""private-fixture-validator""#
        func load(_ response: Reply) {
            ServerOriginalFixture.load([Reply(body: parent), Reply(body: child), response])
        }
        func finish(_ target: ServerOriginalStore) async throws {
            try await MediaServerAuthorizationTests.wait { target.transfer == nil }
        }
        func interrupt(_ store: ServerOriginalStore, after bytes: Int64) async throws {
            try await MediaServerAuthorizationTests.wait { store.received == bytes }
            ServerOriginalFixture.disconnect()
            try await finish(store)
        }
        let complete = Reply(type: video, body: "abcdefgh", tag: strong)
        for index in [0, 2] {
            var replies = [Reply(body: parent), Reply(body: child), complete]
            replies[index].suspendResponse = true
            ServerOriginalFixture.load(replies)
            store.save(prompt())
            try await MediaServerAuthorizationTests.wait { ServerOriginalFixture.awaitingRelease }
            registry.key = "rotated-between-callbacks"
            ServerOriginalFixture.disconnect(completed: true)
            try await finish(store)
            registry.key = ServerFixture.token
            precondition(ServerOriginalFixture.requests.count == index + 1 && store.copies.isEmpty,
                         "A credential rotation must stop the next request and prevent publication")
        }
        for tag in [nil, #"W/"weak""#] as [String?] {
            load(Reply(type: video, body: "abc", length: 8, tag: tag, interrupted: true))
            store.save(prompt())
            try await interrupt(store, after: 3)
            precondition(store.partial(for: prompt()) == nil && store.copies.isEmpty)
        }
        load(Reply(type: video, body: "abc", length: 8, tag: strong, interrupted: true))
        store.save(prompt())
        try await interrupt(store, after: 3)
        let retry = ServerOriginalStore(archive: archive)
        guard let checkpoint = retry.partial(for: prompt()) else { fatalError("Interrupted original was lost") }
        precondition(checkpoint.received == 3 && retry.copies.isEmpty)
        let folder = archive.root.appendingPathComponent(prompt().copy.viewer, isDirectory: true)
        let contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        guard let prefix = contents.first(where: { $0.pathExtension == "piece" }) else { fatalError("No prefix") }
        for url in contents {
            let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
            precondition(!text.contains(base) && !text.contains(ServerFixture.token) && !text.contains(user))
            precondition(!text.contains("private-fixture-validator") && !text.contains("Authorization") && !text.contains("tt1234567"))
        }
        let intended = prompt()
        let oldStaging = folder.appendingPathComponent(UUID().uuidString + ".part")
        try Data("interrupted".utf8).write(to: oldStaging)
        let copyForSpace = intended.copy
        let oversized = ServerSavedOriginal(id: UUID(), viewer: copyForSpace.viewer, edition: copyForSpace.edition,
            library: copyForSpace.library, video: copyForSpace.video, title: copyForSpace.title,
            container: copyForSpace.container, season: nil, episode: nil, resolution: nil, version: nil,
            bytes: Int64.max / 2, saved: Date())
        do { _ = try archive.staging(oversized); fatalError("Unsafe staging accepted") }
        catch ServerOriginalFailure.storage {}
        precondition(!FileManager.default.fileExists(atPath: oldStaging.path))
        precondition(retry.partial(for: intended) == checkpoint)
        let question = ServerOriginalConfirmation(intended, previous: checkpoint)
        precondition(question.matches(prompt()) && question.isCurrent)
        let valid = Reply(status: 206, type: video, body: "defgh", tag: strong, range: "bytes 3-7/8")
        let prior = ProfileStore.shared.active
        ServerOriginalFixture.load([])
        let oldOffer = prompt()
        ProfileStore.shared.active = .init()
        precondition(!question.isCurrent)
        retry.save(oldOffer, previous: checkpoint, resume: true)
        precondition(retry.transfer == nil && retry.partial(for: oldOffer) == nil && ServerOriginalFixture.requests.isEmpty)
        ProfileStore.shared.active = prior
        registry.key = "new-login-fixture"
        retry.save(oldOffer, previous: checkpoint, resume: true)
        precondition(retry.transfer == nil && ServerOriginalFixture.requests.isEmpty)
        registry.key = ServerFixture.token
        let wrong = PlaybackMeta(libraryId: "tt888", videoId: "tt888", type: "movie",
                                 name: "Fixture", poster: nil, season: nil, episode: nil)
        let wrongOffer = ServerOriginalOffer(source: source, stream: streams[1], target: target, meta: wrong)!
        precondition(!question.matches(wrongOffer))
        retry.save(wrongOffer, previous: checkpoint, resume: true)
        retry.save(prompt()) // A plain Save cannot silently start over.
        precondition(retry.transfer == nil && ServerOriginalFixture.requests.isEmpty)
        ServerOriginalFixture.load([Reply(body: parent), Reply(body: child.replacingOccurrences(of: "true", with: "false")), valid])
        retry.save(prompt(), previous: checkpoint, resume: true)
        try await finish(retry)
        precondition(ServerOriginalFixture.requests.count == 2 && retry.partial(for: prompt()) == checkpoint)
        for response in [Reply(type: video, body: "abcdefgh", tag: strong),
                         Reply(status: 416, type: video, body: "", tag: strong, range: "bytes */8"),
                         Reply(status: 302, body: "", location: "https://foreign.fixture.invalid/"),
                         Reply(status: 206, type: video, body: "defgh", tag: #""changed""#, range: "bytes 3-7/8"),
                         Reply(status: 206, type: video, body: "defgh", range: "bytes 3-7/8"),
                         Reply(status: 206, type: video, body: "defgh", tag: strong, range: "bytes 2-6/8"),
                         Reply(status: 206, type: video, body: "defgh", tag: strong, range: "bytes 3-7/9"),
                         Reply(status: 206, type: video, body: "defgh", tag: strong, range: "bytes 3-6/8"),
                         Reply(status: 206, type: video, body: "defgh", tag: strong, range: "bytes 3-7/8", encoding: "gzip"),
                         Reply(status: 206, type: video, body: "defgh", length: 4, tag: strong, range: "bytes 3-7/8")] {
            load(response)
            retry.save(prompt(), previous: checkpoint, resume: true)
            try await finish(retry)
            let requests = ServerOriginalFixture.requests
            precondition(requests.count == 3 && requests.last?.value(forHTTPHeaderField: "Range") == "bytes=3-")
            precondition(requests.dropLast().allSatisfy { $0.value(forHTTPHeaderField: "Range") == nil })
            precondition(requests.allSatisfy { $0.url?.absoluteString.contains(ServerFixture.token) == false })
            let untouched = try Data(contentsOf: prefix)
            precondition(untouched == Data("abc".utf8) && retry.partial(for: prompt()) == checkpoint && retry.copies.isEmpty)
        }
        load(valid)
        let cancelled = prompt()
        retry.save(cancelled, previous: checkpoint, resume: true)
        retry.cancel(cancelled.copy)
        try await finish(retry)
        precondition(ServerOriginalFixture.requests.isEmpty && retry.partial(for: prompt()) == checkpoint)
        load(valid)
        retry.save(prompt(), previous: checkpoint, resume: true)
        registry.grantRevision = UUID()
        try await finish(retry)
        precondition(ServerOriginalFixture.requests.isEmpty && retry.partial(for: prompt()) == checkpoint)
        load(Reply(status: 206, type: video, body: "de", length: 5, tag: strong, range: "bytes 3-7/8", interrupted: true))
        retry.save(prompt(), previous: checkpoint, resume: true)
        try await interrupt(retry, after: 5)
        guard let next = retry.partial(for: prompt()) else { fatalError("Second interruption lost progress") }
        precondition(next.received == 5 && next != checkpoint && !FileManager.default.fileExists(atPath: prefix.path))
        load(Reply(status: 206, type: video, body: "fgh", tag: strong, range: "bytes 5-7/8"))
        retry.save(prompt(), previous: checkpoint, resume: true)
        precondition(retry.transfer == nil && ServerOriginalFixture.requests.isEmpty)
        retry.save(prompt(), previous: next, resume: true)
        try await finish(retry)
        guard let resumed = retry.copies.first, let url = retry.playback(id: resumed.id, expected: meta)?.url else {
            fatalError("No resumed copy")
        }
        let completed = try Data(contentsOf: url)
        precondition(completed == Data("abcdefgh".utf8) && retry.partial(for: prompt()) == nil)
        precondition(ServerOriginalFixture.requests.last?.value(forHTTPHeaderField: "Range") == "bytes=5-")
        retry.remove(resumed)
        load(Reply(type: video, body: "abc", length: 8, tag: strong, interrupted: true))
        retry.save(prompt())
        try await interrupt(retry, after: 3)
        let original = retry.partial(for: prompt())!
        load(Reply(type: video, body: "01234567", tag: #""other""#))
        retry.save(prompt(), previous: original)
        try await finish(retry)
        let replacement = retry.copies.first!
        let fresh = try Data(contentsOf: retry.playback(id: replacement.id, expected: meta)!.url)
        precondition(fresh == Data("01234567".utf8) && retry.partial(for: prompt()) == nil)
        precondition(ServerOriginalFixture.requests.count == 3 && ServerOriginalFixture.requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Range") == nil
        })
        retry.remove(replacement)
        load(Reply(type: video, body: "abc", length: 8, tag: strong, interrupted: true))
        retry.save(prompt())
        try await interrupt(retry, after: 3)
        let replaced = retry.partial(for: prompt())!
        let pieces = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        let piece = pieces.first(where: { $0.pathExtension == "piece" })!
        try Data("xyz".utf8).write(to: piece, options: .atomic)
        ServerOriginalFixture.load([])
        retry.save(prompt(), previous: replaced, resume: true)
        try await finish(retry)
        precondition(retry.copies.isEmpty && ServerOriginalFixture.requests.isEmpty)
        print("PASS explicit server resume, exact range, strong validator, interruption, owner, cancellation and replacement")
        let confirmed = prompt()
        precondition(confirmed.copy.version == 2 && confirmed.file.metadata.count == 2)
        ServerOriginalFixture.load([.init(body: parent), .init(body: child), .init(type: "video/x-matroska", body: "abcdefgh")])
        store.save(confirmed)
        try await MediaServerAuthorizationTests.wait { store.transfer == nil }
        let relaunched = ServerOriginalStore(archive: archive)
        relaunched.refresh()
        guard let copy = relaunched.copies.first else { fatalError("No copy after relaunch") }
        let played = relaunched.playback(id: copy.id, expected: meta)
        precondition(copy.downloadRecord == played?.record && copy.edition == selected.editionDigest)
        precondition(copy.downloadRecord.headers == nil && copy.downloadRecord.remoteURL == "vortx-offline://server")
        precondition(ServerOriginalFixture.requests.count == 3)
        let other = folder.appendingPathComponent("not-a-download.piece")
        try Data("keep".utf8).write(to: other)
        let link = folder.appendingPathComponent(UUID().uuidString + ".piece")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: other)
        relaunched.refresh()
        let scraps = relaunched.interrupted!
        precondition(scraps.files.count == 2)
        let active = ProfileStore.shared.active
        ProfileStore.shared.active = .init()
        relaunched.clearInterrupted(scraps)
        precondition(relaunched.interrupted == nil && FileManager.default.fileExists(atPath: piece.path))
        precondition(relaunched.copies.isEmpty && relaunched.playback(id: copy.id, expected: meta) == nil)
        relaunched.remove(copy)
        ProfileStore.shared.active = active
        precondition(relaunched.playback(id: copy.id, expected: meta) != nil)
        try Data("new!".utf8).write(to: piece, options: .atomic)
        relaunched.clearInterrupted(scraps)
        precondition(FileManager.default.fileExists(atPath: piece.path))
        relaunched.refresh()
        let newScraps = relaunched.interrupted!
        relaunched.clearInterrupted(newScraps)
        precondition(relaunched.interrupted == nil && !FileManager.default.fileExists(atPath: piece.path))
        precondition(FileManager.default.fileExists(atPath: other.path) && FileManager.default.fileExists(atPath: link.path))
        precondition(relaunched.playback(id: copy.id, expected: meta) != nil)
        print("PASS explicit start over, insufficient space, login rotation and viewer-scoped interrupted file cleanup")
        relaunched.remove(copy)
        precondition(relaunched.copies.isEmpty && relaunched.playback(id: copy.id, expected: meta) == nil)
        print("PASS confirmed chosen row, stale offer and grant, relaunch, owner-bound play and removal")
    }
}
#endif
