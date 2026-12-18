// Production-linked executable for the sealed media-server target and merge capability.
//
//   xcrun swiftc -D SOURCE_INDEX_IDENTITY_TESTING -swift-version 6 \
//     -strict-concurrency=complete -warnings-as-errors -o /tmp/media-server-identity-boundary \
//     app/SourcesShared/SourceIndexContract.swift \
//     app/SourcesShared/SourceIndexIdentity.swift \
//     app/SourcesShared/MediaServerSource.swift \
//     app/Tests/MediaServerIdentityBoundaryTests.swift && /tmp/media-server-identity-boundary

import Foundation
import Combine

struct CoreStream: Codable, Equatable, Sendable {
    var name: String?
    var description: String?
    var url: String?
    var infoHash: String?
    var nzbUrl: String?
    var vortxProvider: String?
    var behaviorHints: [String: String]?
    var mediaServerPlaybackURL: URL?
    var mediaServerSelectionID: UUID?
    var mediaServerLinkedFile: Bool?
    var mediaServerEditionDigest: String?
    var mediaServerGrantRevision: UUID?
}

enum PlexMultipartGrant {
    @MainActor static func admits(_ route: URL, server: UUID, digest: String?) -> Bool {
        CommunityStreamGateway.shared.isCurrentJellyfinRoute(route)
    }
}

struct CommunityStreamGateway: Sendable {
    static let shared = Self()
    func isCurrentJellyfinRoute(_ url: URL) -> Bool { url.lastPathComponent != "retired" }
}

struct CoreStreamSourceGroup: Equatable, Sendable {
    let id: String
    let addon: String
    let streams: [CoreStream]
}

struct MediaServerHit: Sendable, Equatable {
    let serverId: UUID
    let serverName: String
    let fileName: String?
    let container: String?
    let resolution: Int?
    let sizeBytes: Int64?
    let streamURL: URL
    var playbackRoute: URL?
    var editionKey = "jellyfin|movie|one"
    var editionName: String?
    var editionDigest: String?
    var formatDetails: [String] = []
}

struct MediaServerOwner: Hashable, Sendable {
    let revision = UUID()
    @MainActor static var current: Self? = Self()
    @MainActor static let credentialRejected = PassthroughSubject<UUID, Never>()
    @MainActor static var rejected = Set<UUID>()
    @MainActor func allows(_ id: UUID) -> Bool { Self.current == self && !Self.rejected.contains(id) }
    @MainActor func expired(_ id: UUID) {
        guard self == Self.current else { return }
        Self.rejected.insert(id)
        Self.credentialRejected.send(id)
    }
}

@MainActor
final class MediaServerStore: ObservableObject {
    static let shared = MediaServerStore()
    var servers: [String] = []
}

@MainActor
final class MediaServerCoordinator {
    static let shared = MediaServerCoordinator()
    var hits: [MediaServerHit] = []
    var calls = 0
    var lastLookupID: String?
    var unavailable = false
    var hold = false
    private var continuation: CheckedContinuation<[MediaServerHit], Never>?
    private var scriptedMode = false
    private var nextScriptedID = 0
    private var scriptedRequests: [(id: Int, key: String)] = []
    private var scriptedPending: [Int: CheckedContinuation<[MediaServerHit], Never>] = [:]
    private var scriptedCancellations: Set<Int> = []

    struct Notice: Identifiable {
        struct Stage { var message: String? }
        let id: UUID, server: UUID
        let name: String, stage: Stage
        let canRetry: Bool
        func renewed() -> Notice { self }
        func current(for owner: MediaServerOwner) -> Notice { self }
    }

