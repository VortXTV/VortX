import SwiftUI

enum VXProbe {
    static func log(_ category: StaticString, _ message: @autoclosure () -> String) {}
}

// Synthetic shell and metadata resolver. Exercise the actual menu coordinator, including
// callbacks delivered after a change to a profile, card, source, or player.
@MainActor final class ProfileStore: ObservableObject {
    static let shared = ProfileStore()
    struct Profile { var isKids = false }
    struct Picker { var pinChallenge: Int? }
    var activeID = UUID()
    var active: Profile? = .init()
    var needsPicker = false
    var picker = Picker()
    func pickerPresentation() -> Picker { picker }
    static var disabled = Set<String>()
    static func activeDisabledAddons() -> Set<String> { disabled }
    static func activeIsKids() -> Bool { shared.active?.isKids == true }
}
@MainActor enum RemoteConfig {
    @MainActor struct Config { func isFeatureOn(_ key: String, default: Bool) -> Bool { RemoteConfig.enabled } }
    static var enabled = true
    static let snapshot = Config()
}
@MainActor final class CoreBridge {
    struct Resource {
        var name = "meta", invalidTypes = false
        var types: [String]? = ["movie"]
        var idPrefixes: [String]? = ["tt"]
    }
    struct Manifest {
        var types: [String]? = ["movie"]
        var idPrefixes: [String]?
        var resources: [Resource]? = [.init()]
    }
    struct Descriptor {
        var manifest = Manifest()
        let baseUrl: String
        var transportUrl: String { baseUrl + "/manifest.json" }
    }
    static let shared = CoreBridge()
    var addons = [Descriptor]()
    var viewer = UUID()
}
struct PlaybackMutationTarget {
    let viewer: UUID
    @MainActor static func capture(core: CoreBridge) -> Self { .init(viewer: core.viewer) }
    @MainActor func stillOwnsCurrentContext(core: CoreBridge) -> Bool { viewer == core.viewer }
}
@MainActor final class LiveStationPrivacy {
    static let shared = LiveStationPrivacy()
    var revision = UUID()
    static var membership: LiveStationPrivacy { shared }
    var denied: String?
    func withholds(_ id: String, from base: String) -> Bool { denied == base }
}

struct PosterTrailer: Equatable {
    let type, id, title: String
    struct Playback: Identifiable {
        let id = UUID()
        let url = URL(string: "https://media.invalid/film.mp4")!
        let audio: URL? = nil
        let youTubeID: String?
        let title: String
        var lookup: (height: Int, seconds: Double, started: Date)?
        @MainActor func report(opening: String?) { PosterTrailer.openings.append(opening) }
    }
    @MainActor static var lookup: (([URL]) -> Bool)?
    @MainActor static var selectedID: String?
    @MainActor static var openings: [String?] = []
    @MainActor func resolve(sources: [URL], current: @escaping @MainActor @Sendable () -> Bool) async -> Playback? {
        guard current(), Self.lookup?(sources) == true else { return nil }
        await Task.yield()
        // Deliberately deliver the result even when cancellation was requested.
        return .init(youTubeID: Self.selectedID, title: title)
    }
}
extension EnvironmentValues {
    var engineObservationActive: Bool { true }
    var ambientShowing: Bool { false }
}
#if os(tvOS)
struct PlaybackRequest {
    let url: URL
    let title: String
    let isTrailer: Bool
    let trailerYouTubeID: String?
    let audioSidecarURL: URL?
    let id = UUID()
}
final class PlayerPresenter: ObservableObject {
    var requestGeneration = UUID()
    var request: PlaybackRequest?
}
#else
@MainActor final class MacPlayerHost {
    static let shared = MacPlayerHost()
    var content: AnyView?
    var owner: UUID?
    func present(_ view: AnyView, owner: UUID) {
        precondition(content == nil)
        self.owner = owner
        content = view
    }
    func dismiss(owner: UUID) {
        guard self.owner == owner else { return }
        self.owner = nil
        content = nil
    }
}
extension View {
    func platformFullScreenPlayerCover<Item: Identifiable, C: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> C) -> some View { self }
}
enum Theme {
    enum Space { static let md: CGFloat = 12 }
    enum Typography { static let label: Font = .body }
}
extension View {
    func vortxGlassDisc(in shape: Circle) -> some View { self }
}

