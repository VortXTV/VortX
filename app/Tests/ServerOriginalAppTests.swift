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
        let active = ProfileStore.shared.active
        ProfileStore.shared.active = .init()
        precondition(relaunched.copies.isEmpty && relaunched.playback(id: copy.id, expected: meta) == nil)
        relaunched.remove(copy)
        ProfileStore.shared.active = active
        precondition(relaunched.playback(id: copy.id, expected: meta) != nil)
        relaunched.remove(copy)
        precondition(relaunched.copies.isEmpty && relaunched.playback(id: copy.id, expected: meta) == nil)
        print("PASS confirmed chosen row, stale offer and grant, relaunch, owner-bound play and removal")
    }
}
#endif