    func find(imdb: String?, season: Int?, episode: Int?, title: String?, year: Int?,
              only: UUID? = nil, onProgress: (([MediaServerHit], [Notice]) -> Void)? = nil,
              onOmission: (() -> Void)? = nil) async
        -> [MediaServerHit] {
        calls += 1
        lastLookupID = imdb
        if unavailable { onOmission?() }
        if scriptedMode {
            let request = (id: nextScriptedID,
                           key: "\(imdb ?? "")|\(season ?? -1)|\(episode ?? -1)|\(title ?? "")|\(year ?? -1)")
            nextScriptedID += 1
            scriptedRequests.append(request)
            return await withTaskCancellationHandler(operation: {
                await withCheckedContinuation { continuation in
                    scriptedPending[request.id] = continuation
                }
            }, onCancel: {
                Task { @MainActor in self.scriptedCancellations.insert(request.id) }
            })
        }
        if hold {
            return await withCheckedContinuation { continuation = $0 }
        }
        return hits
    }

    func release() {
        continuation?.resume(returning: hits)
        continuation = nil
        hold = false
    }

    func beginScripted() {
        scriptedMode = true
        nextScriptedID = 0
        scriptedRequests = []
        scriptedPending = [:]
        scriptedCancellations = []
    }

    func scriptedRequestIDs() -> [Int] { scriptedRequests.map(\.id) }
    func scriptedCancellationCount() -> Int { scriptedCancellations.count }

    func releaseScripted(_ id: Int, hits: [MediaServerHit]) {
        scriptedPending.removeValue(forKey: id)?.resume(returning: hits)
    }
}

enum SourceContributorSettlement: Equatable, Sendable {
    case inactive
    case pending
    case terminal
}

private func target(_ titleID: String, season: Int? = nil, episode: Int? = nil)
    -> SourceIndexIdentity.TargetResolution {
    SourceIndexIdentity.publicationTarget(
        SourceIndexIdentity.Roles(
            catalogID: titleID, defaultVideoID: nil, currentVideoID: nil,
            kind: season == nil && episode == nil ? .movie : .series
        ),
        season: season, episode: episode
    )
}

