// test-tv-picture-in-picture.sh inserts the production methods at the two markers below.
import Foundation
#if os(tvOS)
import AVKit
#else
private class AVAsset {}
private final class AVURLAsset: AVAsset {
    let url: URL
    init(url: URL) { self.url = url }
}
private final class AVPlayerItem {
    var asset: AVAsset = AVURLAsset(url: URL(string: "https://example.invalid/play.m3u8")!)
}
private final class AVPlayer { var currentItem: AVPlayerItem? }
private final class AVPlayerLayer { var player: AVPlayer?; var isReadyForDisplay = true }
private final class AVPictureInPictureController {
    let playerLayer: AVPlayerLayer
    init(playerLayer: AVPlayerLayer) { self.playerLayer = playerLayer }
}
#endif

private struct PlayerLoadToken: Equatable { let id = UUID() }
@MainActor private protocol PlayerEngine: AnyObject { var activeLoadToken: PlayerLoadToken? { get } }
@MainActor private class TestPlayer: PlayerEngine { var activeLoadToken: PlayerLoadToken? = PlayerLoadToken() }
@MainActor private final class Control {
    var state = AVPlayerPictureInPictureState()
    var starts = 0, stops = 0
    init() { state.attach(supported: true, possible: true, active: false) }
    func startPictureInPicture() -> Bool {
        guard state.requestStart() != nil else { return false }
        starts += 1
        return true
    }
    func stopPictureInPicture() -> Bool {
        guard state.requestStop() != nil else { return false }
        stops += 1
        return true
    }
    func invalidate() { state.invalidate() }
}
@MainActor private final class AetherEngineController: TestPlayer {
    let pictureInPicture = Control()
    func reconcileTVPictureInPicture() {
        if !pictureInPicture.state.isSupported {
            pictureInPicture.state.attach(supported: true, possible: true, active: false)
        }
    }
}
@MainActor private final class AVPlayerEngineController: TestPlayer {
    struct Receipt {
        let source, local: URL
        func ownsDirectMovie(source: URL?, transport: URL) -> Bool {
            source == self.source && transport == local
        }
    }
    var mountedNextVideo: Receipt?
    struct Latch { var hasEmitted = false }
    let player = AVPlayer(), control = Control()
    var item: AVPlayerItem?
    var playerLayer: AVPlayerLayer?
    var pipController: AVPictureInPictureController?
    var pipState: AVPlayerPictureInPictureState { control.state }
    var isReady = true, fatalErrorEmitted = false
    var terminalLatch = Latch()
    var nativeMediaAdmission: (@Sendable () -> Bool)?
    var lastLoadURL = URL(string: "https://example.invalid/play.m3u8")
    var isRemuxMounted = false
    var currentItemGeneration: UInt64 = 1
    func installPictureInPictureController(on layer: AVPlayerLayer) {
        pipController = AVPictureInPictureController(playerLayer: layer)
        control.state.attach(supported: true, possible: true, active: false)
    }
    func resetPictureInPictureController(for event: AVPlayerPictureInPictureOwnershipEvent) {
        if event.invalidatesController { pipController = nil; control.invalidate() }
    }
    func startPictureInPicture() -> Bool { control.startPictureInPicture() }
    func stopPictureInPicture() -> Bool { control.stopPictureInPicture() }
    // Direct controller methods
}

@MainActor private final class ProfileStore {
    static let shared = ProfileStore()
    var needsPicker = false
    var pinChallenge: Int?
    func pickerPresentation() -> ProfileStore { self }
}

