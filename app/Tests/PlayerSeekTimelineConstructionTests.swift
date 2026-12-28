import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Fixtures replace application state and external effects only. The script extracts the exact
// production bottomBar factories, every editor section/tooltip body, and concrete view bodies.
// GlassStyle, Theme, ThemeManager and SkipSegments compile from their production files.
@MainActor
@propertyWrapper
struct ProbeValue<Value>: Sendable {
    @MainActor final class Storage { var value: Value; init(_ value: Value) { self.value = value } }
    private let storage: Storage
    init(wrappedValue: Value) { storage = Storage(wrappedValue) }
    var wrappedValue: Value {
        get { storage.value }
        nonmutating set { storage.value = newValue }
    }
    var projectedValue: Binding<Value> {
        Binding(get: { storage.value }, set: { storage.value = $0 })
    }
}

struct PlaybackMeta {
    var type = "series"
    var libraryId = "tt1234567"
    var videoId = "tt1234567:1:2"
    var season: Int? = 1
    var episode: Int? = 2
}
enum ProbePanel: String { case speed, subtitles, audio, video, quality, sources, episodes, chapters, sleep, info, playerSettings, customizeControls }
enum PlayerActionSettings { static let canEdit = true }
final class ProbeEffects {
    var events: [String] = []
    var seeks: [Double] = []
    var partyControls: [String] = []
    var activeLoadToken: UUID? = UUID()
    func seek(to time: Double) { seeks.append(time) }
}
struct ProbeCoordinator { var player: ProbeEffects? }
typealias ScrubThumbnailsStore = ProbeThumbnails
/// Stands in for the production preview store: observable like it, so the leaves observe it unchanged.
final class ProbeThumbnails: ObservableObject {
    @Published var image: Int?
    var shown: [Double] = []
    var clears = 0
    func show(time: Double) { shown.append(time) }
    func clear() { clears += 1 }
}

/// Scrub editing resets the watched-time dwell; the probe only records that it happened.
final class ProbeWatchedDwell { private(set) var resets = 0; func reset() { resets += 1 } }

/// Signature stand-ins for the engine models the extracted controls name (CoreModels.swift is app-bound).
struct CoreStream { var needsMovieFile = false }
struct CoreStreamSourceGroup { var streams: [CoreStream] = [] }
struct PlayerLoadToken: Hashable, Sendable {}

@MainActor
enum SkipTimestampService {
    static var recordedEndMs: Int? = 60_000
    static func cachedIntroEnd(for owner: SkipLookupRequestOwner<PlayerLoadToken>) async -> Int? {
        recordedEndMs
    }
}

enum SkipDBClient {
    struct Editor {
        let id = UUID()
        let meta = PlaybackMeta()
        let destinations = ["primary", "community"]
    }
    struct Report {
        let stored = false
        let message = "Primary rejected, community accepted"
    }
    @MainActor static func submit(_ request: SkipEditPolicy.Submission, to destinations: [String],
                                  current: () -> Bool, lookupDuration: Double) async -> Report {
        precondition(current() && request.issue == nil)
        SkipTimestampService.recordedEndMs = nil
        return Report()
    }
}

/// Watch Party ships dark: these probes join no party and the remote flag keeps its default (off), so the
/// control bar must omit the Watch Party button exactly as a production build does.
enum RemoteConfig {
    struct Snapshot { func isFeatureOn(_ key: String, default fallback: Bool) -> Bool { fallback } }
    static let snapshot = Snapshot()
}
struct WatchPartyApplyContext {}

/// Signature stand-in for StreamRanking (StreamRanking.swift is app-bound).
enum StreamRanking {
    static func manualFilter(debridCachedHashes: Set<String>) -> (CoreStream) -> Bool { { _ in true } }
    static func isNonVideo(_ stream: CoreStream) -> Bool { false }
    static func hasMultipleResolutions(_ groups: [CoreStreamSourceGroup]) -> Bool { !groups.isEmpty }
}

