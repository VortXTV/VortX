import SwiftUI
#if os(iOS) || os(tvOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#elseif os(macOS)
import AppKit
#endif

private struct AmbientShowingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var ambientShowing: Bool {
        get { self[AmbientShowingKey.self] }
        set { self[AmbientShowingKey.self] = newValue }
    }
}

#if os(tvOS)
/// Watches the remote while the shell is on screen and decides when the ambient screen appears, using the pure
/// rules in `AmbientIdle`. Owned once by `RootView`, which feeds it what blocks ambient (playback, the profile
/// picker or a PIN, a covered shell, the app in the background) and every press the window sees.
@MainActor
final class AmbientIdleMonitor: ObservableObject {
    @Published private(set) var phase: AmbientIdle.Phase = .off
    /// When the current ambient showing began; nil while it is not showing.
    @Published private(set) var shownSince: Date?
    /// Today's episodes, kept for the whole session so the series are looked up at most once a day.
    let calendar = ReleaseCalendarModel()

    private var lastActivity = Date()
    private var blocked = true
    private var playbackActive = false
    private var holdsIdle = false
    private var ticker: Task<Void, Never>?

    func start() {
        guard ticker == nil else { return }
        ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.evaluate(Date())
                let pause: Duration = self.phase == .off ? .seconds(5) : .seconds(1)
                try? await Task.sleep(for: pause)
            }
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        applyIdleHold(false)
    }

    /// Any press or touch on the remote. While ambient shows, the ambient screen handles presses itself.
    func noteActivity() {
        guard phase != .showing else { return }
        lastActivity = Date()
        evaluate(lastActivity)
    }

    /// The ambient screen was dismissed by a press: the countdown starts again from now.
    func dismissed() {
        lastActivity = Date()
        evaluate(lastActivity)
    }

    /// Playback, a picker, a PIN, a covered shell or the app leaving the foreground. The countdown restarts
    /// when the screen is free again, so ambient never appears the moment playback ends.
    func setBlocked(_ value: Bool, playbackActive: Bool) {
        self.playbackActive = playbackActive
        guard value != blocked else { return }
        blocked = value
        lastActivity = Date()
        evaluate(lastActivity)
    }

    private func evaluate(_ now: Date) {
        let defaults = UserDefaults.standard
        let delay = AmbientIdle.delayMinutes(defaults)
        // Something else presented over the shell (an alert, a sheet, a cover) blocks ambient from starting;
        // once ambient itself is up, its own cover is that presentation.
        let covered = phase != .showing && Self.shellIsCovered()
        let next = AmbientIdle.phase(
            enabled: AmbientIdle.isEnabled(defaults),
            remoteAllowed: RemoteConfig.snapshot.isFeatureOn(AmbientIdle.remoteFeature, default: AmbientIdle.remoteDefault),
            blocked: blocked || covered,
            idleSeconds: now.timeIntervalSince(lastActivity),
            delayMinutes: delay)
        if next == .showing {
            if shownSince == nil { shownSince = lastActivity.addingTimeInterval(Double(delay * 60)) }
        } else if shownSince != nil {
            shownSince = nil
        }
        if next != phase { phase = next }
        applyIdleHold(next.holdsSystemIdle)
    }

    /// Keeps the system screen saver away while ambient counts down or shows, and lets go at the maximum time.
    /// Once playback owns the screen the player keeps its own hold, so letting go never clears the player's.
    private func applyIdleHold(_ wanted: Bool) {
        if wanted {
            // The player can release its hold after the shell reappears. Renew ours on every tick.
            holdsIdle = true
            UIApplication.shared.isIdleTimerDisabled = true
        } else if holdsIdle {
            holdsIdle = false
            if !playbackActive { UIApplication.shared.isIdleTimerDisabled = false }
        }
    }

    private static func shellIsCovered() -> Bool {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        guard let root = windows.first(where: \.isKeyWindow)?.rootViewController else { return false }
        // A title page pushed in the selected tab is not a presented controller. Ignore dormant tabs.
        func covered(_ controller: UIViewController) -> Bool {
            if controller.presentedViewController != nil { return true }
            if let tabs = controller as? UITabBarController {
                return tabs.selectedViewController.map(covered) ?? false
            }
            if let nav = controller as? UINavigationController, nav.viewControllers.count > 1 { return true }
            return controller.children.contains { $0.viewIfLoaded?.window != nil && covered($0) }
        }
        return covered(root)
    }
}

