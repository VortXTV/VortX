import SwiftUI
import Combine
#if canImport(AppKit)
import AppKit
#endif

private struct PlayerCoverBottomSafeAreaKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var playerCoverBottomSafeArea: CGFloat {
        get { self[PlayerCoverBottomSafeAreaKey.self] }
        set { self[PlayerCoverBottomSafeAreaKey.self] = newValue }
    }
}

/// Cross-platform shims for iOS-only SwiftUI modifiers, so the shared SourcesiOS views compile on
/// macOS too (where these modifiers do not exist). On iOS they apply exactly as before; on macOS
/// they are no-ops or the nearest macOS equivalent.
extension View {
    /// Inline navigation title bar on iOS; no-op on macOS (macOS has no display-mode modifier).
    @ViewBuilder func inlineNavigationTitle() -> some View {
        #if os(iOS)
        self.navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// Email-style text field tuning on iOS; no-op on macOS.
    @ViewBuilder func emailFieldStyle() -> some View {
        #if os(iOS)
        self.keyboardType(.emailAddress).textInputAutocapitalization(.never)
        #else
        self
        #endif
    }

    /// Full-screen cover on iOS; a sheet on macOS (which has no fullScreenCover).
    @ViewBuilder func platformFullScreenCover<Item: Identifiable, C: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> C) -> some View {
        #if os(iOS)
        self.fullScreenCover(item: item) { content($0).vortxDialogSurface() }
        #else
        self.sheet(item: item) { content($0).vortxDialogSurface() }
        #endif
    }

    /// `isPresented`-driven twin of the cover above: a real full-screen cover on iPhone / iPad, a sheet on
    /// macOS. Used for the launch "Who's watching?" picker, which tvOS presents with `.fullScreenCover`.
    @ViewBuilder func platformFullScreenCover<C: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> C) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, content: content)
        #else
        self.sheet(isPresented: isPresented) { content().vortxDialogSurface() }
        #endif
    }

    /// Like `platformFullScreenCover`, but on macOS the presented content is sized to fill the screen
    /// so the player / trailer reads as a large, window-filling, in-app surface, NOT the tiny floating
    /// sheet a `.sheet` collapses to around full-bleed (`Color.black.ignoresSafeArea`) content with no
    /// intrinsic size. On iOS / iPadOS this is identical to `platformFullScreenCover` (the system
    /// already presents `fullScreenCover` edge-to-edge). Use this ONLY for media covers (player /
    /// trailer); ordinary form sheets (e.g. the profile editor) should stay on `platformFullScreenCover`.
    @ViewBuilder func platformFullScreenPlayerCover<Item: Identifiable, C: View>(
        item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
        requiresVacancy: @escaping (Item) -> Bool = { _ in false },
        @ViewBuilder content: @escaping (Item) -> C) -> some View {
        #if os(iOS)
        // The player and anything it presents are on screen: never inherit the covered shell's closed gate.
        self.fullScreenCover(item: item, onDismiss: onDismiss) { item in
            GeometryReader { viewport in
                content(item)
                    .environment(\.playerCoverBottomSafeArea, viewport.safeAreaInsets.bottom)
                    .environment(\.engineObservationActive, true)
            }
        }
        #else
        // macOS has no fullScreenCover, and a .sheet renders as a separate, mis-positioned window that
        // floats OUTSIDE the app (titlebar + nav chrome leak above the video, controls under the Dock).
        // Lift the player to the app window's ROOT via MacPlayerHost; MacRootPlayerOverlay (applied once
        // at the WindowGroup scene root, ABOVE any sheet) renders it full-window edge-to-edge. The bridge
        // only mirrors `item` into the host.
        self.background(MacPlayerCoverBridge(item: item, requiresVacancy: requiresVacancy, content: content))
        #endif
    }

    /// Like `platformFullScreenCover(isPresented:)`, but on macOS the content is hosted WINDOW-FILLING at
    /// the scene root (via MacProfileCoverHost / MacRootProfileCoverOverlay) instead of collapsing to a
    /// content-sized `.sheet`. Used for the launch "Who's watching?" picker so its card row (incl. the
    /// trailing Add Profile circle) is never clipped by a sheet's intrinsic width. UNLIKE the player cover
    /// this host does NOT hide the window chrome, so the macOS traffic lights stay live over the picker, and
    /// it uses a SEPARATE host so it never collides with a full-window player. On iOS / iPadOS this is a
    /// plain `.fullScreenCover`.
    @ViewBuilder func platformFullScreenRootCover<C: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> C) -> some View {
        #if os(iOS)
        self.fullScreenCover(isPresented: isPresented, content: content)
        #else
        self.background(MacProfileCoverBridge(isPresented: isPresented, content: content))
        #endif
    }
}