struct YouTubeEmbedView: View {
    enum Mode { case interactive(startSeconds: Int) }
    let youTubeID: String
    let mode: Mode
    let onFailure: () -> Void
    static var refuse: (() -> Void)?
    static var starts: [Int] = []
    var body: some View {
        Color.clear.onAppear {
            Self.refuse = onFailure
            if case .interactive(let start) = mode { Self.starts.append(start) }
        }
    }
}

#if os(macOS)
// Exercise both production covers. Only the network host and the movie player are doubles.
@MainActor private func checkTrailerCover() {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let size = CGRect(x: 0, y: 0, width: 640, height: 360)
    let panel = NSPanel(contentRect: size, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    let movie = URL(string: "https://media.invalid/video")!
    let sound = URL(string: "https://media.invalid/sound")!
    let launch = ManualTrailerLaunch(title: "Fixture", source: .embed("testclip123"),
                                     fallback: .player(movie, audio: sound))
    let host = NSHostingView(rootView: AnyView(launch.player { preconditionFailure("refusal closed the player") }))
    host.frame = size
    panel.setFrameOrigin(CGPoint(x: -6000, y: -5000))
    panel.alphaValue = 0
    panel.contentView = host
    panel.orderBack(nil)
    defer { panel.orderOut(nil) }
    func settle() {
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.10))
        host.layoutSubtreeIfNeeded()
    }
    func check(_ value: Bool, _ note: String = "", line: Int = #line) {
        if !value { print("Cover assertion failed", line, note); exit(1) }
    }
    let gate = FullscreenPlaybackGate.shared
    settle()
    check(gate.activePlayers == 1 && YouTubeEmbedView.refuse != nil)
    YouTubeEmbedView.refuse?()
    settle()
    check(gate.activePlayers == 1)
    check(PlayerScreen.preview == nil, "a short preview must be explicitly requested")
    // The title sits directly above the Preview button. Inspect only that strip
    // of the offscreen view. The failed cover stays black outside its text.
    let strip = CGRect(x: 225, y: 150, width: 190, height: 21)
    let image = host.bitmapImageRepForCachingDisplay(in: strip)!
    host.cacheDisplay(in: strip, to: image)
    let hasMessage = (0..<image.pixelsHigh).contains { y in
        (0..<image.pixelsWide).contains { x in
            (image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB)?.redComponent ?? 0) > 0.5
        }
    }
    check(hasMessage, "missing notice")
    // Send directly to this isolated panel. Do not activate the app or move the cursor.
    func click(_ x: CGFloat) {
        for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = NSEvent.mouseEvent(with: kind, location: CGPoint(x: size.midX + x, y: size.midY - 15),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
            panel.sendEvent(e)
        }
        settle()
    }
    let stale = YouTubeEmbedView.refuse
    click(-45)
    check(YouTubeEmbedView.starts == [0, 0] && gate.activePlayers == 1, "retry did not start a fresh embed")
    stale?()
    settle()
    click(45)
    check(PlayerScreen.preview == nil, "a retired attempt replaced the current trailer")
    YouTubeEmbedView.refuse?()
    settle()
    click(45)
    check(PlayerScreen.preview?.url == movie && PlayerScreen.preview?.audio == sound)
    check(gate.activePlayers == 0, "the retired embed still blocks the backdrop")
    host.rootView = AnyView(EmptyView())
    settle()
    check(gate.activePlayers == 0)
    check(PlayerScreen.fail == nil, "a failed preview must not loop back to the embed")
    let direct = ManualTrailerLaunch(title: "Same cut", source: .player(movie, audio: sound),
                                     fallback: .embed("testclip123"), canResumeInEmbed: true)
    host.rootView = AnyView(direct.player { preconditionFailure("a mid-play error dismissed the cover") })
    settle()
    let failOnce = PlayerScreen.fail
    check(failOnce?(60.874) == true, "a stopped trailer did not switch to the exact clip")
    settle()
    check(YouTubeEmbedView.starts == [0, 0, 60] && gate.activePlayers == 1, "lost the trailer position")
    check(failOnce?(0) == false, "a late duplicate failure restarted the trailer")
    YouTubeEmbedView.refuse?()
    settle()
    click(0)
    check(YouTubeEmbedView.starts == [0, 0, 60, 60], "retry lost the trailer position")
    host.rootView = AnyView(EmptyView())
    settle()
    check(gate.activePlayers == 0)
    YouTubeEmbedView.refuse = nil
    PlayerScreen.preview = nil
    PlayerScreen.fail = nil
    panel.contentView = nil
    print("Trailer refusal, user-selected preview with sound and presentation counter passed")
}
#endif