@MainActor
struct PlayerScreen {
    let timePosClock: TimePosClock = {
        let clock = TimePosClock()
        clock.position = 25
        return clock
    }()
    let effects = ProbeEffects()
    let scrubThumbnails = ProbeThumbnails()
    func showScrubPreview(at time: Double) { scrubThumbnails.show(time: time) }
    var coordinator: ProbeCoordinator { ProbeCoordinator(player: effects) }
    @ProbeValue var hideTask: Task<Void, Never>? = nil
    @ProbeValue var isLive = false
    var privatePlayback: Bool?
    var invokingPanelRow: String?
    enum Suspension { case skip }
    func suspendPanel(_ reason: Suspension, row: String) { effects.events.append(row) }
    var canOpenStationHUD: Bool { isLive && privatePlayback == nil }
    func openStationHUD() { effects.events.append("channels") }
    var isPaused = false
    var controlsVisible = true
    var isLocked = false
    @ProbeValue var duration = 2_700.0
    var currentTime: Double {
        get { timePosClock.position }
        nonmutating set { timePosClock.position = newValue }
    }
    @ProbeValue var scrubbing = false
    @ProbeValue var scrubTarget = 30.0
    // Production holds hover and the buffered edge in the leaf clocks; these are its forwarders.
    let seekHoverPreview = SeekHoverPreview()
    var hoverPreviewTime: Double? {
        get { seekHoverPreview.time }
        nonmutating set { seekHoverPreview.time = newValue }
    }
    var hoverPreviewRatio: CGFloat? {
        get { seekHoverPreview.ratio }
        nonmutating set { seekHoverPreview.ratio = newValue }
    }
    @ProbeValue var showExternalChooser = false
    let bufferClock: PlaybackBufferClock = {
        let clock = PlaybackBufferClock()
        clock.update(60)
        return clock
    }()
    var chapterFractions = [0.1, 0.5, 0.9]
    var skipSegments = [SkipSegment(kind: .intro, start: 0, end: 60),
                        SkipSegment(kind: .credits, start: 2_600, end: 2_700)]
    var speed = 1.0
    var playerActionLayout = PlayerActionLayout()
    struct Cache {
        struct Snapshot { var hashes = Set<String>() }
        let confirmedCacheSnapshot = Snapshot()
    }
    var sourceCache: Cache?
    var audioTracks: [Int] = [1]
    var hasMultipleQualities = true
    var hasAlternateSources = true
    // The control bar now derives Quality and Sources from the current source groups.
    var currentSourceGroups = [CoreStreamSourceGroup(streams: [CoreStream(), CoreStream()])]
    func playableURL(for stream: CoreStream) -> URL? { URL(string: "https://example.invalid/stream") }
    struct NextSourceJoin { func withdraw() {} }
    var nextSourceJoin: NextSourceJoin?
    let watchedDwell = ProbeWatchedDwell()
    var isEpisodePlaybackContext = true
    var hasChapters = true
    var sleepArmed = false
    var sleepLabel = "Sleep"
    var curMeta: PlaybackMeta? = PlaybackMeta()
    typealias EpisodeRow = (id: String, season: Int?, episode: Int?)
    var recordMeta: PlaybackMeta?
    var episodes: [EpisodeRow] = []
    var authoritativeSeriesEpisodes: (id: String, type: String, rows: [EpisodeRow])?
    @ProbeValue var showSkipDBEdit = false
    @ProbeValue var skipDBEditStart = 10.0
    @ProbeValue var skipDBEditEnd = 30.0
    @ProbeValue var skipDBEditType = SkipDBSubmitView.SegmentType.intro
    @ProbeValue var skipDBShowEndTime = true
    @ProbeValue var skipDBSubmitResult: Bool? = nil
    @ProbeValue var skipDBReceipt: String? = nil
    var skipDBSubmitError: String? = nil
    func skipDBIssue(_ meta: PlaybackMeta) -> String? { skipDBSubmitError }
    func skipDBSummary(_ meta: PlaybackMeta) -> String? { "Send to VortX" }
    @ProbeValue var skipDBPreviewing = false
    @ProbeValue var skipDBPreviewReturnPosition: Double? = nil
    @ProbeValue var skipDBPreviewWasPaused = false
    @ProbeValue var skipDBPreviewOwner: UUID? = nil
    @ProbeValue var skipDBSubmitting = false
    @ProbeValue var skipDBSubmittedKeys: Set<String> = []
    @ProbeValue var skipDBIntroEndMs: Int? = 60_000
    @ProbeValue var skipDBEditor: SkipDBClient.Editor? = .init()
    let skipFetchOwner = SkipLookupRequestOwner(metaId: "tt1234567", season: 1, episode: 2,
                                                durationSeconds: 2700, sourceGeneration: 1, loadToken: PlayerLoadToken())
    var currentSkipLookupOwner: SkipLookupRequestOwner<PlayerLoadToken>? { skipFetchOwner }
    let skipFetchAttempt: UUID? = UUID()
    let skipSubmissionFallbackRuntimeSeconds: Double? = nil
    let downloadedPlayback: Bool? = nil
    func skipDBCurrent(_ editor: SkipDBClient.Editor) -> Bool {
        showSkipDBEdit && skipDBEditor?.id == editor.id
    }
    func invalidateSkipLookup() { effects.events.append("invalidate") }
    func fetchSkipTimestamps() { effects.events.append("fetch") }
    func timeString(_ time: Double) -> String { "\(Int(time))" }
    func speedLabel(_ speed: Double) -> String { "\(speed)x" }
    func issueSeek(to time: Double, reason: String) { effects.seek(to: time); effects.events.append(reason) }
    func reportSeek(_ time: Double) { effects.events.append("report:\(time)") }
    func scheduleHide() { effects.events.append("hide") }
    var canBrowse = false
    func openPlayerBrowser() -> Bool {
        if canBrowse { effects.events.append("browser") }
        return canBrowse
    }
    func openPanel(_ panel: ProbePanel) { effects.events.append(panel.rawValue) }
    func grabFrame() { effects.events.append("grab") }
    final class TestPartyLobby {
        var chatExpanded = false
        func toggleChat(_ ticket: Int) {
            precondition(ticket == 3)
            chatExpanded.toggle()
        }
    }
    let partyLobby = TestPartyLobby()
    var playerChatTicket: Int?
    func playerChatTicket(eligible: @autoclosure () -> Bool) -> Int? { eligible() ? playerChatTicket : nil }
    func noteInteraction() { effects.events.append("interaction") }
    var currentWatchPartyContext: WatchPartyApplyContext? = nil
    func beginWatchParty() { effects.events.append("watchParty") }
    func publishWatchPartyControl(_ action: String, position: Double) {
        effects.partyControls.append("\(action):\(position)")
    }
    func viewerPlay() { effects.events.append("play") }
    func viewerPause() { effects.events.append("pause") }
    func restartFromBeginning() { effects.events.append("restart") }
    func seedSkipDBEditor() { effects.events.append("seed-editor") }
    func engageLock() { effects.events.append("lock") }
    func trickplayPopup(time: Double) -> some View { Text("\(time)") }
    func trickplayBubbleOffset(sliderWidth: CGFloat) -> CGFloat { 0 }
}

