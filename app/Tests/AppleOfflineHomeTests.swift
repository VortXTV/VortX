import AVFoundation
import Foundation

// All traffic terminates at this local fixture. No live catalog, account, DNS or file picker.
struct ServerOriginal: Sendable {
    static let formats: Set<String> = ["mp4", "m4v", "mov", "mkv", "webm"]
    static let metadataLimit = 1_048_576
    let edition: String
    let bytes: Int64
    let download: URLRequest
    let metadata: [URLRequest]
    let supportsResume = false
    func revisionWitness(_ data: Data) -> String? { nil }
    func matches(_ data: Data, at index: Int) -> Bool { false }
}

final class ServerOriginalFixture: URLProtocol, @unchecked Sendable {
    struct Reply {
        var code = 200
        var body: Data
        var length: Int?
        var mime = "video/mp4"
        var redirect = false
        var suspended = false
        var encoding: String?
        var range: String?
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var reply = Reply(body: Data())
    nonisolated(unsafe) private static var sent: [URLRequest] = []
    static func use(_ reply: Reply) { lock.withLock { self.reply = reply; sent = [] } }
    static var requests: [URLRequest] { lock.withLock { sent } }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let reply = Self.lock.withLock { Self.sent.append(request); return Self.reply }
        var fields = ["Content-Type": reply.mime, "Content-Length": String(reply.length ?? reply.body.count)]
        fields["Content-Range"] = reply.range
        fields["Content-Encoding"] = reply.encoding
        let url = request.url!
        let response = HTTPURLResponse(url: url, statusCode: reply.code, httpVersion: nil, headerFields: fields)!
        if reply.redirect {
            let next = URLRequest(url: URL(string: "https://other.fixture.invalid/different.mp4")!)
            client?.urlProtocol(self, wasRedirectedTo: next, redirectResponse: response)
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        if reply.suspended { return }
        client?.urlProtocol(self, didLoad: reply.body)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main enum AppleOfflineHomeTests {
    static let url = URL(string: "https://media.fixture.invalid/movies/Film.mp4")!
    static let meta = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567", type: "movie", name: "Film",
                                   poster: "https://private.fixture.invalid/poster", season: nil, episode: nil)
    static func source(_ fields: [String: Any] = [:], url: URL = url, meta: PlaybackMeta = meta) throws -> OfflineSource? {
        var raw = fields
        raw["url"] = fields["url"] ?? url.absoluteString
        let stream = try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: raw))
        return OfflineSource(stream: stream, meta: meta, mounted: url, duration: 120)
    }

