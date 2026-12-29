import Foundation
import CoreMedia

// Supply routing state to the production AVPlayer eligibility methods.
struct CoreStream { var dv = false }
enum StreamRanking {
    static func signature(_ stream: CoreStream) -> Bool { stream.dv }
    static func isDolbyVision(_ hint: Bool) -> Bool { hint }
}
@MainActor enum VortXRemuxHLSServer { static var deliveryEnabled = true }
@MainActor enum VortXExternalEngine {
    enum Plan { case onDevice, external }
    static let shared = TypeBox()
    final class TypeBox { var mountPlan = Plan.onDevice }
}
@MainActor enum PlayerEngineRouter {
    static var enabled = true
    static var dvEnabled = true
    static func shouldDVRemux(url: URL) -> Bool { dvEnabled }
    static func shouldPlainRemux(url: URL) -> Bool { enabled && url.pathExtension.lowercased() == "mkv" }
}
enum PreparedTransportPolicy {
    static let remoteConfigKey = "bingeFinalTransport"
    static let bakedDefault = true
}
@MainActor struct RemoteConfig {
    static var snapshot = RemoteConfig()
    var enabled = true
    func isFeatureOn(_ key: String, default fallback: Bool) -> Bool {
        precondition(key == PreparedTransportPolicy.remoteConfigKey)
        return enabled
    }
}
@MainActor enum DirectMovieOutput { static var airPlayActive = false }
@MainActor final class Controller {
    struct Player {
        var isExternalPlaybackActive = false
        var seeks: [(Bool) -> Void] = []
        mutating func seek(to: CMTime, completion: @escaping (Bool) -> Void) { seeks.append(completion) }
    }
    struct Clock {
        func beginSeek(generation: UInt64, requestID: UInt64) {}
        func finishSeek(generation: UInt64, requestID: UInt64) {}
    }
    let nativeStartupClock = Clock()
    let activeLoadToken: Int? = 7
    var seekDestination = AVPlayerRecoverySettlementPolicy.SeekDestination()
    var itemGeneration: UInt64 = 1, playbackMountIdentity: UInt64 = 1, seekRequestGeneration: UInt64 = 0
    var pendingSeek: Double?, pendingPlaybackIntent: AVPlayerRecoverySettlementPolicy.SeekDestination?
    var playbackPositionSeconds = 0.0, resumedAt: Double?
    var player = Player()
    struct Picture { var isActive = false; var isTransitioning = false; var isPictureInPictureActive = false }
    var pipState = Picture()
    var pipController: Picture?
    struct AVURLAsset { let url: URL }
    final class AVPlayerItem { var asset: Any? }
    struct Receipt {
        let movie, transport: URL
        func ownsDirectMovie(source: URL, transport: URL) -> Bool {
            source == movie && transport == self.transport
        }
    }
    struct Latch { var hasEmitted = false }
    let item = AVPlayerItem()
    var terminalLatch = Latch()
    var didStart = false, fatalErrorEmitted = false, isRemuxMounted = false
    var lastLoadURL: URL?, lastLoadHeaders: [String: String]?, lastLoadLive = false
    var nativeMediaAdmission: (() -> Bool)?
    var mountedNextVideo: Receipt?
    var remounts: [URL] = []
    func owns(_ candidate: AVPlayerItem, loadToken: PlayerLoadToken) -> Bool {
        candidate === item && loadToken == 7
    }
    func loadFile(_ original: URL, headers: [String: String]?, live: Bool, audioSidecar: URL?,
                  reusing token: PlayerLoadToken) -> PlayerLoadToken {
        precondition(token == 7 && headers == nil && !live && audioSidecar == nil)
        remounts.append(original)
        resumedAt = pendingRequestedSourcePositionSeconds ?? playbackPositionSeconds
        mountedNextVideo = nil
        return token
    }
    func route(_ token: Int = 7, stale: Bool = false) {
        reconcileMovieOutput(stale ? AVPlayerItem() : item, loadToken: token)
    }
    func startSeek(_ seconds: Double) {
        seekRequestGeneration += 1
        seekDestination.clear()
        seekBeforeStart(playerSeconds: seconds, item: item, loadToken: 7)
    }
    /* ROUTING */
}