@MainActor
enum PlayerBottomBarConstructionProbe {
    #if !os(macOS)
    static var window: UIWindow?
    #endif

    static func host<V: View>(_ view: V, width: CGFloat = 720, height: CGFloat = 260) {
        #if os(macOS)
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        #else
        let controller = UIHostingController(rootView: view)
        let frame = CGRect(x: 0, y: 0, width: width, height: height)
        let window = window ?? UIWindow(frame: frame)
        self.window = window
        window.frame = frame
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.frame = CGRect(x: 0, y: 0, width: width, height: height)
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        #endif
    }

    static func verifyCommunityEditRetiresOffer() async {
        let screen = PlayerScreen()
        screen.showSkipDBEdit = true
        precondition(screen.skipDBIntroEndMs == 60_000)
        screen.doSkipDBSubmit(meta: screen.curMeta!)
        for _ in 0..<200 where screen.skipDBSubmitting { await Task.yield() }
        precondition(screen.skipDBReceipt == "Primary rejected, community accepted")
        screen.skipDBReceipt = nil
        guard screen.skipDBIntroEndMs == nil, screen.effects.events.isEmpty else {
            print("FAIL community edit retained the old intro or retried a provider")
            exit(1)
        }
        screen.toggleSkipDBEditor()
        screen.skipDBIntroEndMs = 60_000
        screen.toggleSkipDBEditor()
        precondition(screen.skipDBIntroEndMs == nil)
        print("PASS community edit and fresh opening retire stale timestamps")
    }

