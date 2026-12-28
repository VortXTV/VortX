import SwiftUI
#if os(iOS)
import UIKit
#endif

#if CINEMA_UI_SMOKE_RENDERER
// The regular app entry point is intentionally excluded from the offline renderer. These are the two
// platform-neutral bridge declarations iOSRootView's macOS layout references while it is compiled as a
// real production view tree; neither starts an account, player, or window lifecycle.
enum MacCommands {
    static let tabRequest = Notification.Name("stremiox.macCommands.tabRequest")
    enum Destination: Int { case home, discover, live, library, search, addons, settings }
    static func go(_ destination: Destination) {
        NotificationCenter.default.post(name: tabRequest, object: nil, userInfo: ["tab": destination.rawValue])
    }
}

#if os(macOS)
@MainActor
final class MacSearchBridge: ObservableObject {
    static let shared = MacSearchBridge()
    private init() {}
    @Published var pending: SearchHistoryStore.Submission?
}
#endif
#endif

#if !CINEMA_UI_SMOKE_RENDERER

/// Native iPhone / iPad entry point. Boots the SAME stremio-core engine + embedded server as the
/// Apple TV app (no web host), then hands off to the native SwiftUI UI. Mirrors VortXTVApp's
/// engine/server/profile wiring; the UI layer (SourcesiOS) is touch-native instead of focus-driven.
///
/// 0.3.0 Track 1, built incrementally: this scaffold proves the shared engine layer compiles and
/// the Rust⇄Swift FFI links on iOS (the schema-version log is the smoke check). Screens land one
/// by one on top of this shell.
@main
struct VortXiOSApp: App {
    // Initialized only when the window mounts its account-backed shell.
    private static let account = StremioAccount()
    @Environment(\.scenePhase) private var scenePhase
    /// The account-backed shell mounts after the launch splash.
    @State private var splashFinished = false
    @State private var shellReady = false

    // macOS only: the embedded streaming server runs as a `node` CHILD PROCESS (MacNodeServer),
    // and Foundation does NOT kill that child when the app quits; it would be reparented to
    // launchd and keep holding port 11470, accumulating orphans across launches. An app-delegate
    // gives us the one reliable "the app is really quitting" hook (applicationWillTerminate),
    // which scenePhase .background/.inactive does NOT provide on macOS; those fire on ordinary
    // window/focus changes, so killing the server there would wrongly stop it mid-use.
    #if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    #endif

    // iOS / iPadOS: an app delegate that reports the current allowed-orientation mask, so the player can
    // force landscape (rotating even when the user has rotation lock on) and the rest of the app rotates
    // freely again on exit. See OrientationAppDelegate / PlayerOrientation at the bottom of this file.
    #if os(iOS)
    @UIApplicationDelegateAdaptor(OrientationAppDelegate.self) private var orientationDelegate
    #endif

    /// STANDALONE ENGINE SERVER. Evaluated before `init()` runs, because a stored property's initializer is the
    /// earliest point this app can act. With `--engine-daemon` on the command line (or VORTX_ENGINE_DAEMON=1 in
    /// the environment) this starts the engine host, drops the dock icon, and then NEVER RETURNS: the process
    /// serves the network from the main dispatch queue and no interface is ever built. That is what makes it
    /// launchd-able as a background service rather than an app somebody has to remember to open.
    ///
    /// Not returning is the mechanism, and it is not a shortcut. SwiftUI's `SceneBuilder` has no support for
    /// conditionals, so there is no way to express "build no scene today" in `body`. Blocking here instead means
    /// AppKit's own run loop is simply never started, which for a headless service is the correct outcome: what
    /// the listener and the signal sources actually need is a serviced main queue, not an NSApplication.
    ///
    /// In every ordinary launch this is one string comparison that returns false.
    #if os(macOS)
    private let runningAsEngineDaemon = VortXEngineDaemon.bootIfRequested()
    #endif