typealias PlayerLoadToken = Int
enum DiagnosticsLog { static func log(_ channel: String, _ text: String) {} }
class TestPlayer { var activeLoadToken = 7 }
final class AVPlayerEngineController: TestPlayer {}
final class AetherEngineController: TestPlayer {}
final class MPVMetalViewController: TestPlayer {}
final class RetryHost {
    struct Coordinator { var player: TestPlayer? }
    var coordinator = Coordinator()
    var isAetherEngineActive: Bool { coordinator.player is AetherEngineController }
    var finalTransportFallback = PreparedTransportFallback<PlayerLoadToken>()
    var hasStartedPlaying = false
    var retries = 0

    func retryLoad(resetAutoRetries: Bool) {
        precondition(!resetAutoRetries)
        retries += 1
    }

    /* RETRY */

    func run(terminalEventFirst: Bool, mounted: TestPlayer) {
        finalTransportFallback.arm(owner: 7)
        precondition(!retryBufferedInputIfNeeded(owner: 7))
        coordinator.player = TestPlayer()
        precondition(!retryBufferedInputIfNeeded(owner: 7))
        coordinator.player = mounted
        precondition(!retryBufferedInputIfNeeded(owner: nil))
        precondition(!retryBufferedInputIfNeeded(owner: 6))
        func terminalEvent() {
            if finalTransportFallback.takeFallback(failedOwner: 7, hasStartedPlaying: hasStartedPlaying) {
                retryLoad(resetAutoRetries: false)
            }
        }
        if terminalEventFirst { terminalEvent() }
        precondition(retryBufferedInputIfNeeded(owner: 7) != terminalEventFirst)
        terminalEvent()
        precondition(retries == 1)
        finalTransportFallback.arm(owner: 7)
        hasStartedPlaying = true
        precondition(!retryBufferedInputIfNeeded(owner: 7))
        precondition(retries == 1)
    }
}