    static func run() {
        precondition(Thread.isMainThread)
        var channelScreen = PlayerScreen()
        precondition(channelScreen.bottomBar.live.channels == nil)
        channelScreen.isLive = true
        channelScreen.bottomBar.live.channels?()
        precondition(channelScreen.effects.events == ["channels"])
        channelScreen.privatePlayback = true
        precondition(channelScreen.bottomBar.live.channels == nil)
        print("PASS live channel control invokes its supplied action and disappears when unavailable")
        var cases = 0
        for duration in [0.0, 2_700.0] {
            for scrubbing in [false, true] {
                for editor in [false, true] {
                    for live in [false, true] {
                        for optionalPanels in [false, true] {
                            var screen = PlayerScreen()
                            screen.duration = duration
                            screen.scrubbing = scrubbing
                            screen.showSkipDBEdit = editor
                            screen.isLive = live
                            screen.audioTracks = optionalPanels ? [1] : []
                            screen.hasMultipleQualities = optionalPanels
                            screen.hasAlternateSources = optionalPanels
                            // Quality and Sources now follow the current source groups (two playable streams).
                            screen.currentSourceGroups = optionalPanels
                                ? [CoreStreamSourceGroup(streams: [CoreStream(), CoreStream()])] : []
                            screen.isEpisodePlaybackContext = optionalPanels
                            screen.hasChapters = optionalPanels
                            let bar = screen.bottomBar
                            let type = String(reflecting: Swift.type(of: bar.body))
                            for leaf in ["PlayerLiveIndicator", "PlayerBottomTimeline", "PlayerSkipEditorLayout", "PlayerTransportToolbar"] {
                                precondition(type.contains(leaf), "missing nominal boundary: \(leaf)")
                            }
                            precondition(!type.contains("PlayerControlButton"), "button type leaked through toolbar boundary")
                            precondition(!type.contains("PlayerSeekSliderSurface"), "slider type leaked through timeline boundary")
                            precondition((bar.editor != nil) == editor)
                            precondition((bar.toolbar.audio != nil) == optionalPanels)
                            precondition((bar.toolbar.quality != nil) == optionalPanels)
                            precondition((bar.toolbar.sources != nil) == optionalPanels)
                            precondition((bar.toolbar.episodes != nil) == optionalPanels)
                            precondition((bar.toolbar.chapters != nil) == optionalPanels)
                            for width: CGFloat in [320, 390, 844, 1_024] {
                                host(bar, width: width)
                            }
                            screen.timePosClock.position = 25
                            host(screen.bottomBar)
                            cases += 1
                        }
                    }
                }
            }
        }
        precondition(SkipDBSubmitView.SegmentType.available(in: "movie") == [.intro, .outro, .preview])
        precondition(SkipDBSubmitView.SegmentType.available(in: "series") == [.intro, .recap, .outro, .preview])
        // Exercise actual production editor closures even if a platform postpones child layout.
        for type in SkipDBSubmitView.SegmentType.allCases {
            for showEnd in [false, true] {
                for status in 0..<3 {
                    var screen = PlayerScreen()
                    screen.showSkipDBEdit = true
                    screen.skipDBEditType = type
                    screen.skipDBShowEndTime = showEnd
                    screen.skipDBSubmitting = status == 1
                    screen.skipDBSubmitResult = status == 2 ? true : nil
                    screen.skipDBSubmitError = status == 0 ? "Probe submit error" : nil
                    screen.skipDBSubmittedKeys = ["tt1234567:1:2:\(type.rawValue)"]
                    let editor = screen.bottomSkipEditor!
                    host(editor.typeControls()); host(editor.timeControls()); host(editor.actions())
                    host(screen.bottomBar)
                    cases += 1
                }
            }
        }
        verifyCallbacks()
        verifyPreviewExit()
        verifySeekStylesAndAdjustment()
        verifyPinchPolicy()
        verifyOptionsAndTouchLayouts()
        print("PASS \(cases) production full bottom-bar/editor constructions and layouts on main thread")
        print("PASS production toolbar routing, seek/scrub/hover callbacks and nominal metadata boundaries")
        print("PASS all 14 real seek styles, live preference changes, adjustable seek, touch layouts and pinch policy")
        print("LIMIT: service fixtures do not test media playback; runtime coverage is only this executable's OS")
    }