#endif

#if os(iOS) || os(tvOS)
/// A zero-size view that puts an observer on its window: every remote press and touch counts as activity.
/// The observer never recognises anything, so presses reach the focused control exactly as before.
struct AmbientActivityProbe: UIViewRepresentable {
    let onActivity: @MainActor () -> Void

    func makeUIView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onActivity = onActivity
        return view
    }

    func updateUIView(_ view: ProbeView, context: Context) {
        view.onActivity = onActivity
    }

    final class ProbeView: UIView {
        var onActivity: (@MainActor () -> Void)? {
            didSet { recognizer.onActivity = onActivity }
        }
        private let recognizer = ActivityRecognizer(target: nil, action: nil)

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
        }

        required init?(coder: NSCoder) { nil }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            recognizer.view?.removeGestureRecognizer(recognizer)
            newWindow?.addGestureRecognizer(recognizer)
        }
    }

    final class ActivityRecognizer: UIGestureRecognizer, UIGestureRecognizerDelegate {
        var onActivity: (@MainActor () -> Void)?

        override init(target: Any?, action: Selector?) {
            super.init(target: target, action: action)
            cancelsTouchesInView = false
            delaysTouchesBegan = false
            delaysTouchesEnded = false
            let presses: [UIPress.PressType] = [.select, .menu, .playPause, .upArrow, .downArrow, .leftArrow, .rightArrow]
            allowedPressTypes = presses.map { NSNumber(value: $0.rawValue) }
            delegate = self
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) {
            onActivity?()
            state = .failed
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
            onActivity?()
            state = .failed
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
    }
}

#endif

#if os(tvOS)
/// The ambient screen itself: one full-screen picture at a time, drifting slowly, cross-fading between slides
/// and dimming in steps. Select on a Continue Watching slide resumes it; any other press only closes the screen.
struct AmbientScreen: View {
    let shownSince: Date
    @ObservedObject var calendar: ReleaseCalendarModel
    let onPress: @MainActor (AmbientIdle.Press, AmbientSlide, RandomPickUIAccess?) -> Void

    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @ReducedMotion private var reduceMotion
    @State private var showingAccess: RandomPickUIAccess?
    @State private var slides: [AmbientSlide] = [.generic]
    @State private var librarySeries: Set<String> = []
    @FocusState private var focused: Bool

    var body: some View {
        TimelineView(.periodic(from: shownSince, by: 1)) { context in
            let shown = context.date.timeIntervalSince(shownSince)
            let index = AmbientIdle.slideIndex(shownSeconds: shown, count: slides.count)
            let access = currentAccess
            let slide = access != nil && slides.indices.contains(index) ? slides[index] : .generic
            let offset = AmbientIdle.drift(shownSeconds: shown, reduceMotion: reduceMotion)
            let dim = AmbientIdle.dimLevel(shownSeconds: shown)
            Button {
                onPress(.select, slide, access)
            } label: {
                ZStack {
                    Color.black
                    AmbientSlideView(slide: slide, now: context.date)
                        .offset(x: offset.x, y: offset.y)
                        .id(slide.identity)
                        .transition(.opacity)
                    Color.black.opacity(1 - dim).allowsHitTesting(false)
                }
                .ignoresSafeArea()
                .animation(.easeInOut(duration: reduceMotion ? 1.0 : 1.6), value: slide.identity)
                .animation(reduceMotion ? nil : .linear(duration: 1), value: offset)
                .animation(.easeInOut(duration: 3), value: dim)
                .id(access != nil) // Never fade the previous viewer's art into the privacy screen.
            }
            .buttonStyle(AmbientButtonStyle())
            .focused($focused)
            .onMoveCommand { _ in onPress(.other, slide, access) }
            .onPlayPauseCommand { onPress(.other, slide, access) }
            .onExitCommand { onPress(.back, slide, access) }
            .accessibilityLabel(Self.accessibilityLabel(for: slide))
            .accessibilityHint(slide.resumable
                ? String(localized: "Press select to resume. Any other button closes the ambient screen.")
                : String(localized: "Press any button to close the ambient screen."))
        }
        .ignoresSafeArea()
        .onAppear {
            focused = true
            showingAccess = RandomPickUIAccess.capture(profiles: profiles, core: core)
            rebuild()
            refreshToday()
        }
        .onReceive(calendar.$upcoming) { _ in DispatchQueue.main.async { rebuild() } }
    }