#if os(macOS)
/// Holds the macOS player view to present at the app window's ROOT. A SwiftUI `.sheet` on macOS becomes
/// a separate, mis-positioned window; this singleton lets the deep `platformFullScreenPlayerCover` call
/// sites hand their player up to `MacRootPlayerOverlay` so it fills the actual app window instead.
@MainActor
final class MacPlayerHost: ObservableObject {
    static let shared = MacPlayerHost()
    @Published var content: AnyView?
    /// Whether the player's controls are showing; the window buttons follow it while the player is up.
    @Published var chromeVisible = true
    /// Identity of the cover bridge currently presenting. Several call sites (Search, the detail page,
    /// Continue-Watching resume) each attach a bridge and all feed THIS one host, so a bridge must only
    /// ever clear the player IT put up, never one another bridge owns, and a bridge being torn down
    /// (e.g. its detail page popped while the player was up) must be able to clean up after itself.
    private var ownerID: UUID?
    func occupied(byOtherThan owner: UUID) -> Bool { content != nil && ownerID != owner }
    private init() {}

    func present(_ view: AnyView, owner: UUID) {
        ownerID = owner
        content = view
    }

    /// Clear the player only if `owner` is the one currently presenting; a stale bridge tearing down must
    /// not yank a player a newer bridge owns.
    func dismiss(owner: UUID) {
        guard ownerID == owner else { return }
        ownerID = nil
        content = nil
        chromeVisible = true
    }
}

/// Mirrors a player cover's `item` into `MacPlayerHost`: set the binding -> snapshot the player into the
/// host; clear it (or leave the view tree) -> remove it. A clear background so it lives in the call site's
/// view tree (so its `onChange` fires when the player closes) without drawing anything itself.
private struct MacPlayerCoverBridge<Item: Identifiable, C: View>: View {
    @Binding var item: Item?
    let requiresVacancy: (Item) -> Bool
    @ViewBuilder let content: (Item) -> C
    /// Stable per-instance identity (persisted across re-renders by @State) so the host knows which bridge
    /// owns the on-screen player and a torn-down bridge clears only its own; see MacPlayerHost.ownerID.
    @State private var ownerID = UUID()
    var body: some View {
        Color.clear
            .onChange(of: item?.id) { _, _ in sync() }
            .onAppear { if item != nil { sync() } }
            // If this bridge leaves the tree while its player is still up (e.g. a detail page popped via a
            // menu/keyboard path), clear the host so the overlay can't strand a player over the disabled app.
            .onDisappear { MacPlayerHost.shared.dismiss(owner: ownerID) }
    }
    private func sync() {
        if let item {
            // An explicit trailer can finish just before a poster or movie takes
            // the window. Recheck on the actual presentation turn as well.
            if requiresVacancy(item), MacPlayerHost.shared.occupied(byOtherThan: ownerID) {
                self.item = nil
                return
            }
            MacPlayerHost.shared.present(AnyView(content(item)), owner: ownerID)
        } else {
            MacPlayerHost.shared.dismiss(owner: ownerID)
        }
    }
}