@main
struct MediaServerIdentityBoundaryTests {
    @MainActor
    static func main() async {
        func expect(_ condition: @autoclosure () -> Bool, _ name: String) {
            if condition() {
                print("PASS \(name)")
            } else {
                print("FAIL \(name)")
                exit(1)
            }
        }

        let validPage = target("tt0903747", season: 1, episode: 1)
        let validMedia = SourceIndexIdentity.mediaServerTarget(page: validPage)!
        let fallback = SourceIndexIdentity.mediaServerTarget(metaID: "library", videoID: "episode")!
        let embeddedSeparator = SourceIndexIdentity.mediaServerTarget(metaID: "library|wrong", videoID: "episode")
        expect(fallback.token == "meta:library|video:episode" && embeddedSeparator == nil,
               "IMDb-less media fallback is injective and rejects separator-bearing parts")

        let mismatchPage = SourceIndexIdentity.publicationTarget(
            SourceIndexIdentity.Roles(
                catalogID: "tt0903747", defaultVideoID: "tt1375666",
                currentVideoID: nil, kind: .movie
            )
        )
        expect(SourceIndexIdentity.mediaServerTarget(
            preferring: mismatchPage, metaID: "library", videoID: "episode"
        ) == nil, "mismatched roles cannot fall back into a media-server target")

        MediaServerStore.shared.servers = ["server"]
        MediaServerCoordinator.shared.hits = [
            MediaServerHit(
                serverId: UUID(), serverName: "Test Server", fileName: "movie.mkv",
                container: "mkv", resolution: 1080, sizeBytes: 1_024,
                streamURL: URL(string: "https://server.example/movie.mkv?ApiKey=test-key")!,
                playbackRoute: URL(string: "http://127.0.0.1:18000/jellyfin/fixture-ticket")!
            )
        ]
        let source = MediaServerSource()
        source.refresh(imdb: "tt0903747", season: 1, episode: 1,
                       title: "Test", publicationTarget: validMedia)
        for _ in 0..<1_000 where source.groups.isEmpty {
            await Task.yield()
        }
        let mapped = source.groups.first?.streams.first
        expect(mapped?.url?.hasPrefix("vortx-media://") == true &&
               mapped?.url?.contains("server.example") == false && mapped?.url?.contains("test-key") == false &&
               mapped?.url?.contains("fixture-ticket") == false &&
               mapped?.mediaServerPlaybackURL?.lastPathComponent == "fixture-ticket",
               "source identity discloses neither server, token nor loopback ticket")
        expect(MediaServerCoordinator.shared.calls == 1
               && source.publishedTarget == validMedia
               && !source.groups.isEmpty,
               "media-server rows publish only under the exact fetched target")

        let denied = MediaServerSource.merge(
            authorizedBy: nil, source.groups, into: []
        )
        let authorized = MediaServerSource.merge(
            authorizedBy: SourceIndexIdentity.mediaServerMergeAuthorization(
                published: validMedia, page: validMedia
            ),
            source.groups, into: []
        )
        expect(denied.isEmpty && !authorized.isEmpty,
               "media-server merge requires the exact target capability")

        // Same role resolution, sealed target, nil IMDb and refresh used by
        // both Detail callers. The shared pool must stay IMDb-only.
        let tmdb = MediaServerSource()
        let roles = SourceIndexIdentity.Roles(catalogID: "tmdb:94997", defaultVideoID: nil,
                                              currentVideoID: "tmdb:94997:1:2", kind: .series)
        let page = SourceIndexIdentity.publicationTarget(roles, season: 1, episode: 2)
        let media = SourceIndexIdentity.mediaServerTarget(preferring: page, metaID: roles.catalogID,
                                                         videoID: roles.currentVideoID)
        let primary = SourceIndexIdentity.resolve(roles).titleID
        expect(page == .absent && primary == nil && media != nil,
               "TMDB has a sealed media page and no shared-pool identity")
        tmdb.refresh(imdb: primary, season: 1, episode: 2, title: "Example", publicationTarget: media)
        for _ in 0..<1_000 where tmdb.groups.isEmpty { await Task.yield() }
        expect(MediaServerCoordinator.shared.lastLookupID == "tmdb:94997" && !tmdb.groups.isEmpty,
               "TMDB-only episode sends its series id to the actual coordinator boundary")
        let movie = SourceIndexIdentity.mediaServerTarget(preferring: .absent, metaID: "tmdb:movie:11")
        tmdb.refresh(imdb: nil, publicationTarget: movie)
        for _ in 0..<1_000 where tmdb.groups.isEmpty { await Task.yield() }
        expect(MediaServerCoordinator.shared.lastLookupID == "tmdb:11" && !tmdb.groups.isEmpty,
               "typed movie id is usable without free text")
        let alternateRoles = SourceIndexIdentity.Roles(catalogID: "kitsu:123", defaultVideoID: nil,
                                                        currentVideoID: "tmdb:94997:1:2", kind: .series)
        let alternate = SourceIndexIdentity.mediaServerTarget(
            preferring: SourceIndexIdentity.publicationTarget(alternateRoles, season: 1, episode: 2),
            metaID: alternateRoles.catalogID, videoID: alternateRoles.currentVideoID)
        tmdb.refresh(imdb: SourceIndexIdentity.resolve(alternateRoles).titleID, season: 1, episode: 2,
                     title: "Example", publicationTarget: alternate)
        for _ in 0..<1_000 where tmdb.groups.isEmpty { await Task.yield() }
        expect(MediaServerCoordinator.shared.lastLookupID == "tmdb:94997" && !tmdb.groups.isEmpty,
               "the selected TMDB episode identifies its series even under a different catalogue namespace")
        let count = MediaServerCoordinator.shared.calls
        // The shared index intentionally reduces the selected video's ID to a title.
        // Only the media server must verify it still refers to this exact episode.
        let special = target("tt0903747", season: 0, episode: 3)
        let otherSeason = SourceIndexIdentity.mediaServerTarget(
            preferring: special, metaID: "tt0903747", videoID: "tt0903747:1:3")
        tmdb.refresh(imdb: "tt0903747", season: 0, episode: 3, title: "Example", publicationTarget: otherSeason)
        await Task.yield()
        expect(MediaServerCoordinator.shared.calls == count && tmdb.groups.isEmpty &&
               !tmdb.ownerStateForTesting.hasTask,
               "a conflicting canonical episode ID cannot select a season-zero file")
        func episodePage(_ meta: String, _ video: String, _ season: Int?, _ episode: Int?,
                         defaultVideo: String? = nil) -> SourceIndexIdentity.MediaServerTarget? {
            let selected = SourceIndexIdentity.Roles(catalogID: meta, defaultVideoID: defaultVideo,
                                                      currentVideoID: video, kind: .series)
            let page = SourceIndexIdentity.publicationTarget(selected, season: season ?? 0, episode: episode)
            return SourceIndexIdentity.mediaServerTarget(preferring: page, metaID: meta, videoID: video,
                                                         season: season, episode: episode)
        }
        for meta in ["tt0903747", "tmdb:94997", "local:71"] {
            expect(episodePage(meta, meta + ":0:3", nil, nil) == nil &&
                   episodePage(meta, meta + ":0:3", nil, 3) == nil &&
                   episodePage(meta, meta + ":0:3", 0, nil) == nil,
                   "a default season or an episode ID cannot fill absent selected coordinates")
            expect(episodePage(meta, meta + ":1:3", 0, 3) == nil &&
                   episodePage(meta, meta + ":0:4", 0, 3) == nil &&
                   episodePage(meta, meta + ":00:3", 0, 3) == nil &&
                   episodePage(meta, meta + ":0:0", 0, 0) == nil,
                   "wrong or noncanonical episode identifiers remain unavailable")
            let exact = episodePage(meta, meta + ":0:3", 0, 3)
            let imdb = meta.hasPrefix("tt") ? meta : nil
            expect(exact?.lookup(imdb: imdb, season: 0, episode: 3) != nil &&
                   exact?.lookup(imdb: imdb, season: 1, episode: 3) == nil &&
                   exact?.lookup(imdb: imdb, season: nil, episode: nil) == nil,
                   "a proved special cannot be rebound to a different season or a movie")
        }
        let opaqueA = episodePage("local:71", "v8", 1, 8)
        let opaqueB = episodePage("local:71", "v8", 2, 8)
        expect(opaqueA != nil && opaqueB != nil &&
               SourceIndexIdentity.mediaServerMergeAuthorization(published: opaqueA, page: opaqueB) == nil,
               "a reused opaque video ID cannot merge a stale server episode")
        expect(episodePage("tmdb:94997", "tt0903747:0:3", 0, 3, defaultVideo: "tt0903747:1:1")?.token ==
               "tt0903747:0:3" &&
               episodePage("kitsu:123", "tmdb:94997:0:3", 0, 3)?
                .lookup(imdb: nil, season: 0, episode: 3)?.providerID == "tmdb:94997",
               "a selected episode may provide the only external title ID independently of the default video")
        expect(episodePage("tmdb:movie:94997", "tt0903747:0:3", 0, 3) == nil &&
               episodePage("tt0903747:1:3", "tt0903747:0:3", 0, 3) == nil &&
               episodePage("tt0903747", "tmdb:94997:1:3", 0, 3) == nil,
               "an IMDb role cannot override another role's contradictory episode or title kind")
        for (meta, video) in [("tt0903747", " tt0903747:1:3"), ("tt0903747", "tt0903747:0:3\n"),
                              ("tmdb:94997", "\ttmdb:94997:1:3"), (" local:71", "E3"),
                              ("local:71", "local:88:1:3"), ("local:71", "local:88:0:3"),
                              ("local:71", "foreign:0:3"), ("local:71", "other:1:3"),
                              ("local:71", "local:88:01:03")] {
            expect(episodePage(meta, video, 0, 3) == nil,
                   "padded identities and foreign episode pairs cannot be reinterpreted as opaque IDs")
        }
        expect(episodePage("kitsu:123", "kitsu:123:17", 2, 5) != nil &&
               episodePage("local:71", "opaque-value", 1, 3) != nil &&
               episodePage("local:71", "chapter:3", 1, 3) != nil,
               "opaque selections and single absolute numbers have no contradictory season pair")
        for (meta, video) in [("tmdb:94997", "tmdb:777:1:2"), ("tmdb:94997", "tmdb:94997:1:3"),
                              ("tmdb:movie:94997", "tmdb:94997:1:2"), ("tmdb:0", "unknown"),
                              ("kitsu:123", "tmdb:94997:1:3"), ("kitsu:123", "tmdb:movie:94997"),
                              ("kitsu:123", "tmdb:0"), ("kitsu:123", "tmdb:tv:94997:1")] {
            let target = SourceIndexIdentity.mediaServerTarget(preferring: .absent, metaID: meta, videoID: video)
            tmdb.refresh(imdb: nil, season: 1, episode: 2, title: "Example", publicationTarget: target)
            await Task.yield()
            expect(MediaServerCoordinator.shared.calls == count && tmdb.groups.isEmpty &&
                   !tmdb.ownerStateForTesting.hasTask, "bad TMDB title, kind or coordinates cannot degrade to text")
        }

        let cuts = MediaServerSource()
        let original = MediaServerCoordinator.shared.hits[0]
        var cinema = original
        cinema.editionName = "Cinema"
        cinema.editionDigest = String(repeating: "a", count: 64)
        cinema.formatDetails = ["1920×800", "HLG"]
        var longer = original
        longer.editionName = "Extended"
        longer.editionDigest = String(repeating: "b", count: 64)
        longer.editionKey = "jellyfin|movie|two"
        longer.playbackRoute = URL(string: "http://127.0.0.1:18000/jellyfin/another-ticket")!
        let sibling = MediaServerHit(serverId: UUID(), serverName: cinema.serverName,
            fileName: nil, container: nil, resolution: 1080, sizeBytes: nil, streamURL: original.streamURL)
        MediaServerCoordinator.shared.hits = [longer, sibling, cinema]
        MediaServerCoordinator.shared.unavailable = true
        cuts.refresh(imdb: "tt0903747", season: 1, episode: 1, publicationTarget: validMedia)
        for _ in 0..<1_000 where cuts.groups.isEmpty { await Task.yield() }
        let first = cuts.groups.flatMap(\.streams)
        expect(first.count == 3 && Set(first.compactMap(\.url)).count == 3 && Set(cuts.groups.map(\.addon)).count == 2,
               "identical server names and paths still give distinct servers and cuts")
        expect(first[0].mediaServerEditionDigest == cinema.editionDigest &&
               first[1].mediaServerEditionDigest == longer.editionDigest &&
               first[1].mediaServerGrantRevision == MediaServerOwner.current?.revision &&
               first[2].mediaServerEditionDigest == nil,
               "only the selected file carries its exact edition and current grant to the player")
        expect(first[0].name?.contains("Cinema") == true && first[0].description?.contains("HLG") == true &&
               first[1].name?.contains("Extended") == true && first[1].url?.contains("ticket") == false &&
               first[1].mediaServerPlaybackURL == longer.playbackRoute && cuts.needsVersionChoice(first[1]),
               "server labels and exact private routes survive quality ties without granting automatic selection")
        expect(cuts.admits(first[1], for: validMedia, url: longer.playbackRoute) &&
               !cuts.admits(first[1], for: validMedia, url: cinema.playbackRoute) &&
               !cuts.admits(first[1], for: fallback) && cuts.unavailableMessage(for: validMedia) != nil &&
               cuts.unavailableMessage(for: fallback) == nil, "exact target, route and scoped unavailable reason")
        cuts.clearResults()
        cuts.refresh(imdb: "tt0903747", season: 1, episode: 1, publicationTarget: validMedia)
        let restored = cuts.groups[0].streams[1]
        expect(first[1].url == restored.url && !cuts.admits(first[1], for: validMedia) &&
               cuts.admits(restored, for: validMedia), "returning to cached A cannot revive an old tap")
        expect(cuts.originalHit(restored, for: validMedia) == longer &&
               cuts.originalHit(first[1], for: validMedia) == nil &&
               cuts.originalHit(restored, for: fallback) == nil &&
               cuts.originalHit(first[2], for: validMedia) == nil,
               "only the fresh exact row can request download permission for that cut")
        cuts.invalidateCache()
        longer.playbackRoute = URL(string: "http://127.0.0.1:18000/jellyfin/retired")!
        MediaServerCoordinator.shared.hits = [cinema, longer, sibling]
        MediaServerCoordinator.shared.unavailable = false
        cuts.refresh(imdb: "tt0903747", season: 1, episode: 1, publicationTarget: validMedia)
        for _ in 0..<1_000 where cuts.groups.isEmpty { await Task.yield() }
        expect(cuts.groups.flatMap(\.streams).compactMap(\.url) == first.compactMap(\.url) &&
               !cuts.admits(cuts.groups[0].streams[1], for: validMedia) && !cuts.admits(restored, for: validMedia) &&
               cuts.unavailableMessage(for: validMedia) == nil,
               "identities outlive response shuffle and route replacement, grants and notices do not")
        let current = cuts.groups[0].streams[0]
        MediaServerOwner.current?.expired(original.serverId)
        expect(!cuts.admits(current, for: validMedia) && cuts.groups.count == 1,
               "a revoked server withdraws its exact playable rows")
        MediaServerOwner.rejected.remove(original.serverId)
        MediaServerCoordinator.shared.hits = [original]

        MediaServerCoordinator.shared.hold = true
        let nextMedia = SourceIndexIdentity.mediaServerTarget(
            page: target("tt0903747", season: 1, episode: 2)
        )!
        source.refresh(imdb: "tt0903747", season: 1, episode: 2,
                       title: "Test", publicationTarget: nextMedia)
        source.refresh(imdb: nil, title: "Test", publicationTarget: nil)
        MediaServerCoordinator.shared.release()
        for _ in 0..<1_000 {
            await Task.yield()
        }
        expect(source.publishedTarget == nil && source.groups.isEmpty,
               "a mismatched replacement clears delayed media-server publication")

        let revisitSource = MediaServerSource()
        let cachedTarget = nextMedia
        let uncachedTarget = SourceIndexIdentity.mediaServerTarget(
            page: target("tt0903747", season: 1, episode: 3)
        )!
        let cachedHit = MediaServerHit(
            serverId: UUID(), serverName: "Cached Server", fileName: "cached.mkv",
            container: "mkv", resolution: 1080, sizeBytes: 1_024,
            streamURL: URL(string: "https://server.example/cached.mkv")!
        )
        let deniedHit = MediaServerHit(
            serverId: UUID(), serverName: "Denied Server", fileName: "denied.mkv",
            container: "mkv", resolution: 720, sizeBytes: 512,
            streamURL: URL(string: "https://server.example/denied.mkv")!
        )
        let lateHit = MediaServerHit(
            serverId: UUID(), serverName: "Late Server", fileName: "late.mkv",
            container: "mkv", resolution: 720, sizeBytes: 512,
            streamURL: URL(string: "https://server.example/late.mkv")!
        )
        let freshHit = MediaServerHit(
            serverId: UUID(), serverName: "Fresh Server", fileName: "fresh.mkv",
            container: "mkv", resolution: 2160, sizeBytes: 2_048,
            streamURL: URL(string: "https://server.example/fresh.mkv")!
        )
        MediaServerCoordinator.shared.beginScripted()
        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 2,
                              title: "Test", publicationTarget: cachedTarget)
        for _ in 0..<1_000 where MediaServerCoordinator.shared.scriptedRequestIDs().count < 1 {
            await Task.yield()
        }
        let cachedBRequest = MediaServerCoordinator.shared.scriptedRequestIDs()[0]
        MediaServerCoordinator.shared.releaseScripted(cachedBRequest, hits: [cachedHit, deniedHit])
        for _ in 0..<1_000 where revisitSource.groups.isEmpty {
            await Task.yield()
        }
        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 2,
                              title: "Test", publicationTarget: cachedTarget)
        await Task.yield()
        expect(MediaServerCoordinator.shared.scriptedRequestIDs().count == 1,
               "repeated media-server cache hits do not duplicate transport")
        let beforeExpiry = revisitSource.epoch
        MediaServerOwner.current?.expired(deniedHit.serverId)
        expect(revisitSource.groups.map(\.addon) == [cachedHit.serverName] &&
               revisitSource.epoch > beforeExpiry && revisitSource.publishedTarget == cachedTarget,
               "an individual denial immediately withdraws that source and preserves its authorised sibling")

        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 3,
                              title: "Test", publicationTarget: uncachedTarget)
        for _ in 0..<1_000 where MediaServerCoordinator.shared.scriptedRequestIDs().count < 2 {
            await Task.yield()
        }
        let oldARequest = MediaServerCoordinator.shared.scriptedRequestIDs()[1]
        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 2,
                              title: "Test", publicationTarget: cachedTarget)
        for _ in 0..<1_000 where MediaServerCoordinator.shared.scriptedCancellationCount() < 1 {
            await Task.yield()
        }
        let ownerAfterCachedReplacement = revisitSource.ownerStateForTesting
        expect(ownerAfterCachedReplacement.inFlightKey == nil
               && !ownerAfterCachedReplacement.hasTask
               && revisitSource.groups.map(\.addon) == [cachedHit.serverName],
               "cached media-server replacement cancels A and clears its owner state before publishing B")

        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 3,
                              title: "Test", publicationTarget: uncachedTarget)
        for _ in 0..<1_000 where MediaServerCoordinator.shared.scriptedRequestIDs().count < 3 {
            await Task.yield()
        }
        let freshARequest = MediaServerCoordinator.shared.scriptedRequestIDs()[2]
        let ownerOnFreshA = revisitSource.ownerStateForTesting
        expect(freshARequest != oldARequest
               && ownerOnFreshA.inFlightKey != nil
               && ownerOnFreshA.hasTask,
               "revisiting A after a cached B starts exactly one fresh media-server request")
        MediaServerCoordinator.shared.releaseScripted(oldARequest, hits: [lateHit])
        for _ in 0..<100 { await Task.yield() }
        expect(revisitSource.groups.isEmpty,
               "late canceled media-server A cannot publish after A is revisited")
        MediaServerCoordinator.shared.releaseScripted(freshARequest, hits: [freshHit, deniedHit])
        for _ in 0..<1_000 where revisitSource.groups.isEmpty {
            await Task.yield()
        }
        expect(revisitSource.groups.map(\.addon) == [freshHit.serverName],
               "fresh revisited media-server A publishes only after its own completion and skips a rejected server")
        MediaServerOwner.current = MediaServerOwner()
        expect(revisitSource.publishedTarget == nil,
               "old profile loses typed publication immediately before a refresh")
        revisitSource.refresh(imdb: "tt0903747", season: 1, episode: 3,
                              title: "Test", publicationTarget: uncachedTarget)
        for _ in 0..<1_000 where MediaServerCoordinator.shared.scriptedRequestIDs().count < 4 {
            await Task.yield()
        }
        expect(revisitSource.groups.isEmpty && MediaServerCoordinator.shared.scriptedRequestIDs().count == 4,
               "owner rotation misses the previous profile's cached result")
        MediaServerOwner.current = nil
        MediaServerCoordinator.shared.releaseScripted(MediaServerCoordinator.shared.scriptedRequestIDs()[3], hits: [freshHit])
        for _ in 0..<1_000 where revisitSource.ownerStateForTesting.hasTask { await Task.yield() }
        expect(revisitSource.groups.isEmpty && revisitSource.publishedTarget == nil,
               "unsettled owner drops the result before group publication")
        print("ALL PASS")
    }
}