    private var currentAccess: RandomPickUIAccess? {
        guard !AmbientIdle.usesGenericArt(), let showingAccess,
              showingAccess.isCurrent(profiles: profiles, core: core) else { return nil }
        return showingAccess
    }

    private func rebuild() {
        guard let access = currentAccess else { slides = [.generic]; return }
        let isKids = access.profile.isKids
        slides = AmbientFeed.build(continueWatching: continueWatching(),
                                   airingToday: airingToday(),
                                   watchlist: isKids ? [] : watchlist(),
                                   forYou: isKids ? [] : forYou(),
                                   isKids: isKids,
                                   genericArt: AmbientIdle.usesGenericArt())
    }

    /// This profile's own Continue Watching on this device. A rail from a sync service is left out: it is the
    /// service's list, and a resume from it belongs to the Home rail that can show where it came from.
    private func continueWatching() -> [AmbientFeed.Candidate] {
        let snapshot = HomeContinueWatchingSelection.current(core: core, profiles: profiles, localOnly: true)
        guard !snapshot.awaitsProducer, snapshot.selection.source == .local,
              snapshot.intent.isCurrent(core: core, profiles: profiles) else { return [] }
        return snapshot.selection.items
            .filter { (item: CoreCWItem) -> Bool in
                (EpisodePlaybackIdentity.usesSeriesLifecycle(type: item.type) || !item.isFinished)
                    && item.removed != true && item.temp != true
            }
            .map { (item: CoreCWItem) -> AmbientFeed.Candidate in
                AmbientFeed.Candidate(id: item.id, type: item.type, title: item.name, poster: item.poster,
                                      // Up next: the stored episode is the finished one, so the title page picks the next.
                                      videoID: item.isUpNext ? nil : item.state.videoId,
                                      resumeSeconds: !item.isUpNext && item.resumeSeconds > 0 ? item.resumeSeconds : nil)
            }
    }

    /// Episodes of this profile's own shows that air today. Only series in this profile's library count, so a
    /// lookup left from another profile can never show here.
    private func airingToday() -> [AmbientFeed.Candidate] {
        let calendarNow = Calendar.current
        return calendar.upcoming
            .filter { librarySeries.contains($0.seriesId) && calendarNow.isDateInToday($0.airDate) }
            .map { AmbientFeed.Candidate(id: $0.seriesId, type: "series", title: $0.seriesName) }
    }

    private func watchlist() -> [AmbientFeed.Candidate] {
        LibraryAutoAdd.watchlist().map {
            AmbientFeed.Candidate(id: $0.id, type: $0.type, title: $0.name ?? "", poster: $0.poster)
        }
    }

    /// Use the same readiness and visibility checks as Home, even for a retained recommendation.
    private func forYou() -> [AmbientFeed.Candidate] {
        let store = ForYouStore.shared
        guard let active = profiles.activeID, store.ready, store.profileID == active,
              let mask = RecommendationFeedback.shared.mask else { return [] }
        return AmbientFeed.recommendations(retained: TopShelfRecommendationStore.load(), profileID: active.uuidString,
                                           hidden: HomeRailPreferences.shared.isHidden(.forYou),
                                           watchedIDs: WatchedIndex.shared.ids, now: Date())
            .filter { mask.allows(type: $0.type, id: $0.id) }
    }