    static func verifySeekStylesAndAdjustment() {
        let saved = UserDefaults.standard.object(forKey: SeekBarStyle.storageKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: SeekBarStyle.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: SeekBarStyle.storageKey) }
        }
        let screen = PlayerScreen()
        func slider(width: CGFloat = 320, animated: Bool = true) -> PlayerStyledSeekSlider {
            let track = screen.bottomTimeline.track(CGSize(width: width, height: 44))
            return PlayerStyledSeekSlider(clock: screen.timePosClock,
                scrubbing: track.$scrubbing, scrubTarget: track.$scrubTarget,
                buffer: track.buffer, duration: track.duration,
                width: width, accent: track.accent, animated: animated,
                onScrubChanged: track.onScrubChanged, onEditingChanged: track.onEditingChanged)
        }
        precondition(SeekBarStyle.allCases.count == 14)
        for style in SeekBarStyle.allCases {
            UserDefaults.standard.set(style.rawValue, forKey: SeekBarStyle.storageKey)
            for width: CGFloat in [320, 390, 1_024] {
                let seek = slider(width: width)
                precondition(seek.selectedStyle == style && seek.artwork.style == style)
                host(seek, width: width, height: 44)
                let paused = slider(width: width, animated: false)
                precondition(!paused.artwork.animated)
                host(paused, width: width, height: 44)
            }
        }
        UserDefaults.standard.set("wave", forKey: SeekBarStyle.storageKey)
        let livePreference = slider()
        precondition(livePreference.selectedStyle == .wave)
        UserDefaults.standard.set("minimal", forKey: SeekBarStyle.storageKey)
        precondition(livePreference.selectedStyle == .minimal, "live seek preference was cached")
        UserDefaults.standard.set("unknown-style", forKey: SeekBarStyle.storageKey)
        precondition(slider().selectedStyle == .classic)
        screen.timePosClock.position = 100
        let seek = slider()
        seek.adjust(forward: true)
        seek.adjust(forward: false)
        precondition(screen.effects.seeks == [110, 100])
        precondition(screen.effects.events == ["scrub", "report:110.0", "hide", "scrub", "report:100.0", "hide"])
        precondition(screen.scrubThumbnails.shown == [110, 100])
        precondition(!screen.scrubbing)
        precondition(PlayerSeekInteractionPolicy.target(x: -40, width: 320, duration: 100) == 0)
        precondition(PlayerSeekInteractionPolicy.target(x: 160, width: 320, duration: 100) == 50)
        precondition(PlayerSeekInteractionPolicy.target(x: 400, width: 320, duration: 100) == 100)
        precondition(PlayerSeekInteractionPolicy.target(x: .nan, width: 320, duration: 100) == nil)
        precondition(PlayerSeekInteractionPolicy.target(x: 10, width: 20, duration: 100) == nil)
        for duration in [0, -1, Double.nan, Double.infinity] {
            precondition(PlayerSeekInteractionPolicy.target(x: 10, width: 320, duration: duration) == nil)
            precondition(PlayerSeekInteractionPolicy.adjusted(20, duration: duration, forward: true) == nil)
        }
        precondition(PlayerSeekInteractionPolicy.adjusted(5, duration: 100, forward: false) == 0)
        precondition(PlayerSeekInteractionPolicy.adjusted(95, duration: 100, forward: true) == 100)
        precondition(PlayerSeekInteractionPolicy.animates(requested: true, scrubbing: false, reduceMotion: false))
        precondition(!PlayerSeekInteractionPolicy.animates(requested: true, scrubbing: false, reduceMotion: true))
        precondition(!PlayerSeekInteractionPolicy.animates(requested: true, scrubbing: true, reduceMotion: false))
        precondition(!PlayerSeekInteractionPolicy.animates(requested: false, scrubbing: false, reduceMotion: false))
    }

    static func verifyPinchPolicy() {
        var zoom = PlayerVideoSizeGesturePolicy<Int>()
        precondition(zoom.update(1.2, for: 1) == nil)
        zoom.begin(for: 1)
        precondition(zoom.update(1.25, for: 1) == 1.25)
        precondition(zoom.update(1.5, for: 1) == 1.5)
        precondition(zoom.update(8, for: 1) == 3)
        precondition(zoom.update(2, for: 1, commit: true) == 2)
        precondition(zoom.update(2, for: 1, commit: true) == nil)
        zoom.begin(for: 1)
        precondition(zoom.update(0.75, for: 1) == 1.5)
        precondition(zoom.cancel()?.scale == 2)
        precondition(zoom.cancel() == nil)
        for invalid in [CGFloat.nan, .infinity, 0, -1] {
            zoom.begin(for: 1)
            precondition(zoom.update(invalid, for: 1) == nil)
            precondition(zoom.cancel()?.scale == 2)
        }
        zoom.begin(for: 1)
        precondition(zoom.update(0.25, for: 1, commit: true) == 1)
        zoom.begin(for: 1)
        precondition(zoom.update(1.5, for: 2) == nil)
        precondition(zoom.update(2, for: 1, commit: true) == 2)
        zoom.begin(for: 2)
        precondition(zoom.update(1.25, for: 2, commit: true) == 1.25)
    }

    static func verifyPreviewExit() {
        // The production Stop/close functions are extracted, not reimplemented by this fixture.
        for paused in [false, true] {
            let screen = PlayerScreen()
            screen.currentTime = 10
            screen.skipDBPreviewing = true
            screen.skipDBPreviewReturnPosition = 400
            screen.skipDBPreviewWasPaused = paused
            screen.skipDBPreviewOwner = screen.effects.activeLoadToken
            screen.stopSkipDBPreview()
            precondition(screen.effects.seeks == [400] && screen.currentTime == 400)
            precondition(screen.effects.events == (paused ? ["preview-exit", "pause"] : ["preview-exit"]))
            precondition(!screen.skipDBPreviewing && screen.skipDBPreviewOwner == nil
                         && screen.skipDBPreviewReturnPosition == nil)
        }
        let replaced = PlayerScreen()
        replaced.skipDBPreviewing = true
        replaced.showSkipDBEdit = true
        replaced.skipDBPreviewReturnPosition = 400
        replaced.skipDBPreviewOwner = UUID() // old media cannot reposition its accepted replacement
        replaced.toggleSkipDBEditor()
        precondition(replaced.effects.seeks.isEmpty && replaced.effects.events.isEmpty)
        precondition(!replaced.showSkipDBEdit && !replaced.skipDBPreviewing)
        let unowned = PlayerScreen()
        unowned.skipDBPreviewing = true
        unowned.effects.activeLoadToken = nil
        unowned.skipDBPreviewOwner = nil
        unowned.skipDBPreviewReturnPosition = 400
        unowned.stopSkipDBPreview()
        precondition(unowned.effects.seeks.isEmpty, "two absent owners do not authorize a return seek")
    }

    static func verifyOptionsAndTouchLayouts() {
        var screen = PlayerScreen()
        screen.curMeta = PlaybackMeta(libraryId: "tt1234567", season: 1, episode: 2)
        screen.playerActionLayout = PlayerActionLayout(platform: .touch)
        let options = screen.touchOptionsActions
        precondition(options.map(\.id) == ["restart", "aspect", "sleep", "grab", "editor", "lock", "info", "settings", "customize", "external"])
        options.forEach { $0.action() }
        precondition(screen.effects.events == ["restart", "video", "sleep", "grab", "seed-editor", "lock", "info", "playerSettings", "customizeControls"])
        precondition(screen.showSkipDBEdit && screen.showExternalChooser)
        screen.isLive = true
        precondition(!screen.touchOptionsActions.contains { ["restart", "editor"].contains($0.id) })
        screen.isLive = false
        screen.showSkipDBEdit = false
        screen.currentWatchPartyContext = WatchPartyApplyContext()
        screen.playerChatTicket = 3
        for width: CGFloat in [300, 320, 375, 390, 440, 568, 844, 1_024] {
            host(ProbeTouchChrome(screen: screen), width: width, height: width > 500 ? 390 : 700)
        }
        #if os(iOS)
        for width: CGFloat in [.nan, .infinity, -.infinity, -1, 0] {
            precondition(PlayerTransportToolbar.inlineCount(width: width, count: 9) == 0)
        }
        precondition(PlayerTransportToolbar.inlineCount(width: .greatestFiniteMagnitude, count: 9) == 9)
        for width: CGFloat in [236, 268, 288, 343, 358, 393, 408, 443, 444, 812, 880, 956] {
            for count in 1...12 {
                let shown = PlayerTransportToolbar.inlineCount(width: width, count: count)
                let slots = shown + (shown < count ? 1 : 0)
                precondition(shown >= min(2, count) && shown <= count)
                let gap = PlayerTransportToolbar.buttonGap(width: width, slots: slots)
                let used = CGFloat(slots * 44) + CGFloat(slots - 1) * gap
                precondition(slots == 1 ? gap == 0 : (6...16).contains(gap))
                precondition(used <= width + 0.001)
                if slots > 1 && width >= 812 {
                    precondition(min(width, 880) - used > (slots <= 9 ? 250 : 100))
                }
                precondition(shown == count || CGFloat((slots + 1) * 44 + slots * 6) > width)
            }
        }
        #endif
        host(ProbeTouchChrome.options(screen: screen), width: 300, height: 380)
    }

    static func verifyCallbacks() {
        let screen = PlayerScreen()
        let toolbar = screen.bottomTransportToolbar
        precondition(toolbar.watchParty == nil && toolbar.partyChat == nil)
        var joined = PlayerScreen()
        joined.currentWatchPartyContext = WatchPartyApplyContext()
        precondition(joined.bottomTransportToolbar.watchParty != nil && joined.bottomTransportToolbar.partyChat == nil)
        joined.playerChatTicket = 3
        precondition(joined.bottomTransportToolbar.partyChat?.title == "Show chat")
        joined.bottomTransportToolbar.partyChat?.action()
        precondition(joined.bottomTransportToolbar.partyChat?.title == "Hide chat")
        joined.bottomTransportToolbar.partyChat?.action()
        precondition(!joined.partyLobby.chatExpanded && joined.effects.events == ["interaction", "interaction"])
        joined.currentWatchPartyContext = nil
        let expired = joined.bottomTransportToolbar
        precondition(expired.watchParty == nil && expired.partyChat == nil)
        let buttons = [toolbar.speed, toolbar.subtitles, toolbar.audio!, toolbar.aspect, toolbar.quality!,
                       toolbar.sources!, toolbar.episodes!, toolbar.chapters!, toolbar.grab, toolbar.sleep]
        precondition(buttons.map(\.title) == ["Speed", "Subtitles", "Audio", "Aspect", "Quality", "Sources", "Episodes", "Chapters", "Grab", "Sleep"])
        buttons.forEach { $0.action() }
        precondition(screen.effects.events == ["speed", "subtitles", "audio", "video", "quality", "sources", "episodes", "chapters", "grab", "sleep"])
        screen.effects.events = []
        var withBrowser = PlayerScreen()
        withBrowser.canBrowse = true
        withBrowser.bottomTransportToolbar.episodes?.action()
        precondition(withBrowser.effects.events == ["browser"])
        let track = screen.bottomTimeline.track(CGSize(width: 720, height: 24))
        track.onHoverPreviewChanged(0.5)
        precondition(screen.hoverPreviewTime == 1_350 && screen.hoverPreviewRatio == 0.5)
        precondition(screen.scrubThumbnails.shown.last == 1_350)
        track.onEditingChanged(true)
        precondition(screen.scrubbing && screen.scrubTarget == 25)
        precondition(screen.hoverPreviewTime == nil && screen.hoverPreviewRatio == nil)
        track.onScrubChanged(75)
        precondition(screen.scrubThumbnails.shown.last == 75)
        track.scrubTarget = 75
        precondition(screen.scrubTarget == 75, "production binding disconnected")
        track.onEditingChanged(false)
        precondition(!screen.scrubbing && screen.currentTime == 75)
        precondition(screen.effects.seeks == [75])
        precondition(screen.effects.events == ["scrub", "report:75.0", "hide"])
        precondition(screen.effects.partyControls == ["seek:75.0"], "a committed scrub is shared with a party")
        precondition(screen.scrubThumbnails.clears == 1)
        track.onHoverPreviewChanged(nil)
        precondition(screen.hoverPreviewTime == nil && screen.scrubThumbnails.clears == 2)
        var activeScreen = PlayerScreen()
        activeScreen.speed = 1.5; activeScreen.sleepArmed = true
        precondition(activeScreen.bottomTransportToolbar.speed.active)
        precondition(activeScreen.bottomTransportToolbar.speed.title == "1.5x")
        precondition(activeScreen.bottomTransportToolbar.sleep.active)
        precondition(activeScreen.bottomTransportToolbar.sleep.icon == "moon.zzz.fill")
        activeScreen.showSkipDBEdit = true; activeScreen.curMeta = nil
        precondition(activeScreen.bottomSkipEditor == nil)
    }
}