    @MainActor static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let direct = try source(["name": "private-provider", "description": "hidden-release"])!
        precondition(direct.estimatedBytes == nil)
        let episode = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567:2:3", type: "series", name: "Series",
                                   poster: nil, season: 2, episode: 3)
        let wrongEpisode = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567:2:4", type: "series", name: "Series",
                                        poster: nil, season: 2, episode: 3)
        precondition(OfflineSource.permits(episode) && !OfflineSource.permits(wrongEpisode))
        let sized = try source(["behaviorHints": ["videoSize": "123456"]])!
        precondition(sized.estimatedBytes == 123456)
        for locator in ["http://media.fixture.invalid/Film.mp4", "https://media.fixture.invalid/playlist.m3u8",
                        "https://media.fixture.invalid/file.mp4?token=secret", "https://u:p@media.fixture.invalid/file.mp4",
                        "https://127.0.0.1/movie.mp4", "https://nas.local/movie.mp4", "https://media.fixture.invalid/key/secret/movie.mp4",
                        "https://media.fixture.invalid/a.mp4#fragment", "https://media.fixture.invalid/a.mpd",
                        "file:///movie.mp4", "https://media.fixture.invalid/signed%2Ftoken.mp4"] {
            let refused = try source(url: URL(string: locator)!)
            precondition(refused == nil, "Unsupported transport")
        }
        let forbidden: [[String: Any]] = [
            ["url": "https://media.fixture.invalid/movies/different.mp4"],
            ["ytId": "clip"], ["externalUrl": "external"], ["infoHash": "hash"], ["nzbUrl": "nzb"],
            ["nzbUrls": ["nzb"]], ["headers": [:]], ["requestHeaders": ["Authorization": "private"]],
            ["behaviorHints": ["vortx": ["licenseURL": "private"]]], ["Authorization": "private"],
            ["behaviorHints": ["keySystem": "private"]], ["cookie": "private"], ["requiresAuth": true],
            ["drm": ["kind": "protected"]], ["licenseUrl": "address"], ["behaviorHints": ["drmInfo": true]],
            ["behaviorHints": ["vortx": ["drm": true]]], ["behaviorHints": ["proxyHeaders": ["request": ["Token": "private"]]]],
            ["behaviorHints": ["filename": "master.m3u8"]], ["vortxProvider": "linked"], ["servers": ["server"]]
        ]
        for raw in forbidden {
            let refused = try source(raw)
            precondition(refused == nil, "Unsupported source fields")
        }
        for name in ["https://private.fixture.invalid", "token=private", "secret\npath", "www.example.org",
                     "magnet:?xt=urn:btih:dummy", "data:text", "Blob:opaque", "Cookie: dummy", "sessionId=private"] {
            precondition(!OfflineSource.safeTitle(name))
            let bad = PlaybackMeta(libraryId: "tt1234567", videoId: "tt1234567", type: "movie", name: name,
                                   poster: nil, season: nil, episode: nil)
            let refused = try source(meta: bad)
            precondition(refused == nil)
        }
        for id in ["data:identifier", "URL:secret", "mailto:private", "cookie:private", "access_token:private",
                   "blob:identifier", "urn:btih:dummy", "tmdb:123", "kitsu:456"] {
            let movie = PlaybackMeta(libraryId: id, videoId: id, type: "movie", name: "Film",
                                     poster: nil, season: nil, episode: nil)
            precondition(OfflineSource.permits(movie) == (id == "tmdb:123" || id == "kitsu:456"))
        }
        precondition(ServerOriginalFixture.requests.isEmpty)
        let id = UUID()
        let viewer = OfflineSource.viewer(roster: "first", binding: "one")
        let successor = OfflineSource.viewer(roster: "second", binding: "one")
        precondition(viewer != successor && viewer != OfflineSource.viewer(roster: "first", binding: "two"))
        let archive = ServerOriginalArchive(root: root.appendingPathComponent("copies"))
        let staging = try archive.offlineStaging(viewer: viewer, id: id, estimate: nil, container: direct.container)
        let bytes = try await syntheticMovie(in: root)
        try await checkLibrary(root: root.appendingPathComponent("library"), movie: bytes, source: direct)
        ServerOriginalFixture.use(.init(body: bytes))
        let (stamp, duration) = try await direct.transfer(to: staging, current: { true }, progress: { _, _ in })
        precondition(stamp.bytes == bytes.count)
        let requests = ServerOriginalFixture.requests
        precondition(requests.count == 1 && requests[0].url == url && requests[0].httpMethod == "GET")
        precondition(!requests[0].httpShouldHandleCookies && requests[0].value(forHTTPHeaderField: "Authorization") == nil)
        let receipt = direct.receipt(viewer: viewer, id: id, bytes: stamp.bytes, duration: duration)
        let installed = try archive.commit(receipt, staging: staging, expected: stamp)
        let encoded = String(decoding: try JSONEncoder().encode(installed), as: UTF8.self)
        precondition(!encoded.contains("://") && !encoded.contains("private") && !encoded.contains("hidden-release"))
        let reopened = ServerOriginalArchive(root: archive.root)
        precondition(reopened.copies(viewer: viewer) == [installed] && reopened.copies(viewer: successor).isEmpty)
        let file = reopened.playback(id: id, viewer: viewer)!.1
        precondition(reopened.playback(id: id, viewer: successor) == nil)
        do { try reopened.remove(installed, viewer: successor); preconditionFailure("wrong owner deleted file") } catch {}
        try Data(repeating: 9, count: bytes.count).write(to: file, options: .atomic)
        precondition(reopened.playback(id: id, viewer: viewer) == nil, "same-size replacement")
        do { try reopened.remove(installed, viewer: viewer); preconditionFailure("changed file deleted") } catch {}
        precondition(FileManager.default.fileExists(atPath: file.path))
        print("PASS exact playing source, privacy, mounted URL, tenant, restart and same-ID replacement")
        for reply in [ServerOriginalFixture.Reply(code: 302, body: bytes, redirect: true),
                      .init(code: 403, body: bytes), .init(code: 206, body: bytes),
                      .init(body: bytes, length: bytes.count + 3), .init(body: bytes, mime: "text/html"),
                      .init(body: bytes, encoding: "gzip"), .init(body: bytes, range: "bytes 0-3/4"),
                      .init(body: Data("not media".utf8)), .init(body: Data("#EXTM3U".utf8))] {
            ServerOriginalFixture.use(reply)
            do {
                _ = try await direct.transfer(to: staging, current: { true }, progress: { _, _ in })
                preconditionFailure("Invalid response accepted")
            } catch {}
            try? FileManager.default.removeItem(at: staging)
            precondition(ServerOriginalFixture.requests.count == 1)
        }
        ServerOriginalFixture.use(.init(body: bytes))
        do {
            _ = try await direct.transfer(to: staging, current: { false }, progress: { _, _ in })
            preconditionFailure("retired viewer opened a request")
        } catch {}
        precondition(ServerOriginalFixture.requests.isEmpty)
        do {
            _ = try archive.offlineStaging(viewer: viewer, id: UUID(), estimate: Int64.max)
            preconditionFailure("insufficient storage")
        } catch ServerOriginalFailure.storage {}
        let full = root.appendingPathComponent("blocked")
        try Data("not a directory".utf8).write(to: full)
        do {
            _ = try ServerOriginalArchive(root: full).offlineStaging(viewer: viewer, id: UUID(), estimate: nil)
            preconditionFailure("storage access failure")
        } catch {}
        let interrupted = try archive.offlineStaging(viewer: viewer, id: UUID(), estimate: nil, container: "mp4")
        try bytes.write(to: interrupted)
        let pending = archive.interrupted(viewer: viewer)!
        let totals = OfflineInventorySize([100, 200, nil])
        precondition(totals.known == 300 && totals.unknown == 1)
        precondition(OfflineInventorySize([Int64.max, 1]).known == nil)
        try archive.clear(pending, viewer: viewer)
        precondition(archive.interrupted(viewer: viewer) == nil)
        print("PASS rejected redirects, malformed and partial media, cancellation, storage failure, totals and recovery")
    }

    // Two tiny, silent, generated video frames permit real AVFoundation validation without a user asset.
    static func syntheticMovie(in root: URL) async throws -> Data {
        let file = root.appendingPathComponent("fixture.mp4")
        let writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 32, AVVideoHeightKey: 32
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        var pixels: CVPixelBuffer?
        precondition(CVPixelBufferCreate(nil, 32, 32, kCVPixelFormatType_32BGRA, nil, &pixels) == kCVReturnSuccess)
        for index in 0..<2 {
            precondition(adaptor.append(pixels!, withPresentationTime: CMTime(value: Int64(index * 60), timescale: 1)))
        }
        writer.endSession(atSourceTime: CMTime(value: 120, timescale: 1))
        input.markAsFinished()
        await writer.finishWriting()
        let measured = try await AVURLAsset(url: file).load(.duration)
        precondition(measured.seconds == 120, "fixture expected a two-minute movie")
        return try Data(contentsOf: file)
    }
}