@MainActor enum YouTubeDirectResolver {
    static var denied = false
    static var afterRead: (() -> Void)?
    static var probes = 0
    static func stopsEarly(_ url: URL) async -> Bool {
        probes += 1
        await Task.yield()
        afterRead?()
        return denied
    }
}
struct PlayerScreen: View {
    let url: URL, title: String, headers: [String: String]?, resumeSeconds: Double, recordMeta: String?
    let isTrailer: Bool, audioSidecarURL: URL?, onTrailerFailure: ((Double) -> Bool)?, onClose: () -> Void
    static var preview: (url: URL, audio: URL?)?
    static var fail: ((Double) -> Bool)?
    var body: some View {
        Color.clear.onAppear {
            Self.preview = (url, audioSidecarURL)
            Self.fail = onTrailerFailure
        }
    }
}
#endif

extension View {
    func trailerAutoplayCovered(_ covered: Bool) -> some View { self }
}

struct PosterTrailerButtonFixture: View {
    var body: some View {
        VStack {
            Button("Title") {}
                .posterTitleMenu(type: "movie", id: "tt1234567", title: "Title")
            Button("Title") {}
                .posterTitleMenu(type: "movie", id: "tt1234567", title: "Title", hasItems: true) {
                    Button("Add to Library") {}
                }
        }
        .modifier(PosterTrailerHost(enabled: true))
    }
}