/// Screenshot/layout fixture: all interactive child views are the exact production declarations.
/// Only the background and external-service callbacks are fixtures.
struct ProbeTouchChrome: View {
    let screen: PlayerScreen
    static func options(screen: PlayerScreen) -> PlayerTouchOptionsPanel {
        PlayerTouchOptionsPanel(actions: screen.touchOptionsActions,
            volume: { AnyView(Slider(value: .constant(0.7)).frame(minHeight: 44)) },
            routePicker: { AnyView(Label("AirPlay", systemImage: "airplay.video").frame(height: 44)) },
            dismiss: {})
    }
    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.12, green: 0.16, blue: 0.19), .black],
                startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(spacing: 0) {
                PlayerTouchHeader(title: "A Long Movie Title · Episode 2", metadataPills: [
                        PlaybackMetadataPill(id: "resolution", text: "4K", systemImage: "4k.tv", accessibilityLabel: "4K"),
                        PlaybackMetadataPill(id: "range", text: "HDR", systemImage: "sun.max", accessibilityLabel: "HDR"),
                        PlaybackMetadataPill(id: "audio", text: "EAC3 6ch", systemImage: "speaker.wave.3", accessibilityLabel: "EAC3 six channels")],
                    close: PlayerTouchIconButton(icon: "chevron.down", label: "Close player", action: {}),
                    pictureInPicture: { AnyView(HStack(spacing: 4) {
                        PlayerTouchIconButton(icon: "tv", label: "Cast", action: {})
                        PlayerTouchIconButton(icon: "pip.enter", label: "Picture in Picture", action: {})
                    }) },
                    aspect: PlayerTouchAspectButton(mode: "original", toggle: {}, select: { _ in }),
                    fullscreen: PlayerTouchIconButton(icon: "arrow.up.left.and.arrow.down.right", label: "Fullscreen", action: {}),
                    options: PlayerTouchOptionsButton(presented: .constant(false),
                        content: { Self.options(screen: screen) }, onVisibilityChanged: { _ in }))
                Spacer()
                PlayerTouchTransport(paused: false, live: false, seekStep: "10",
                    previous: PlayerTouchIconButton(icon: "backward.end.fill", label: "Previous episode", action: {}),
                    next: PlayerTouchIconButton(icon: "forward.end.fill", label: "Next episode", action: {}),
                    backward: {}, forward: {}, toggle: {})
                Spacer()
                screen.bottomBar
            }
        }
    }
}

