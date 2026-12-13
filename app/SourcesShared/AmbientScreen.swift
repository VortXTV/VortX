#if os(tvOS)
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

private struct AmbientShowingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var ambientShowing: Bool {
        get { self[AmbientShowingKey.self] }
        set { self[AmbientShowingKey.self] = newValue }
    }
}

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
        guard let active = profiles.activeID, store.ready, store.profileID == active else { return [] }
        return AmbientFeed.recommendations(retained: TopShelfRecommendationStore.load(), profileID: active.uuidString,
                                           hidden: HomeRailPreferences.shared.isHidden(.forYou),
                                           watchedIDs: WatchedIndex.shared.ids, now: Date())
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