    private func refreshToday() {
        guard currentAccess != nil else { return }
        let series = (core.library?.catalog ?? []).filter { $0.type == "series" && $0.removed != true }
        librarySeries = Set(series.map(\.id))
        let names = Dictionary(series.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let bases = account.addons.filter { $0.providesMeta }.map(\.baseUrl)
        calendar.refresh(seriesIDs: series.map(\.id), seriesNames: names, metaBases: bases,
                         reference: Calendar.current.startOfDay(for: Date()))
    }

    static func accessibilityLabel(for slide: AmbientSlide) -> String {
        switch slide.kind {
        case .continueWatching: return String(localized: "Ambient screen. \(slide.title), continue watching.")
        case .airingToday: return String(localized: "Ambient screen. \(slide.title), new episode today.")
        case .watchlist: return String(localized: "Ambient screen. \(slide.title), on your watchlist.")
        case .forYou: return String(localized: "Ambient screen. \(slide.title), picked for you.")
        case .generic: return String(localized: "Ambient screen.")
        }
    }
}

/// No focus lift or halo: the whole screen is the one control.
private struct AmbientButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { configuration.label }
}

/// One slide: the show's own artwork (never an episode still), its name, what it is, and the time.
private struct AmbientSlideView: View {
    let slide: AmbientSlide
    let now: Date
    @State private var backdrop: String?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if slide.kind == .generic {
                LinearGradient(colors: [Theme.Palette.accent.opacity(0.35), Theme.Palette.canvas, .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
            } else if let backdrop {
                FullBleedBackdrop(url: backdrop, fallbackURLs: [slide.poster])
            } else {
                FullBleedBackdrop(url: slide.poster, contentMode: .fit)
            }
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                if let caption {
                    Text(caption)
                        .font(Theme.Typography.eyebrow)
                        .textCase(.uppercase)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                if !slide.title.isEmpty {
                    Text(slide.title)
                        .font(Theme.Typography.hero)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(2)
                }
                if slide.resumable {
                    Label("Press select to resume", systemImage: "play.fill")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textPrimary.opacity(0.9))
                }
            }
            .frame(maxWidth: 1100, alignment: .leading)
            .padding(.leading, 120)
            .padding(.bottom, 110)
            VStack(alignment: .trailing, spacing: 4) {
                Text(now, style: .time)
                    .font(slide.kind == .generic ? Theme.Typography.hero : Theme.Typography.sectionTitle)
                    .monospacedDigit()
                if slide.kind == .generic {
                    Text(now.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        .font(Theme.Typography.body)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
            }
            .foregroundStyle(Theme.Palette.textPrimary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .padding(.top, 80)
            .padding(.trailing, 120)
        }
        .task(id: slide.identity) {
            guard slide.kind != .generic else { return }
            backdrop = await LandscapeBackdropCache.backdrop(id: slide.id, type: slide.type)
        }
    }

    private var caption: String? {
        switch slide.kind {
        case .continueWatching: return String(localized: "Continue watching")
        case .airingToday: return String(localized: "New episode today")
        case .watchlist: return String(localized: "On your watchlist")
        case .forYou: return String(localized: "Picked for you")
        case .generic: return nil
        }
    }
}
#endif

#if os(iOS) || os(macOS)
/// A positive signal from the visible Home landing page. No viewing history
/// or title information is needed for the private clock.
struct BrowseAmbientViewer: Equatable, Sendable {
    let profile: UUID
    let credentials: UInt64
}

struct BrowseAmbientHomeKey: PreferenceKey {
    static let defaultValue: BrowseAmbientViewer? = nil
    static func reduce(value: inout BrowseAmbientViewer?, nextValue: () -> BrowseAmbientViewer?) {
        value = nextValue() ?? value
    }
}

struct BrowseAmbientSettings: View {
    @AppStorage(AmbientIdle.enabledKey) private var enabled = AmbientIdle.enabledDefault
    @AppStorage(AmbientIdle.delayKey) private var delay = AmbientIdle.delayDefaultMinutes

    static var supported: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad
        #else
        true
        #endif
    }

    var body: some View {
        if Self.supported {
            Toggle("Ambient clock on Home", isOn: $enabled)
            if enabled {
                Picker("Show after", selection: Binding(get: { AmbientIdle.delayMinutes(stored: delay) },
                                                        set: { delay = $0 })) {
                    ForEach(AmbientIdle.delayChoices, id: \.self) { minutes in
                        Text("\(minutes) minutes").tag(minutes)
                    }
                }
                Text("Shows the time and date on this device after Home is idle. Interact to dismiss. Your usual screen lock and sleep settings still apply.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct BrowseAmbientHost: ViewModifier {
    let allowed: Bool
    let homeSelected: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Environment(\.isEnabled) private var enabled
    @AppStorage(AmbientIdle.enabledKey) private var optedIn = AmbientIdle.enabledDefault
    @AppStorage(AmbientIdle.delayKey) private var delay = AmbientIdle.delayDefaultMinutes
    @State private var home: BrowseAmbientViewer?
    @StateObject private var clock = BrowseAmbientClock()

    func body(content: Content) -> some View {
        let available = optedIn && BrowseAmbientSettings.supported && allowed && enabled
            && scenePhase == .active && !voiceOver
        let viewer = available ? home : nil
        let current = viewer != nil && viewer == clock.owner
        let showing = current && clock.shownSince != nil
        let holdingWake = current && clock.holdingWake
        let pausePreview = homeSelected && optedIn && !voiceOver && home != nil && clock.pausedViewer == home
        content
            .onPreferenceChange(BrowseAmbientHomeKey.self) { home = $0 }
            .environment(\.ambientShowing, showing || pausePreview)
            .onValueChange(of: home) { _ in clock.releasePreview() }
            .onValueChange(of: voiceOver) { if $0 { clock.releasePreview() } }
            .disabled(showing || holdingWake)
            .allowsHitTesting(!showing && !holdingWake)
            .accessibilityHidden(showing)
            .overlay {
                if showing, let since = clock.shownSince {
                    BrowseAmbientFace(since: since)
                        .contentShape(Rectangle())
                        .onTapGesture { clock.wake() }
                        .accessibilityAddTraits(.isButton)
                        .accessibilityLabel("Dismiss ambient clock")
                        .accessibilityAction { clock.wake() }
                }
            }
            .onContinuousHover { phase in
                if viewer != nil, case .active = phase { clock.wake() }
            }
            .background {
                if let viewer {
                    BrowseAmbientProbe(clock: clock)
                        .frame(width: 0, height: 0)
                        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("vortx.browseControllerActivity"))) { _ in
                            clock.wake()
                        }
                        .task(id: viewer) {
                            guard !Task.isCancelled else { return }
                            clock.owner = viewer
                            clock.setHeld(false)
                            clock.wake()
                            while !Task.isCancelled {
                                clock.tick()
                                try? await Task.sleep(for: .seconds(1))
                            }
                        }
                        .onValueChange(of: delay) { _ in clock.wake() }
                        .onDisappear {
                            clock.owner = nil
                            clock.setHeld(false)
                            clock.wake()
                        }
                }
            }
    }
}

@MainActor
private final class BrowseAmbientClock: ObservableObject {
    @Published private(set) var shownSince: Date?
    // Losing focus dismisses the clock but must not restart a hidden trailer.
    // Release that pause only on the next eligible tick in the key window.
    @Published private(set) var pausedViewer: BrowseAmbientViewer?
    @Published private(set) var holdingWake = false
    var owner: BrowseAmbientViewer?
    weak var probe: BrowseAmbientProbe.InputView?
    private var countdown = BrowseAmbientCountdown()

    func releasePreview() {
        if pausedViewer != nil { pausedViewer = nil }
    }

    // UIKit and the game controller can report the same physical press in
    // either order. Keep Home disabled until the matching release.
    func setHeld(_ held: Bool) {
        let consume = held && (holdingWake || shownSince != nil)
        if consume != holdingWake { holdingWake = consume }
    }

    func wake() {
        countdown.reset()
        if shownSince != nil { shownSince = nil }
    }

    func tick() {
        let visible = !FullscreenPlaybackGate.shared.playerActive && probe?.available == true
        let ready = visible && AmbientIdle.isEnabled()
            && RemoteConfig.snapshot.isFeatureOn(AmbientIdle.remoteFeature, default: AmbientIdle.remoteDefault)
        let next = countdown.update(now: Date(), ready: ready, delayMinutes: AmbientIdle.delayMinutes())
        if next != shownSince { shownSince = next }
        if visible {
            let pause = next == nil ? nil : owner
            if pausedViewer != pause { pausedViewer = pause }
        }
    }
}

/// The generic TV gradient, clock and date only. Keep the background full bleed
/// while the text drifts inside the safe area, even in a narrow split window.
private struct BrowseAmbientFace: View {
    let since: Date
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.periodic(from: since, by: 1)) { tick in
            let seconds = tick.date.timeIntervalSince(since)
            let offset = AmbientIdle.drift(shownSeconds: seconds, reduceMotion: reduceMotion)
            let dim = AmbientIdle.dimLevel(shownSeconds: seconds)
            ZStack {
                LinearGradient(colors: [Theme.Palette.accent.opacity(0.35), Theme.Palette.canvas, .black],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .background(Color.black)
                VStack(alignment: .trailing, spacing: 4) {
                    Text(tick.date, style: .time).font(Theme.Typography.hero).monospacedDigit()
                    Text(tick.date.formatted(.dateTime.weekday(.wide).day().month(.wide)))
                        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                }
                .foregroundStyle(Theme.Palette.textPrimary)
                .minimumScaleFactor(0.5)
                .padding(.horizontal, 56).padding(.vertical, 40)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                .offset(x: offset.x, y: offset.y)
                .animation(reduceMotion ? nil : .linear(duration: 1), value: offset)
                Color.black.opacity(1 - dim)
                    .animation(.easeInOut(duration: 3), value: dim)
            }
        }
        .ignoresSafeArea()
    }
}

#if os(macOS)
private struct BrowseAmbientProbe: NSViewRepresentable {
    let clock: BrowseAmbientClock

    func makeNSView(context: Context) -> InputView {
        let view = InputView()
        view.clock = clock
        clock.probe = view
        return view
    }
    func updateNSView(_ view: InputView, context: Context) {}
    static func dismantleNSView(_ view: InputView, coordinator: ()) { view.retire() }

    final class InputView: NSView {
        weak var clock: BrowseAmbientClock?
        private var monitor: Any?
        private var mouse = BrowseAmbientPress()
        private var key = BrowseAmbientPress()
        private var menuTracking = false

        var available: Bool {
            guard let window, window.isKeyWindow, NSApp.isActive, window.isVisible,
                  window.occlusionState.contains(.visible), !window.isMiniaturized,
                  window.attachedSheet == nil, NSApp.modalWindow == nil,
                  !(window.firstResponder is NSText), !(window.firstResponder is NSTextField),
                  MacPlayerHost.shared.content == nil, MacProfileCoverHost.shared.content == nil else { return false }
            return !mouse.held && !key.held && !menuTracking && !window.inLiveResize
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            retire()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window)
            center.addObserver(self, selector: #selector(windowDidResignKey), name: NSWindow.willBeginSheetNotification, object: window)
            center.addObserver(self, selector: #selector(menuOpened), name: NSMenu.didBeginTrackingNotification, object: nil)
            center.addObserver(self, selector: #selector(menuClosed), name: NSMenu.didEndTrackingNotification, object: nil)
            // Observe activity only in this app's focused window. Never inspect key values.
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged, .scrollWheel,
                .leftMouseDown, .rightMouseDown, .otherMouseDown, .leftMouseUp, .rightMouseUp, .otherMouseUp,
                .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .mouseMoved, .magnify, .swipe, .rotate]) { [weak self] event in
                guard let self, let window = self.window, event.window === window, window.isKeyWindow else { return event }
                let waking = self.clock?.shownSince != nil && self.available
                let consume: Bool
                switch event.type {
                case .keyDown, .keyUp:
                    consume = self.key.change(held: event.type == .keyDown, showing: waking)
                case .leftMouseDown, .rightMouseDown, .otherMouseDown,
                     .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
                    consume = self.mouse.change(held: true, showing: waking)
                case .leftMouseUp, .rightMouseUp, .otherMouseUp:
                    consume = self.mouse.change(held: false, showing: waking)
                default: consume = waking
                }
                self.clock?.wake()
                return consume ? nil : event
            }
        }

        @objc private func windowDidResignKey() {
            mouse = BrowseAmbientPress()
            key = BrowseAmbientPress()
            clock?.wake()
        }
        @objc private func menuOpened() { menuTracking = true; clock?.wake() }
        @objc private func menuClosed() { menuTracking = false; clock?.wake() }

        func retire() {
            NotificationCenter.default.removeObserver(self)
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            menuTracking = false
            key = BrowseAmbientPress()
            mouse = BrowseAmbientPress()
        }
    }
}
#else
private struct BrowseAmbientProbe: UIViewRepresentable {
    let clock: BrowseAmbientClock

    func makeUIView(context: Context) -> InputView {
        let view = InputView()
        view.isUserInteractionEnabled = false
        view.activity.clock = clock
        clock.probe = view
        return view
    }
    func updateUIView(_ view: InputView, context: Context) {}
    static func dismantleUIView(_ view: InputView, coordinator: ()) { view.retire() }

    final class InputView: UIView, UIGestureRecognizerDelegate {
        let activity = Activity(target: nil, action: nil)
        private lazy var wheel = UIPanGestureRecognizer(target: self, action: #selector(scrolled))

        var available: Bool {
            #if !CINEMA_UI_SMOKE_RENDERER
            let cast = GoogleCastManager.shared.state
            guard !cast.owned, !cast.connecting, !cast.suspended else { return false }
            #endif
            guard let window, window.isKeyWindow, window.windowScene?.activationState == .foregroundActive,
                  let root = window.rootViewController, !covered(root),
                  !UIAccessibility.isVoiceOverRunning, !activity.held, !editing(window) else { return false }
            return wheel.state != .began && wheel.state != .changed
        }

        private func covered(_ controller: UIViewController) -> Bool {
            if controller.presentedViewController != nil { return true }
            return controller.children.contains { $0.viewIfLoaded?.window != nil && covered($0) }
        }

        private func editing(_ view: UIView) -> Bool {
            if view.isFirstResponder, view is UIKeyInput { return true }
            return view.subviews.contains(where: editing)
        }

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            retire()
            guard let newWindow else { return }
            NotificationCenter.default.addObserver(self, selector: #selector(windowDidResignKey),
                                                   name: UIWindow.didResignKeyNotification, object: newWindow)
            let presses: [UIPress.PressType] = [.select, .menu, .playPause, .upArrow, .downArrow, .leftArrow, .rightArrow]
            activity.allowedPressTypes = presses.map { NSNumber(value: $0.rawValue) }
            wheel.allowedScrollTypesMask = .all
            wheel.allowedTouchTypes = []
            for observer in [activity as UIGestureRecognizer, wheel] {
                observer.cancelsTouchesInView = false
                observer.delaysTouchesBegan = false
                observer.delaysTouchesEnded = false
                observer.delegate = self
                newWindow.addGestureRecognizer(observer)
            }
        }

        @objc private func scrolled() { activity.clock?.wake() }
        @objc private func windowDidResignKey() {
            activity.clock?.setHeld(false)
            activity.clock?.wake()
        }
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }
        func retire() {
            NotificationCenter.default.removeObserver(self)
            activity.view?.removeGestureRecognizer(activity)
            wheel.view?.removeGestureRecognizer(wheel)
        }
    }

    // Stay possible until release so a stationary finger or press cannot time
    // out into the clock. This observer never wins or delays another recognizer.
    final class Activity: UIGestureRecognizer {
        weak var clock: BrowseAmbientClock?
        private var contacts: Set<ObjectIdentifier> = []
        var held: Bool { !contacts.isEmpty }

        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func reset() {
            if held { clock?.setHeld(false) }
            contacts.removeAll()
            super.reset()
        }

        private func change<T: AnyObject & Hashable>(_ inputs: Set<T>, began: Bool) {
            if began { contacts.formUnion(inputs.map(ObjectIdentifier.init)) }
            else { contacts.subtract(inputs.map(ObjectIdentifier.init)) }
            clock?.setHeld(held)
            clock?.wake()
            if contacts.isEmpty { state = .failed }
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { change(touches, began: true) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { change(touches, began: false) }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { change(touches, began: false) }
        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent) { change(presses, began: true) }
        override func pressesEnded(_ presses: Set<UIPress>, with event: UIPressesEvent) { change(presses, began: false) }
        override func pressesCancelled(_ presses: Set<UIPress>, with event: UIPressesEvent) { change(presses, began: false) }
    }
}
#endif
#endif