#if os(macOS)
@main
struct PlayerSeekTimelineConstructionTests {
    @MainActor static func main() async {
        _ = NSApplication.shared
        await PlayerBottomBarConstructionProbe.verifyCommunityEditRetiresOffer()
        PlayerBottomBarConstructionProbe.run()
    }
}
#else
final class PlayerBottomBarProbeDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DispatchQueue.main.async {
            // Screenshots can render independently of the large synchronous construction batch.
            // Normal execution still runs every assertion; visual-only mode makes no test claim.
            let visualOnly = ProcessInfo.processInfo.environment["PLAYER_PROBE_VISUAL_ONLY"] == "1"
            if !visualOnly { PlayerBottomBarConstructionProbe.run() }
            if ProcessInfo.processInfo.environment["PLAYER_PROBE_SCREENSHOT"] == "1" {
                UserDefaults.standard.set("wave", forKey: SeekBarStyle.storageKey)
                var screen = PlayerScreen()
                screen.currentWatchPartyContext = WatchPartyApplyContext()
                screen.playerChatTicket = 3
                screen.audioTracks = [1]
                screen.hasMultipleQualities = true
                screen.isEpisodePlaybackContext = true
                screen.hasAlternateSources = true
                screen.currentSourceGroups = [CoreStreamSourceGroup(streams: [CoreStream(), CoreStream()])]
                screen.hasChapters = true
                screen.timePosClock.position = 900
                PlayerBottomBarConstructionProbe.host(ProbeTouchChrome(screen: screen),
                    width: UIScreen.main.bounds.width, height: UIScreen.main.bounds.height)
            } else {
                exit(0)
            }
        }
        return true
    }
}
@main
struct PlayerSeekTimelineConstructionTests {
    static func main() {
        UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(PlayerBottomBarProbeDelegate.self))
    }
}
#endif