@main enum PosterTrailerSessionTests {
    @MainActor static func main() async {
        #if os(macOS)
        checkTrailerCover()
        let session = PosterTrailerSession()
        let core = CoreBridge.shared
        let viewer = PlaybackMutationTarget.capture(core: core)
        let title = PosterTrailer(type: "movie", id: "tt1234567", title: "First")
        let old = UUID()
        var visible = true
        func press() { session.play(title, card: old, viewer: viewer, stillVisible: { visible }) }
        func completed() async {
            for _ in 0..<1000 {
                if session.pending == nil { return }
                await Task.yield()
            }
            preconditionFailure("Poster lookup did not finish")
        }
        var reads = 0
        let permitted: CoreBridge.Descriptor = .init(baseUrl: "https://meta.invalid")
        core.addons = [permitted, .init(baseUrl: "https://disabled.invalid"),
                       .init(manifest: .init(resources: [.init(name: "stream")]), baseUrl: "https://streams.invalid"),
                       .init(manifest: .init(resources: [.init(idPrefixes: ["tmdb:"])]), baseUrl: "https://prefix.invalid"),
                       .init(manifest: .init(types: ["series"]), baseUrl: "https://series.invalid"),
                       .init(baseUrl: "http://invalid.invalid")]
        ProfileStore.disabled = ["https://disabled.invalid/manifest.json"]
        LiveStationPrivacy.shared.denied = permitted.transportUrl
        precondition(PosterTrailerSession.sources(title).isEmpty)
        LiveStationPrivacy.shared.denied = nil
        PosterTrailer.lookup = { urls in
            reads += 1
            precondition(urls.map(\.absoluteString) == ["https://meta.invalid/meta/movie/tt1234567.json"])
            return true
        }
        let profiles = ProfileStore.shared
        profiles.active?.isKids = true
        press()
        profiles.active?.isKids = false
        profiles.needsPicker = true
        press()
        profiles.needsPicker = false
        profiles.picker.pinChallenge = 1
        press()
        profiles.picker.pinChallenge = nil
        RemoteConfig.enabled = false
        press()
        RemoteConfig.enabled = true
        MacPlayerHost.shared.content = AnyView(Text("Another movie"))
        press()
        MacPlayerHost.shared.content = nil
        FullscreenPlaybackGate.shared.playerDidAppear(old)
        press()
        FullscreenPlaybackGate.shared.playerDidDisappear(old)
        visible = false
        press()
        visible = true
        precondition(session.pending == nil && reads == 0)
        press()
        await completed()
        precondition(reads == 1 && session.launch?.title == "First")
        precondition(MacPlayerHost.shared.content != nil && MacPlayerHost.shared.owner == session.launch?.id)
        press()
        precondition(session.pending == nil)
        let first = session.launch!
        session.close(first)
        precondition(MacPlayerHost.shared.content == nil && session.launch == nil)
        PosterTrailer.lookup = { _ in false }
        press()
        await completed()
        precondition(session.launch == nil && session.unavailable)
        session.cancel()
        precondition(!session.unavailable)
        let original = core.addons
        let changes: [@MainActor () -> Void] = [{ core.viewer = UUID() }, { visible = false },
                                              { LiveStationPrivacy.shared.revision = UUID() },
                                              { core.addons = [] }, { profiles.active?.isKids = true },
                                              { MacPlayerHost.shared.content = AnyView(Text("Another movie")) },
                                              {
                                                  let screen = UUID()
                                                  FullscreenPlaybackGate.shared.playerDidAppear(screen)
                                                  FullscreenPlaybackGate.shared.playerDidDisappear(screen)
                                              },
                                              { session.cancel(card: old) }]
        for revoke in changes {
            PosterTrailer.lookup = { _ in revoke(); return true }
            press()
            await completed()
            precondition(session.launch == nil && !session.unavailable)
            core.viewer = viewer.viewer
            visible = true
            core.addons = original
            profiles.active?.isKids = false
            MacPlayerHost.shared.content = nil
        }
        precondition(YouTubeDirectResolver.probes == 0, "skip the tail read without a video id")
        PosterTrailer.openings = []
        let picked = "Abc123abc_X"
        PosterTrailer.selectedID = picked
        YouTubeDirectResolver.denied = true
        PosterTrailer.lookup = { _ in true }
        press()
        await completed()
        precondition(session.launch?.source == .embed(picked), "use the same clip in the interactive player")
        precondition(session.launch?.fallback == .player(URL(string: "https://media.invalid/film.mp4")!, audio: nil))
        session.close(session.launch!)
        YouTubeDirectResolver.denied = false
        press()
        await completed()
        precondition(session.launch?.source == .player(URL(string: "https://media.invalid/film.mp4")!, audio: nil))
        precondition(session.launch?.fallback == .embed(picked))
        session.close(session.launch!)
        precondition(YouTubeDirectResolver.probes == 2)
        for revoke in changes {
            YouTubeDirectResolver.afterRead = revoke
            press()
            await completed()
            precondition(session.launch == nil && !session.unavailable, "lost ownership during tail read")
            core.viewer = viewer.viewer
            visible = true
            core.addons = original
            profiles.active?.isKids = false
            MacPlayerHost.shared.content = nil
        }
        precondition(PosterTrailer.openings == ["embed", "whole"], "report only live choices")
        YouTubeDirectResolver.afterRead = nil
        let next = PosterTrailer(type: "movie", id: "tt7654321", title: "Replacement")
        YouTubeDirectResolver.afterRead = {
            YouTubeDirectResolver.afterRead = nil
            session.play(next, card: old, viewer: viewer, stillVisible: { true })
        }
        press()
        await completed()
        precondition(session.launch?.title == "Replacement" && MacPlayerHost.shared.owner == session.launch?.id,
                     "the first end check cannot clear a second press on the same card")
        session.close(session.launch!)
        PosterTrailer.selectedID = nil
        let newer = PosterTrailer(type: "movie", id: "tt7654321", title: "Second")
        PosterTrailer.lookup = { _ in
            PosterTrailer.lookup = { _ in true }
            session.play(newer, card: UUID(), viewer: viewer, stillVisible: { true })
            session.cancel(card: old)
            return true
        }
        press()
        await completed()
        session.close(first)
        precondition(session.launch?.title == "Second" && MacPlayerHost.shared.owner == session.launch?.id)
        let replacement = UUID()
        MacPlayerHost.shared.owner = replacement
        session.close(session.launch!)
        precondition(MacPlayerHost.shared.content != nil && MacPlayerHost.shared.owner == replacement)
        print("Poster session profile, PIN, player, source and last-gesture ownership passed")
        #endif
    }
}