// No name service is consulted by this fixture.
enum DebridPublicURLPolicy { static func permits(_ url: URL) -> Bool { true } }

import Combine

// A replaceable account, profile and installation drive the real privilege and store checks.
enum PlaybackMutationTarget: Hashable {
    struct Binding: Hashable {
        struct Credential: Hashable {
            enum Scope: Hashable { case account(UUID), signedOutDevice }
            let scope: Scope
            var namespace: String { String(describing: scope) }
        }
        let profileID: UUID
        let credential: Credential
    }
    case native(Binding?)
}

@MainActor final class RecommendationFeedback: ObservableObject {
    static let shared = RecommendationFeedback()
    struct Viewer: Equatable {
        let target: PlaybackMutationTarget
        let stamp: String
        var epoch = UUID()
    }
    @Published var revision = 0
    var viewer: Viewer? { didSet { revision += 1 } }
}

final class DownloadSubtitleLifetime: Sendable {
    var isCurrent: Bool { true }
}
enum DownloadSubtitleFile {
    static let applicationSupport = URL(fileURLWithPath: CommandLine.arguments[1])
    static func removeDownload(_ download: UUID, in root: URL) {}
}
@MainActor enum SceneCareAccess {
    static let ownerChanged = Notification.Name("ownerChanged")
    static var ticket = DownloadSubtitleLifetime()
    static var roster = "roster"
    static func seasonBinding(for target: PlaybackMutationTarget) -> (roster: String, viewer: String, lifetime: DownloadSubtitleLifetime)? {
        guard let present = RecommendationFeedback.shared.viewer, target == present.target else { return nil }
        return (roster, present.stamp, ticket)
    }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var allowed = true
    var playerActive = false
    struct NativePlaybackReadCapability {
        @MainActor func permitsSeasonSubtitles() -> Bool { CoreBridge.shared.allowed }
    }
    func captureNativePlaybackReadCapability(_ target: PlaybackMutationTarget) -> NativePlaybackReadCapability? {
        .init()
    }
}