    init() {
        // Self-capture crashes into the exportable diagnostic log FIRST, before anything else can fault.
        // The owner cannot easily pull .ips reports off a sideloaded device, so the app writes its own: a
        // crash records a marker, the next launch folds it into the exportable log. See VortXCrashReporter.
        VortXCrashReporter.install()
        DispatchQueue.global(qos: .utility).async {
            DiagnosticExportFiles.expire(in: FileManager.default.temporaryDirectory)
        }
        #if os(iOS)
        GoogleCastManager.configure()
        #endif
        // Prior-launch termination evidence (jetsam vs watchdog vs clean exit). See TerminationReceipt.
        TerminationReceipt.install()
        // Always-on main-thread stall lines (over 100 ms, rate-limited) in the exportable diagnostics log.
        MainThreadHangWatchdog.install()
        // Gated diagnostic logging: starts the once-a-second heartbeat only when VORTX_PROBE=1 or the
        // Settings toggle is on, then narrates the boot. No-op (and no cost) otherwise.
        VXProbeHeartbeat.start()
        VXProbe.log("boot", "VortX launched probe=\(VXProbe.enabled)")
        // Offline mode (#120): start the process-wide connectivity monitor before the shell mounts, so
        // its FIRST verdict (launchOffline) is ready to route an offline launch to Downloads / Settings
        // and the shell's "You're offline" banner tracks the live (debounced) state.
        ConnectivityMonitor.shared.start()
        // The account boundary also asks the local engine to forget its book of usenet releases.
        UsenetLocalResolver.installAccountBoundaryForget()
        #if !VORTX_NO_EMBEDDED_SERVER
        if !PlaybackSettings.torrentsDisabled,
           !ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            NodeServer.startIfNeeded()
            // The lifecycle entry point starts exactly the selected transport.
            Task.detached(priority: .utility) { await StremioServer.applyServerConfig() }
        }
        #endif
        #if os(macOS)
        // The app-side toggle is persisted, so an ordinary launch must restore the listener without requiring
        // the owner to flip it off and on. Daemon mode never reaches this initializer after its boot takes over.
        VortXEngineHost.shared.startIfEnabledAsync()
        #endif
        // Install the dedicated, large image URLCache BEFORE any poster loads. The default shared cache is
        // far too small to hold a catalog page of posters, which was the root of the "half the posters stay
        // blank + the app is laggy on open" report (constant re-fetch through the tiny shared cache).
        PosterImageLoader.configureSharedCache()
        // Safety sweep: clear any leftover libmpv on-disk streaming cache from a previous run. The
        // player wipes it on a genuine exit, but a crash mid-playback could leave bytes behind; this
        // guarantees a fresh, bounded start so the configurable cache can never accumulate unbounded.
        // Detached so the directory scan + delete (multi-GB after a crash) never blocks launch.
        Task.detached(priority: .utility) { DiskCacheSetting.clearCache() }
        // Publish whether the user has their own usenet provider configured, so bare-NZB rows are tappable
        // from launch (before the Settings screen is ever opened). One Keychain read; no-op if unset.
        UsenetProviderStore.refreshAvailability()
    }

    private func startCore() {
        CoreBridge.shared.start()
        NSLog("%@", "[StremioX-iOS] stremio-core schema version = \(CoreBridge.shared.schemaVersion)")
    }

    private func startShellIfReady(_ phase: ScenePhase) {
        guard splashFinished, !shellReady else { return }
        #if os(macOS)
        guard phase != .background else { return }
        #else
        guard phase == .active else { return }
        #endif
        startCore()
        shellReady = true
    }

    private struct WindowShell: View {
        let launchReady: Bool
        let scenePhase: ScenePhase
        @ObservedObject var account: StremioAccount
        @StateObject private var core = CoreBridge.shared
        @StateObject private var sync = VortXSyncManager.shared

        var body: some View {
            iOSRootView(launchReady: launchReady)
                // ScenePhase's initial value does not necessarily emit a change on cold launch. Starting here
                // closes that gap; UpdateChecker makes repeated root/scene calls idempotent and single-flight.
                .onAppear { UpdateChecker.shared.startMonitoring() }
                .onValueChange(of: scenePhase) { phase in   // preserves the iOS 16 deployment floor
                    if phase == .active {
                        UpdateChecker.shared.startMonitoring()
                        InfuseReturnCoordinator.applyReturned()   // a position Infuse reported before VortX was ready
                        // RemoteConfig had NO foreground pull: `refreshIfForegroundDue` existed with zero
                        // call sites anywhere in the repo, so the only refreshes were the cold-launch fetch
                        // and the 6-hourly periodic Task, whose sleep does not advance while the process is
                        // suspended. Users routinely never fully quit the app, so a device could hold a
                        // stale config (and therefore a stale KILL SWITCH) indefinitely. Throttled to once
                        // per 30 minutes inside the actor, detached so it cannot delay this hook, and
                        // fail-soft by construction (refresh never throws and keeps last-good on any error).
                        Task.detached(priority: .utility) { await RemoteConfig.shared.refreshIfForegroundDue() }
                        Task {
                            await VortXSyncManager.shared.syncDown()      // pull other devices' changes on foreground
                            // Account-owns-everything: if the engine is degraded (no stream add-on),
                            // hydrate the VortX account's owned add-ons + library so the lists never read
                            // zero on foreground. Idempotent + never-zero guarded inside the sync manager.
                            if CoreBridge.shared.hasNoUserStreamAddon {
                                await VortXSyncManager.shared.hydrateEngineFromOwnedAddons()
                            }
                            VortXSyncManager.shared.requestSyncSoon()     // then push THIS device's state (incl. the library + add-ons mirror) so the web dashboard repopulates on open, not only on background
                        }
                        VortXSyncManager.shared.startRealtime()   // SyncRoom WebSocket + while-active poll (real-time pull)
                    } else {
                        UpdateChecker.shared.stopMonitoring()
                    }
                    if phase == .background {
                        // Drop the memoized YouTube-trailer range-proxy listener: iOS can reclaim its bound
                        // loopback port across a suspension, and the proxy caches the port once, so every hero
                        // preview trailer fails after a resume until it rebinds. proxied() rebinds lazily on the
                        // next preview, so this just clears the stale listener/port.
                        VXTrailerProxy.shared.invalidate()
                        VortXSyncManager.shared.stopRealtime()   // drop the socket + poll while suspended
                        // push profiles + settings under a background-task grace window so a just-made library
                        // removal / rewind survives a sideload-update process kill (CW resurrection fix).
                        VortXSyncManager.shared.syncUpOnBackground()
                    }
                }
                .onValueChange(of: sync.isSignedIn) { signedIn in   // preserves the iOS 16 deployment floor
                    // A VortX sign-in from ANY entry point (password, create, recover, QR approve) must
                    // restore add-ons + owner library WITHOUT waiting for a background/foreground cycle:
                    // adopt() hydrates at the sign-in chokepoint, and this root-level hook re-runs the
                    // degraded-engine check once the signed-in flag flips, catching an adopt-time pass
                    // that raced the engine still booting. Never-zero guarded inside the manager (a
                    // .failed/.empty pull does nothing; install-only union; library recovery only when
                    // the engine POSITIVELY reports an empty account library).
                    guard signedIn else { return }
                    Task {
                        if CoreBridge.shared.hasNoUserStreamAddon {
                            await VortXSyncManager.shared.hydrateEngineFromOwnedAddons()
                        }
                    }
                }
                .onAppear {
                    // Cold-launch pull: the initial scenePhase == .active on a fresh process does NOT fire
                    // .onChange(of: scenePhase), so nothing opens the sync channel on launch. Open it now so a
                    // relaunch / reinstall pulls the account's real profile immediately instead of waiting for
                    // the first real foreground transition. Idempotent (guards isSignedIn + !realtimeActive)
                    // and it already performs an immediate syncDown().
                    VortXSyncManager.shared.startRealtime()
                    InfuseReturnCoordinator.applyReturned()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                        ProfileStore.shared.bootstrapSync()
                    }
                    // Reconnect any offline download still running from a previous launch: a background
                    // AVAssetDownloadURLSession / .background byte session keeps its tasks alive after the
                    // app is killed, but the new process has empty task<->record maps, so pause/cancel would
                    // silently no-op until we re-adopt them. Idempotent + fail-soft; a no-op when there are
                    // no in-flight downloads. (The background-relaunch path also calls this via
                    // adoptBackgroundEvents, but that only fires when iOS wakes us to deliver FINISHED events,
                    // not on an ordinary user-tapped launch.)
                    DownloadManager.shared.reconnectInFlightDownloads()
                    if core.library == nil { core.loadLibrary() }   // so the F5 sweep below has data to work with
                    // Account-owns-everything launch wiring (additive, fail-soft):
                    //  - hydrate the engine from the VortX account's owned add-ons when it boots degraded
                    //    (no stream add-on), so a logged-out / post-update device never shows zero;
                    //  - snapshot-on-import ONCE on an already-synced device that has add-ons but has never
                    //    anchored ownership (addonsOwnedAt unset), so existing users get auto-migrated.
                    // Both are no-ops when signed out / unreachable (never-zero guarded inside the manager).
                    Task { @MainActor in
                        if CoreBridge.shared.hasNoUserStreamAddon {
                            await VortXSyncManager.shared.hydrateEngineFromOwnedAddons()
                        }
                        if !CoreBridge.shared.addons.isEmpty,
                           await VortXSyncManager.shared.ownedAddonsNeverSnapshotted() {
                            await VortXSyncManager.shared.snapshotOwnedFromEngine()
                        }
                    }
                }
                .task(id: core.library?.catalog.count ?? 0) {
                    // F5 library-wide sweep: once the library is loaded, schedule the next-episode alert for
                    // EVERY series in it, not just the ones the user opens (alerts are on by default). Re-runs
                    // when the library count changes; each series holds a single pending request, so the whole
                    // sweep stays under iOS's 64 pending-notification cap.
                    let series = (core.library?.catalog ?? []).filter { $0.type == "series" }
                    guard NewEpisodeNotifications.isEnabled, !series.isEmpty else { return }
                    let names = Dictionary(series.map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
                    let bases = account.addons.filter { $0.providesMeta }.map(\.baseUrl)
                    await NewEpisodeNotifications.sweepLibrary(seriesIDs: series.map(\.id), seriesNames: names, metaBases: bases)
                }
                // macOS: present the player full-window at the scene ROOT (above the dimmed app), not as a
                // separate floating window. The overlay is applied HERE, INSIDE the environmentObjects
                // below, so those objects wrap the overlay's ZStack and the hoisted player (a sibling of
                // the root content, fed through MacPlayerHost) inherits CoreBridge / StremioAccount /
                // ThemeManager. Injecting them deeper than the overlay crashed the player the instant it
                // launched: the hoisted AnyView read an @EnvironmentObject that was not one of its
                // ancestors, so SwiftUI hit EnvironmentObject.error() (a fatal assertion, SIGTRAP). See
                // MacRootPlayerOverlay / MacPlayerHost in PlatformModifiers.
                #if os(macOS)
                .modifier(MacRootPlayerOverlay())
                // Sibling of the player overlay (same reason it sits INSIDE the environmentObjects below:
                // the hoisted "Who's watching?" picker reads ProfileStore / StremioAccount / CoreBridge /
                // ThemeManager). Renders the picker WINDOW-FILLING at the scene root without hiding the
                // window chrome, so the trailing Add Profile circle is never clipped by a content-sized
                // sheet. See MacRootProfileCoverOverlay / MacProfileCoverHost in PlatformModifiers.
                .modifier(MacRootProfileCoverOverlay())
                #endif
                .environmentObject(account)
                .environmentObject(core)
                .environmentObject(ThemeManager.shared)
                .environmentObject(ProfileStore.shared)
                .environmentObject(VortXSyncManager.shared)
                // Tint the whole scene so system chrome inside separately-presented sheets (SignIn /
                // OpenLink) and the ProfileEditor cover renders the app accent, not system blue.
                .modifier(LocalThemeHost())
        }
    }

    private func windowContent() -> some View {
        launchContent {
            WindowShell(launchReady: shellReady, scenePhase: scenePhase, account: Self.account)
        }
        // Keep the URL receiver active while the shell is still unmounted. Infuse's return comes first; a VortX
        // link is parked for the shell, which opens its title page once the profile is settled.
        .onOpenURL { url in
            if InfuseReturnCoordinator.handle(url, applyImmediately: shellReady) { return }
            VortXLinkInbox.shared.receive(url)
        }
        // The open window takes every link. Without this a Mac, or an iPad with several windows, opens a new window
        // for each link that arrives, and each would show the same title page.
        .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        .onValueChange(of: splashFinished) { _ in startShellIfReady(scenePhase) }
        .onValueChange(of: scenePhase) { phase in
            // Keep termination evidence current even while the splash is on screen.
            switch phase {
            case .active: TerminationReceipt.note(phase: TerminationReceiptPolicy.phaseActive)
            case .inactive: TerminationReceipt.note(phase: TerminationReceiptPolicy.phaseInactive)
            case .background: TerminationReceipt.note(phase: TerminationReceiptPolicy.phaseBackground)
            @unknown default: break
            }
            #if os(iOS) && !VORTX_NO_EMBEDDED_SERVER
            // The in-process server starts before the shell, so handle suspension here as well.
            if phase == .active { VortxNativeServer.startIfNeeded() }
            if phase == .background { VortxNativeServer.stopOnBackground() }
            #endif
            startShellIfReady(phase)
        }
        .preferredColorScheme(.dark)
        #if os(macOS)
        .frame(minWidth: 900, minHeight: 600)
        // Keep the existing hidden-toolbar workaround and traffic lights during both launch phases.
        .toolbar(.hidden, for: .windowToolbar)
        .background(MacWindowChrome())
        #endif
    }

    @ViewBuilder private func launchContent<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if shellReady {
            content()
        } else if splashFinished {
            SplashView.canvas.ignoresSafeArea()
        } else {
            // Account initialization and checkpoint restoration can do synchronous work on the
            // main actor. Start the core and mount the account-backed shell after the splash.
            SplashView {
                splashFinished = true
            }
            .ignoresSafeArea()
            .visualEffectsRoot()
        }
    }

    var body: some Scene {
        WindowGroup { windowContent() }
        // macOS opens the window at a real default size (the deployment target is macOS 14, so
        // .defaultSize / .windowResizability, macOS 13+, are available), and .contentMinSize lets
        // the user shrink it only down to the root's min frame above, never to nothing.
        #if os(macOS)
        .defaultSize(width: 1280, height: 820)
        .windowResizability(.contentMinSize)
        // `.hiddenTitleBar` is LOAD-BEARING for the NSToolbar crash: AppKit never stands up the
        // titlebar/toolbar host at window creation, so `_insertNewItemWithItemIdentifier` has nothing
        // to insert into even when SwiftUI's toolbar bridge (e.g. a NavigationStack back button across
        // the seven simultaneously-mounted stacks) publishes items. Build 145 switched this to
        // `.titleBar` to restore the traffic lights and the crash came straight back; the buttons are
        // instead restored by MacWindowChrome below, which keeps `.titled` in the styleMask and unhides
        // the standard window buttons over the full-size content. Never switch back to `.titleBar`.
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) { }
            // Settings remains an in-window destination on Mac. Replacing the system command keeps
            // Cmd-, on the floating navigation route instead of opening a second SwiftUI Settings
            // scene with its own window chrome.
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") { MacCommands.go(.settings) }
                    .keyboardShortcut(",", modifiers: .command)
            }
            CommandGroup(after: .appInfo) {
                Button("Check for Updates...") { UpdateChecker.shared.checkNow() }
            }
            CommandMenu("Go") {
                Button("Home")     { MacCommands.go(.home) }.keyboardShortcut("1", modifiers: .command)
                Button("Discover") { MacCommands.go(.discover) }.keyboardShortcut("2", modifiers: .command)
                Button("Live TV")  { MacCommands.go(.live) }.keyboardShortcut("3", modifiers: .command)
                Button("Library")  { MacCommands.go(.library) }.keyboardShortcut("4", modifiers: .command)
                Button("Add-ons")  { MacCommands.go(.addons) }.keyboardShortcut("5", modifiers: .command)
                Divider()
                Button("Search")   { MacCommands.go(.search) }.keyboardShortcut("f", modifiers: .command)
            }
        }
        #endif
    }
}

