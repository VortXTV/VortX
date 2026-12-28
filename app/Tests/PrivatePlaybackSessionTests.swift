import SwiftUI

// Inert host state for the real offer and source lifetime. No session data is read or saved.
@MainActor struct PlaybackMutationTarget {
    let generation: Int
    static func capture(core: CoreBridge) -> Self { Self(generation: core.generation) }
    func stillOwnsCurrentContext(core: CoreBridge) -> Bool { generation == core.generation }
}
@MainActor final class CoreBridge {
    static let shared = CoreBridge()
    var generation = 1
}
@MainActor final class ProfileStore {
    static let shared = ProfileStore()
    @Published var activeID: UUID? = UUID()
    struct User { var isKids = false }
    var active: User? = .init()
    var needsPicker = false
    struct Picker { var pinChallenge: UUID? }
    var challenge: UUID?
    func pickerPresentation() -> Picker { .init(pinChallenge: challenge) }
}
@MainActor final class WatchPartyLobby {
    static let shared = WatchPartyLobby()
    @Published var connected = false
}
@MainActor final class FullscreenPlaybackGate {
    static let shared = FullscreenPlaybackGate()
    var playerActive = false
}
#if os(iOS)
@MainActor final class GoogleCastManager {
    static let shared = GoogleCastManager()
    struct State { var owned = false, connecting = false, suspended = false }
    var state = State()
}
#endif

enum StreamRanking { static func signature(_ stream: CoreStream) -> String { "1080p" } }

struct CoreStream {
    var url: String? = "https://video.example/movie.mp4"
    var isTorrent = false, isUsenet = false, isYouTubeTrailer = false, isCommunityJavaScriptProvider = false
    var infoHash: String?, externalUrl: String?, mediaServerPlaybackURL: URL?, mediaServerSelectionID: UUID?
    var installedServiceID: UUID?, vortxProvider: String?, communityPlaybackGrant: Int?, indexerEvidence: Int?
    var archive: Int?, requestHeaders: [String: String]?
    var mediaServerResumeID: UUID?, mediaServerEditionDigest: String?, mediaServerGrantRevision: UUID?, mediaServerLinkedFile: Bool?
}

@main private enum PrivatePlaybackSessionTests {
    @MainActor private final class Owner {
        var generation = 1
        var inRoom = false
    }

    @MainActor static func main() async {
        let users = ProfileStore.shared
        let handoff = SourcePlayerChoicePolicy.Handoff()
        handoff.appear()
        var launches = 0
        func request(_ stream: CoreStream = .init()) -> PrivatePlaybackOffer {
            PrivatePlaybackOffer(stream: stream, url: URL(string: stream.url!)!,
                                 sourceCurrent: handoff.activate({ true })) { _ in
                launches += 1
                return true
            }
        }
        users.active?.isKids = true
        precondition(!request().available)
        users.active?.isKids = false
        users.needsPicker = true
        precondition(!request().available)
        users.needsPicker = false
        users.challenge = UUID()
        precondition(!request().available)
        users.challenge = nil
        WatchPartyLobby.shared.connected = true
        precondition(!request().available)
        WatchPartyLobby.shared.connected = false
        let covered = request()
        FullscreenPlaybackGate.shared.playerActive = true
        precondition(!covered.start())
        FullscreenPlaybackGate.shared.playerActive = false
        precondition(!covered.start())
        let replaced = request()
        handoff.retire()
        precondition(!replaced.start())
        let original = request()
        CoreBridge.shared.generation += 1
        precondition(!original.start())
        precondition(!request(.init(isTorrent: true)).start() && launches == 0)
        let accepted = request()
        precondition(accepted.start() && !accepted.start() && launches == 1)
        CoreBridge.shared.generation += 1
        precondition(accepted.session?.isCurrent == false)
        print("PASS profile, PIN, room, competing player, retired source, blocked acquisition and one launch")
        let owner = Owner()
        let source = CoreStream()
        let url = URL(string: source.url!)!
        var starts = 0
        func offer(_ stream: CoreStream = CoreStream()) -> PrivatePlaybackSession? {
            let generation = owner.generation
            return PrivatePlaybackSession(stream: stream, url: url, current: {
                owner.generation == generation && !owner.inRoom
            })
        }
        func play(_ candidate: PrivatePlaybackSession?, route: Bool = true) {
            guard let candidate, candidate.claim(routeCurrent: route) else { return }
            starts += 1
        }
        for unsupported in [CoreStream(url: nil), CoreStream(url: "https://video.example/sibling.mp4"),
                            CoreStream(isTorrent: true), CoreStream(isUsenet: true),
                            CoreStream(isYouTubeTrailer: true), CoreStream(isCommunityJavaScriptProvider: true),
                            CoreStream(infoHash: "file"), CoreStream(mediaServerPlaybackURL: url),
                            CoreStream(mediaServerSelectionID: UUID()), CoreStream(installedServiceID: UUID()),
                            CoreStream(vortxProvider: "fixture"), CoreStream(communityPlaybackGrant: 1),
                            CoreStream(indexerEvidence: 1), CoreStream(archive: 1),
                            CoreStream(mediaServerResumeID: UUID()), CoreStream(mediaServerEditionDigest: "fixture"),
                            CoreStream(mediaServerGrantRevision: UUID()), CoreStream(mediaServerLinkedFile: true)] {
            play(offer(unsupported))
        }
        for raw in ["file:///local.mp4", "http://localhost/movie", "https://user@video.example/file",
                    "https://192.168.0.1/movie", "https://127.0.0.1/movie"] {
            play(PrivatePlaybackSession(stream: .init(url: raw), url: URL(string: raw)!, current: { true }))
        }
        let stale = offer()
        owner.generation += 1
        play(stale)
        let joined = offer()
        owner.inRoom = true
        play(joined)
        owner.inRoom = false
        play(joined)
        let differentTitle = offer()
        play(differentTitle, route: false)
        play(differentTitle)
        let cancelled = offer()
        cancelled?.end()
        play(cancelled)
        guard starts == 0 else { print("FAIL unsupported or cancelled launches", starts); exit(1) }
        let cancelledTask = offer()!
        let admission = Task { @MainActor in cancelledTask.claim(routeCurrent: true) }
        admission.cancel()
        let admitted = await admission.value
        precondition(!admitted && !cancelledTask.claim(routeCurrent: true))
        let headers = ["Referer": "https://video.example/"]
        let selected = offer(CoreStream(requestHeaders: headers))
        precondition(selected?.headers == headers && selected?.url == url && selected?.sourceHint == "1080p")
        let session = offer(source)!
        play(session)
        play(session)
        precondition(starts == 1 && session.isCurrent)
        owner.generation += 1
        precondition(!session.isCurrent)
        owner.generation -= 1
        precondition(!session.isCurrent)
        let next = offer()!
        play(next)
        precondition(next.isCurrent && starts == 2)
        next.end()
        precondition(!next.isCurrent)
        print("PASS source admission, one claim, cancellation, changed source, joined room, viewer change and fresh presentation")
    }
}