extension AppleOfflineHomeTests {
    @MainActor static func checkLibrary(root: URL, movie: Data, source: OfflineSource) async throws {
        let feedback = RecommendationFeedback.shared
        let one = UUID(), two = UUID(), profile = UUID()
        func install(_ account: UUID) {
            feedback.viewer = .init(target: .native(.init(profileID: profile, credential: .init(scope: .account(account)))),
                                    stamp: account.uuidString)
        }
        install(one)
        var owner = OfflineViewer.current!
        let library = OfflineLibrary(root: root)
        let sessionForMenu = UUID().uuidString
        let raw = try JSONDecoder().decode(CoreStream.self, from: JSONSerialization.data(withJSONObject: ["url": url.absoluteString]))
        _ = OfflinePlayerUpdates(viewer: owner, session: sessionForMenu, source: 1, episode: 1,
                                 notify: { _ in }, leave: {})
        let first = PlayerReplayTools.Input()
        func command(_ input: PlayerReplayTools.Input) -> OfflineSaveChoice? {
            OfflineSaveChoice(stream: raw, mounted: url, meta: meta, playback: input,
                              target: owner.target, session: sessionForMenu)
        }
        ServerOriginalFixture.use(.init(body: movie))
        let shown = command(first)!
        precondition(shown.perform(ifCurrent: command(.init())) == nil)
        precondition(command(.init(current: false)) == nil && command(.init(upNext: true)) == nil)
        precondition(ServerOriginalFixture.requests.isEmpty)
        let shared = OfflineLibrary.shared
        let featureFilm = PlayerReplayTools.Input()
        featureFilm.duration = 7200
        let wrongDuration = command(featureFilm)!
        precondition(wrongDuration.perform(ifCurrent: command(featureFilm)) != nil)
        for _ in 0..<500 where shared.transfer(for: owner) != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(shared.copies(for: owner).isEmpty && shared.interrupted(for: owner) == nil,
                     "a two-minute clip replaced the playing feature film")
        ServerOriginalFixture.use(.init(body: movie))
        precondition(shown.perform(ifCurrent: command(first)) != nil)
        for _ in 0..<500 where shared.transfer(for: owner) != nil { try await Task.sleep(for: .milliseconds(10)) }
        let entry = shared.copies(for: owner).first!
        precondition(entry.offlineDuration == 120)
        var native = entry.offlineRecord
        precondition(!owner.includes(native))
        native.ownerAccountID = one.uuidString.lowercased()
        precondition(owner.includes(native))
        native.originProfileID = UUID()
        precondition(!owner.includes(native))
        native.originProfileID = profile
        native.originViewerStamp = "superseded"
        precondition(!owner.includes(native))
        native.originViewerStamp = feedback.viewer!.stamp
        precondition(owner.includes(native))
        native.peerProfileID = UUID()
        precondition(!owner.includes(native))
        native.peerProfileID = profile
        native.ownerUnknown = true
        precondition(!owner.includes(native))
        native.ownerUnknown = nil
        native.heldForOwner = true
        precondition(!owner.includes(native))
        native.heldForOwner = nil
        let file = root.appendingPathComponent("ordinary.mp4")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try movie.write(to: file)
        let regular = AppleDownloadedPlayback(record: native, url: file)
        DownloadStore.shared.available = regular
        let bound = regular.forOfflineViewer(owner)
        precondition(bound.revalidated() != nil)
        try movie.write(to: file, options: .atomic)
        precondition(bound.revalidated() == nil, "a replacement ordinary file inherited the mounted item")
        let store = DownloadStore.shared
        store.records = [native, native]
        store.remove(id: native.id, requiringFile: file)
        precondition(store.records.count == 2 && FileManager.default.fileExists(atPath: file.path))
        store.records = [native]
        store.remove(id: native.id, requiringFile: root.appendingPathComponent("different.mp4"))
        precondition(store.records == [native] && FileManager.default.fileExists(atPath: file.path))
        store.remove(id: native.id, requiringFile: file)
        precondition(store.records.isEmpty && !FileManager.default.fileExists(atPath: file.path))
        store.available = nil
        print("PASS ordinary download ownership, replacement, duplicate IDs and confirmed disk deletion")
        var hls = native
        hls.hlsRelativePath = "device/package.movpkg"
        let package = root.appendingPathComponent("package.movpkg", isDirectory: true)
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        let localSeries = AppleDownloadedPlayback(record: hls, url: package)
        store.available = localSeries
        let pinned = localSeries.forOfflineViewer(owner)
        precondition(pinned.revalidated() != nil)
        try FileManager.default.moveItem(at: package, to: root.appendingPathComponent("retired.movpkg"))
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: false)
        precondition(pinned.revalidated() == nil, "mounted HLS package identity changed")
        store.available = nil
        let candidate = AppleDownloadedPlayback(record: entry.offlineRecord, url: shared.open(entry, viewer: owner)!)
            .forOfflineViewer(owner, source: entry)
        let prepared = await candidate.prepareForPlayback(core: .shared, refreshSeasonBoundary: false)
        precondition(prepared?.resume == 93 && prepared?.copy.record == entry.offlineRecord)
        let stale = await candidate.prepareForPlayback(core: .shared, displayedResume: 130, refreshSeasonBoundary: false)
        precondition(stale?.resume == 0, "out-of-range resume retained after file save")
        precondition(ServerOriginalFixture.requests.count == 1, "local open fetched media again")
        precondition(shared.remove(entry, viewer: owner) && candidate.revalidated() == nil)
        print("PASS menu load, duration mismatch, bounded local resume and deletion before mount")
        ServerOriginalFixture.use(.init(body: movie))
        let prior = PlayerReplayTools.Input()
        let offer = command(prior)!
        precondition(offer.perform(ifCurrent: command(prior)) != nil)
        prior.current = false
        for _ in 0..<500 where shared.transfer(for: owner) != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(ServerOriginalFixture.requests.isEmpty && shared.copies(for: owner).isEmpty,
                     "source substitution retained a foreground save")
        ServerOriginalFixture.use(.init(body: movie, suspended: true))
        precondition(shown.perform(ifCurrent: command(first)) != nil)
        for _ in 0..<500 where ServerOriginalFixture.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        precondition(ServerOriginalFixture.requests.count == 1)
        shared.stop(session: UUID().uuidString)
        precondition(shared.transfer(for: owner) != nil, "another player cancelled this session")
        shared.stop(session: sessionForMenu)
        for _ in 0..<500 where shared.transfer(for: owner) != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(shared.transfer(for: owner) == nil && shared.copies(for: owner).isEmpty)
        precondition(shared.interrupted(for: owner) == nil)
        print("PASS source substitution, exact player stop and cleanup during a stalled transfer")
        ServerOriginalFixture.use(.init(body: movie))
        let session = UUID().uuidString
        let id = library.start(source, viewer: owner, session: session, mounted: { true })
        precondition(id != nil && library.start(source, viewer: owner, session: session, mounted: { true }) == nil)
        for _ in 0..<600 where library.transfer(for: owner) != nil { try await Task.sleep(for: .milliseconds(10)) }
        precondition(library.copies(for: owner).count == 1)
        let saved = library.copies(for: owner)[0]
        let restored = OfflineLibrary(root: root)
        precondition(restored.open(saved, viewer: owner) != nil)
        let folder = restored.open(saved, viewer: owner)!.deletingLastPathComponent()
        let original = restored.open(saved, viewer: owner)!
        let stamp = ServerOriginalStamp(original)
        try restored.changeReviewedCopy(saved, viewer: owner, action: .remove)
        let reopened = OfflineLibrary(root: root)
        precondition(reopened.open(saved, viewer: owner) == nil && reopened.copies(for: owner).isEmpty)
        let removed = reopened.reviewedCopies(for: owner).first!
        precondition(removed.offlineRemoved == true && ServerOriginalStamp(original) == stamp)
        precondition(reopened.interrupted(for: owner) == nil)
        install(two)
        precondition(reopened.reviewedCopies(for: .current!).isEmpty)
        precondition((try? reopened.changeReviewedCopy(removed, viewer: owner, action: .restore)) == nil)
        install(one)
        let reopenedViewer = OfflineViewer.current!
        let displaced = root.appendingPathComponent("evicted.mp4")
        try FileManager.default.moveItem(at: original, to: displaced)
        let evicted = OfflineLibrary(root: root)
        precondition(evicted.reviewedCopies(for: reopenedViewer) == [removed])
        guard (try? evicted.changeReviewedCopy(removed, viewer: reopenedViewer, action: .restore)) == nil else {
            print("FAIL a missing player save was restored after eviction")
            exit(1)
        }
        try FileManager.default.moveItem(at: displaced, to: original)
        try reopened.changeReviewedCopy(removed, viewer: reopenedViewer, action: .restore)
        precondition(reopened.copies(for: reopenedViewer) == [saved] && ServerOriginalStamp(original) == stamp)
        print("PASS recoverable player save, hidden after relaunch, protected across viewer changes, exact restore")
        owner = reopenedViewer
        let orphan = folder.appendingPathComponent(UUID().uuidString + ".mp4")
        let unrelated = folder.appendingPathComponent("something.mp4")
        try movie.write(to: orphan)
        try movie.write(to: unrelated)
        guard let leftovers = restored.interrupted(for: owner) else { preconditionFailure("unindexed movie after restart") }
        precondition(leftovers.files.count == 1 && restored.clear(leftovers, viewer: owner))
        precondition(!FileManager.default.fileExists(atPath: orphan.path))
        precondition(FileManager.default.fileExists(atPath: unrelated.path) && restored.open(saved, viewer: owner) != nil)
        print("PASS interrupted publication cleanup preserves confirmed files and unrelated names")
        precondition(ServerOriginalFixture.requests.count == 1)
        install(two)
        precondition(!owner.currentlyAdmitted && restored.open(saved, viewer: owner) == nil)
        precondition(restored.copies(for: .current!).isEmpty, "reused profile ID under a different tenant")
        install(one)
        precondition(!owner.currentlyAdmitted && restored.open(saved, viewer: owner) == nil, "stale action after A-B-A")
        let returned = OfflineViewer.current!
        precondition(restored.open(saved, viewer: returned) != nil)
        CoreBridge.shared.allowed = false
        precondition(OfflineViewer.current == nil && restored.open(saved, viewer: returned) == nil)
        CoreBridge.shared.allowed = true
        SceneCareAccess.ticket = DownloadSubtitleLifetime()
        precondition(!returned.currentlyAdmitted)
        SceneCareAccess.roster = "replacement"
        precondition(restored.copies(for: .current!).isEmpty, "replaced binding inherited a saved copy")
        SceneCareAccess.roster = "roster"
        let current = OfflineViewer.current!
        precondition(!restored.remove(saved, viewer: owner))
        try restored.changeReviewedCopy(saved, viewer: current, action: .remove)
        let toDelete = restored.reviewedCopies(for: current).first!
        try restored.changeReviewedCopy(toDelete, viewer: current, action: .delete)
        precondition(restored.reviewedCopies(for: current).isEmpty && !FileManager.default.fileExists(atPath: original.path))
        precondition(FileManager.default.fileExists(atPath: unrelated.path))
        print("PASS permanent player-save deletion keeps unrelated files")
        ServerOriginalFixture.use(.init(body: movie))
        precondition(restored.start(source, viewer: current, session: session, mounted: { true }) != nil)
        for _ in 0..<500 where restored.transfer(for: current) != nil { try await Task.sleep(for: .milliseconds(10)) }
        let beforeDelete = restored.copies(for: current).first!
        let account = PlaybackMutationTarget.Binding.Credential(scope: .account(one))
        let matches = try restored.matchDirectory(for: current).appendingPathComponent("matches-v1.local")
        try Data("fixture".utf8).write(to: matches)
        precondition((try? restored.matchDirectory(for: owner)) == nil, "a revoked visit reopened matches")
        restored.retire(profile: UUID(), namespace: account.namespace)
        precondition(restored.open(beforeDelete, viewer: current) != nil)
        precondition(FileManager.default.fileExists(atPath: matches.path))
        restored.retire(profile: profile, namespace: account.namespace)
        precondition(!FileManager.default.fileExists(atPath: matches.path))
        print("PASS local matches follow exact viewer revocation and profile retirement")
        install(one)
        let recreated = OfflineViewer.current!
        precondition(restored.copies(for: recreated).isEmpty && restored.open(beforeDelete, viewer: recreated) == nil)
        print("PASS removed profile cannot inherit files even when all roster IDs are reused")
        ServerOriginalFixture.use(.init(body: movie))
        let stopped = restored.start(source, viewer: recreated, session: session, mounted: { true })!
        restored.cancel(stopped, viewer: recreated)
        try await Task.sleep(for: .milliseconds(80))
        precondition(restored.copies(for: recreated).isEmpty && ServerOriginalFixture.requests.isEmpty)
        let abandoned = restored.start(source, viewer: recreated, session: session, mounted: { true })
        precondition(abandoned != nil)
        feedback.viewer = nil
        try await Task.sleep(for: .milliseconds(80))
        precondition(ServerOriginalFixture.requests.isEmpty)
        print("PASS real store save, exact reopen, tenant, retired grant, reused ID, delete and cancel")
    }
}