/// macOS menu-bar command bridge. The menu commands live at the SwiftUI `Scene` level, outside the
/// view tree, so they cannot touch iOSRootView's `@State tab` directly; they post a notification the
/// root view observes and maps to its tab selection. Tiny and platform-neutral so it compiles on every
/// SourcesiOS target even though only macOS builds a menu bar.
enum MacCommands {
    /// Posted with a `tab` userInfo `Int` matching `iOSRootView.Tab.rawValue`.
    static let tabRequest = Notification.Name("stremiox.macCommands.tabRequest")

    /// Menu destinations. Raw values MUST mirror iOSRootView.Tab's order
    /// (home, discover, live, library, search, addons, settings).
    enum Destination: Int { case home, discover, live, library, search, addons, settings }

    static func go(_ destination: Destination) {
        NotificationCenter.default.post(name: tabRequest, object: nil, userInfo: ["tab": destination.rawValue])
    }
}

#if os(macOS)
import AppKit

/// Hands a query typed in the persistent macOS top bar (iOSRootView.macTopBar) to whichever screen
/// hosts the engine search (the Search tab, or Discover in merged mode). A `@Published` value, not a
/// notification, because the target screen may be LAZILY mounted on its first visit: the mount happens
/// a render after the tab switch, and `onReceive` of a published value still delivers the pending query
/// to the newly-mounted screen, where a notification posted pre-mount would be lost.
@MainActor
final class MacSearchBridge: ObservableObject {
    static let shared = MacSearchBridge()
    private init() {}
    /// The query awaiting consumption; the consuming screen runs it and resets this to nil.
    @Published var pending: SearchHistoryStore.Submission?
}