/// Applied ONCE at the WindowGroup scene root (VortXiOSApp, macOS only) so it sits ABOVE any sheet
/// (SignIn / OpenLink) or cover: renders the active MacPlayerHost player full-window over the dimmed +
/// disabled app, and hides the window titlebar while it is up so no nav chrome floats over the video.
/// Full-window edge-to-edge, matching the v0.1.6 WebView build. The macOS twin of the tvOS root player.
struct MacRootPlayerOverlay: ViewModifier {
    @ObservedObject private var host = MacPlayerHost.shared
    func body(content: Content) -> some View {
        ZStack {
            content
                .opacity(host.content == nil ? 1 : 0)
                .disabled(host.content != nil)
            if let player = host.content {
                // Full-bleed black base UNDER the player, spanning every edge including the safe-area /
                // titlebar strip. In native fullscreen the window's (light) background otherwise bled
                // through wherever the player did not paint - the "white gap bottom-left" report. A black
                // backdrop across the whole window makes the surface read edge-to-edge no matter what the
                // player view's own bounds are, so nothing but video (or letterbox black) ever shows.
                ZStack {
                    Color.black.ignoresSafeArea(.all)
                    player
                        .ignoresSafeArea(.all)
                        // Hoisted beside the app shell, so the shell's accent tint never reached the
                        // player's panels, toggles and spinners; carry it here.
                        .tint(Theme.Palette.accent)
                }
                .ignoresSafeArea(.all)
                .background(MacPlayerChromeHider())
            }
        }
    }
}

/// While the root player overlay is up, hide the window's title + toolbar so the hoisted nav chrome
/// (back button, title, the Search field) cannot float in a strip above the video. Restored on dismiss.
/// Deliberately does NOT touch `styleMask` / `.fullSizeContentView`: reassigning the styleMask on restore
/// collapsed the window to its minimum size (observed on-device). Only title + toolbar visibility are
/// toggled, which leaves a thin traffic-light strip at top but never resizes the window.
private struct MacPlayerChromeHider: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        let c = context.coordinator
        // The window isn't attached yet, so defer one runloop turn to find + mutate it. If the view is
        // dismantled BEFORE this runs (rapid present-then-dismiss in the same cycle), `c.cancelled` is
        // already set, so we bail without hiding the titlebar; otherwise we'd hide it with nothing left
        // to restore it and the window would lose its titlebar permanently.
        DispatchQueue.main.async { [weak view, c] in
            guard !c.cancelled, let host = view?.window else { return }
            c.host = host
            c.savedTitleVisibility = host.titleVisibility
            c.savedTitlebarTransparent = host.titlebarAppearsTransparent
            host.titleVisibility = .hidden
            host.titlebarAppearsTransparent = true
            // Windowed: the traffic lights stay in MacWindowControls' own host (never the titlebar container,
            // whose material drew the grey band of FINDING 7) and fade with the player's controls, so they
            // come back whenever the pointer moves. Full screen keeps the chain collapsed: AppKit's full-screen
            // titlebar would also reveal the app's navigation toolbar over the video.
            c.follow(host)
            c.titlebarObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.didUpdateNotification, object: host, queue: .main
            ) { [weak c] _ in
                // NotificationCenter's callback is nonisolated even with queue: .main. Carry only
                // this original coordinator into the owner turn; dismantle revokes it before restore.
                DispatchQueue.main.async { [weak c] in
                    guard let c, !c.cancelled, let host = c.host,
                          MacPlayerHost.shared.content != nil, host.styleMask.contains(.fullScreen) else { return }
                    c.collapseTitlebar(host)
                }
            }
            // DO NOT toggle `host.toolbar?.isVisible`. That NSToolbar is OWNED by SwiftUI's ToolbarBridge;
            // mutating its visibility here corrupts the bridge, so the NEXT SwiftUI-driven toolbar rebuild
            // (navigating into a Settings sub-screen after the player has been up) crashed in
            // -[NSToolbar _insertNewItemWithItemIdentifier:...] (EXC_BREAKPOINT). Live-repro'd 2026-07-05:
            // play -> close -> open "VortX account & sync" crashed; a fresh navigation never did. The
            // transparent titlebar + hidden title already keep chrome off the full-window player cover.
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.cancelled = true   // stops a not-yet-run makeNSView async block from hiding the titlebar
        if let obs = coordinator.titlebarObserver {
            // Stop re-asserting the collapse BEFORE we restore, so the observer cannot re-hide what we unhide.
            NotificationCenter.default.removeObserver(obs)
            coordinator.titlebarObserver = nil
        }
        coordinator.chromeSubscription = nil
        guard let host = coordinator.host else { return }
        if !host.styleMask.contains(.fullScreen) { MacWindowControls.setVisible(true, in: host) }
        host.titleVisibility = coordinator.savedTitleVisibility
        host.titlebarAppearsTransparent = coordinator.savedTitlebarTransparent
        // Restore the titlebar chain we collapsed. With the player gone (content == nil), MacWindowChrome's
        // didUpdate observer + its delayed re-applies then bring the traffic lights fully back.
        for node in coordinator.collapsedNodes { node.view.isHidden = node.wasHidden }
        coordinator.collapsedNodes.removeAll()
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    @MainActor
    final class Coordinator {
        var host: NSWindow?
        var cancelled = false
        var savedTitleVisibility: NSWindow.TitleVisibility = .visible
        var savedTitlebarTransparent = false
        var savedToolbarVisible: Bool?
        // Titlebar-chain nodes (NSTitlebarView / NSTitlebarContainerView) we collapsed, with their prior
        // isHidden so dismantle restores them exactly. See collapseTitlebar(_:).
        var collapsedNodes: [(view: NSView, wasHidden: Bool)] = []
        // Re-assert observer that keeps the chain collapsed while the player is up in full screen.
        var titlebarObserver: NSObjectProtocol?
        var chromeSubscription: AnyCancellable?

        /// Windowed: fade the window buttons with the player's controls. The host owns all publisher
        /// writes on MainActor. Keep the existing queued delivery, checking this receiver's lifetime
        /// again after the queue boundary rather than assuming a scheduler confers actor isolation.
        func follow(_ window: NSWindow) {
            MacWindowControls.restore(in: window, visible: MacPlayerHost.shared.chromeVisible)
            chromeSubscription = MacPlayerHost.shared.$chromeVisible.removeDuplicates()
                .sink { [weak self, weak window] visible in
                    DispatchQueue.main.async { [weak self, weak window] in
                        guard let self, !self.cancelled, let window, !window.styleMask.contains(.fullScreen) else { return }
                        MacWindowControls.setVisible(visible, in: window)
                    }
                }
        }

        /// Hide the whole titlebar chain from the traffic-light buttons up to (but not including) the theme
        /// frame, exactly the chain MacWindowChrome.apply force-resurrects, reversing it. Only `isHidden`
        /// is touched (never styleMask or frame height): hiding a view cannot resize the window, and the grey
        /// band is the NSTitlebarContainerView's NSVisualEffectView material, which stops drawing once the
        /// container is hidden. Each node's prior state is recorded ONCE so dismantle restores it; a fresh
        /// fullscreen container seen on a later re-assert is recorded fresh and harmlessly restored too.
        /// (Hiding the container also hides the traffic lights during playback, which is the correct full-bleed
        /// behavior; the player exposes its own close/chevron control.)
        func collapseTitlebar(_ window: NSWindow) {
            let stop = window.contentView?.superview
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                var node: NSView? = window.standardWindowButton(kind)?.superview
                while let v = node, v !== stop {
                    if !collapsedNodes.contains(where: { $0.view === v }) {
                        collapsedNodes.append((v, v.isHidden))
                    }
                    if !v.isHidden { v.isHidden = true }
                    node = v.superview
                }
            }
        }
    }
}