// Narrow app-shell seams for the real player action, launch revalidation and SwiftUI surfaces.
import SwiftUI
@MainActor enum PlayerReplayTools {
    @MainActor final class Input {
        var current: Bool
        var upNext: Bool
        var duration: Double = 120
        let load = UUID()
        init(current: Bool = true, upNext: Bool = false) {
            self.current = current
            self.upNext = upNext
        }
        func matches(_ other: Input?) -> Bool { current && other?.current == true && load == other?.load }
    }
}
extension PlaybackMutationTarget {
    @MainActor static func capture(core: CoreBridge) -> Self { RecommendationFeedback.shared.viewer?.target ?? .native(nil) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { self == .capture(core: core) }
}
extension CoreBridge {
    var usesNativeProfileState: Bool { true }
    func engineResumeSecondsByLibraryId(for meta: PlaybackMeta) -> Double? { nil }
    func nativeResumeSeconds(for meta: PlaybackMeta, target: PlaybackMutationTarget) async -> Double { 93 }
}
@MainActor final class ProfileStore: ObservableObject {
    struct Profile { var isKids = false }
    static let shared = ProfileStore()
    var active: Profile? = Profile()
    var activeID: UUID? {
        guard case .native(let binding?) = RecommendationFeedback.shared.viewer?.target else { return nil }
        return binding.profileID
    }
    func resumeOffset(for meta: PlaybackMeta) -> Double { 0 }
}
@MainActor final class ConnectivityMonitor {
    static let shared = ConnectivityMonitor()
    var hasConfirmedOfflinePath = true
}
@MainActor final class DownloadStore: ObservableObject {
    static let shared = DownloadStore()
    var permitsLibrary = true
    var diskOperation: UUID?
    func record(id: UUID) -> DownloadRecord? { nil }
    let fileManager = FileManager.default
    var pendingProgressRecords: [UUID: DownloadRecord] = [:]
    var packageScans: [UUID: UUID] = [:]
    var packageSizes: [UUID: Int64] = [:]
    func validatedPlaybackURL(for record: DownloadRecord) -> URL? { available?.url }
    func storedFileURL(for record: DownloadRecord) -> URL? { available?.url }
    func fileURL(for record: DownloadRecord) -> URL { available!.url }
    func persist() {}
    func packageBytes(_ record: DownloadRecord) -> Int64? { nil }
    func isAvailableInReady(_ record: DownloadRecord) async -> Bool { false }
    var records: [DownloadRecord] = []
    var available: AppleDownloadedPlayback?
    func playableDownload(id: UUID, expected: PlaybackMeta) -> AppleDownloadedPlayback? { available }
    func stillAdmitsSeasonRollover(_ witness: DownloadSeasonRolloverWitness, candidate: DownloadRecord) -> Bool { false }
    func refreshSeasonBoundaries(libraryID: String, type: String, owner: PlaybackMutationTarget,
                                 startingFrom record: DownloadRecord) { preconditionFailure("Unexpected metadata lookup") }
}
extension EnvironmentValues {
    var engineObservationActive: Bool { true }
}
@MainActor final class MacDownloadLocations: ObservableObject {
    static let shared = MacDownloadLocations()
    func removeOwnedFile(location: UUID, filename: String, fileID: UInt64, bytes: Int64?) -> Bool { false }
}
@MainActor final class ServerOriginalStore: ObservableObject {
    static let shared = ServerOriginalStore()
    var copies: [ServerSavedOriginal] = []
    func refresh() {}
    func playback(id: UUID, expected: PlaybackMeta) -> AppleDownloadedPlayback? { nil }
    func remove(_ copy: ServerSavedOriginal) {}
}
struct DownloadTimeQuery: Equatable {
    let completed: [DownloadRecord] = []
    let enabled = true
    init(core: CoreBridge, profiles: ProfileStore, store: DownloadStore, active: Bool) {}
}
@MainActor @propertyWrapper struct VisibleCore: DynamicProperty {
    var wrappedValue: CoreBridge { .shared }
}
final class StremioAccount: ObservableObject {}
struct iOSPlayerLaunch: Identifiable {
    let id = UUID()
    static func downloaded(_ copy: AppleDownloadedPlayback, resume: Double) -> Self { .init() }
}
@MainActor final class PlayerPresenter: ObservableObject {
    static let shared = PlayerPresenter()
    var request: iOSPlayerLaunch?
}
extension View {
    func macBackAffordance() -> some View { self }
    func iOSPlayerCover(_ player: Binding<iOSPlayerLaunch?>, account: StremioAccount, core: CoreBridge) -> some View { self }
}
struct DownloadTripLink: View {
    enum List { case device }
    var list: List
    var body: some View { EmptyView() }
}
@MainActor final class FullscreenPlaybackGate {
    static let shared = FullscreenPlaybackGate()
    var playerActive = false
}
struct LocalMusicLink: View {
    let viewer: OfflineViewer
    var body: some View { EmptyView() }
}
struct LocalVideoRepairView: View {
    let viewer: OfflineViewer
    var body: some View { EmptyView() }
}
struct DownloadDiskButton: View {
    var record: DownloadRecord?
    var offlineViewer: OfflineViewer?
    var body: some View { EmptyView() }
}
struct ChipButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}
enum Theme {
    enum Typography { static let body = Font.body, label = Font.caption, cardTitle = Font.headline }
    enum Palette { static let textPrimary = Color.primary, textSecondary = Color.secondary, canvas = Color.black, surface1 = Color.gray }
    enum Space { static let lg: CGFloat = 32, md: CGFloat = 20, sm: CGFloat = 12, screenInset: CGFloat = 20 }
    enum Radius { static let card: CGFloat = 16 }
}