/// Hosts the original traffic-light buttons above full-size content without reviving the collapsed
/// SwiftUI titlebar. `.hiddenTitleBar` and the hidden window toolbar remain the NSToolbar crash guard.
private struct MacWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowAccessor {
        let view = WindowAccessor(frame: .zero)
        view.windowChanged = { [coordinator = context.coordinator] in coordinator.attach(to: $0) }
        return view
    }

    func updateNSView(_ nsView: WindowAccessor, context: Context) {
        context.coordinator.attach(to: nsView.window)
    }

    static func dismantleNSView(_ nsView: WindowAccessor, coordinator: Coordinator) {
        nsView.windowChanged = nil
        coordinator.attach(to: nil)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class WindowAccessor: NSView {
        var windowChanged: ((NSWindow?) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            windowChanged?(window)
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// Attachment is driven by the actual NSView lifecycle, including reattachment after a window
    /// swap. Fullscreen hands the buttons back to AppKit before its titlebar transition begins.
    @MainActor final class Coordinator: NSObject {
        private weak var observed: NSWindow?
        private var inFullScreenTransition = false
        private var transitionGeneration = 0

        deinit { NotificationCenter.default.removeObserver(self) }

        @MainActor func attach(to window: NSWindow?) {
            if observed !== window {
                NotificationCenter.default.removeObserver(self)
                observed = window
                inFullScreenTransition = false
                transitionGeneration += 1
                if let window {
                    for name in [NSWindow.didUpdateNotification, NSWindow.didResizeNotification,
                                 NSWindow.willEnterFullScreenNotification, NSWindow.didEnterFullScreenNotification,
                                 NSWindow.didExitFullScreenNotification] {
                        NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)),
                                                               name: name, object: window)
                    }
                }
            }
            guard let window else { return }
            apply(to: window)
            Self.probe(window)
        }

        @objc private func windowChanged(_ note: Notification) {
            guard let window = observed else { return }
            if note.name == NSWindow.willEnterFullScreenNotification {
                inFullScreenTransition = true
                transitionGeneration += 1
                let generation = transitionGeneration
                MacWindowControls.prepareForFullScreen(in: window)
                // Failed entry has only an NSWindowDelegate callback, owned by SwiftUI. Recover a
                // cancelled attempt without replacing that delegate or leaving controls suspended.
                DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self, weak window] in
                    guard let self, let window, self.observed === window,
                          self.transitionGeneration == generation,
                          !window.styleMask.contains(.fullScreen) else { return }
                    self.inFullScreenTransition = false
                    self.apply(to: window)
                }
            } else {
                if note.name == NSWindow.didEnterFullScreenNotification || note.name == NSWindow.didExitFullScreenNotification {
                    inFullScreenTransition = false
                    transitionGeneration += 1
                }
                apply(to: window)
            }
        }

        #if DEBUG
        private static var didProbe = false
        #endif

        /// Debug-only field diagnostic for the owner's "no traffic lights" report. At most one hierarchy
        /// snapshot is emitted per process so repeated SwiftUI representable updates stay cheap.
        private static func probe(_ window: NSWindow?) {
            #if DEBUG
            guard !didProbe, let window else { return }
            didProbe = true
            var lines = ["styleMask=\(window.styleMask.rawValue) titleVis=\(window.titleVisibility.rawValue) transparent=\(window.titlebarAppearsTransparent)"]
            for kind: NSWindow.ButtonType in [.closeButton, .miniaturizeButton, .zoomButton] {
                guard let b = window.standardWindowButton(kind) else {
                    lines.append("btn \(kind.rawValue): NIL"); continue
                }
                var chain = "btn \(kind.rawValue): hidden=\(b.isHidden) alpha=\(b.alphaValue) frame=\(NSStringFromRect(b.frame))"
                if let frameView = window.contentView?.superview {
                    let center = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: frameView)
                    chain += " hit=\(frameView.hitTest(center) === b)"
                }
                var v: NSView? = b.superview
                var depth = 0
                while let s = v, depth < 3 {
                    chain += " | sup\(depth)[\(type(of: s))] hidden=\(s.isHidden) alpha=\(s.alphaValue) frame=\(NSStringFromRect(s.frame))"
                    v = s.superview; depth += 1
                }
                lines.append(chain)
            }
            NSLog("[macchrome] %@", lines.joined(separator: "\n"))
            #endif
        }

        @MainActor private func apply(to window: NSWindow) {
            // Keep AppKit's native fullscreen chrome. Windowed, the independent host keeps the buttons; while
            // the player is up they follow its controls (shown with them, faded out when they hide).
            guard !inFullScreenTransition, !window.styleMask.contains(.fullScreen) else { return }
            let player = MacPlayerHost.shared
            MacWindowControls.restore(in: window, visible: player.content == nil || player.chromeVisible)
        }
    }
}
#endif