@main enum NextVideoRemuxTests {
    @MainActor static func main() async {
        for player in [AVPlayerEngineController(), AetherEngineController(), MPVMetalViewController()] as [TestPlayer] {
            RetryHost().run(terminalEventFirst: true, mounted: player)
            RetryHost().run(terminalEventFirst: false, mounted: player)
        }
        let av = Controller()
        let source = URL(string: "https://addon.example/s02e04.mkv")!
        let ordinary = CoreStream()
        precondition(av.acceptsBufferedVideo(source, stream: ordinary))
        let dv = CoreStream(dv: true)
        precondition(av.acceptsBufferedVideo(source, stream: dv))
        precondition(av.acceptsBufferedVideo(URL(string: "https://addon.example/episode.MKV?edition=2")!, stream: dv))
        precondition(!av.acceptsBufferedVideo(source.deletingPathExtension(), stream: dv))
        precondition(!av.acceptsBufferedVideo(URL(string: "http://addon.example/video.mkv")!, stream: dv))
        PlayerEngineRouter.dvEnabled = false
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        precondition(av.acceptsBufferedVideo(source, stream: ordinary))
        PlayerEngineRouter.dvEnabled = true
        RemoteConfig.snapshot.enabled = false
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        RemoteConfig.snapshot.enabled = true
        DirectMovieOutput.airPlayActive = true
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        DirectMovieOutput.airPlayActive = false
        let movie = source.deletingPathExtension().appendingPathExtension("MP4")
        precondition(av.acceptsBufferedVideo(movie, stream: ordinary), "plain MP4 must reach the six-minute opening")
        precondition(!av.acceptsBufferedVideo(movie, stream: dv))
        for other in ["m3u8", "mpd", "m4v", "mov", "mp3", "jpg", "webm"] {
            precondition(!av.acceptsBufferedVideo(source.deletingPathExtension().appendingPathExtension(other), stream: dv))
            precondition(!av.acceptsBufferedVideo(source.deletingPathExtension().appendingPathExtension(other), stream: ordinary))
        }
        VortXRemuxHLSServer.deliveryEnabled = false
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        precondition(!av.acceptsBufferedVideo(source, stream: ordinary))
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        VortXRemuxHLSServer.deliveryEnabled = true
        PlayerEngineRouter.enabled = false
        precondition(!av.acceptsBufferedVideo(source, stream: ordinary))
        PlayerEngineRouter.enabled = true
        VortXExternalEngine.shared.mountPlan = .external
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        precondition(!av.acceptsBufferedVideo(source, stream: ordinary))
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        VortXExternalEngine.shared.mountPlan = .onDevice
        av.player.isExternalPlaybackActive = true
        precondition(!av.acceptsBufferedVideo(source, stream: dv))
        precondition(!av.acceptsBufferedVideo(source, stream: ordinary))
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        av.player.isExternalPlaybackActive = false
        precondition(av.acceptsBufferedVideo(source, stream: ordinary))
        av.pipState.isActive = true
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        av.pipState = .init(isTransitioning: true)
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        av.pipState = .init()
        av.pipController = .init(isPictureInPictureActive: true)
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary))
        av.pipController = nil
        let local = URL(string: "http://127.0.0.1:1234/buffered/movie")!
        av.lastLoadURL = movie
        av.item.asset = Controller.AVURLAsset(url: local)
        av.mountedNextVideo = .init(movie: movie, transport: local)
        av.route()
        DirectMovieOutput.airPlayActive = true
        precondition(!av.acceptsBufferedVideo(movie, stream: ordinary), "AirPlay needs the remote movie URL")
        av.route()
        av.didStart = true
        av.route(6)
        av.route(stale: true)
        av.nativeMediaAdmission = { false }
        av.route()
        av.nativeMediaAdmission = nil
        av.lastLoadURL = source
        av.route()
        av.lastLoadURL = movie
        av.item.asset = Controller.AVURLAsset(url: source)
        av.route()
        av.item.asset = Controller.AVURLAsset(url: local)
        av.terminalLatch.hasEmitted = true
        av.route()
        av.terminalLatch.hasEmitted = false
        av.fatalErrorEmitted = true
        av.route()
        av.fatalErrorEmitted = false
        av.isRemuxMounted = true
        av.route()
        av.isRemuxMounted = false
        DirectMovieOutput.airPlayActive = false
        av.route()
        precondition(av.remounts.isEmpty)
        av.startSeek(153)
        precondition(av.playbackPositionSeconds == 0)
        DirectMovieOutput.airPlayActive = true
        av.route()
        av.route()
        precondition(av.remounts == [movie], "one same-token handoff solely to the admitted remote movie")
        precondition(av.resumedAt == 153, "AirPlay while loading lost the pending resume seek")
        av.mountedNextVideo = .init(movie: movie, transport: local)
        av.startSeek(247)
        av.player.seeks[0](true)
        await Task.yield()
        precondition(av.pendingRequestedSourcePositionSeconds == 247, "stale landing erased a newer seek")
        av.player.seeks[1](true)
        for _ in 0..<10 where av.pendingRequestedSourcePositionSeconds != nil { await Task.yield() }
        precondition(av.pendingRequestedSourcePositionSeconds == nil, "a settled seek cannot override playback")
        av.playbackPositionSeconds = 260
        av.route()
        precondition(av.resumedAt == 260, "AirPlay must use the clock after the seek lands")
        av.startSeek(12)
        precondition(av.pendingRequestedSourcePositionSeconds == nil, "other direct assets stay unchanged")
        av.mountedNextVideo = .init(movie: movie, transport: local)
        av.isRemuxMounted = true
        av.startSeek(3)
        precondition(av.pendingRequestedSourcePositionSeconds == nil, "preroll is not a source-time seek")
        DirectMovieOutput.airPlayActive = false
        precondition(!av.acceptsBufferedVideo(URL(string: "http://addon.example/movie.mp4")!, stream: ordinary))
        precondition(av.acceptsBufferedVideo(movie, stream: ordinary))
        print("AVPlayer next video route passed")
    }
}