@MainActor private final class Panel {
    struct RecentPlayback {
        enum Event { case load }
        static let shared = RecentPlayback()
        func record(_ event: Event, screen: UUID) {}
    }
    let progressUploadHoldToken = UUID()
    struct OptionRow {
        let accessibilityID: String
        let label: String
        let action: () -> Void
    }
    struct Viewer: Equatable {
        var current = true
        func stillOwnsCurrentContext(core: Int) -> Bool { current }
    }
    var player: (any PlayerEngine)?
    var coordinator: Panel { self }
    var playbackMutationTarget = Viewer()
    var pictureInPicturePickerSuspended: PlayerLoadToken?
    var mayFloatPlayback = true
    var privatePlayback: Int?
    let core = 0
    var sourceSwitchGeneration = 0, episodeSwitchGeneration = 0
    var leftPlayback = false, loadFailed = false, switchingEpisode = false, hasStartedPlaying = true
    var hasUncommittedIssuedMedia = false, avToMPVHandoffBlocked = false
    var pendingAdvance: Int?, supersededAdvance: Int?, avToMPVHandoff: Int?
    struct EpisodeChoice { let audioLanguage: String? }
    struct AudioHold {
        private(set) var loads: [PlayerLoadToken] = []
        mutating func begin(_ player: (any PlayerEngine)?, loadToken: PlayerLoadToken) {
            loads.append(loadToken)
        }
    }
    var incomingPickWasExplicit: Bool?
    var currentPickWasExplicit = false
    var incomingEpisodeChoice: EpisodeChoice?
    var incomingAudioHold = AudioHold()
    var sourceHint: String?, curHint: String?
    let url = URL(string: "https://example.invalid/play.m3u8")!
    var curURL: URL?
    var activeNativeLease: Int?
    var closes = 0
    func closePanel() { closes += 1 }
    func refreshPanelRowsPreservingAccessibilityFocus() {}
    // Player Settings methods
    var row: OptionRow? { pictureInPictureRow() }
    func notifyContext() { reconcilePictureInPictureViewer() }
    enum StremioServer { static let base = "https://streamer.example.invalid:1234" }
    func isLoopback(_ url: URL) -> Bool { url.host == "127.0.0.1" }
    // Current streaming server classifier
    func issue(_ url: URL, accepted: Bool, contentHint: String? = nil) {
        guard let player, let owner = player.activeLoadToken else { return }
        let candidateToken = accepted ? owner : PlayerLoadToken()
        // Accepted load boundary
        _ = issuedToken
    }
}