#if os(macOS) && !VORTX_NO_EMBEDDED_SERVER
import AppKit

/// Ordinary quit is deferred until the owned streaming child exits. If shutdown cannot be
/// confirmed, cancel quit and keep the app as owner. Force Quit/crash bypasses this contract.
/// While it waits, held or pending playback progress is uploaded for at most
/// `MacQuitUploadPolicy.uploadBound`, so other devices resume where this Mac stopped.
@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    /// The quit request AppKit is waiting on. The id keeps a late callback of an earlier, cancelled
    /// request from answering a newer one.
    private var quit: (id: UUID, gate: MacQuitUploadPolicy.Gate)?
    private var quitFailureAlert: NSAlert?
    // Install the macOS 26 (Tahoe) NSToolbar-insert crash guard before any window
    // stands up its (hidden) toolbar. SwiftUI's ToolbarBridge otherwise throws an
    // NSException inserting into the shared window toolbar when an off-main model
    // republishes under a pushed detail screen, and AppKit turns that into a fatal
    // SIGTRAP. The window toolbar is hidden and unused here, so the guard swallowing
    // a failed insert has no visible effect. See VortXToolbarCrashGuard.mm.
    func applicationWillFinishLaunching(_ notification: Notification) {
        VortXInstallToolbarCrashGuard()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard quit == nil else { return .terminateLater }
        let id = UUID()
        let gate = MacQuitUploadPolicy.Gate(uploadDue: VortXSyncManager.shared.quitUploadIsDue)
        quit = (id, gate)
        // Cmd+Q while playing never runs the player's close path. Nothing here blocks the main thread:
        // both tasks suspend, and the first of them to finish settles the upload.
        if gate.awaitsUpload {
            Task { @MainActor in
                await VortXSyncManager.shared.uploadForQuit()
                self.resolveQuit(id, sender) { $0.uploadDidSettle() }
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(MacQuitUploadPolicy.uploadBound * 1_000_000_000))
                self.resolveQuit(id, sender) { $0.uploadDidSettle() }
            }
        }
        NodeServer.stop { stopped in
            self.resolveQuit(id, sender) { $0.serverDidStop(stopped) }
        }
        return .terminateLater
    }

    /// Feed one event of quit request `id` to its gate and answer AppKit when the gate says so.
    private func resolveQuit(_ id: UUID, _ sender: NSApplication, _ event: (inout MacQuitUploadPolicy.Gate) -> Bool?) {
        guard var current = quit, current.id == id else { return }
        let reply = event(&current.gate)
        quit = current
        guard let stopped = reply else { return }
        quit = nil
        sender.reply(toApplicationShouldTerminate: stopped)
        guard !stopped, quitFailureAlert == nil else { return }
        let alert = NSAlert()
        alert.messageText = "VortX could not finish shutting down the streaming server"
        alert.informativeText = "Quit was canceled so the app can keep ownership of its server. You can retry Quit or use Restart streaming server in Settings. A forced exit may leave the server running."
        alert.addButton(withTitle: "Keep VortX Open")
        quitFailureAlert = alert
        if let window = sender.windows.first(where: { $0.isVisible && $0 !== alert.window }) {
            alert.beginSheetModal(for: window) { _ in
                Task { @MainActor in self.quitFailureAlert = nil }
            }
        } else {
            // Last-window-close can request quit with no remaining document window.
            // This AppKit modal loop presents the failure; it never joins the server queue.
            sender.activate()
            _ = alert.runModal()
            quitFailureAlert = nil
        }
    }

    /// Closing the only window must QUIT the app (a single-window media app, not a document app).
    /// Without this, the red close button / Cmd-W left the app running headless with the node server
    /// still holding port 11470 and no way to get the window back. This requests the same deferred
    /// quit path; an incomplete shutdown keeps the owner alive and displays the failure.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