/// Holds the macOS "Who's watching?" picker to present WINDOW-FILLING at the app window's ROOT, the same
/// hoist trick MacPlayerHost uses for the player. A DEDICATED singleton (not MacPlayerHost) so the picker
/// and a full-window player can never clobber one another's hosted view, and so the picker path never runs
/// the player's chrome-hider, so the traffic lights stay live over the picker.
@MainActor
final class MacProfileCoverHost: ObservableObject {
    static let shared = MacProfileCoverHost()
    @Published var content: AnyView?
    /// Identity of the bridge currently presenting, so a stale bridge tearing down clears only its own view.
    private var ownerID: UUID?
    private init() {}

    func present(_ view: AnyView, owner: UUID) {
        ownerID = owner
        content = view
    }

    func dismiss(owner: UUID) {
        guard ownerID == owner else { return }
        ownerID = nil
        content = nil
    }
}

/// Mirrors the picker cover's `isPresented` into MacProfileCoverHost: true -> snapshot the picker into the
/// host; false (or leaving the view tree) -> clear it. A clear background, like MacPlayerCoverBridge, so it
/// lives in the call site's view tree without drawing anything itself.
private struct MacProfileCoverBridge<C: View>: View {
    @Binding var isPresented: Bool
    @ViewBuilder let content: () -> C
    /// Stable per-instance identity (persisted across re-renders by @State) so a torn-down bridge clears
    /// only its own hosted view (see MacProfileCoverHost.ownerID).
    @State private var ownerID = UUID()
    var body: some View {
        Color.clear
            .onChange(of: isPresented) { _, _ in sync() }
            .onAppear { if isPresented { sync() } }
            .onDisappear { MacProfileCoverHost.shared.dismiss(owner: ownerID) }
    }
    private func sync() {
        if isPresented {
            MacProfileCoverHost.shared.present(AnyView(content()), owner: ownerID)
        } else {
            MacProfileCoverHost.shared.dismiss(owner: ownerID)
        }
    }
}