#if !os(tvOS)
@main private enum TVPictureInPictureTests {
    @MainActor static func main() {
        var failures = 0
        func check(_ name: String, _ result: Bool) {
            print(result ? "PASS" : "FAIL", name)
            if !result { failures += 1 }
        }
        let menu = Panel(), player = AVPlayerEngineController(), layer = AVPlayerLayer()
        let item = AVPlayerItem()
        menu.player = TestPlayer()
        check("libmpv has no TV PiP action", menu.row == nil)
        menu.player = player
        check("absent physical layer has no action", menu.row == nil)
        player.playerLayer = layer
        player.player.currentItem = item
        layer.player = player.player
        player.installPictureInPictureController(on: layer)
        check("an unclaimed native item has no action", menu.row == nil)
        player.item = item
        layer.isReadyForDisplay = false
        check("a layer must be ready for presentation", menu.row == nil)
        layer.isReadyForDisplay = true
        player.nativeMediaAdmission = { false }
        check("a revoked source never has a start action", menu.row == nil)
        player.nativeMediaAdmission = nil
        let route = String(repeating: "1", count: 40) + "/2"
        let torrent = URL(string: Panel.StremioServer.base + "/" + route)!
        menu.curURL = torrent
        check("a server torrent is not background playback", menu.row == nil)
        menu.curURL = menu.url
        menu.activeNativeLease = 1
        check("a protected server lease cannot cross background suspension", menu.row == nil)
        menu.activeNativeLease = nil
        player.lastLoadURL = URL(string: "http://127.0.0.1:11470/proxy/media")
        check("the actual app proxy wins over a remote title", menu.row == nil)
        player.lastLoadURL = menu.url
        item.asset = AVAsset()
        check("an unknown AVPlayer producer is ineligible", menu.row == nil)
        item.asset = AVURLAsset(url: URL(string: "http://[::1]:1234/stream")!)
        check("a local redirected asset is ineligible", menu.row == nil)
        let original = URL(string: "https://example.invalid/episode.mp4")!
        let local = URL(string: "http://127.0.0.1:1234/buffered/movie")!
        player.lastLoadURL = original
        player.mountedNextVideo = .init(source: original, local: local)
        check("an unrelated loopback cannot inherit the receipt", menu.row == nil)
        item.asset = AVURLAsset(url: local)
        check("an owned buffered movie retains TV PiP", menu.row != nil)
        player.lastLoadURL = menu.url
        check("the same transport cannot present for a different movie", menu.row == nil)
        player.mountedNextVideo = nil
        item.asset = AVURLAsset(url: menu.url)
        player.isRemuxMounted = true
        check("app remux output cannot start TV PiP", menu.row == nil)
        player.isRemuxMounted = false
        player.lastLoadURL = URL(fileURLWithPath: "/media/movie.mp4")
        item.asset = AVURLAsset(url: player.lastLoadURL!)
        check("a native local file is eligible", menu.row != nil)
        item.asset = AVURLAsset(url: menu.url)
        player.lastLoadURL = menu.url
        menu.pendingAdvance = 1
        check("no request is advertised between episodes", menu.row == nil)
        menu.pendingAdvance = nil
        let restricted = menu.row!
        menu.mayFloatPlayback = false
        restricted.action()
        check("a restricted or external viewer cannot use a retained command", menu.row == nil && player.control.starts == 0)
        if failures > 0 { exit(1) }
        menu.mayFloatPlayback = true
        let old = menu.row!
        player.currentItemGeneration += 1
        old.action()
        check("same-load item replacement refuses a captured request", player.control.starts == 0)
        let rebound = menu.row!
        player.installPictureInPictureController(on: layer)
        rebound.action()
        check("same-item controller replacement refuses a captured request", player.control.starts == 0)
        let oldSource = menu.row!
        menu.sourceSwitchGeneration += 1
        oldSource.action()
        check("source intent retires the old action before a new load", player.control.starts == 0)
        let oldViewer = menu.row!
        menu.playbackMutationTarget.current = false
        oldViewer.action()
        check("retired viewer cannot enter PiP", menu.row == nil && player.control.starts == 0)
        menu.playbackMutationTarget.current = true
        menu.curHint = "Movie.2160p.DoVi.P7.FEL"
        check("an explicitly announced Profile 7 is withheld", menu.row == nil)
        menu.curHint = "Movie.2160p.DVP7"
        check("a compact DVP7 tag is withheld", menu.row == nil)
        menu.curHint = "Season 7 Episode 7 1080p"
        check("unrelated season or episode numbers are harmless", menu.row != nil)
        menu.curHint = "Movie.2160p.DV.P8.1"
        let first = menu.row!
        first.action()
        first.action()
        check("remote starts once without exiting playback", player.control.starts == 1 && menu.closes == 1
              && !menu.leftPlayback && menu.row == nil)
        let generation = player.control.state.generation
        player.control.state.didStart(possible: false, active: true, generation: generation)
        layer.isReadyForDisplay = false
        let stop = menu.row!
        stop.action()
        check("active PiP can exit when inline readiness is gone", player.control.stops == 1
              && stop.label != first.label && stop.accessibilityID == first.accessibilityID)
        player.control.state.didStop(possible: true, active: false, generation: generation)
        layer.isReadyForDisplay = true
        stop.action()
        check("a stale stop can never become a start", player.control.starts == 1)
        player.control.state.didStart(possible: false, active: true, generation: generation)
        menu.pendingAdvance = 1
        menu.incomingEpisodeChoice = .init(audioLanguage: "en")
        menu.issue(torrent, accepted: false)
        check("a refused load never holds the outgoing audio", menu.incomingAudioHold.loads.isEmpty)
        menu.incomingPickWasExplicit = true
        check("a refused switch preserves PiP on the outgoing item", player.control.state.isActive)
        menu.issue(URL(string: "https://other.example.invalid:1234/" + route)!, accepted: true)
        check("a similar path away from the streaming server remains native", player.control.state.isActive)
        check("an explicit pick does not wait for automatic audio", menu.incomingAudioHold.loads.isEmpty)
        menu.incomingPickWasExplicit = false
        menu.issue(torrent, accepted: true)
        check("the accepted episode alone owns the audio hold",
              menu.incomingAudioHold.loads.count == 1 && menu.incomingAudioHold.loads.first == player.activeLoadToken)
        menu.pendingAdvance = nil
        menu.incomingEpisodeChoice = nil
        menu.incomingPickWasExplicit = nil
        check("an accepted remote torrent retires PiP before the title is published",
              menu.curURL == menu.url && player.pipController == nil)
        player.reconcileTVPictureInPicture()
        menu.issue(menu.url, accepted: true, contentHint: "DoVi Profile 7")
        check("an incoming P7 hint immediately retires the old layer", player.pipController == nil)
        player.reconcileTVPictureInPicture()
        player.control.state.didStart(possible: false, active: true, generation: player.control.state.generation)
        menu.activeNativeLease = 1
        check("a late producer change cannot hide the exit command", menu.row?.label == stop.label)
        menu.activeNativeLease = nil
        player.isRemuxMounted = true
        player.reconcileTVPictureInPicture()
        check("a reused AVPlayer layer detaches its prior controller on remux", player.pipController == nil)
        player.isRemuxMounted = false
        player.reconcileTVPictureInPicture()
        check("later native content can bind the same layer again", menu.row != nil)
        let unlocked = menu.row!
        ProfileStore.shared.pinChallenge = 1
        check("an outstanding PIN challenge hides entry immediately", menu.row == nil)
        menu.notifyContext()
        check("an outstanding PIN detaches the native layer", player.pipController == nil)
        ProfileStore.shared.pinChallenge = nil
        menu.notifyContext()
        unlocked.action()
        check("unlock restores the native action without replaying an old press",
              menu.row != nil && player.control.starts == 1)
        guard let readmitted = menu.row else { exit(1) }
        readmitted.action()
        menu.notifyContext()
        check("a repeated current grant preserves an in-flight start", player.control.state.isTransitioning)
        menu.playbackMutationTarget.current = false
        menu.notifyContext()
        check("same account and profile, different grant retires a pending AVKit start",
              player.pipController == nil && menu.row == nil)
        menu.playbackMutationTarget.current = true
        let aether = AetherEngineController()
        menu.player = aether
        menu.curURL = URL(string: "http://localhost:9999/nzb/stream")
        check("a local server input also blocks native Aether", menu.row == nil)
        menu.curURL = URL(string: "vortx-local://unknown/stream")
        check("unknown player inputs remain ineligible", menu.row == nil)
        menu.curURL = menu.url
        let stale = menu.row!
        menu.mayFloatPlayback = false
        stale.action()
        check("alternate route denies a restricted viewer", menu.row == nil && aether.pictureInPicture.starts == 0)
        menu.mayFloatPlayback = true
        aether.activeLoadToken = PlayerLoadToken()
        stale.action()
        check("Aether rejects the previous logical load", aether.pictureInPicture.starts == 0)
        let detached = menu.row!
        aether.pictureInPicture.state.attach(supported: true, possible: true, active: false)
        detached.action()
        check("Aether rejects a retired display layer", aether.pictureInPicture.starts == 0)
        menu.row!.action()
        check("Aether uses the same remote gesture", aether.pictureInPicture.starts == 1)
        ProfileStore.shared.needsPicker = true
        menu.notifyContext()
        check("picker retires Aether pending state", menu.row == nil && !aether.pictureInPicture.state.isSupported)
        ProfileStore.shared.needsPicker = false
        menu.notifyContext()
        check("picker completion rebinds without automatic start", menu.row != nil && aether.pictureInPicture.starts == 1)
        let current = aether.pictureInPicture.state.generation
        aether.pictureInPicture.state.didStart(possible: true, active: true, generation: current)
        menu.notifyContext()
        check("a repeated grant preserves the active Aether session", aether.pictureInPicture.state.isActive)
        menu.playbackMutationTarget.current = false
        menu.notifyContext()
        check("a different grant with the same visible identity retires active PiP",
              !aether.pictureInPicture.state.isSupported && !aether.pictureInPicture.state.isActive)
        if failures > 0 { exit(1) }
    }
}
#endif