#endif
#endif // !CINEMA_UI_SMOKE_RENDERER

#if os(iOS)
/// Reports the app's currently-allowed interface orientations to UIKit. The player flips `lock` to
/// landscape while it is open, so the video rotates to landscape even when the user has rotation lock on,
/// then back to `.all` on exit so the rest of the app rotates per the user's preference again.
final class OrientationAppDelegate: NSObject, UIApplicationDelegate {
    static var lock: UIInterfaceOrientationMask = .allButUpsideDown
    /// UIKit may relaunch once for byte downloads and once for HLS in the same process. Retain every handler
    /// until DownloadManager has adopted the matching session and reconnected its tasks.
    private var pendingBackgroundCompletions: [String: [() -> Void]] = [:]
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        Self.lock
    }

    /// iOS relaunches the app in the background to deliver finished background downloads, handing us a
    /// completion handler we must call once the matching session drains. Retain it until DownloadManager
    /// re-creates the session, re-attaches its delegate, and reconnects the tasks. Unknown identifiers are
    /// completed immediately so iOS is never left waiting on a session we do not own.
    func application(_ application: UIApplication,
                     handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == DownloadManager.backgroundSessionIdentifier
                || identifier == DownloadManager.hlsSessionIdentifier else {
            completionHandler()
            return
        }
        pendingBackgroundCompletions[identifier, default: []].append(completionHandler)
        Task { @MainActor [weak self] in
            guard let self, let handlers = self.pendingBackgroundCompletions.removeValue(forKey: identifier) else { return }
            DownloadManager.shared.adoptBackgroundEvents(for: identifier) {
                handlers.forEach { $0() }
            }
        }
    }
}

/// Force / release landscape for the player on iPhone and iPad. `requestGeometryUpdate` actually rotates
/// the window and overrides the user's rotation lock for the orientations we report as supported, so a
/// stream opens landscape even when the device is locked to portrait. No-op outside iOS.
enum PlayerOrientation {
    /// AppStorage flag (default on): users who prefer the player to follow rotation lock can turn it off.
    static let autoLandscapeKey = "stremiox.autoLandscapeInPlayer"
    static var autoLandscapeEnabled: Bool {
        UserDefaults.standard.object(forKey: autoLandscapeKey) == nil ? true : UserDefaults.standard.bool(forKey: autoLandscapeKey)
    }

    @MainActor static func forceLandscape() {
        guard autoLandscapeEnabled else { return }
        OrientationAppDelegate.lock = .landscape
        guard let scene = activeScene else { return }
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight))
        scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    @MainActor static func release() {
        OrientationAppDelegate.lock = .allButUpsideDown
        activeScene?.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
    }

    @MainActor private static var activeScene: UIWindowScene? {
        UIApplication.shared.connectedScenes
            .first { $0.activationState == .foregroundActive } as? UIWindowScene
            ?? UIApplication.shared.connectedScenes.first as? UIWindowScene
    }
}
#endif
