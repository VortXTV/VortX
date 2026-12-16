import Foundation

@MainActor enum RemoteConfig {
    static var snapshot = Flags()
    struct Flags {
        var available = true
        func isFeatureOn(_ name: String, default fallback: Bool) -> Bool { available && name == "serverSelection" }
    }
}

enum PlaybackMutationTarget: Equatable, Sendable {
    struct Credential: Equatable { let namespace: String }
    struct Binding: Equatable { let profileID: UUID; let credential: Credential }
    case native(Binding?)
}

struct MediaServerOwner: Equatable, Sendable {
    let revision: UUID
    let target: PlaybackMutationTarget
    @MainActor static var current: Self?
    @MainActor func allows(_ id: UUID) -> Bool { self == Self.current }
}

struct CoreStream: Equatable, Sendable {
    let vortxProvider: String?
    let mediaServerGrantRevision: UUID?
    let mediaServerSelectionID: UUID?
    let mediaServerEditionDigest: String?
    let mediaServerPlaybackURL: URL?
    var mediaServerLinkedFile: Bool? = true
    var mediaServerResumeID: UUID?
}

struct PlaybackMeta {
    let type = "movie", libraryId = "movie", videoId = "movie"
    let season: Int? = nil, episode: Int? = nil
    var usesSeriesLifecycle: Bool { false }
}

enum PlexMultipartGrant {
    @MainActor static func admits(_ route: URL, server: UUID, digest: String?) -> Bool {
        CommunityStreamGateway.shared.isCurrentJellyfinRoute(route)
    }
}

struct CommunityStreamGateway {
    static let shared = Self()
    func isCurrentJellyfinRoute(_ url: URL) -> Bool { url.path != "/revoked" }
}

enum VortxJSON: Equatable, Sendable {
    case null, unsigned(UInt64), object([String: VortxJSON])
    var projectedUInt64: UInt64? { if case .unsigned(let number) = self { return number }; return nil }
    subscript(key: String) -> VortxJSON? { if case .object(let fields) = self { return fields[key] }; return nil }
}
enum VortxNativeCoreFacade {
    struct EditionProgress: Sendable {
        let id: String
        let acknowledged: @Sendable (VortxJSON?, VortxJSON?) -> Void
    }
}
enum VortxNativeSession {
    struct ServerEdition: Sendable {
        let digest: String
        let offset, duration, updated: UInt64
    }
}

@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var queries = 0
    var hold = false
    var suspended: CheckedContinuation<Void, Never>?
    var answer: Double? = 20.125
    func nativeResumeSeconds(for meta: PlaybackMeta, target: PlaybackMutationTarget,
                             edition: VortxNativeSession.ServerEdition) async -> Double? {
        queries += 1
        precondition(edition.digest.count == 64 && edition.duration == 100000 && edition.updated == 9 && edition.offset == 20125)
        if hold { await withCheckedContinuation { suspended = $0 } }
        return answer
    }
}