/// Applied ONCE at the WindowGroup scene root (macOS only), a sibling of MacRootPlayerOverlay: renders the
/// active MacProfileCoverHost picker full-window over the dimmed + disabled app. UNLIKE the player overlay
/// it does NOT hide the window titlebar / traffic lights (no MacPlayerChromeHider), so the picker reads as a
/// normal window that just happens to fill with the "Who's watching?" surface. The picker's own PIN gate
/// and profile-editor / sign-in sheets present ABOVE this, as they attach to the window.
struct MacRootProfileCoverOverlay: ViewModifier {
    @ObservedObject private var host = MacProfileCoverHost.shared
    func body(content: Content) -> some View {
        ZStack {
            content
                .opacity(host.content == nil ? 1 : 0)
                .disabled(host.content != nil)
            if let picker = host.content {
                picker.ignoresSafeArea(.all)
                    .tint(Theme.Palette.accent)
            }
        }
    }
}
#endif


extension View {
    func episodePlayerCover<Item: Identifiable, Player: View>(
        item: Binding<Item?>, willChooseSources: @escaping () -> Void = {},
        requiresVacancy: @escaping (Item) -> Bool = { _ in false },
        @ViewBuilder player: @escaping (Item) -> Player
    ) -> some View {
        modifier(EpisodePlayerCover(item: item, willChooseSources: willChooseSources,
                                    requiresVacancy: requiresVacancy, player: player))
    }
}

/// The player is lifted above the window on Mac and presented in a cover on iOS. Navigate from the
/// original stack only after its exact player has left, including when it was launched from Home.
private struct EpisodePlayerCover<Item: Identifiable, Player: View>: ViewModifier {
    @Binding var item: Item?
    let willChooseSources: () -> Void
    let requiresVacancy: (Item) -> Bool
    let player: (Item) -> Player
    @ObservedObject private var gate = FullscreenPlaybackGate.shared
    @State private var pending: PlayerDestination?
    @State private var dismissed = false
    @State private var destination: PlayerDestination?

    func body(content: Content) -> some View {
        content
            .platformFullScreenPlayerCover(item: $item, onDismiss: playerDismissed, requiresVacancy: requiresVacancy) { launch in
                player(launch)
                    .environment(\.chooseEpisodeSources, { stage(.sources($0), for: launch) })
                    .environment(\.choosePlayerTitle, { stage(.title($0), for: launch) })
                    .environment(\.offerPostPlay, { stage(.postPlay($0), for: launch) })
            }
            .onValueChange(of: item?.id) { id in
                if id != nil {
                    pending = nil
                    dismissed = false
                } else {
                    #if os(macOS)
                    playerDismissed()
                    #else
                    presentIfReady()
                    #endif
                }
            }
            .onValueChange(of: gate.activePlayers) { _ in presentIfReady() }
            .navigationDestination(isPresented: destinationBinding) {
                if let destination {
                    destination.page
                        .environment(\.engineObservationActive, true)
                        .environment(\.watchPartyPage, nil)
                }
            }
    }

    private func stage(_ request: PlayerDestination, for launch: Item) -> Bool {
        guard item?.id == launch.id, pending == nil, destination == nil, request.canPresent else { return false }
        pending = request
        dismissed = false
        willChooseSources()
        return true
    }

    private var destinationBinding: Binding<Bool> {
        let expected = destination?.id
        return Binding(get: { destination != nil }, set: { visible in
            if !visible, destination?.id == expected { destination = nil }
        })
    }

    private func playerDismissed() {
        dismissed = true
        presentIfReady()
    }

    private func presentIfReady() {
        guard dismissed, let request = pending, item == nil, !gate.playerActive else { return }
        pending = nil
        if request.canPresent { destination = request }
    }
}