@main struct ServerEditionPlaybackTests {
    @MainActor static func main() async {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        func open() -> ServerEditionPlayback {
            ServerEditionPlayback(history: ServerEditionHistory(directory: directory))
        }
        let meta = PlaybackMeta()
        let profile = PlaybackMutationTarget.Binding(profileID: UUID(), credential: .init(namespace: "example"))
        let owner = MediaServerOwner(revision: UUID(), target: .native(profile))
        MediaServerOwner.current = owner
        let server = UUID().uuidString
        func file(_ cut: String, revision: UUID) -> CoreStream {
            .init(vortxProvider: server, mediaServerGrantRevision: revision, mediaServerSelectionID: UUID(),
                mediaServerEditionDigest: String(repeating: cut, count: 64),
                mediaServerPlaybackURL: URL(string: "https://example.invalid/" + cut))
        }
        let cinema = file("a", revision: owner.revision)
        let original = open()
        precondition(!original.enabled(owner))
        precondition(original.setEnabled(true, for: owner))
        let old = original.launch(cinema, meta: meta)
        let playing = original.launch(cinema, meta: meta)
        func tick(_ stream: CoreStream, route: URL?) -> VortxNativeCoreFacade.EditionProgress? {
            original.progress(stream, route: route, meta: meta, target: owner.target, position: 20.125, duration: 100)
        }
        precondition(tick(old, route: old.mediaServerPlaybackURL) == nil)
        precondition(tick(playing, route: URL(string: "https://example.invalid/b")) == nil)
        let ack = tick(playing, route: playing.mediaServerPlaybackURL)!
        precondition(ack.id == "movie")
        let point: VortxJSON = .object(["offsetMs": .unsigned(20125), "durationMs": .unsigned(100000), "updatedAt": .unsigned(9)])
        ack.acknowledged(.null, point)
        for _ in 0..<100 {
            if original.automatic(cinema, candidates: [cinema], meta: meta, explicit: false, needsChoice: true) != nil { break }
            await Task.yield()
        }
        let next = open()
        let newOwner = MediaServerOwner(revision: UUID(), target: .native(profile))
        MediaServerOwner.current = newOwner
        let fresh = file("a", revision: newOwner.revision), alternate = file("b", revision: newOwner.revision)
        precondition(next.switching(from: fresh, to: alternate, route: alternate.mediaServerPlaybackURL!,
                                    target: newOwner.target, explicit: true) == .restart)
        precondition(next.switching(from: fresh, to: alternate, route: alternate.mediaServerPlaybackURL!,
                                    target: newOwner.target, explicit: false) == .refuse)
        precondition(next.switching(from: fresh, to: fresh, route: alternate.mediaServerPlaybackURL!,
                                    target: newOwner.target, explicit: true) == .refuse)
        let external = CoreStream(vortxProvider: nil, mediaServerGrantRevision: nil,
            mediaServerSelectionID: nil, mediaServerEditionDigest: nil, mediaServerPlaybackURL: nil)
        let externalRoute = URL(string: "https://example.invalid/external")!
        precondition(next.switching(from: fresh, to: external, route: externalRoute,
                                    target: newOwner.target, explicit: true) == .restart)
        precondition(next.switching(from: fresh, to: external, route: externalRoute,
                                    target: newOwner.target, explicit: false) == .refuse)
        precondition(next.switching(from: external, to: external, route: externalRoute,
                                    target: newOwner.target, explicit: false) == .carry)
        let automatic = next.automatic(alternate, candidates: [alternate, fresh], meta: meta, explicit: false, needsChoice: true)!
        precondition(automatic.stream == fresh && automatic.isCurrent())
        precondition(next.automatic(alternate, candidates: [alternate], meta: meta, explicit: false, needsChoice: false) == nil)
        precondition(next.automatic(alternate, candidates: [alternate, fresh], meta: meta, explicit: true, needsChoice: true)?.stream == alternate)
        precondition(!ServerEditionPlayback.permitsInitialOffset(for: alternate, explicitLink: false))
        precondition(ServerEditionPlayback.permitsInitialOffset(for: alternate, explicitLink: true))
        precondition(ServerEditionPlayback.permitsInitialOffset(for: external, explicitLink: false))
        let admission = next.launchAdmission(fresh, meta: meta)
        precondition(admission())
        let denied = await next.offset(alternate, meta: meta)
        let stale = await next.offset(playing, meta: meta)
        precondition(denied == 0 && stale == 0 && CoreBridge.shared.queries == 0)
        let offset = await next.offset(fresh, meta: meta)
        precondition(offset == 20.125 && CoreBridge.shared.queries == 1)
        CoreBridge.shared.answer = nil
        let unavailable = await next.offset(fresh, meta: meta)
        precondition(unavailable == nil && admission() && automatic.isCurrent())
        CoreBridge.shared.answer = 0
        let cleared = await next.offset(fresh, meta: meta)
        precondition(cleared == 0)
        CoreBridge.shared.answer = 20.125
        func delayed(_ revoke: (Task<Double?, Never>) -> Void) async -> Double? {
            let bridge = CoreBridge.shared
            bridge.hold = true
            let lookup = Task<Double?, Never> { await next.offset(fresh, meta: meta) }
            while bridge.suspended == nil { await Task.yield() }
            revoke(lookup)
            bridge.hold = false
            bridge.suspended?.resume()
            bridge.suspended = nil
            return await lookup.value
        }
        let cancelled = await delayed { $0.cancel() }
        precondition(cancelled == nil, "Cancellation must not become a zero-second launch")
        let retry = await next.offset(fresh, meta: meta)
        precondition(retry == 20.125)
        let retired = await delayed { _ in MediaServerOwner.current = nil }
        precondition(retired == nil, "A revoked playback owner cannot start over")
        MediaServerOwner.current = newOwner
        RemoteConfig.snapshot.available = false
        let count = CoreBridge.shared.queries
        let disabled = await next.offset(fresh, meta: meta)
        precondition(disabled == 0 && CoreBridge.shared.queries == count)
        RemoteConfig.snapshot.available = true
        let revoked = await delayed { _ in precondition(next.setEnabled(false, for: newOwner)) }
        precondition(revoked == nil && !admission())
        precondition(!open().enabled(newOwner) && !admission() && !automatic.isCurrent())
        precondition(next.setEnabled(true, for: newOwner) && !admission() && !automatic.isCurrent())
        print("PASS exact cut, refreshed route, duplicate tap, failed reply, confirmed zero, retry, cancellation and delayed revocation")
    }
}
