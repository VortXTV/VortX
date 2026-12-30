import SwiftUI
import Combine
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// The Apple TV visual hierarchy adapted to each window: floating horizontal navigation on
/// Mac/wide iPad and a compact bottom bar on phones/narrow iPad. One route owner still drives
/// every destination; overflow never creates a second Settings or Add-ons presentation host.
struct iOSRootView: View {
    @Environment(\.simpleViewOptions) private var simpleViewOptions
    let launchReady: Bool

    /// The seven destinations, in display order: Home · Discover · Live · Library · Search · Add-ons
    /// · Settings (Live sits after Discover; Add-ons beside Settings, mirroring tvOS).
    private enum Tab: Int, CaseIterable {
        case home, discover, live, library, search, addons, settings

        var title: String {
            // Localized: rendered via Text(item.title) and used as accessibility labels, where a plain
            // String does NOT auto-localize (only Text("literal")/LocalizedStringKey does). String(localized:)
            // routes the value through the String Catalog at runtime AND gets the key extracted into it.
            switch self {
            case .home: return String(localized: "Home")
            case .discover: return String(localized: "Discover")
            case .live: return String(localized: "Live")
            case .library: return String(localized: "Library")
            case .search: return String(localized: "Search")
            case .addons: return String(localized: "Add-ons")
            case .settings: return String(localized: "Settings")
            }
        }

        var icon: String {
            switch self {
            case .home: return "house.fill"
            case .discover: return "safari.fill"
            case .live: return "dot.radiowaves.left.and.right"
            case .library: return "books.vertical.fill"
            case .search: return "magnifyingglass"
            case .addons: return "puzzlepiece.extension.fill"
            case .settings: return "gearshape.fill"
            }
        }

        /// The unfilled twin of `icon`, shown when the tab is inactive so the active tab reads as
        /// filled-and-tinted against outline neighbours (#22). Symbols without a fill variant (Live's
        /// waves, Search's glass) keep their single glyph.
        var inactiveIcon: String {
            switch self {
            case .home: return "house"
            case .discover: return "safari"
            case .library: return "books.vertical"
            case .addons: return "puzzlepiece.extension"
            case .settings: return "gearshape"
            case .live, .search: return icon
            }
        }

        /// A stable key for the shared scroll-to-top signal (re-tapping an active tab scrolls it up).
        /// Kept as a plain string so `TabScrollToTop` never has to know about this platform's `Tab` type.
        var scrollKey: String {
            switch self {
            case .home: return TabScrollKeys.home
            case .discover: return TabScrollKeys.discover
            case .live: return TabScrollKeys.live
            case .library: return TabScrollKeys.library
            case .search: return TabScrollKeys.search
            case .addons: return TabScrollKeys.addons
            case .settings: return TabScrollKeys.settings
            }
        }

        /// Stable, unlocalized route name fed to the VXProbe diagnostic facility (heartbeat + nav
        /// events). Kept separate from `title` so probe output stays constant across locales.
        var probeName: String {
            switch self {
            case .home: return "Home"
            case .discover: return "Discover"
            case .live: return "Live"
            case .library: return "Library"
            case .search: return "Search"
            case .addons: return "Add-ons"
            case .settings: return "Settings"
            }
        }
    }

    @State private var tab: Tab = .home
    @AppStorage(ControllerActionTable.settingKey) private var controllerEnabled = ControllerActionTable.settingDefault
    @Environment(\.scenePhase) private var controllerScenePhase
    @State private var controllerMenuOpen = false
    @State private var homeBrowse = false
    @State private var homeHasDestination = false
    #if os(iOS)
    @State private var partyActivation = UUID()
    #endif
    @StateObject private var quickViewPresenter = CinemaQuickViewPresenter()
    @StateObject private var profileAuthentication = AccountAuthenticationPresentation()
    /// Phase-0 seeding nag (com.vortx move): armed once per launch by MoveSeeding.armLaunchNag.
    @State private var showSeedingNag = false
    #if os(macOS)
    /// macOS keyboard browse: focus belongs to the persistent desktop navigation, not the content screen.
    @FocusState private var tabFocus: MacBrowseFocus?
    /// The persistent desktop search field's text and focus state.
    @State private var macQuery = ""
    @State private var macQueryViewer: SearchHistoryStore.Viewer?
    @State private var macSearchPresented = false
    @FocusState private var macSearchFocused: Bool
    #endif
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    // Reference state keeps high-frequency hero scroll progress scoped to the small artwork background
    // child; the root view itself does not subscribe to these per-scroll updates.
    @State private var navigationHeight: CGFloat = 80
    @ScaledMetric(relativeTo: .caption) private var compactLabelSize: CGFloat = 11
    /// A new release found by the once-per-foreground check, surfaced as a prominent top banner so users
    /// learn about it without opening Settings. Dismissing it remembers the version, so it reappears only
    /// when a still-newer build ships.
    @ObservedObject private var updates = UpdateChecker.shared
    #if os(macOS)
    @State private var updateCheckFeedback: UpdateCheckFeedback?
    #endif
    #if !os(tvOS)
    /// Offline downloads (#30), observed so the Library tab can carry a live count badge of in-flight
    /// downloads, the persistent "downloads are running, find them here" signal away from the detail page.
    @ObservedObject private var downloads = DownloadStore.shared
    #endif
    /// Live connectivity (#120): drives the quiet "You're offline" strip and the one-shot offline
    /// launch routing below. The monitor debounces changes, so a brief flap never thrashes the shell.
    @ObservedObject private var connectivity = ConnectivityMonitor.shared
    /// One-shot latch for the offline LAUNCH routing (#120): set when the monitor's first verdict is
    /// consumed, so no later connectivity change can ever move tabs (mid-session offline = banner only).
    @State private var offlineLaunchRouted = false
    @AppStorage("stremiox.update.dismissedVersion") private var dismissedUpdateVersion = ""
    /// Per-tab bar visibility (#117): hide Live / Discover / Library / Search from the bar (Settings >
    /// Tab bar). Home, Add-ons, and Settings are not hideable, so the shell always keeps its landing
    /// anchor and the way back to this setting. Live keeps its extra behavior (the screen is not even
    /// mounted while hidden); its value is seeded from the legacy stremiox.hideLiveTab toggle in init.
    /// Selection heals to Home whenever the active tab is hidden (the onChange observers below).
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false
    @AppStorage(TabBarPrefs.hideDiscover) private var hideDiscoverTab = false
    @AppStorage(TabBarPrefs.hideLibrary) private var hideLibraryTab = false
    @AppStorage(TabBarPrefs.hideSearch) private var hideSearchTab = false
    /// Merge Discover + Search into one surface (Settings toggle, default OFF, reversible). When ON the
    /// Search tab is dropped from the bar and Discover hosts an inline search field; OFF keeps them separate.
    @AppStorage("vortx.mergeDiscoverSearch") private var mergeDiscoverSearch = false
    /// A reversible presentation fold; the existing Discover filters, search, and paging stay owned
    /// by iOSDiscoverView. An absent key defaults to the unified Cinema landing surface.
    @AppStorage("vortx.mergeHomeDiscover") private var mergeHomeDiscover = true
    @Environment(\.openURL) private var openURL
    /// The profile roster + launch-picker gate, shared with every surface. When the roster has more than
    /// one profile and none has been chosen this launch, the "Who's watching?" picker is owed at cold
    /// start (and re-presented from Settings' Switch Profile), exactly as tvOS RootView drives it.
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var theme: ThemeManager
    /// Process-wide "a fullscreen player is up" signal. The tvOS launch picker gates on
    /// `presenter.request == nil`; on touch / Mac the player presents from within the shell, so this is
    /// the equivalent "no player cover is presented" guard.
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared

    /// Seed the per-tab Live key from the legacy stremiox.hideLiveTab toggle before the first
    /// @AppStorage read, so a user who had hidden Live keeps it hidden across the #117 generalization.
    init(launchReady: Bool) {
        self.launchReady = launchReady
        TabBarPrefs.migrateLegacyLiveKey()
    }

    /// The "Who's watching?" picker is owed for the ordinary multi-profile launch or an explicit
    /// Profiles & Tools request (ProfileStore.needsPicker), with no fullscreen player up. The tvOS gate is
    /// `splashDone && needsPicker && presenter.request == nil`; iOSRootView has no splash of its own (the
    /// brand splash lives one level up in VortXiOSApp), so per the shared design it gates on needsPicker
    /// alone here rather than inventing a splash flag.
    private var pickerOwed: Bool { profileAuthentication.blocksDismissal || (profiles.needsPicker && !playbackGate.playerActive) }

    /// The main shell is visible only once a profile has settled: while the picker is owed it is hidden
    /// behind brand canvas so no main-profile content (Continue Watching, Library) shows before a viewer is
    /// chosen. On Mac the picker presents as a centered sheet, so hiding the shell here is what keeps the
    /// owner's rails from showing around it too. Mirrors tvOS RootView.shellVisible.
    private var shellVisible: Bool { !pickerOwed }

    /// iPhone and iPad wait for the visible Home shell. Mac has no tab-specific requirement and presents as
    /// soon as its launch splash and profile picker are out of the way.
    private func presentUpdateIfReady(force: Bool = false) {
        #if os(macOS)
        guard launchReady, shellVisible, !playbackGate.playerActive, !showSeedingNag else { return }
        #else
        guard launchReady, shellVisible, !playbackGate.playerActive, tab == .home, !showSeedingNag else { return }
        #endif
        updates.presentAvailableIfNeeded(force: force)
    }

    private var updatePromptBinding: Binding<UpdateChecker.Release?> {
        Binding(get: { updates.prompt }, set: { if $0 == nil { updates.dismissPrompt() } })
    }

    /// Presentation binding for the launch picker: shown while it is owed; dismissing it by any means marks
    /// the launch as picked (pickedThisLaunch), consuming the explicit request until Profiles & Tools asks.
    /// Mirrors tvOS RootView.pickerPresented.
    private var pickerPresented: Binding<Bool> {
        Binding(
            get: { pickerOwed },
            set: { presented in
                guard !profileAuthentication.blocksDismissal else { return }
                if !presented { profiles.pickedThisLaunch = true }
            }
        )
    }

    var body: some View {
        shellWithProfilePicker
            .modifier(WatchPartyLifetime())
            .modifier(iOSPlaybackTitleQueueHost())
            // A shared VortX link opens its title page once the picker and any PIN are done.
            .modifier(iOSDeepLinkHost(pickerOwed: pickerOwed))
    }

    private var controllerMenuAllowed: Bool {
        guard controllerEnabled, controllerScenePhase == .active, launchReady, shellVisible,
              !playbackGate.playerActive, !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              quickViewPresenter.presentation == nil, updates.prompt == nil, !showSeedingNag else { return false }
        #if os(macOS)
        return !macSearchPresented && !macSearchFocused && updateCheckFeedback == nil
        #else
        return true
        #endif
    }

    /// Discover remains reachable from Home when the two share a tab. A folded Search stays
    /// inside Discover. Include overflow destinations without manufacturing a second route owner.
    private var controllerTabs: [Tab] {
        var items = visibleTabs
        if mergeHomeDiscover, !hideDiscoverTab { items.insert(.discover, at: 1) }
        return items
    }

    private var controllerCurrentTab: Tab {
        if tab == .home, mergeHomeDiscover, homeBrowse, !hideDiscoverTab { return .discover }
        return tab
    }

    private func openControllerMenu() {
        guard !controllerMenuOpen, controllerMenuAllowed, ControllerActionTable.isEnabled() else { return }
        controllerMenuOpen = true
    }

    private func chooseControllerTab(_ id: Int) {
        guard controllerMenuOpen, controllerMenuAllowed, ControllerActionTable.isEnabled(),
              let destination = Tab(rawValue: id), controllerTabs.contains(destination) else { return }
        controllerMenuOpen = false
        selectTab(destination)
    }

    /// Also reachable by touch or mouse from a tab that owns its own input, such as a search field.
    private var controllerMenuButton: some View {
        Button(action: openControllerMenu) {
            Image(systemName: "gamecontroller")
                .font(.system(size: 18, weight: .semibold))
                .frame(width: 44, height: 44)
                .vortxNavigationDisc()
        }
        .buttonStyle(.plain)
        .disabled(!controllerMenuAllowed)
        .accessibilityLabel("Open controller navigation")
    }

    private var controllerNavigationShell: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            macDesktopShell
            #else
            mobileCinematicShell
                .environment(\.watchPartyActivation,
                             launchReady && shellVisible && !playbackGate.playerActive ? $partyActivation : nil)
            #endif
        }
        .backgroundPreferenceValue(ControllerMenuShortcutKey.self) { available in
            if available && controllerMenuAllowed && !controllerMenuOpen {
                ControllerMenuOpener(open: openControllerMenu)
            }
        }
        .sheet(isPresented: $controllerMenuOpen) {
            if controllerMenuAllowed && controllerMenuOpen {
                ControllerDestinationMenu(
                    items: controllerTabs.map { .init(id: $0.rawValue, title: $0.title, icon: $0.inactiveIcon) },
                    current: controllerCurrentTab.rawValue, choose: chooseControllerTab,
                    cancel: { controllerMenuOpen = false })
                    .vortxDialogSurface()
            }
        }
        .onValueChange(of: controllerMenuAllowed) { if !$0 { controllerMenuOpen = false } }
        .onValueChange(of: profiles.activeID) { _ in controllerMenuOpen = false }
        .onValueChange(of: controllerCurrentTab) { _ in controllerMenuOpen = false }
        .onValueChange(of: controllerTabs) { _ in controllerMenuOpen = false }
    }

    private var posterTrailerShellVisible: Bool {
        guard launchReady, shellVisible, !controllerMenuOpen, quickViewPresenter.presentation == nil,
              updates.prompt == nil, !showSeedingNag else { return false }
        #if os(macOS)
        return !macSearchPresented && !macSearchFocused && updateCheckFeedback == nil
        #else
        return true
        #endif
    }

    /// Keeps the base presentation subtree in its own inferred type so the root's long-lived
    /// observation and presentation modifiers do not all participate in one SwiftUI type-check.
    private var shellPresentation: some View {
        controllerNavigationShell
        .modifier(ViewerTypography())
        .modifier(PosterTrailerHost(enabled: posterTrailerShellVisible))
        .trailerAutoplayCovered(!launchReady || !shellVisible || controllerMenuOpen
                                || quickViewPresenter.presentation != nil || updates.prompt != nil || showSeedingNag)
        #if os(macOS)
        .trailerAutoplayCovered(macSearchPresented || updateCheckFeedback != nil)
        .modifier(SearchViewerObserver {
            macQuery = ""
            macQueryViewer = nil
            macSearchPresented = false
            macSearchFocused = false
            MacSearchBridge.shared.pending = nil
        })
        #endif
        .environment(\.cinemaQuickViewPresenter, quickViewPresenter)
        .vortxNativeNavigationAppearance()
        .allowsHitTesting(quickViewPresenter.presentation == nil)
        .accessibilityHidden(quickViewPresenter.presentation != nil)
        .overlay { CinemaQuickViewOverlay(presenter: quickViewPresenter) }
        .onValueChange(of: profiles.activeID) { _ in
            quickViewPresenter.close()
        }
        .onValueChange(of: tab) { newTab in
            quickViewPresenter.close()
            presentUpdateIfReady()
            // Diagnostic-only: record the current surface for the heartbeat and log the tab switch.
            VXProbeState.shared.setRoute(newTab.probeName)
            VXProbe.event("nav", "tab \(newTab.probeName)")
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            // Offline strip above the update banner: both are shell-wide top inserts, so they stack
            // rather than fight over the one safe-area slot.
            // ORDER-DEPENDENT: this inset must stay applied BEFORE the shell-opacity modifier below
            // (i.e. inside the shell-opacity subtree) so both banners hide with the shell while the
            // profile picker is owed; hoisting it past .opacity(shellVisible) would strand a visible
            // banner floating over the picker.
            VStack(spacing: 0) {
                offlineBanner
                updateBanner
                if launchReady, shellVisible, !playbackGate.playerActive {
                    NativeWatchedMigrationNotice()
                    #if os(iOS)
                    // Keep the invite sheet mounted across tab changes and iPad window resizing.
                    WatchPartyEntry(activation: partyActivation)
                    #endif
                }
            }
        }
        // Hide the whole shell (screens, tab bar, update banner) behind brand canvas while the launch
        // "Who's watching?" picker is owed, so none of the main profile's rails leak before a viewer is
        // chosen. The canvas background below stays fully opaque behind the faded shell. tvOS twin:
        // RootView wraps RootTabView in the same opacity + disabled gate (shellVisible).
        .opacity(shellVisible ? 1 : 0)
        .disabled(!shellVisible)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .tint(Theme.Palette.accent)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: updates.available?.build)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: dismissedUpdateVersion)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.25), value: connectivity.isOffline)
        .modifier(BrowseAmbientHost(allowed: browseAmbientAllowed, homeSelected: tab == .home && !homeBrowse))
    }

    private var browseAmbientAllowed: Bool {
        guard launchReady, shellVisible, !controllerMenuOpen, tab == .home, !homeBrowse, !homeHasDestination,
              !playbackGate.playerActive, quickViewPresenter.presentation == nil,
              !showSeedingNag, updates.prompt == nil else { return false }
        #if os(macOS)
        guard !macSearchPresented, !macSearchFocused, updateCheckFeedback == nil else { return false }
        #endif
        return true
    }

    private var shellWithConnectivityRouting: some View {
        shellPresentation
        // Offline-at-LAUNCH routing (#120): the monitor's FIRST verdict (and only that one) may redirect
        // the initial tab, so an app opened with no connection lands on something usable instead of a
        // dead Home: the Downloads surface when a completed download exists, else Settings. Strictly
        // one-shot and pre-navigation: the latch consumes the verdict, and the `tab == .home` guard
        // skips the redirect if the user already moved on their own (a late first verdict must never
        // yank navigation). Going offline MID-SESSION only shows the banner; when connectivity returns
        // the banner clears and the user stays exactly where they are.
        .onReceive(connectivity.$launchOffline) { verdict in
            guard let verdict, !offlineLaunchRouted else { return }
            offlineLaunchRouted = true
            guard verdict, tab == .home else { return }
            #if !os(tvOS)
            // Never route to a hidden tab (#117 x #120): with Library hidden the offline launch
            // falls through to Settings, which is unhideable.
            if !hideLibraryTab, downloads.permitsLibrary,
               downloads.records.contains(where: { $0.state == .completed }) ||
                OfflineViewer.current.map({ !OfflineLibrary.shared.copies(for: $0).isEmpty }) == true {
                // The Downloads screen lives INSIDE the Library tab's NavigationStack (the pill's
                // value route), which the shell cannot reach directly: stage the push for the stack
                // to consume when it mounts, then switch to Library.
                iOSLibraryView.pendingDownloadsPush = true
                tab = .library
                return
            }
            #endif
            tab = .settings
        }
        // What's New is no longer shown on launch; it lives in Settings > What's New (the full changelog).
        // Automatic update popup: appears once per launch when a newer build exists (and again when the
        // hourly re-check finds a still-newer one), so users learn about updates without opening Settings.
        .sheet(item: updatePromptBinding, onDismiss: {
            Task { await armSeedingNag() }
        }) { release in
            UpdatePromptView(release: release) {
                updates.dismissPrompt(matching: release.key)
            }
        }
        .onValueChange(of: launchReady) { _ in presentUpdateIfReady() }
        .onValueChange(of: shellVisible) { _ in presentUpdateIfReady() }
        .onValueChange(of: playbackGate.playerActive) { active in
            if active { quickViewPresenter.close() }
            if !active { presentUpdateIfReady() }
        }
        .onValueChange(of: updates.available?.key) { _ in presentUpdateIfReady() }
        .onValueChange(of: updates.forcePresentationNonce) { _ in presentUpdateIfReady(force: true) }
        // Phase-0 seeding nag for the com.vortx move (see MoveSeeding): once per launch, only while this
        // device still owes its first VortX-account sync. armLaunchNag waits out the splashless iOS launch
        // + the profile picker, so the sheet never fights a modal; always dismissible, never blocks use.
        .sheet(isPresented: $showSeedingNag, onDismiss: {
            // Swipe-down, successful setup, Done, and Not now all close the same launch reminder.
            // Persist at the sheet boundary so every dismissal stays quiet for this build.
            MoveSeeding.recordLaunchNagDismissal()
            presentUpdateIfReady()
        }) { MoveSeedingNagView() }
        #if os(macOS)
        .onValueChange(of: updates.manualOutcome) { outcome in
            switch outcome {
            case .upToDate:
                updateCheckFeedback = UpdateCheckFeedback(title: "You’re up to date", message: "This Mac already has the latest VortX build.")
            case .failure:
                updateCheckFeedback = UpdateCheckFeedback(title: "Unable to check for updates", message: "Try again in a moment.")
            default:
                break
            }
        }
        .alert(item: $updateCheckFeedback) { feedback in
            Alert(title: Text(feedback.title), message: Text(feedback.message), dismissButton: .default(Text("OK")))
        }
        #endif
        .task { await armSeedingNag() }
    }

    private var shellWithTabPreferenceRouting: some View {
        shellWithConnectivityRouting
        // A playing title covers the whole shell. Screens on `@VisibleCore` (the tabs and the detail page under it)
        // stop re-rendering on every engine event until it closes, then catch up in one pass.
        .environment(\.engineObservationActive, !playbackGate.playerActive)
        .onValueChange(of: hideLiveTab) { hidden in
            if hidden, tab == .live { tab = .home }   // never leave the bar pointing at a hidden screen
        }
        // Same healing for the other hideable tabs (#117): hiding the ACTIVE tab lands on Home, so the
        // bar can never point at a screen it no longer shows (the tvOS RootTabView twin does the same).
        .onValueChange(of: hideDiscoverTab) { hidden in
            if hidden, tab == .discover { tab = .home }
            if hidden { homeBrowse = false }
        }
        .onValueChange(of: hideLibraryTab) { hidden in
            if hidden, tab == .library { tab = .home }
        }
        .onValueChange(of: hideSearchTab) { hidden in
            if hidden, tab == .search { tab = .home }
        }
        .onValueChange(of: mergeDiscoverSearch) { merged in
            // Search folds into Discover: if the bar was pointing at the now-dropped Search tab, land
            // on Discover, unless Discover itself is hidden in Settings > Tab bar (#117 rule: never
            // route to a hidden tab, fall back to Home like every other healer).
            if merged, tab == .search { selectTab(hideDiscoverTab ? .home : .discover) }
        }
        .onValueChange(of: mergeHomeDiscover) { merged in
            if merged, tab == .discover {
                homeBrowse = !hideDiscoverTab
                tab = .home
            } else if !merged, tab == .home, homeBrowse {
                homeBrowse = false
                tab = hideDiscoverTab ? .home : .discover
            }
        }
        .onAppear {
            updates.startMonitoring()   // cached result immediately, network at most once per day
            presentUpdateIfReady()
        }
    }

    @ViewBuilder
    private var shellWithProfilePicker: some View {
        #if os(macOS)
        // macOS menu-bar commands (the "Go" menu + ⌘-shortcuts) post here, since they live at the
        // Scene level and can't set this @State directly. The raw value mirrors Tab's order.
        shellWithTabPreferenceRouting
        .onReceive(NotificationCenter.default.publisher(for: MacCommands.tabRequest)) { note in
            guard let raw = note.userInfo?["tab"] as? Int, let dest = Tab(rawValue: raw) else { return }
            // ⌘F lands the cursor in the persistent top-bar search field. The destination follows
            // the #117 rule: never route to a hidden tab, fall back to Home. `searchDestination`
            // resolves the merge fold (Discover when merged, else Search) BEFORE the hidden check,
            // so a hidden destination can never resurface with no tab selected in the bar.
            if dest == .search {
                macSearchPresented = true
                macSearchFocused = true
                selectTab(searchDestination)
                return
            }
            // Same rule for every other Go-menu destination: a tab hidden in Settings > Tab bar is
            // never routed to; fall back to Home instead of resurrecting a hidden screen.
            selectTab(hiddenTabs.contains(dest) ? .home : dest)
        }
        // Launch "Who's watching?" picker: a real modal at cold start when the roster has more than one
        // profile and none has been chosen this launch (ProfileStore.needsPicker), re-presented whenever
        // Profiles & Tools explicitly requests it, including an eligible zero/one-profile roster. It is a
        // real fullScreenCover on iPhone / iPad and a sheet on Mac (which has no fullScreenCover). The
        // shell is hidden behind canvas while it is owed (opacity gate above), so nothing of the main
        // profile leaks behind it, matching the tvOS RootView flow. Selecting a profile goes through
        // ProfileStore.select via the shared ProfilePickerView, honoring the per-profile history invariant.
        // On macOS `platformFullScreenRootCover` hosts the picker WINDOW-FILLING at the scene root (via
        // MacProfileCoverHost / MacRootProfileCoverOverlay) instead of a content-sized `.sheet` that
        // clipped the trailing Add Profile circle off the window's right edge. iPhone / iPad keep a real
        // `.fullScreenCover`. The shell behind stays hidden by the opacity gate above.
        .platformFullScreenRootCover(isPresented: pickerPresented) { ProfilePickerView(authentication: profileAuthentication, pickerPresentation: profiles.pickerPresentation()) }
        .modifier(ProfilePickerRecoveryOffer(profiles: profiles, canPresent: launchReady && !playbackGate.playerActive))
        #else
        shellWithTabPreferenceRouting
            .platformFullScreenRootCover(isPresented: pickerPresented) { ProfilePickerView(authentication: profileAuthentication, pickerPresentation: profiles.pickerPresentation()) }
            .modifier(ProfilePickerRecoveryOffer(profiles: profiles, canPresent: launchReady && !playbackGate.playerActive))
        #endif
    }

    /// Phase-0 seeding nag arm (com.vortx move): a named method (not an inline closure) so the shell
    /// body's already-tight type-check budget pays nothing for it. MoveSeeding gates once-per-launch,
    /// waits out the profile picker, and only fires while the device still needs seeding.
    private func armSeedingNag() async {
        await MoveSeeding.armLaunchNag {
            guard !playbackGate.playerActive, updates.prompt == nil else { return false }
            showSeedingNag = true
            return true
        }
    }

    /// One routing owner for every platform. The Mac shell changes only the surrounding chrome; all
    /// destinations remain the existing real views, including the Downloads push inside Library.
    @ViewBuilder private var selectedTabContent: some View {
        switch tab {
        case .home:
            if mergeHomeDiscover { unifiedHomeContent }
            else { iOSHomeView(isActive: true) }
        case .discover:
            if !hideDiscoverTab { iOSDiscoverView(isActive: true) }
        case .live:
            if !hideLiveTab { iOSLiveView() }
        case .library:
            if !hideLibraryTab { iOSLibraryView(isActive: true) }
        case .search:
            if !mergeDiscoverSearch, !hideSearchTab { iOSSearchView(isActive: true) }
        case .addons:
            AddonsView()
        case .settings:
            iOSSettingsView()
        }
    }

    @ViewBuilder private var unifiedHomeContent: some View {
        if homeBrowse, !hideDiscoverTab {
            iOSDiscoverView(isActive: true, onNavigationDepthChanged: { homeHasDestination = $0 > 0 })
        } else {
            iOSHomeView(isActive: true, onBrowse: hideDiscoverTab ? nil : { homeBrowse = true },
                        onNavigationDepthChanged: { homeHasDestination = $0 > 0 })
        }
    }

    private var usesPhoneToolbar: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    private var showsHomeModes: Bool {
        tab == .home && mergeHomeDiscover && !hideDiscoverTab && !homeHasDestination
    }

    @ViewBuilder private var browseActions: some View {
        if !usesPhoneToolbar {
            HStack(spacing: Theme.Space.xs) {
                if showsHomeModes {
                    HStack(spacing: Theme.Space.xs) {
                        homeModeButton("Featured", discover: false)
                        homeModeButton("Discover", discover: true)
                    }
                    .padding(6)
                    #if os(macOS)
                    .vortxGlass(in: Capsule(), tone: .scrim, role: .chrome)
                    #else
                    .vortxGlass(in: Capsule())
                    #endif
                    .padding(.vertical, Theme.Space.xs)
                } else {
                    Spacer(minLength: 0)
                }
                #if os(iOS)
                watchPartyControl
                #endif
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Theme.Space.md)
            #if os(iOS)
            if !usesPhoneToolbar, launchReady, shellVisible, !playbackGate.playerActive {
                WatchPartyBrowseStatus()
            }
            #endif
        }
    }

    private func homeModeButton(_ title: LocalizedStringKey, discover: Bool) -> some View {
        let selected = homeBrowse == discover
        return Button { homeBrowse = discover } label: {
            ViewThatFits(in: .horizontal) {
                Text(title)
                    .padding(.horizontal, Theme.Space.md)
                    .fixedSize()
                Image(systemName: discover ? "safari" : "house.fill")
            }
            .font(.system(size: 14, weight: selected ? .bold : .semibold))
            .foregroundStyle(selected ? Theme.Palette.onAccent : .white)
            .vortxGlassInk(!selected)
            .frame(minWidth: 44, minHeight: 44)
            .vortxGlassActive(selected, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityHint(discover ? "Browse genres and catalogs" : "Show featured titles")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    #if os(macOS)
    private struct UpdateCheckFeedback: Identifiable {
        let id = UUID()
        let title: String
        let message: String
    }
    #endif

    #if os(macOS)
    /// The floating top bar keeps every destination's controls below it, while scrolling content
    /// passes underneath and stays visible through its glass.
    private var macDesktopShell: some View {
        CinemaNavigationShell {
            cinematicTopBar
        } content: {
            measuredTabContent
                .environment(\.cinemaNavigationArtworkInset, navigationHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.canvas)
        .onExitCommand {
            // Escape preserves the content views' own back behavior; when desktop chrome owns focus,
            // it simply returns focus to the active navigation item instead of stranding the cursor.
            if macSearchPresented || macSearchFocused || tabFocus != nil {
                macSearchPresented = false
                macSearchFocused = false
                tabFocus = .tab(tab.rawValue)
            }
        }
    }

    private var macTopBar: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField(text: Binding(get: { macQuery }, set: { value in
                macQueryViewer = SearchHistoryStore.currentViewer(includingKids: true)
                macQuery = value
            })) {
                Text("Search movies or series").foregroundStyle(Theme.Palette.textTertiary)
            }
            .textFieldStyle(.plain)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .focused($macSearchFocused)
            .onSubmit { submitMacSearch() }
            .accessibilityLabel("Search movies or series")
            if !macQuery.isEmpty {
                Button { macQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.Palette.textTertiary)
                }
                .buttonStyle(.plain)
                .frame(minWidth: 28, minHeight: 28)
                .contentShape(Rectangle())
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.sm)
        .padding(.vertical, 6)
        .frame(minWidth: 220, idealWidth: 300, maxWidth: 360)
        .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous),
                    fillAlpha: VortXGlass.pillFillAlpha, shadow: .pill)
    }

    /// Where a search request lands (#117 rule: never route to a hidden tab, fall back to Home).
    /// Resolve the natural destination FIRST (merged mode folds Search into Discover, so merge on
    /// means Discover, else Search), then apply the hidden state: if the user hid THAT tab in
    /// Settings > Tab bar, land on Home, the same fallback every per-toggle healer uses. This covers
    /// all four hideSearchTab x mergeDiscoverSearch / hideDiscoverTab combinations: merge off routes
    /// to Search (Home when Search is hidden; hiding Discover is irrelevant), merge on routes to
    /// Discover (Home when Discover is hidden; the Search toggle is irrelevant, the tab is folded).
    private var searchDestination: Tab {
        let dest: Tab = mergeDiscoverSearch ? .discover : .search
        return hiddenTabs.contains(dest) ? .home : dest
    }

    private func submitMacSearch() {
        let query = macQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty, let viewer = macQueryViewer,
              viewer == SearchHistoryStore.currentViewer(includingKids: true) else { return }
        let destination = searchDestination
        if destination != .home { MacSearchBridge.shared.pending = .init(query: query, viewer: viewer) }
        selectTab(destination)
        macSearchPresented = false
    }

    #endif

    #if !os(macOS)
    private var mobileCinematicShell: some View {
        GeometryReader { geometry in
            // Window width, not physical-screen width: Split View/Stage Manager retain the phone
            // treatment when narrow, and rotating a phone never turns it into a desktop shell.
            let topNavigation = UIDevice.current.userInterfaceIdiom == .pad && geometry.size.width >= 760
            // Nested detail GeometryReaders retain a real unobscured viewport; scrolling content
            // passes beneath the floating top bar.
            Group {
                if topNavigation {
                    CinemaNavigationShell {
                        cinematicTopBar
                    } content: {
                        // Keep the native bar below the floating tabs even when the actions row is empty.
                        measuredTabContent.environment(\.cinemaNavigationArtworkInset, navigationHeight)
                            .padding(.top, Theme.Space.xs)
                    }
                } else {
                    CinemaCompactNavigationShell {
                        measuredTabContent
                    } navigation: {
                        bottomTabBarRow
                    }
                    .environment(\.cinemaCompactTopNavigation, simpleViewOptions.compactTop)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
    }
    #endif

    private var measuredTabContent: some View {
        GeometryReader { geometry in
            #if os(macOS)
            selectedTabContent
                .environment(\.cinemaCardViewportWidth, geometry.size.width)
            #else
            VStack(spacing: 0) {
                browseActions
                selectedTabContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.cinemaCardViewportWidth, geometry.size.width)
            }
            #endif
        }
    }

    @ViewBuilder private var watchPartyControl: some View {
        if launchReady, shellVisible, !playbackGate.playerActive {
            WatchPartyShellBar()
        }
    }

    private var cinematicTopBar: some View {
        VStack(spacing: 0) {
            cinematicNavigationRow
            #if os(macOS)
            if showsHomeModes { browseActions }
            #endif
        }
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: CinemaNavigationHeightKey.self, value: geometry.size.height)
            }
        }
        .onPreferenceChange(CinemaNavigationHeightKey.self) { height in
            if height > 0, height != navigationHeight { navigationHeight = height }
        }
    }

    private var cinematicNavigationRow: some View {
        HStack(spacing: Theme.Space.sm) {
            VortXWordmark(fontSize: 22).fixedSize()
            horizontalTabBar
            if controllerEnabled { controllerMenuButton }
            profileSwitchButton
            #if os(macOS)
            Button { macSearchPresented = true } label: {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .vortxNavigationDisc()
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Search movies or series")
            .help("Search (⌘F)")
            .popover(isPresented: $macSearchPresented) {
                macTopBar.padding(Theme.Space.md)
                    .vortxDialogSurface()
                    .onAppear { macSearchFocused = true }
            }
            watchPartyControl
            #endif
        }
        .frame(maxWidth: 1_200)
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity)
    }

    private var horizontalTabBar: some View {
        ViewThatFits(in: .horizontal) {
            // A wide iPad/Mac capsule hugs its destinations instead of leaving an empty right tail.
            horizontalTabItems.fixedSize(horizontal: true, vertical: true)
            scrollingHorizontalTabBar
        }
        .vortxNavigationGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Main navigation")
    }

    private var horizontalTabItems: some View {
        HStack(spacing: 4) {
            ForEach(visibleTabs, id: \.rawValue) { item in
                horizontalTabButton(item).id(item.rawValue)
            }
        }
        .padding(6)
        #if os(macOS)
        .focusSection()
        #endif
    }

    private var scrollingHorizontalTabBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                horizontalTabItems
            }
            .onValueChange(of: tab) { item in
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                    proxy.scrollTo(item.rawValue, anchor: .center)
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func selectTab(_ item: Tab) {
        if mergeHomeDiscover, item == .home {
            let alreadyFeatured = tab == .home && !homeBrowse
            homeBrowse = false
            tab = .home
            if alreadyFeatured { TabScrollToTop.shared.bump(TabScrollKeys.home) }
        } else if mergeHomeDiscover, item == .discover {
            let alreadyBrowsing = tab == .home && homeBrowse && !hideDiscoverTab
            homeBrowse = !hideDiscoverTab
            tab = .home
            if alreadyBrowsing { TabScrollToTop.shared.bump(TabScrollKeys.discover) }
        } else if tab == item {
            TabScrollToTop.shared.bump(item == .home && mergeHomeDiscover && homeBrowse
                                      ? TabScrollKeys.discover : item.scrollKey)
        } else { tab = item }
    }

    private func horizontalTabButton(_ item: Tab) -> some View {
        let selected = tab == item
        let button = Button { selectTab(item) } label: {
            HStack(spacing: 7) {
                Image(systemName: selected ? item.icon : item.inactiveIcon)
                    .font(.system(size: 16, weight: .semibold))
                    .overlay(alignment: .topTrailing) {
                        if item == .library, activeDownloadCount > 0 {
                            downloadCountBadge(activeDownloadCount)
                                .scaleEffect(0.75, anchor: .topTrailing)
                                .offset(x: 5, y: -5)
                        }
                    }
                Text(item.title)
                    .font(.system(size: simpleViewOptions.comfortable ? 16 : 14, weight: selected ? .bold : .semibold))
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(selected ? Theme.Palette.onAccent : .white)
            .vortxGlassInk(!selected)
            .padding(.horizontal, 14)
            .frame(minHeight: simpleViewOptions.controlHeight(44))
            .vortxGlassActive(selected, in: Capsule())
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityHint("Switches to \(item.title)")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
        #if os(macOS)
        return button
        .focusable()
        .focused($tabFocus, equals: .tab(item.rawValue))
        .macFocusRing(tabFocus == .tab(item.rawValue), cornerRadius: Theme.Radius.control)
        #else
        return button
        #endif
    }

    @ViewBuilder private var bottomTabBarRow: some View {
        #if os(macOS)
        EmptyView()
        #else
        VStack(spacing: 0) {
            if usesPhoneToolbar, launchReady, shellVisible, !playbackGate.playerActive {
                WatchPartyBrowseStatus()
            }
            customTabBar
        }
        #endif
    }

    /// Tabs shown in the bar; any tab the user hid in Settings > Tab bar is dropped (#117).
    private var visibleTabs: [Tab] {
        Tab.allCases.filter {
            if hiddenTabs.contains($0) { return false }
            if mergeHomeDiscover, $0 == .discover { return false }
            // Merged mode folds Search into Discover, so drop the standalone Search tab.
            if mergeDiscoverSearch, $0 == .search { return false }
            return true
        }
    }

    /// The tabs hidden by the per-tab Settings toggles (#117). Only the four hideable tabs can appear
    /// here; Home / Add-ons / Settings have no toggle, so the bar always keeps its anchors.
    private var hiddenTabs: Set<Tab> {
        var hidden: Set<Tab> = []
        if hideLiveTab { hidden.insert(.live) }
        if hideDiscoverTab { hidden.insert(.discover) }
        if hideLibraryTab { hidden.insert(.library) }
        if hideSearchTab { hidden.insert(.search) }
        return hidden
    }

    private var customTabBar: some View {
        CinemaTabBarChrome {
            HStack(spacing: 0) {
                ForEach(compactTabLayout.primary, id: \.rawValue) { item in
                    tabButton(item)
                }
                if !compactTabLayout.overflow.isEmpty { overflowTabMenu }
                if controllerEnabled { controllerMenuButton }
            }
        }
    }

    private var compactTabLayout: (primary: [Tab], overflow: [Tab]) {
        TabBarPrefs.compactLayout(visible: visibleTabs, preferred: [.home, .discover, .library, .search],
                                  maximumItems: simpleViewOptions.compactTabLimit(controller: controllerEnabled,
                                                                                   label: compactLabelSize))
    }

    private var overflowTabMenu: some View {
        let selected = compactTabLayout.overflow.contains(tab)
        return Menu {
            Button { profiles.requestPicker() } label: {
                Label("Profiles & Tools", systemImage: "person.crop.circle")
            }
            .disabled(!profiles.canRequestPicker)
            Divider()
            ForEach(compactTabLayout.overflow, id: \.rawValue) { item in
                Button { selectTab(item) } label: {
                    Label(item.title, systemImage: tab == item ? "checkmark" : item.inactiveIcon)
                }
            }
        } label: {
            compactTabLabel(title: selected ? tab.title : String(localized: "More"),
                            icon: selected ? tab.icon : "ellipsis", selected: selected)
        }
        .menuStyle(.borderlessButton)
        .accessibilityLabel("More destinations")
        .accessibilityValue(selected ? tab.title : "")
        .accessibilityHint("Opens Live, Add-ons and Settings when they are not in the main bar")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// A first-class profile affordance in the wide Cinema shell. It reuses the root's existing picker
    /// gate, preserving profile/session fencing instead of inventing a parallel account sheet.
    private var profileSwitchButton: some View {
        Button { profiles.requestPicker() } label: {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 19, weight: .semibold))
                .frame(width: 44, height: 44)
                .vortxNavigationDisc()
        }
        .buttonStyle(.plain)
        .disabled(!profiles.canRequestPicker)
        .accessibilityLabel("Profiles & Tools")
        .accessibilityHint("Opens profile selection and backup tools")
    }

    private func compactTabLabel(title: String, icon: String, selected: Bool,
                                 downloadBadge: Bool = false) -> some View {
        CinemaCompactTabLabel(title: title, icon: icon, selected: selected,
                              downloadBadge: downloadBadge ? activeDownloadCount : nil,
                              fontSize: simpleViewOptions.comfortable ? max(13, compactLabelSize) : compactLabelSize,
                              minimumHeight: simpleViewOptions.controlHeight(44))
    }

    /// Quiet, persistent "You're offline" strip (#120), shown across every tab while the device has no
    /// network path. Deliberately NOT an alert and NOT the accent update banner: a subdued surface
    /// chip that says the app knows, points at what still works, and clears on its own when
    /// connectivity returns (the monitor's debounced signal, so a brief flap never flashes it).
    /// Signal only: it never navigates, and online surfaces stay reachable for cached browsing.
    @ViewBuilder private var offlineBanner: some View {
        if connectivity.isOffline {
            HStack(spacing: 8) {
                Image(systemName: "wifi.slash")
                    .font(.system(size: 13, weight: .semibold))
                Text("You're offline. Downloads and Settings still work.")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background {
                Color.clear.vortxGlassStrip(edge: .top)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Theme.Palette.hairline).frame(height: 0.5)
                    }
            }
            .accessibilityElement(children: .combine)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    /// Quiet update strip shown across every tab when a newer release is available and not yet
    /// dismissed for that version. Open only its exact release page. The × remembers this version.
    @ViewBuilder private var updateBanner: some View {
        // Suppress while the modal popup is pending so the user isn't nagged twice; the banner is the quiet
        // fallback for after the popup is dismissed (dismissing it sets dismissedUpdateVersion, so the banner
        // then stays hidden for that build too).
        if let u = updates.available, u.key != dismissedUpdateVersion, updates.prompt == nil {
            // S10: a quiet surface strip with an accent icon/title, not a full solid-accent fill. The accent
            // is contractually focus / selection / primary / progress, not a passive-notice background; this
            // matches the offline strip's treatment (surface fill + bottom hairline) while still reading as
            // actionable via the accent icon and title.
            HStack(spacing: 10) {
                Button {
                    guard updates.available == u, let url = u.releasePageURL else { return }
                    openURL(url)
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "arrow.down.circle.fill").font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(Theme.Palette.accent)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Update available").font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(Theme.Palette.accent)
                            Text("\(u.name) · tap to get it")
                                .font(.system(size: 12)).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
                        }
                        Spacer(minLength: 8)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Update available: \(u.name). Opens the downloads page.")
                Button { dismissedUpdateVersion = u.key } label: {
                    Image(systemName: "xmark").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .padding(8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss update notice")
            }
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background {
                Color.clear.vortxGlassStrip(edge: .top)
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(Theme.Palette.hairline).frame(height: 0.5)
                    }
            }
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    #if !os(tvOS)
    /// Number of downloads currently in flight (state == .downloading), driving the Library tab badge so
    /// the user can see work is running and where it lives. Excludes completed/failed/queued/paused.
    private var activeDownloadCount: Int {
        guard downloads.permitsLibrary else { return 0 }
        return downloads.records.reduce(0) { $0 + ($1.state == .downloading ? 1 : 0) }
    }

    /// A small accent notification badge carrying the active-download count, overlaid on the Library tab.
    /// Subtle by design: the ember accent circle with onAccent ink, capped at "9+" so a long queue stays
    /// a compact pill. Offset up-and-out so it reads as a badge on the glyph rather than over it.
    private func downloadCountBadge(_ count: Int) -> some View {
        Text(count > 9 ? "9+" : "\(count)")
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(Theme.Palette.onAccent)
            .padding(.horizontal, 5)
            .frame(minWidth: 16, minHeight: 16)
            .background(Theme.Palette.accent, in: Capsule())
            .offset(x: 6, y: -6)
            .accessibilityLabel("\(count) active downloads")
    }
    #endif

    private func tabButton(_ item: Tab) -> some View {
        let selected = tab == item
        let base = Button { selectTab(item) } label: {
            compactTabLabel(title: item.title, icon: selected ? item.icon : item.inactiveIcon,
                            selected: selected, downloadBadge: item == .library)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(item.title)
        .accessibilityHint("Switches to \(item.title) tab")
        .accessibilityAddTraits(selected ? [.isSelected] : [])

        #if os(macOS)
        return base
            .focusable()
            .focused($tabFocus, equals: .tab(item.rawValue))
            .macFocusRing(tabFocus == .tab(item.rawValue), cornerRadius: Theme.Radius.control)
        #else
        return base
        #endif
    }
}

// NavigationStack can drop the tab bar's safe area in a pushed destination.
// Measure the complete reservation, including an active party row and the home indicator.
private enum CinemaCompactBottomInsetKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    @Entry var cinemaCompactTopNavigation = false

    var cinemaCompactBottomInset: CGFloat {
        get { self[CinemaCompactBottomInsetKey.self] }
        set { self[CinemaCompactBottomInsetKey.self] = newValue }
    }
}

/// Shipping and offline render fixtures share the same inset owner, so the floating pill reserves
/// scroll clearance while the screen's safe-area background can continue behind and around it.
struct CinemaCompactNavigationShell<Screen: View, Navigation: View>: View {
    @Environment(\.cinemaCompactTopNavigation) private var compactTop
    @ViewBuilder let screen: Screen
    @ViewBuilder let navigation: Navigation

    var body: some View {
        GeometryReader { viewport in
            screen
                .environment(\.cinemaCompactBottomInset, viewport.safeAreaInsets.bottom)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .safeAreaInset(edge: compactTop ? .top : .bottom, spacing: 0) { navigation }
    }
}

/// Shared compact navigation chrome. RootTabView supplies the real destination buttons; the offline
/// Cinema fixture supplies inert buttons, which lets it render the actual safe-area treatment without
/// constructing the root's account/session state.
struct CinemaTabBarChrome<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            #if os(macOS)
            .focusSection()
            #endif
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Tabs")
            .padding(.horizontal, Theme.Space.sm)
            .padding(.vertical, Theme.Space.xs)
            .vortxNavigationGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.xs)
    }
}

/// Shared compact tab glyph/label treatment. The root continues to own tab selection and download state.
struct CinemaCompactTabLabel: View {
    let title: String
    let icon: String
    let selected: Bool
    var downloadBadge: Int? = nil
    var fontSize: CGFloat = 12
    var minimumHeight: CGFloat = 44

    var body: some View {
        VStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .semibold))
                .frame(height: 22)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)
                .foregroundStyle(selected ? Theme.Palette.onAccent : .white)
                .vortxGlassInk(!selected)
                .vortxGlassActive(selected, in: Capsule())
                .overlay(alignment: .topTrailing) {
                    if let downloadBadge, downloadBadge > 0 {
                        Text(downloadBadge > 9 ? "9+" : "\(downloadBadge)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(Theme.Palette.onAccent)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 16, minHeight: 16)
                            .background(Theme.Palette.accent, in: Capsule())
                            .offset(x: 6, y: -6)
                            .accessibilityLabel("\(downloadBadge) active downloads")
                    }
                }
            Text(title)
                .font(.system(size: fontSize, weight: selected ? .bold : .semibold))
                .foregroundStyle(.white)
                .vortxGlassInk()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: minimumHeight)
        .padding(.bottom, 2)
        .contentShape(Rectangle())
    }
}

private struct CinemaFixtureDisablesArtworkLoadingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var cinemaFixtureDisablesArtworkLoading: Bool {
        get { self[CinemaFixtureDisablesArtworkLoadingKey.self] }
        set { self[CinemaFixtureDisablesArtworkLoadingKey.self] = newValue }
    }
}

private extension View {
    /// macOS: reclaim the top container safe area (the window titlebar / traffic-light band) so a
    /// full-bleed root view reaches the physical window top (y=0) instead of starting below the ~20pt
    /// titlebar strip. Applied to the Home NavigationStack so the billboard hero matches the Detail hero's
    /// edge-to-edge top (a scroll view nested inside the stack cannot reclaim past the stack's own frame,
    /// so the ignore has to sit on the stack). No-op on iOS / iPad (no titlebar strip; they already bleed).
    @ViewBuilder func macBleedUnderTitlebar() -> some View {
        #if os(macOS)
        ignoresSafeArea(.container, edges: .top)
        #else
        self
        #endif
    }
}

/// Home: Continue Watching + each installed catalog as a horizontal poster rail, from the shared
/// engine, under the interactive featured hero. Signed-out shows a sign-in prompt; the rails populate
/// as the engine hydrates.
private struct iOSCWDetailTarget: Hashable {
    let item: FeaturedHeroItem
    let resumeSeconds: Double?
    let videoID: String?
    let traktSessionID: TraktSessionID?
    let intent: HomeContinueWatchingSelection.Intent
}

private struct iOSLibraryCWDetailTarget: Hashable {
    let item: FeaturedHeroItem
    let resumeSeconds: Double?
    let videoID: String?
    let owner: PlaybackMutationTarget

    init(_ rail: RailItem, owner: PlaybackMutationTarget) {
        item = .from(rail: rail)
        resumeSeconds = rail.resumeSeconds
        videoID = rail.cwVideoId
        self.owner = owner
    }
}

/// A quick-view Watch intent. Detail owns authoritative metadata/source settlement; this value only says
/// that the viewer explicitly chose Watch, keeping it distinct from a plain Details navigation. It remains
/// module-visible so the paginated category browser can preserve that distinction after resolving a `tmdb:` id.
struct CinemaDetailTarget: Hashable {
    let item: FeaturedHeroItem
    let autoPlay: Bool
}

private struct iOSCWProducerProvenance: @unchecked Sendable {
    let source: TraktPlaybackShadow.ContinueWatchingSource
    let traktSessionID: TraktSessionID?
    let intent: HomeContinueWatchingSelection.Intent

    @MainActor
    func isCurrent(traktSessionID currentSessionID: TraktSessionID?) -> Bool {
        guard intent.isCurrent() else { return false }
        switch source {
        case .local:
            return traktSessionID == nil
        case .trakt:
            guard let traktSessionID else { return false }
            return currentSessionID == traktSessionID
        case .simkl:
            return intent.simklSessionID != nil && SIMKLAuth.storedSessionID == intent.simklSessionID
        }
    }
}

private struct iOSCWRenderSnapshot {
    let items: [RailItem]
    let provenance: iOSCWProducerProvenance
    let status: String?
}

private struct iOSCWDisplayedRows {
    let display: CWDisplayProjection
    let provenance: iOSCWProducerProvenance
    let items: [RailItem]
    let unknownSections: [HomeContinueSection<RailItem>]
    let status: String?
    let hasQueue: Bool
}

private extension iOSCWRenderSnapshot {
    @MainActor func displaying(_ calendar: ReleaseCalendarModel, active: Bool) -> iOSCWDisplayedRows {
        let display = CWDisplayProjection(source: provenance.source, target: provenance.intent.context.nativeTarget,
                                          calendar: calendar, active: active && !items.isEmpty)
        let grouped = display.groups(items)
        return .init(display: display, provenance: provenance, items: grouped.items,
                     unknownSections: display.unknownSections(grouped.unknown), status: status, hasQueue: !items.isEmpty)
    }
}

private struct iOSCWPresentationSnapshot {
    let selection: HomeContinueWatchingSelection.Snapshot
    let render: iOSCWRenderSnapshot
    let localInput: [AppleHomeHistoryProjection.Key]
}

/// A static Home-only continuation of the hero palette. No blur, material, image work or
/// animation loop: the theme canvas remains opaque, including OLED's true-black base.
private struct HomeCinemaAtmosphere: View {
    let canvas: Color
    let tint: Color
    let reduceTransparency: Bool
    let highContrast: Bool
    let reach: CGFloat

    var body: some View {
        let alpha = HomeAtmospherePolicy.alpha(reduceTransparency: reduceTransparency, highContrast: highContrast)
        return ZStack {
            canvas
            if alpha > 0 {
                RadialGradient(colors: [tint.opacity(alpha), .clear],
                               center: .topLeading, startRadius: 8, endRadius: reach)
                RadialGradient(colors: [tint.opacity(alpha * 0.62), .clear],
                               center: .topTrailing, startRadius: 20, endRadius: reach)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct iOSHomeView: View {
    @Environment(\.browseDecorations) private var decorations
    /// True only when this is the visible tab; gates the macOS window-titlebar wordmark (#46).
    var isActive: Bool = true
    var onBrowse: (() -> Void)? = nil
    var onNavigationDepthChanged: ((Int) -> Void)? = nil
    @Environment(\.scenePhase) private var scenePhase
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    /// A fullscreen player covers Home (macOS keeps it mounted at opacity 0 under the root overlay): the
    /// playback-time refresh handlers below hold, and one catch-up runs when the player closes.
    @ObservedObject private var playbackGate = FullscreenPlaybackGate.shared
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks the tabs even with no Stremio account connected
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @EnvironmentObject private var profiles: ProfileStore   // gate Continue Watching on the active profile's own history
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
    @State private var showSignIn = false
    @State private var homeSurpriseRoute: HomeSurpriseRoute?
    @StateObject private var heroOwner = HomeHeroOwner()
    private var hero: FeaturedHeroModel { heroOwner.model }
    @ObservedObject private var homeTaste = HomeTaste.shared
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var recommendationNotice: RecommendationNotice?
    private var recommendationActions: RecommendationActions? {
        RecommendationActions(feedback.viewer, notice: $recommendationNotice)
    }
    private var visibleInterests: [ForYouRowsModel.Row] {
        feedback.visibleInterests(forYouRows, store: forYou)
    }
    @StateObject private var topPicks = TopPicksModel()   // local recommendations from this profile's history
    @StateObject private var becauseYouWatched = BecauseYouWatchedModel()   // "Because you watched <title>" rail, seeded from recent watches
    @StateObject private var traktRails = TraktRailsModel()   // Trakt watchlist as a client-side rail (dormant with empty creds)
    @StateObject private var simklRails = SIMKLRailsModel()   // SIMKL plan-to-watch as a client-side rail (dormant with empty creds)
    @StateObject private var mediaServerRails = MediaServerCatalogsModel()   // "Recently added" on connected Plex/Jellyfin/Emby servers (dormant with none)
    @StateObject private var releaseCalendar = ReleaseCalendarModel()   // "Upcoming Episodes" from the series library (next 45 days)
    @StateObject private var curated = CuratedCollectionsModel()   // editorial Cinemeta-backed rails (B3)
    @StateObject private var forYouRows = ForYouRowsModel()   // For You interest rows + smart collections pinned to Home
    @ObservedObject private var forYou = ForYouStore.shared   // the profile's interests and smart collections (synced)
    @State private var interestsPresentation: iOSForYouInterestsPresentation?
    /// Profiles already offered the interests picker this session, so dismissing the sheet is "not now".
    @State private var interestsOffered: Set<UUID> = []
    @AppStorage("vortx.home.showCuratedRails") private var showCuratedRails = true   // owner-toggleable: hide the built-in editorial rails
    @ObservedObject private var collectionsHub = CollectionsHubModel.shared   // Collections hub (shared singleton)
    @ObservedObject private var imported = ImportedCatalogs.shared   // user-imported list catalogs, rendered as Home rows
    @ObservedObject private var homeLayout = HomeCatalogueStore.shared
    @State private var homeWatchSnapshot: HomeWatchSnapshot?
    private var catalogueVisibility: HomeCatalogueVisibility {
        .init(revision: homeLayout.revision, owner: homeLayout.owner?.id, expanded: homeLayout.window.expanded,
              railHidden: railPrefs.isHidden(.addonCatalogs), hidden: homeCatalogPrefs.hidden)
    }
    private var cataloguePresentation: HomeCataloguePresentation {
        .init(board: core.boardRows, layout: homeLayout.layout, hidden: homeCatalogPrefs.hidden,
              demand: core.homeCatalogueDemand)
    }
    private var visibleHomeRows: [CoreBoardRow] {
        // Stations use the filtered Live shelf. Bare catalogue IDs are never
        // hero, recommendation, warm-up or keyboard candidates.
        guard !profiles.needsPicker, !railPrefs.isHidden(.addonCatalogs) else { return [] }
        return cataloguePresentation.visibleRows(expanded: homeLayout.window.expanded)
            .filter { !LiveGuideChannel.isLinearType($0.type) }
    }
    @ObservedObject private var railPrefs = HomeRailPreferences.shared   // user's Home row order + hidden set (Continue Watching stays pinned first)
    @ObservedObject private var homeCatalogPrefs = CatalogPreferences.shared
    private var showCollectionsHub: Bool { homeCatalogPrefs.showCollectionsHome }
    @AppStorage(ContinueWatchingPreferences.sourceKey) private var continueWatchingSource = "local"
    @AppStorage(ContinueWatchingPreferences.windowKey) private var continueWatchingWindow = "20"
    @State private var overlayHistory = ApplePresentationPublicationCache<[String: WatchEntry],
        (cw: [CoreCWItem], library: [CoreCWItem])>()
    @State private var cachedContinueWatching: iOSCWPresentationSnapshot?
    @State private var path = NavigationPath() {
        didSet { if path != oldValue { continueWatchingRequestID = nil } }
    }
    private var pathBinding: Binding<NavigationPath> {
        Binding(get: { path }, set: { path = $0 })
    }
    @State private var unavailableContinueWatching: String?
    @State private var showCustomizeHome = false   // presents the Home rows reorder/hide editor
    /// A Continue-Watching card's direct resume launches the player straight from Home (#11).
    @State private var player: iOSPlayerLaunch? {
        didSet { if player?.id != oldValue?.id { continueWatchingRequestID = nil } }
    }
    private var playerBinding: Binding<iOSPlayerLaunch?> {
        Binding(get: { player }, set: { player = $0 })
    }
    @State private var continueWatchingRequestID: UUID?
    @State private var resumeTask: Task<Void, Never>?
    @State private var pendingPlay: AppleCWPendingPlay<HomeContinueWatchingSelection.Intent>?
    @State private var unavailableSource: CWManualSourceRequest?
    /// Owns the post-playback source contribution started by a direct resume.
    /// Cancellation must follow Home teardown instead of escaping in a detached task.
    @State private var resumeHoardTask: Task<Void, Never>?
    #if os(macOS)
    /// macOS keyboard browse: which Home poster card is focused. Passed to each rail so its cards become
    /// `.focusable()` and join native arrow traversal; nil on iOS (this whole member is macOS-only).
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var macFocus: MacBrowseFocus?
    @State private var macGenreIDs: [String: [String]] = [:]
    @State private var macCatalogueIDs: [String: [String]] = [:]
    /// Debounces the focus -> hero feature: focus churns rapidly as the rails enrich, so we wait for ~300ms
    /// of focus stability before cross-fading the billboard (otherwise the hero flickers every 0.3-0.5s).
    @State private var macFocusDebounceTask: Task<Void, Never>?
    @State private var macReleaseIDs: [String] = []
    @State private var macDiscoveryRows: [DiscoverShelfKeyboard.Targets] = []
    @State private var macStationIDs: [String: [String]] = [:]
    #endif

    /// All Home rail items in display order (Continue Watching first, then catalog rows), as
    /// `RailItem`s carrying the catalog preview fields so the hero seeds richly. CW entries also
    /// carry their in-progress `video_id` so a direct resume can confirm the remembered link
    /// still matches the episode the engine is parked on. The owner profile rides the account's
    /// engine history; an overlay profile rides its own private synced overlay (never the account).
    private var continueWatchingSnapshot: HomeContinueWatchingSelection.Snapshot {
        cachedContinueWatching?.selection
            ?? HomeContinueWatchingSelection.waitingForPresentation(core: core, profiles: profiles)
    }

    private var continueWatchingRenderSnapshot: iOSCWRenderSnapshot {
        if let cached = cachedContinueWatching {
            guard cached.selection.intent.isCurrent(core: core, profiles: profiles) else {
                // Every sync merge republishes the native account binding, and the next history publication
                // re-captures it. Until then the same profile keeps its row instead of flashing empty; any other
                // profile, source or session change still blanks it.
                if HomeContinueWatchingSelection.awaitsRecapture(cached.selection.intent, core: core, profiles: profiles) {
                    return cached.render
                }
                return iOSCWRenderSnapshot(items: [], provenance: cached.render.provenance,
                                          status: "Waiting for this profile's acknowledged account and Continue Watching settings…")
            }
            return cached.render
        }
        let snapshot = continueWatchingSnapshot
        return iOSCWRenderSnapshot(items: [], provenance: iOSCWProducerProvenance(
            source: snapshot.selection.source, traktSessionID: snapshot.selection.sessionID,
            intent: snapshot.intent), status: snapshot.selection.status)
    }

    /// ProfileStore publishes in willSet. Call this after that publication commits so the
    /// existing profile builders read the new watch dictionary, once per actual mutation.
    @discardableResult
    private func refreshOverlayHistoryProjection() -> Bool {
        guard !core.usesNativeProfileState, !profiles.activeUsesEngineHistory else { return false }
        let store = profiles
        return overlayHistory.accept(store.watch, owner: store.activeID) {
            (cw: store.cwItems, library: store.libraryItems)
        }
    }

    private var localContinueWatchingItems: [CoreCWItem] {
        core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? core.continueWatching : overlayHistory.value(for: profiles.activeID)?.cw ?? []
    }

    private var homeHistoryKey: [AppleHomeHistoryProjection.Key] {
        AppleHomeHistoryProjection.key(localContinueWatchingItems)
    }

    /// Selection sorting and metadata/card conversion happen on source publications, never
    /// on unrelated Home body evaluations. The selected user window (including 100/90 days)
    /// remains intact; only observer/hero inputs are capped at thirty.
    private func refreshContinueWatchingPresentation(localItems: [CoreCWItem]? = nil, selectionChanged: Bool = true) {
        let incoming = localItems ?? localContinueWatchingItems
        // A cached waiting placeholder is never accepted data: its captured context can turn current
        // once the profile settles, so every publication selects again until a real producer lands.
        let reusable = !selectionChanged ? cachedContinueWatching.flatMap { cached in
            (!cached.selection.awaitsProducer && cached.selection.intent.isCurrent(core: core, profiles: profiles)) ? cached : nil
        } : nil
        let input = reusable?.localInput ?? AppleHomeHistoryProjection.inputKey(incoming)
        if localItems != nil, selectionChanged, let cached = cachedContinueWatching,
           !cached.selection.awaitsProducer, cached.localInput == input,
           cached.selection.intent.isCurrent(core: core, profiles: profiles) { return }
        let snapshot: HomeContinueWatchingSelection.Snapshot
        if let cached = reusable {
            snapshot = cached.selection
        } else {
            snapshot = HomeContinueWatchingSelection.current(core: core, profiles: profiles,
                localItemsOverride: incoming)
        }
        let selection = snapshot.selection
        let residentCatalog = visibleHomeRows.flatMap(\.items)
        let items = selection.items.map {
            // Remote private history keeps its own bounded snapshot. Local history can reuse public
            // metadata already resident in the catalog/detail; drawing a shelf never fetches anything.
            if selection.source.isPrivate {
                return RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster,
                                progress: selection.displayProgress[$0.id] ?? $0.progress,
                                cwVideoId: $0.state.videoId, cwUpNext: $0.isUpNext, caption: selection.captions[$0.id],
                                resumeSeconds: $0.resumeSeconds, permitsFocusLookup: false, cwState: $0.state)
            }
            return cinemaHistoryRailItem($0, catalog: residentCatalog, residentMeta: core.metaDetails?.meta)
        }
        let render = iOSCWRenderSnapshot(
            items: items,
            provenance: iOSCWProducerProvenance(
                source: selection.source,
                traktSessionID: selection.sessionID,
                intent: snapshot.intent
            ),
            status: selection.status
        )
        cachedContinueWatching = iOSCWPresentationSnapshot(selection: snapshot, render: render, localInput: input)
    }

    private func refreshContinueWatchingAfterHistoryReceipt() {
        // The source payload already updated a current producer. A receipt only needs to
        // reselect a snapshot captured before the account/profile binding finished settling,
        // or the waiting placeholder, which is never a producer even once its context is current.
        if let cached = cachedContinueWatching, !cached.selection.awaitsProducer,
           cached.selection.intent.isCurrent(core: core, profiles: profiles) { return }
        refreshContinueWatchingPresentation(selectionChanged: false)
    }

    private var continueWatchingItems: [RailItem] {
        continueWatchingRenderSnapshot.items
    }

    #if os(macOS)
    /// Every Home rail item flattened, for the keyboard-browse hero coupling: a focused card id resolves
    /// to its `RailItem` so the hero can feature it. Mirrors the same sources the rails render from.
    private var allRailItems: [RailItem] {
        // A remote Trakt row stays keyboard-focusable, but never enters the generic hero enrichment pool.
        let continueWatching = continueWatchingRenderSnapshot
        var out = continueWatching.provenance.source.isPrivate ? [] : continueWatching.items
        let suggestions = homeSuggestions
        out += (suggestions.top + (suggestions.watched?.items ?? [])).map { RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, progress: 0) }
        out += visibleHomeRows.flatMap { $0.items }.map {
            RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, progress: 0,
                     background: $0.background, description: $0.description, releaseInfo: $0.releaseInfo,
                     imdbRating: $0.imdbRating, genres: $0.genres)
        }
        if showCuratedRails {
            out += curated.collections.flatMap { $0.items }.map { RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, progress: 0) }
        }
        return out
    }

    /// The Home rails as (title, item-ids) in display order, keyed by the SAME titles the cards focus on
    /// (`MacBrowseFocus.card(rail:item:)`), so arrow nav can step within a row and between rows.
    private var macRails: [(title: String, ids: [String])] {
        var rails: [(String, [String])] = []
        // Continue Watching is pinned first (not part of HomeRailPreferences), matching the render order.
        let watchHistory = homeWatchSnapshot?.presentation(for: continueWatchingSnapshot) ?? .init()
        let rendered = continueWatchingRenderSnapshot.displaying(releaseCalendar, active: isActive && path.isEmpty)
        for group in HomeContinueSection.sections(items: rendered.items, split: homeLayout.layout.watching.split)
            + rendered.unknownSections {
            rails.append((group.title, group.items.map(\.id)))
        }
        if let ids = macStationIDs[LiveStationKeyboard.pinned], !ids.isEmpty {
            rails.append((LiveStationKeyboard.pinned, ids))
        }
        if !watchHistory.recent.isEmpty {
            rails.append((String(localized: "Recently Watched"), watchHistory.recent.map(\.homeFocusID)))
        }
        func add<Card: HomeWatchCard>(_ title: String, _ items: [Card]) {
            let ids = watchHistory.visible(items).map(\.id)
            if !ids.isEmpty { rails.append((title, ids)) }
        }
        // Walk the SAME arranged, non-hidden order the body renders so keyboard traversal matches the screen.
        // Only the keyboard-navigable card rails contribute (the hub/upcoming/etc. rails were never in this
        // nav model); the rest are skipped, exactly as before, just now honoring order + hidden.
        let suggestions = homeSuggestions
        for section in railPrefs.arrange(HomeRail.iOSDefaultOrder) where !railPrefs.isHidden(section) {
            switch section {
            case .forYou:
                if forYouEnabled { for row in visibleInterests { add(row.title, row.items) } }
            case .smartCollections:
                for row in forYouRows.collectionRows { rails.append((row.title, row.items.map(\.id))) }
            case .topPicks:
                add(String(localized: "Top Picks for you"), suggestions.top)
            case .becauseYouWatched:
                if let rail = suggestions.watched { add(rail.title, rail.items) }
            case .addonCatalogs:
                if !profiles.needsPicker, !macReleaseIDs.isEmpty {
                    rails.append((HomeReleaseKeyboard.rail, macReleaseIDs))
                }
                if !profiles.needsPicker {
                    rails += macDiscoveryRows.map { ($0.rail, $0.ids) }
                    rails += cataloguePresentation.keyboardRails(expanded: homeLayout.window.expanded,
                        genreIDs: macGenreIDs, boardLabel: { row in
                            LiveGuideChannel.isLinearType(row.type) ? LiveStationKeyboard.provider(row.id)
                                : HomeCatalogueLayout.catalogue(row.id)
                        }) { row in
                            if LiveGuideChannel.isLinearType(row.type) {
                                return macStationIDs[LiveStationKeyboard.provider(row.id)] ?? []
                            }
                            if let ids = macCatalogueIDs[HomeCatalogueLayout.catalogue(row.id)] { return ids }
                            let cards = LiveTypes.contains(row.type) ? row.items : watchHistory.visible(row.items)
                            return cards.map(\.id)
                        }
                }
            case .editorialCollections:
                if showCuratedRails {
                    for c in curated.collections { add(c.title, c.items) }
                }
            default: break
            }
        }
        return rails
    }

    /// Translate an arrow key into a focus move across `macRails`: Left/Right within a row, Up/Down between
    /// rows (keeping the column where possible). Seeds the first card when nothing is focused yet. This is
    /// what makes arrows actually MOVE on macOS - `.focusable()` + `.focusSection()` join the Tab loop but
    /// never bind arrows to focus movement the way tvOS does, so the ring used to show on a clicked card and
    /// then sit there dead.
    private func advanceMacFocus(_ direction: MoveCommandDirection) {
        let rails = macRails
        guard !rails.isEmpty else { return }
        var r = 0, i = 0
        if case let .card(railTitle, itemID) = macFocus,
           let ri = rails.firstIndex(where: { $0.title == railTitle }),
           let ii = rails[ri].ids.firstIndex(of: itemID) {
            r = ri; i = ii
        } else {
            macFocus = .card(rail: rails[0].title, item: rails[0].ids[0]); return
        }
        switch direction {
        case .left, .right:
            let forward = (direction == .right) != (layoutDirection == .rightToLeft)
            i = max(0, min(rails[r].ids.count - 1, i + (forward ? 1 : -1)))
        case .up:    if r > 0 { r -= 1; i = min(i, rails[r].ids.count - 1) }
        case .down:  if r < rails.count - 1 { r += 1; i = min(i, rails[r].ids.count - 1) }
        @unknown default: break
        }
        macFocus = .card(rail: rails[r].title, item: rails[r].ids[i])
    }

    /// Splitting the resume queue changes rail titles, and Hide may retire the focused card.
    /// Preserve the item when it still has a visible target. Never take focus from the tab bar.
    private func restoreWatchingFocus() {
        if case .tab = macFocus { return }
        let rails = macRails
        if case let .card(rail, item) = macFocus {
            if rails.contains(where: { $0.title == rail && $0.ids.contains(item) }) { return }
            if let next = rails.first(where: { $0.ids.contains(item) }) {
                macFocus = .card(rail: next.title, item: item)
                return
            }
        }
        if let first = rails.first, let id = first.ids.first {
            macFocus = .card(rail: first.title, item: id)
        } else { macFocus = nil }
    }

    /// Changes whenever the Home rails gain/lose content, so focus-seeding can retry once rails hydrate.
    private var macRailSeedKey: Int {
        continueWatchingItems.count + homeSuggestions.top.count + (homeSuggestions.watched?.items.count ?? 0) + visibleHomeRows.count
            + (showCuratedRails ? curated.collections.count : 0) + railPrefs.hidden.count
    }

    /// Seed keyboard focus onto the first card once the rails exist, so a card is the first responder and the
    /// ScrollView's `.onMoveCommand` actually receives arrows. Without a seeded responder macOS has nothing
    /// focused at launch and arrows do nothing (the "Mac arrow-key nav dead" report). Idempotent: seeds only
    /// when nothing is focused yet, once rails have hydrated.
    private func seedMacFocusIfNeeded() {
        guard macFocus == nil, let first = macRails.first, let firstID = first.ids.first else { return }
        macFocus = .card(rail: first.title, item: firstID)
    }
    #endif

    /// The hero's rotation pool: the first ~2-3 of Continue Watching, then the first items of the top
    /// catalog row, capped by the model. These are the titles a Home visitor sees first.
    private var heroCandidates: [FeaturedHeroItem] {
        // A Continue-Watching entry carries only name + poster (no rating / year / genres), so a
        // CW-sourced hero is bare until the slow background HTTP enrichment lands, and when that fetch
        // is unreliable, the hero's meta row stays empty (the reported "no metadata on the backdrop").
        // If the same title is ALSO in a loaded catalog row, seed from that CoreMeta instead: it carries
        // the links-derived rating/year/genres (and a synopsis), so the hero shows its meta immediately,
        // no network round-trip. Falls back to the bare CW seed + enrichment for titles not in a catalog.
        let metaByID = Dictionary(visibleHomeRows.flatMap { $0.items }.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        // Overlay profiles seed from their own watch overlay, never the account's CW.
        let cwSource = localContinueWatchingItems.filter { !LiveGuideChannel.isLinearType($0.type) }
        var items: [FeaturedHeroItem] = cwSource.prefix(3).map { cw in
            if let meta = metaByID[cw.id] { return FeaturedHeroItem.from(meta: meta) }
            return FeaturedHeroItem.from(cw: cw)
        }
        if let row = visibleHomeRows.first(where: { !$0.items.isEmpty }) {
            items += row.items.prefix(3).map(FeaturedHeroItem.from(meta:))
        }
        return items
    }

    private var compactPhoneHome: Bool {
        #if os(iOS)
        return UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    /// Hold one model for the lifetime of Home. Only the banner and its backdrop
    /// subscribe to changes, so rotating the artwork does not rebuild the rails.
    @MainActor
    private final class HomeHeroOwner: ObservableObject {
        let model = FeaturedHeroModel()
        let tint = Tint()

        @MainActor final class Tint: ObservableObject {
            @Published var snapshot: FeaturedHeroTintSnapshot<Color>?
        }

        static func key(for hero: FeaturedHeroModel) -> FeaturedHeroTintKey {
            .init(id: hero.hero?.id, type: hero.hero?.type,
                  artwork: hero.hero?.backdrop ?? hero.hero?.poster)
        }

        func acceptHomeHeroTint(_ snapshot: FeaturedHeroTintSnapshot<Color>) {
            guard snapshot.key == Self.key(for: model) else { return }
            tint.snapshot = snapshot
        }
    }

    private struct HomeHeroBackdrop: View {
        @ObservedObject var model: FeaturedHeroModel
        @ObservedObject var tint: HomeHeroOwner.Tint
        let canvas: Color
        let fallbackAccent: Color
        let reduceTransparency: Bool
        let highContrast: Bool
        let reach: CGFloat

        var body: some View {
            // Retire the old tint as soon as the artwork changes, even before sampling starts.
            let key = HomeHeroOwner.key(for: model)
            HomeCinemaAtmosphere(canvas: canvas, tint: tint.snapshot?.value(for: key) ?? fallbackAccent,
                                 reduceTransparency: reduceTransparency, highContrast: highContrast, reach: reach)
        }
    }

    @ViewBuilder private var homeAmbientCanvas: some View {
        if decorations {
            HomeHeroBackdrop(model: hero, tint: heroOwner.tint,
                             canvas: theme.canvas, fallbackAccent: theme.accent,
                             reduceTransparency: reduceTransparency, highContrast: accessibilityContrast == .increased,
                             reach: FeaturedHeroView.heroHeight + Self.homeHeroExtension + 180)
        } else {
            theme.canvas
        }
    }

    #if os(macOS)
    /// Mac Home: the hero runs down to just above the Customize row (owner, 2026-10-16), which sits `xs` under
    /// it. The hero takes over the rest of the two stack gaps (with the 1pt back-to-top marker between them)
    /// that used to separate them, so Customize and everything below it keep their place on screen.
    private static let homeCustomizeGap = Theme.Space.xs
    private static let homeHeroExtension = Theme.Space.lg * 2 + 1 - homeCustomizeGap
    #else
    private static let homeHeroExtension: CGFloat = 0
    #endif

    /// The shared hero owns its contained card geometry on every touch/desktop page.
    @ViewBuilder
    private var homeFeaturedHero: some View {
        FeaturedHeroView(model: hero, onOpen: { path.append($0) }, eyebrow: String(localized: "Featured"),
                         onTintChange: heroOwner.acceptHomeHeroTint, extraHeight: Self.homeHeroExtension,
                         fadesWhenIdle: true)
            .trailerAutoplayCovered(!isActive || !path.isEmpty || homeSurpriseRoute != nil || showSignIn
                                    || showCustomizeHome || interestsPresentation != nil || unavailableContinueWatching != nil
                                    || continueWatchingRequestID != nil || player != nil)
    }

    @ViewBuilder
    private var homeNavigation: some View {
        let renderedContinueWatching = continueWatchingRenderSnapshot.displaying(releaseCalendar,
            active: isActive && scenePhase == .active && path.isEmpty && player == nil)
        let renderedNextEpisodes = continueWatchingSnapshot.nextEpisodes.filter(TraktNextEpisodeHomeRow.permitsOpening)
        let watchHistory = homeWatchSnapshot?.presentation(for: continueWatchingSnapshot) ?? .init()
        NavigationStack(path: pathBinding) {
            // The hero is the first scrolling element (an ambient billboard header), not a
            // behind-the-scroll backdrop: that keeps its Play / Trailer buttons + the tappable poster
            // cards reachable (a ScrollView layered over a hero would otherwise eat the hero's taps).
            // Its bottom fades cleanly into canvas with a small gap before the first rail (#52), the
            // old negative-overlap tuck made the hero bleed into Continue Watching.
            ScrollView {
                // In-flow hero: the band is the FIRST scrolling child of the column (not a pinned section
                // header). Pinning put it ON TOP of the rails on macOS, where it intercepted every tap;
                // as a normal first child it scrolls with the content and its own controls stay hit-tested.
                LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                    // The redesign mockup's ember "Featured" hero kicker (Home only; Library / Discover pass
                    // no eyebrow so their heroes are unchanged).
                    // Keep the scroll-to-top identity on the hero itself. A zero-height first sibling still
                    // participates in LazyVStack spacing, which inserted one full `Theme.Space.lg` of canvas
                    // between the navigation bar and the first artwork pixel on Mac.
                    homeFeaturedHero
                        .scrollToTopAnchor()
                    // Once this marker (just below the hero) scrolls out of view, the floating
                    // back-to-top button appears; it hides again when you return to the top (#8).
                    // `active: isActive` keeps a hidden (opacity-switched) Home from writing stale state.
                    // Discover already has either a Home switch or its own tab; no duplicate entry card.
                    #if os(macOS)
                    // macOS has no navigation-bar toolbar on Home (custom chrome), and this app's shared
                    // NSToolbar is fragile (see the Sign In toolbar note below), so the "Customize Home"
                    // entry lives inline here as a subtle trailing button rather than in a toolbar.
                    // The marker shares this stack child so it adds no second gap; the row sits
                    // `homeCustomizeGap` under the hero, which grows into the reclaimed space.
                    VStack(spacing: 0) {
                        Color.clear.frame(height: 0).backToTopMarker(key: TabScrollKeys.home, active: isActive)
                        HStack {
                            Spacer()
                            Button { showCustomizeHome = true } label: {
                                Label(String(localized: "Customize"), systemImage: "slider.horizontal.3")
                                    .font(Theme.Typography.label)
                            }
                            .buttonStyle(.plain)
                            .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.top, Self.homeCustomizeGap - Theme.Space.lg - 1)
                    #else
                    Color.clear.frame(height: 0).backToTopMarker(key: TabScrollKeys.home, active: isActive)
                    #endif
                    FlowLayout(spacing: Theme.Space.sm) {
                        HomeSurpriseButton(isActive: isActive, candidates: homeSurpriseCandidates) { homeSurpriseRoute = $0 }
                        HomeCatalogueEditorLink()
                    }
                    .padding(.horizontal, Theme.Space.md)
                    if renderedContinueWatching.hasQueue {
                        CWDisplayBar(display: renderedContinueWatching.display, hasMatches: !renderedContinueWatching.items.isEmpty)
                    }
                    ForEach(HomeContinueSection.sections(items: renderedContinueWatching.items,
                                                          split: homeLayout.layout.watching.split)
                            + renderedContinueWatching.unknownSections) { group in
                        // Continue Watching is PINNED first (not part of HomeRailPreferences): it is a resume
                        // queue stepped through in recency order, not a browse surface. A CW card tap resumes
                        // the exact last-played stream or finds a fresh source for the same target.
                        // Long-press still offers Details and Remove from Continue Watching.
                        homeRail(PosterRail(title: group.title,
                                            eyebrow: renderedContinueWatching.provenance.source.isPrivate
                                                ? "From \(renderedContinueWatching.provenance.source.label)"
                                                : String(localized: "Pick up where you left off"),
                                            items: group.items,
                                            onTap: {
                                                handleContinueWatchingTap(
                                                    $0,
                                                    provenance: renderedContinueWatching.provenance
                                                )
                                            },
                                            // Trakt-sourced rows are read-only. Their dismiss action targets
                                            // the local engine, not Trakt, so omit it until remote delete is
                                            // separately designed and authorized.
                                            menu: renderedContinueWatching.provenance.source.isPrivate
                                                ? .none
                                                : .continueWatching,
                                            onDetails: {
                                                guard let target = cwDetailTarget(
                                                    for: $0,
                                                    provenance: renderedContinueWatching.provenance
                                                ) else { return }
                                                path.append(target)
                                            },
                                            accessibilityProvenance:
                                                renderedContinueWatching.provenance.source.isPrivate
                                                ? "From \(renderedContinueWatching.provenance.source.label)"
                                                : nil))
                            .environment(\.cwDisplay, renderedContinueWatching.display)
                            .posterTrailerWhile { renderedContinueWatching.provenance.intent.isCurrent() }
                    }
                    if let status = renderedContinueWatching.status {
                        Text(status).font(.caption).foregroundStyle(.secondary).padding(.horizontal, Theme.Space.md)
                    }
                    TraktNextEpisodeHomeRow(offers: renderedNextEpisodes) { offer in
                        guard TraktNextEpisodeHomeRow.permitsOpening(offer) else { return }
                        path.append(TraktNextEpisodeHomeRoute(offer: offer))
                    }
                    LiveStationShelf(source: .home, active: isActive) { path.append($0) }
                    if let snapshot = homeWatchSnapshot, !watchHistory.recent.isEmpty {
                        recentlyWatchedRail(watchHistory.recent, snapshot: snapshot)
                    }
                    // Every other Home section renders in the user's arranged order, minus the hidden ones
                    // (HomeRailPreferences). Default order + nothing hidden == today's Home exactly, so this is
                    // a no-op until the user customizes via the "Customize Home" editor.
                    ForEach(railPrefs.arrange(HomeRail.iOSDefaultOrder)) { section in
                        if !railPrefs.isHidden(section) {
                            homeSection(section, watchHistory: watchHistory)
                        }
                    }
                    // Use the profile-aware CW source so an overlay profile WITH history never reads as
                    // empty, and one with none still shows the empty state honestly.
                    if core.boardRows.isEmpty && !renderedContinueWatching.hasQueue && renderedNextEpisodes.isEmpty && watchHistory.recent.isEmpty && core.homeCatalogueDemand == nil {
                        emptyState
                    }
                }
                .padding(.bottom, Theme.Space.md)
            }
            // A scroll gesture quiets the ambient hero rotation (resumes after inactivity), the
            // billboard never yanks the page while the user is browsing (#53).
            .scrollDismissesHeroRotation(model: hero)
            .homeWatchReading(isActive && !playbackGate.playerActive ? homeLayout.watchRequest : nil, into: $homeWatchSnapshot)
            .task(id: isActive && scenePhase == .active && continueWatchingSource == "trakt") {
                guard isActive, scenePhase == .active, continueWatchingSource == "trakt" else { return }
                HomeContinueWatchingSelection.refreshVisibleTraktNextEpisodes(core: core, profiles: profiles)
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 300_000_000_000) }
                    catch { return }
                    guard !Task.isCancelled, isActive, scenePhase == .active,
                          continueWatchingSource == "trakt" else { return }
                    HomeContinueWatchingSelection.refreshVisibleTraktNextEpisodes(core: core, profiles: profiles)
                }
            }
            // Re-tapping the active Home tab scrolls back to the top anchor above the hero.
            .scrollToTopOnBump(TabScrollKeys.home)
            .disablePosterTrailers(!isActive || !path.isEmpty || homeSurpriseRoute != nil || showSignIn
                || showCustomizeHome || interestsPresentation != nil || unavailableContinueWatching != nil
                || player != nil || continueWatchingRequestID != nil)
            // A floating back-to-top button appears once you scroll past the fold (#8); it bumps the same
            // signal as a tab re-tap, so it shares the anchor and animation above.
            .backToTopButton(key: TabScrollKeys.home, active: isActive)
            #if os(macOS)
            // Arrow keys MOVE the keyboard-browse selection. These live on the ScrollView (not the
            // NavigationStack) because on macOS the inner ScrollView is first responder and swallows arrow
            // keys, so onMoveCommand attached to the stack never fired (the "Mac arrow-key nav dead" report).
            // On plain SwiftUI/macOS, .focusable() + .focusSection() join the Tab loop but do NOT bind arrows
            // to focus movement (unlike tvOS). advanceMacFocus walks the rails and sets macFocus.
            .environment(\.sourceFocusVisible, isActive && scenePhase == .active && path.isEmpty && player == nil)
            .onMoveCommand {
                SourceFocus.shared.directionMoved()
                advanceMacFocus($0)
            }
            .environment(\.homeReleaseFocus, $macFocus)
            .onPreferenceChange(LiveStationKeyboard.self) { ids in
                macStationIDs = ids
                if isActive { restoreWatchingFocus() }
            }
            .onPreferenceChange(HomeReleaseKeyboard.self) { ids in
                macReleaseIDs = ids
                if isActive { restoreWatchingFocus() }
            }
            .onPreferenceChange(DiscoverShelfKeyboard.self) { rows in
                let previous = macDiscoveryRows
                macDiscoveryRows = rows
                guard isActive, path.isEmpty else { return }
                if case let .card(rail, id) = macFocus, let old = previous.first(where: { $0.rail == rail }),
                   let next = rows.first(where: { $0.rail == rail })?.restoring(id, from: old) {
                    macFocus = .card(rail: rail, item: next)
                } else { restoreWatchingFocus() }
            }
            .onPreferenceChange(HomeGenreKeyboard.self) { ids in
                macGenreIDs = ids
                if isActive { restoreWatchingFocus() }
            }
            .onPreferenceChange(HomeCatalogueKeyboard.self) { ids in
                macCatalogueIDs = ids
                if isActive && path.isEmpty { restoreWatchingFocus() }
            }
            // Escape steps focus up a level: drop the focused card so the keyboard browse returns to a
            // neutral state (the bottom tab strip is its own focus space, reachable via Tab / arrows).
            .onExitCommand { macFocus = nil }
            // Keyboard browse drives the hero: the focused poster features in the billboard (the tvOS
            // focused-card-hero behaviour, adapted for the Mac). Focus leaving the cards lets it resume.
            // Debounced ~300ms: focus churns as the rails enrich, so feature only once focus settles.
            .onValueChange(of: macFocus) { newValue in
                macFocusDebounceTask?.cancel()
                macFocusDebounceTask = Task {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    guard !Task.isCancelled else { return }
                    if case let .card(_, itemID) = newValue, let item = allRailItems.first(where: { $0.id == itemID }) {
                        hero.feature(FeaturedHeroItem.from(rail: item))
                    } else {
                        hero.noteInteraction()
                    }
                }
            }
            // Seed focus onto the first card so a responder exists and arrows start moving: once on appear,
            // and again when the rails first hydrate (boardRows / CW arrive async after onAppear).
            .onAppear { seedMacFocusIfNeeded() }
            .onValueChange(of: macRailSeedKey) { _ in seedMacFocusIfNeeded() }
            .onValueChange(of: homeWatchSnapshot?.request) { _ in if isActive { restoreWatchingFocus() } }
            .onValueChange(of: homeLayout.layout.watching.split) { _ in if isActive { restoreWatchingFocus() } }
            .onValueChange(of: renderedContinueWatching.display.options.mode) { _ in
                if isActive && path.isEmpty { restoreWatchingFocus() }
            }
            .onValueChange(of: feedback.revision) { _ in if isActive && path.isEmpty { restoreWatchingFocus() } }
            #endif
            .background(homeAmbientCanvas.viewerBackground().ignoresSafeArea())
            .stremioWordmarkTitle(String(localized: "Home"), isActive: isActive, showsPhoneParty: false)
            // iOS-only: a runtime insert/remove of this trailing toolbar item when sign-in flips also
            // trips the shared-window NSToolbar on macOS (same crash class as the principal item). On
            // macOS sign-in lives in Settings -> Account ("VortX account & sync").
            #if os(iOS)
            .toolbar {
                if compactPhoneHome, let onBrowse, path.isEmpty {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button(action: onBrowse) {
                            Label("Discover", systemImage: "safari")
                                .labelStyle(.iconOnly)
                                .font(.body.weight(.semibold))
                                .frame(width: 44, height: 44)
                                .vortxNavigationDisc()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Discover")
                        .accessibilityHint("Browse genres and catalogs")
                    }
                }
                // Always-present (never inserted/removed at runtime), so it never trips the NSToolbar churn
                // the conditional Sign In item is guarded against below. iOS uses a UINavigationBar here, so
                // it is safe regardless; the entry point on macOS is the inline button in the rail column.
                ToolbarItemGroup(placement: .primaryAction) {
                    if UIDevice.current.userInterfaceIdiom == .phone, path.isEmpty {
                        WatchPartyBrowseButton(iconOnly: true)
                    }
                    Button { showCustomizeHome = true } label: { Image(systemName: "slider.horizontal.3") }
                        .accessibilityLabel(Text("Customize Home"))
                }
                if !(account.isSignedIn || vortxSync.isSignedIn) {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Sign In") { showSignIn = true }
                    }
                }
            }
            #endif
            .sheet(isPresented: $showSignIn) { iOSSignInView().vortxDialogSurface() }
            .sheet(isPresented: $showCustomizeHome) { HomeRailEditorView() }
            .alert("Playback unavailable", isPresented: Binding(get: { unavailableContinueWatching != nil }, set: { if !$0 { unavailableContinueWatching = nil } })) {
                Button("OK", role: .cancel) { unavailableContinueWatching = nil }
            } message: { Text(unavailableContinueWatching ?? "") }
            .onReceive(profiles.$activeID) { incoming in
                if let route = homeSurpriseRoute, incoming != route.access.profile.id { homeSurpriseRoute = nil }
            }
            .onReceive(profiles.$profiles) { incoming in
                if let route = homeSurpriseRoute,
                   !route.access.matchesPublishedNavigationProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch) { homeSurpriseRoute = nil }
            }
            .onReceive(profiles.$pickedThisLaunch) { picked in
                if !picked, profiles.profiles.count > 1 { homeSurpriseRoute = nil }
            }
            .onReceive(core.$revision) { _ in
                if let route = homeSurpriseRoute, !route.access.isNavigationCurrent(profiles: profiles, core: core) { homeSurpriseRoute = nil }
            }
            .onReceive(account.$credentialBoundaryGeneration) { _ in homeSurpriseRoute = nil }
            .liveTVProfileBinding()
            .navigationDestination(for: LiveStationChoice.self) { choice in
                LiveChannelPage(choice: choice, title: choice.channel.guideName)
            }
            .navigationDestination(isPresented: homeSurprisePresented) {
                if let route = homeSurpriseRoute {
                    HomeSurpriseDestination(route: route).id(route.id)
                }
            }
            .navigationDestination(for: FeaturedHeroItem.self) { item in
                // Thread the hub card's already-resolved art so the detail hero never blanks while (or if)
                // Cinemeta meta is nil for a new/unreleased title.
                iOSDetailView(id: item.id, type: item.type, title: item.name,
                              seedBackdrop: item.backdrop, seedLogo: item.logo)
            }
            .navigationDestination(for: CWManualSourceRequest.self) { CWManualSourcePage(request: $0) }
            .navigationDestination(for: iOSCWDetailTarget.self) { target in
                if target.intent.permitsDetails(id: target.item.id, type: target.item.type, videoID: target.videoID), target.traktSessionID == nil
                    || TraktAuth.storedSessionID == target.traktSessionID {
                    iOSDetailView(
                        id: target.item.id,
                        type: target.item.type,
                        title: target.item.name,
                        seedBackdrop: target.item.backdrop,
                        seedLogo: target.item.logo,
                        initialResumeSeconds: target.resumeSeconds,
                        initialVideoID: target.videoID,
                        initialTraktSessionID: target.traktSessionID,
                        initialContinueWatchingIntent: target.intent
                    )
                }
            }
            .navigationDestination(for: TraktNextEpisodeHomeRoute.self) { target in
                TraktNextEpisodeHomeDestination(offer: target.offer)
            }
            .navigationDestination(for: CinemaDetailTarget.self) { target in
                iOSDetailView(id: target.item.id, type: target.item.type, title: target.item.name,
                              seedBackdrop: target.item.backdrop, seedLogo: target.item.logo,
                              autoPlayOnAppear: target.autoPlay)
            }
            .navigationDestination(for: HubTarget.self) { target in
                iOSCategoryBrowse(target: target, path: pathBinding)
            }
            .navigationDestination(for: CinemaBoardCatalogTarget.self) { target in
                CinemaBoardCatalogBrowse(target: target, path: pathBinding)
            }
            .navigationDestination(for: XperienceHomeRoute.self) { _ in
                XperienceCollectionsBrowserView()
                    #if os(macOS)
                    .macBackAffordance()
                    #endif
            }
            .modifier(AppleCWProgress(pending: continueWatchingRequestID != nil,
                                      unavailable: $unavailableSource, choose: { fallback in
                guard isActive, path.isEmpty, player == nil, !showSignIn, !showCustomizeHome,
                      fallback.intent == continueWatchingRenderSnapshot.provenance.intent else { return }
                path.append(fallback)
            }) {
                continueWatchingRequestID = nil
                resumeTask?.cancel()
            })
            .onValueChange(of: continueWatchingRequestID) { id in
                if id == nil { resumeTask?.cancel(); resumeTask = nil; pendingPlay = nil }
            }
            .iOSPlayerCover(playerBinding, account: account, core: core)
        }
    }

    private var homeHistoryObservers: some View {
        homeNavigation
        // Home black-band follow-up: reclaim the last ~20pt window-titlebar strip so the billboard art
        // reaches y=0 like the Detail hero. The ScrollView-level ignore above reclaims the shell's floated
        // chrome band, but the NavigationStack still respects the window titlebar safe area, which a scroll
        // view inside it cannot punch through, so the stack itself ignores that top region. macOS-only.
        .macBleedUnderTitlebar()
        // Re-tapping the active Home tab pops any pushed detail back to root (#22); the scroll-to-top
        // above then lands on the root anchor. Switching tabs never bumps, so pushes survive switches.
        .popToRootOnBump(TabScrollKeys.home, path: pathBinding)
        .controllerMenuShortcut(when: isActive && path.isEmpty && homeSurpriseRoute == nil
            && !showSignIn && !showCustomizeHome && interestsPresentation == nil
            && player == nil && unavailableContinueWatching == nil && continueWatchingRequestID == nil)
        .onValueChange(of: path.count) { depth in
            onNavigationDepthChanged?(depth)
            // The Mac shell always passes isActive: true, so the isActive observer below never fires there.
            // Popping a pushed detail back to the root recaptures a row retired or left waiting meanwhile.
            if depth == 0, !playbackGate.playerActive { refreshContinueWatchingAfterHistoryReceipt() }
        }
        .onAppear { onNavigationDepthChanged?(path.count) }
        // Hidden tabs stay mounted (opacity-switched) and never hit onDisappear, so quiet the ambient
        // hero rotation while this is not the visible tab and re-arm it on return (#24 main-thread work).
        .onValueChange(of: isActive) { active in
            if active {
                refreshContinueWatchingPresentation(selectionChanged: false)
                if scenePhase == .active { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles) }
                hero.seed(heroCandidates, reduceMotion: reduceMotion)
            } else {
                continueWatchingRequestID = nil
                hero.stop()
            }
        }
        .onValueChange(of: scenePhase) { phase in
            if phase == .active, isActive {
                refreshContinueWatchingPresentation()
                HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            }
        }
        // Reseed the pool as content arrives; the model ignores no-op reseeds so rotation isn't reset
        // by routine engine re-emits.
        .onAppear {
            _ = refreshOverlayHistoryProjection()
            refreshContinueWatchingPresentation()
            // Populate the board on appear (mirrors Discover/Library) so the default Cinemeta catalogs
            // fill Home even when SIGNED OUT; the landing screen shows a real backdrop hero + rails
            // instead of a bare empty state. The Sign In button stays in the toolbar. Guarded on empty
            // so a signed-in session (board already loaded at bootstrap) isn't re-fetched.
            if !profiles.needsPicker && core.boardRows.isEmpty && !core.homeCatalogueAdmitted { core.loadBoard() }
            else { core.refreshHomeCatalogueDemand() }
            if isActive, scenePhase == .active { HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles) }
            hero.seed(heroCandidates, reduceMotion: reduceMotion)
            refreshTopPicks()
            refreshReleaseCalendar()
            // Editorial rails are global (Cinemeta-backed), so build them once; the model no-ops while
            // already loaded or in flight, and retries on the next appearance if the first fetch failed.
            if showCuratedRails { curated.load() }
            if showCollectionsHub { collectionsHub.load() }
        }
        // Board publications refresh resident metadata once; history observers below compare
        // at most thirty exact visible entries, including interior progress and artwork changes.
        // ProfileStore.cwItems itself is unbounded and is evaluated only at its watch publication.
        // Every playback-time source below (progress saves, history receipts, scrobble shadows, library adds,
        // the player's own meta load) holds while a fullscreen player covers Home: each one wrote Home state
        // and, on Mac, re-laid out the whole hidden window behind the video. `catchUpAfterPlayback` folds
        // them into one pass when the player closes.
        .onReceive(core.$boardRows.dropFirst()) { _ in
            guard !playbackGate.playerActive else { return }
            DispatchQueue.main.async {
                refreshContinueWatchingPresentation(selectionChanged: false)
                if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
            }
        }
        .onReceive(core.metaDetailsPublisher.dropFirst()) { _ in
            guard !playbackGate.playerActive else { return }
            DispatchQueue.main.async { refreshContinueWatchingPresentation(selectionChanged: false) }
        }
        .onReceive(core.$continueWatching.dropFirst()) { items in
            guard !playbackGate.playerActive else { return }
            guard core.usesNativeProfileState || profiles.activeUsesEngineHistory else { return }
            refreshContinueWatchingPresentation(localItems: items)
        }
        .onValueChange(of: homeHistoryKey) { _ in
            guard !playbackGate.playerActive else { return }
            guard core.usesNativeProfileState || profiles.activeUsesEngineHistory else { return }
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }; refreshTopPicks()
        }
        // The old `.onChange(of: core.revision)` hook observed every board/meta event. Observe the
        // durable history-receipt revision instead; the former `core.changedFields.contains("continue_watching_preview")`
        // check was only a latest-event hint and is intentionally replaced by the durable receipt below.
        .onReceive(core.homeProfilePublished.receive(on: DispatchQueue.main)) { target in
            // Deferred past the profile setters. A superseded receipt cannot expose history.
            // Player dismissal already owes a fresh selection if it was active at delivery.
            guard !playbackGate.playerActive, target.stillOwnsCurrentContext(core: core) else { return }
            refreshContinueWatchingAfterHistoryReceipt()
        }
        .onValueChange(of: core.lastAcceptedHistoryReceipt?.revision) { _ in
            guard !playbackGate.playerActive else { return }
            guard core.lastAcceptedHistoryReceipt != nil else { return }
            refreshContinueWatchingAfterHistoryReceipt()
            refreshTopPicks()
        }
        .onValueChange(of: playbackGate.playerActive) { active in
            if !active { catchUpAfterPlayback() }
        }
    }

    /// The one refresh owed when a fullscreen player closes: everything the held playback-time handlers would
    /// have done (overlay history, Continue Watching, the hero pool, recommendations, Upcoming) in a single
    /// pass, so the viewer comes back to current rows without Home having churned behind the video.
    private func catchUpAfterPlayback() {
        _ = refreshOverlayHistoryProjection()
        refreshContinueWatchingPresentation()
        if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        refreshTopPicks()
        refreshReleaseCalendar()
    }

    private var homeAccountObservers: some View {
        homeHistoryObservers
        .onReceive(profiles.$watch) { watch in
            guard !playbackGate.playerActive else { return }
            let profileID = profiles.activeID
            DispatchQueue.main.async {
                guard profiles.activeID == profileID, profiles.watch == watch,
                      refreshOverlayHistoryProjection() else { return }
                if !core.usesNativeProfileState && !profiles.activeUsesEngineHistory {
                    refreshContinueWatchingPresentation()
                    if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
                    refreshTopPicks()
                }
            }
        }
        .onValueChange(of: profiles.activeID) { _ in
            _ = refreshOverlayHistoryProjection()
            refreshContinueWatchingPresentation()
            HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }; refreshTopPicks()
        }
        .onValueChange(of: core.usesNativeProfileState) { _ in
            _ = refreshOverlayHistoryProjection()
            refreshContinueWatchingPresentation()
        }
        .onValueChange(of: profiles.activeUsesEngineHistory) { _ in
            _ = refreshOverlayHistoryProjection()
            refreshContinueWatchingPresentation()
            refreshTopPicks()
        }
        .onValueChange(of: profiles.active?.discovery?.continueWatchingSource) { _ in refreshContinueWatchingPresentation() }
        .onValueChange(of: profiles.active?.discovery?.continueWatchingWindow) { _ in refreshContinueWatchingPresentation() }
        .onValueChange(of: continueWatchingSource) { _ in
            refreshContinueWatchingPresentation()
            HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
            refreshTopPicks()
        }
        .onValueChange(of: continueWatchingWindow) { _ in refreshContinueWatchingPresentation() }
        .onReceive(NotificationCenter.default.publisher(for: ContinueWatchingPreferences.changedNote)) { _ in
            HomeContinueWatchingSelection.refreshCurrent(core: core, profiles: profiles)
            refreshContinueWatchingPresentation()
        }
        // SIMKL sign-out clears the shadow on the SIMKLAuth actor, which posts there. Main-actor action: hop first.
        .onReceive(NotificationCenter.default.publisher(for: SIMKLContinueWatchingShadow.changedNote)
            .receive(on: DispatchQueue.main)) { _ in
            guard !playbackGate.playerActive else { return }
            refreshContinueWatchingPresentation()
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktHomeNextEpisodeProducer.changedNote)) { _ in
            guard !playbackGate.playerActive else { return }
            refreshContinueWatchingPresentation()
        }
        .onReceive(NotificationCenter.default.publisher(for: TraktPlaybackShadow.changedNote)) { _ in
            guard !playbackGate.playerActive else { return }
            refreshContinueWatchingPresentation()
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
            refreshTopPicks()
        }
        // Library membership drives both Top Picks (its seed set includes the library) and Upcoming Episodes.
        // Library membership remains independently keyed from the bounded visible CW observer.
        .onValueChange(of: core.library?.catalog.count ?? 0) { _ in
            guard !playbackGate.playerActive else { return }
            refreshTopPicks(); refreshReleaseCalendar()
        }
        .onReceive(core.$library.dropFirst()) { _ in
            guard !playbackGate.playerActive else { return }
            DispatchQueue.main.async {
                refreshContinueWatchingPresentation(selectionChanged: continueWatchingSnapshot.selection.source.isPrivate)
            }
        }
        // The Upcoming Episodes bases come from `account.addons`, which loads async after sign-in; rebuild
        // once they arrive (same input set as the notification sweep).
        .onValueChange(of: ReleaseCalendarModel.scope(core, account, profiles)) { _ in refreshReleaseCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshReleaseCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshReleaseCalendar() }
        .onValueChange(of: account.isSignedIn) { _ in refreshTopPicks() }
        .onValueChange(of: homeTaste.revision) { _ in refreshHistorySuggestions() }
        .onValueChange(of: railPrefs.hidden) { _ in refreshHistorySuggestions() }
        .onValueChange(of: catalogueVisibility) { _ in
            core.refreshHomeCatalogueDemand()
            #if os(macOS)
            macFocusDebounceTask?.cancel()
            macFocus = nil
            #endif
            // Remove the previous pool immediately, including any hidden title waiting
            // behind the ordinary hero seed debounce.
            hero.seed([], reduceMotion: reduceMotion)
            if isActive && !playbackGate.playerActive {
                refreshContinueWatchingPresentation(selectionChanged: false)
                hero.seed(heroCandidates, reduceMotion: reduceMotion)
            }
        }
        .onValueChange(of: becauseYouWatchedOwnerKey) { _ in refreshTopPicks() }
        // StremioAccount deliberately suppresses true -> true isSignedIn publication during a same-slot
        // replacement. Email is published by the successful sign-in path, so observe that event directly.
        .onReceive(account.$email) { _ in refreshTopPicks() }
        .onReceive(MediaServerStore.shared.objectWillChange) { _ in
            Task { @MainActor in mediaServerRails.refresh() }
        }
        .onValueChange(of: MediaServerOwner.current) { _ in mediaServerRails.refresh() }
        // A same-slot credential replacement can retain the same email and isSignedIn=true. The
        // non-secret account-boundary generation is published by StremioAccount and is the refresh edge
        // for that replacement; CoreBridge rotates its settled binding before a history receipt is accepted.
        .onReceive(account.$credentialBoundaryGeneration) { _ in
            DispatchQueue.main.async { refreshContinueWatchingPresentation(); refreshTopPicks() }
        }
    }

    var body: some View {
        homeForYouObservers
            .recommendationNotice($recommendationNotice)
            .preference(key: BrowseAmbientHomeKey.self, value: ambientViewer)
    }

    // Only the actual Home landing page can start the clock. Pushed pages, forms,
    // pending Play requests and overlays do not inherit idle time from Home.
    private var ambientViewer: BrowseAmbientViewer? {
        guard BrowseAmbientSettings.supported, AmbientIdle.isEnabled(),
              isActive, path.isEmpty, homeSurpriseRoute == nil, !showSignIn, !showCustomizeHome,
              interestsPresentation == nil, unavailableContinueWatching == nil,
              player == nil, continueWatchingRequestID == nil, !playbackGate.playerActive,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              let profile = profiles.active, profile.id == profiles.activeID,
              !profile.isKids, account.isSignedIn || vortxSync.isSignedIn else { return nil }
        if vortxSync.isSignedIn {
            guard vortxSync.account != nil, vortxSync.accountRestoreState == .ready,
                  !vortxSync.accountReconnectRequired else { return nil }
        }
        return BrowseAmbientViewer(profile: profile.id, credentials: account.credentialBoundaryGeneration)
    }

    /// For You and smart collections follow the profile's synced choices; the interests picker is
    /// offered once per profile the first time its choices are known and still undecided.
    private var homeForYouObservers: some View {
        homeCoreBody
        .onValueChange(of: forYou.interests) { _ in refreshForYou() }
        .onValueChange(of: forYou.collections) { _ in refreshForYou() }
        .onValueChange(of: forYou.ready) { _ in refreshForYou() }
        .onValueChange(of: forYou.profileID) { _ in refreshForYou() }
        .onValueChange(of: isActive) { _ in offerInterestsIfNeeded() }
        .onValueChange(of: profiles.needsPicker) { _ in offerInterestsIfNeeded() }
        .sheet(item: $interestsPresentation) { presentation in
            ForYouInterestsView(session: presentation.session, firstRun: presentation.firstRun) {
                if interestsPresentation?.id == presentation.id { interestsPresentation = nil }
            }
            .environmentObject(theme)
        }
    }

    private var homeCoreBody: some View {
        homeAccountObservers
        // Editorial-rails toggle: build them when turned on, drop them when turned off (the "extra
        // catalogs I can't remove from Home" report). The render + hero pool are gated on the same flag.
        .onValueChange(of: showCuratedRails) { show in if show { curated.load() } else { curated.clear() } }
        .onValueChange(of: showCollectionsHub) { show in if show { collectionsHub.load() } }   // no clear() on toggle-off: the render is already gated on showCollectionsHub, and clear() blanked the shared hub for the OTHER surface (Home vs Discover)
        // A replacement provider registry may have the same count. Read it after publication.
        .onValueChange(of: core.addons.count) { _ in refreshReleaseCalendar() }
        .onReceive(core.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        }
        // Trakt disconnect: drop the watchlist rail immediately rather than waiting for the refresh window.
        .onReceive(NotificationCenter.default.publisher(for: TraktRailsModel.disconnectedNote)) { _ in traktRails.clear() }
        // SIMKL disconnect: same contract as Trakt above, drop the plan-to-watch rail now.
        .onReceive(NotificationCenter.default.publisher(for: SIMKLRailsModel.disconnectedNote)) { _ in simklRails.clear() }
        // A watchlist bookmark toggle feeds the Upcoming rails (refreshUpcoming folds it in), so rebuild them now.
        .onReceive(NotificationCenter.default.publisher(for: LibraryAutoAdd.watchlistChangedNote)) { _ in refreshReleaseCalendar() }
        .onDisappear(perform: stopHomeTasks)
    }

    private func stopHomeTasks() {
        continueWatchingRequestID = nil
        resumeTask?.cancel()
        resumeTask = nil
        hero.stop()
        resumeHoardTask?.cancel()
        resumeHoardTask = nil
    }

    private func recentlyWatchedRail(_ entries: [HomeWatchHistory.Recent], snapshot: HomeWatchSnapshot) -> some View {
        let title = String(localized: "Recently Watched")
        let items = entries.map {
            RailItem(id: $0.id, type: $0.type, name: $0.name, poster: nil, progress: 0, recentFocusID: $0.homeFocusID)
        }
        return homeRail(PosterRail(title: title, items: items, onTap: { item in
            guard let route = snapshot.detail(for: item) else { return }
            continueWatchingRequestID = nil
            resumeHoardTask?.cancel()
            resumeHoardTask = nil
            homeSurpriseRoute = route
        }, accessibilityProvenance: title, serverRow: true))
    }

    /// Keep the recommendation adapter separate from the large Home section switch so native Mac and
    /// phone builds do not have to solve its nested optional/map/view-builder types in that expression.
    @ViewBuilder
    private func becauseYouWatchedHomeRail(_ watchHistory: HomeWatchHistory) -> some View {
        if let rail = homeSuggestions.watched {
            let items = watchHistory.visible(rail.items)
            if !items.isEmpty {
                homeRail(PosterRail(title: rail.title, items: items.map(forYouRailItem),
                                    onTap: handleTap, showWatchedBadges: true, recommendation: recommendationActions), dimming: watchHistory)
            }
        }
    }

    /// Render one reorderable Home section. Each case is the section's ORIGINAL block, unchanged, moved
    /// behind a stable `HomeRail` key so `HomeRailPreferences` can order + hide it. Continue Watching is
    /// pinned separately (above), so it has no case here. The internal gates (empty checks, `showCollectionsHub`,
    /// `showCuratedRails`, pagination) all still apply, so a hidden-off section is byte-identical to today.
    @ViewBuilder
    private func homeSection(_ section: HomeRail, watchHistory: HomeWatchHistory) -> some View {
        switch section {
        case .forYou:
            forYouHomeRails(watchHistory)
        case .smartCollections:
            smartCollectionHomeRails
        case .collectionsHub:
            // Collections hub (Discover cards, Streaming-service tiles, Genre tiles). Each tile pushes a
            // sub-catalog browse grid. Needs a TMDB key; hidden without one.
            if showCollectionsHub, CollectionsHubModel.isAvailable {
                CurationDefaultsHomeShelf(onOpen: { item in handleTap(forYouRailItem(item)) })
                iOSCollectionsHub(model: collectionsHub)
            }
        case .topPicks:
            topPicksHomeRail(watchHistory)
        case .becauseYouWatched:
            becauseYouWatchedHomeRail(watchHistory)
        case .traktWatchlist:
            traktWatchlistHomeRail
        case .simklWatchlist:
            simklWatchlistHomeRail
        case .mediaServers:
            mediaServerHomeRails
        case .upcomingEpisodes:
            upcomingEpisodesHomeRail
        case .upcomingMovies:
            upcomingMoviesHomeRail
        case .addonCatalogs:
            addonCatalogHomeRails(watchHistory)
        case .editorialCollections:
            editorialCollectionHomeRails(watchHistory)
        case .importedLists:
            importedListHomeRails(watchHistory)
        }
    }

    // Solve each rail's mapping and conditional layout separately. The section dispatcher remains
    // statically typed; splitting its expression avoids a Release compiler timeout on native macOS.
    /// Rows built from the profile's stated interests, each labelled with its reason. Never on a kids
    /// profile, and never before this profile's saved choices are known on this device.
    @ViewBuilder
    private func forYouHomeRails(_ watchHistory: HomeWatchHistory) -> some View {
        if forYouEnabled {
            let rows = watchHistory.interestRows(visibleInterests)
            if !rows.isEmpty {
                iOSForYouHeader(onTune: { tuneInterests() })
                ForEach(rows) { row in
                    homeRail(PosterRail(title: row.title, eyebrow: row.eyebrow, items: row.items.map(forYouRailItem),
                                        onTap: handleTap, showWatchedBadges: true, recommendation: recommendationActions), dimming: watchHistory)
                }
            } else if forYou.interests?.isEmpty ?? true {
                iOSForYouInvite(onTune: { tuneInterests() })
            }
        }
    }

    /// The profile's own rule-built collections that are pinned to Home.
    @ViewBuilder
    private var smartCollectionHomeRails: some View {
        if forYouEnabled {
            CurationCollectionsHome(onOpen: { item in handleTap(forYouRailItem(item)) },
                resolved: .init(interests: forYouRows.interestRows.flatMap(\.items)))
        }
    }

    private func forYouRailItem(_ preview: MetaPreview) -> RailItem {
        RailItem(id: preview.id, type: preview.type, name: preview.name, poster: preview.poster, progress: 0)
    }

    /// Use the existing iOS 16 boolean-destination pattern without losing item identity.
    /// An outgoing destination may dismiss only its own route, never a newer Surprise pick.
    private var homeSurprisePresented: Binding<Bool> {
        let routeID = homeSurpriseRoute?.id
        return Binding(
            get: { routeID != nil && homeSurpriseRoute?.id == routeID },
            set: { presented in
                guard !presented, let routeID, homeSurpriseRoute?.id == routeID else { return }
                homeSurpriseRoute = nil
            }
        )
    }

    /// Match the visible Home sections; hidden/disabled catalogs and private Continue Watching
    /// never become a surprise source. No fetch or source resolution occurs here.
    private func homeSurpriseCandidates() -> HomeSurprisePool {
        var pool = HomeSurprisePool()
        if !railPrefs.isHidden(.forYou), forYouEnabled {
            pool.recommendations += visibleInterests.flatMap(\.items).map(HomeSurpriseItem.init)
        }
        if profiles.active?.isKids != true, !railPrefs.isHidden(.topPicks) {
            pool.recommendations += homeSuggestions.top.map(HomeSurpriseItem.init)
        }
        if !railPrefs.isHidden(.addonCatalogs) {
            // Re-apply current visibility at action time: preference changes may precede the
            // coalesced board publication. allCatalogs retains disabled/tombstone admission.
            let allowed = Set(core.allCatalogs.map(\.key)).subtracting(CatalogPrefsStore.hidden())
            pool.catalogs = visibleHomeRows.filter { allowed.contains($0.id) }
                .flatMap(\.items).map(HomeSurpriseItem.init)
        }
        // The random choice is generated too. Leave the normal catalog rows untouched.
        guard let mask = feedback.mask else { return HomeSurprisePool() }
        pool.catalogs.removeAll { !mask.allows(type: $0.type, id: $0.id) }
        return pool
    }

    private var forYouEnabled: Bool {
        forYou.ready && forYou.profileID == profiles.activeID && profiles.active?.isKids != true
    }

    /// Refetches only when the profile, interests or pinned rules change; library and Continue Watching
    /// changes just re-filter the rows already fetched.
    private func refreshForYou() {
        let library = core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? (core.library?.catalog ?? []) : profiles.libraryItems
        let owned = Set((localContinueWatchingItems + library)
            .filter { !$0.id.isEmpty && $0.removed != true && $0.temp != true }.map(\.id))
        forYouRows.refresh(profileID: profiles.activeID, interests: forYou.interests, collections: [],
                           owned: owned, watched: WatchedIndex.shared.ids, enabled: forYouEnabled)
        offerInterestsIfNeeded()
    }

    private func offerInterestsIfNeeded() {
        // Only once a viewer is chosen ("Who's watching?" settled) and this profile's own choices have loaded:
        // before that the store reads nil interests, which looks undecided for every profile.
        guard isActive, interestsPresentation == nil, player == nil, !showSignIn, !showCustomizeHome, forYouEnabled,
              !profiles.needsPicker, let profile = profiles.activeID, forYou.ready, forYou.profileID == profile,
              forYou.interests?.decided != true, !interestsOffered.contains(profile),
              let session = try? forYou.captureInterestsEdit() else { return }
        interestsOffered.insert(profile)
        interestsPresentation = iOSForYouInterestsPresentation(firstRun: true, session: session)
    }

    private func tuneInterests() {
        guard let session = try? forYou.captureInterestsEdit() else { return }
        interestsPresentation = iOSForYouInterestsPresentation(firstRun: false, session: session)
    }

    @ViewBuilder
    private func topPicksHomeRail(_ watchHistory: HomeWatchHistory) -> some View {
        // Local recommendations seeded from this profile's recent watch history (#0.3.9). Hidden when
        // there's no TMDB key, no history to seed from, or no results.
        let picks = watchHistory.visible(homeSuggestions.top)
        if !picks.isEmpty {
            homeRail(PosterRail(title: String(localized: "Top Picks for you"),
                                eyebrow: String(localized: "Based on what you watch"),
                                items: picks.map {
                                    RailItem(id: $0.id, type: $0.type, name: $0.name,
                                             poster: $0.poster, progress: 0)
                                },
                                onTap: handleTap, showWatchedBadges: true, recommendation: recommendationActions), dimming: watchHistory)
        }
    }

    @ViewBuilder
    private var traktWatchlistHomeRail: some View {
        // Trakt watchlist as a client-side rail (opens the normal detail page by imdb id via handleTap).
        // Zero engine writes; hidden until Trakt is connected (dormant with empty creds).
        if !traktRails.items.isEmpty {
            homeRail(PosterRail(title: String(localized: "Trakt Watchlist"),
                                eyebrow: String(localized: "From Trakt"),
                                items: traktRails.items.map {
                                    RailItem(id: $0.id, type: $0.type, name: $0.name,
                                             poster: $0.poster, progress: 0)
                                },
                                onTap: handleTap, showWatchedBadges: true))
        }
    }

    @ViewBuilder
    private var simklWatchlistHomeRail: some View {
        // SIMKL plan-to-watch as a client-side rail (opens the normal detail page by imdb id via handleTap).
        // Zero engine writes; hidden until SIMKL is connected (dormant with empty creds). The read-back
        // half of SIMKL: before this the app only ever PUSHED to SIMKL and showed the user nothing.
        if !simklRails.items.isEmpty {
            homeRail(PosterRail(title: String(localized: "SIMKL Watchlist"),
                                eyebrow: String(localized: "From SIMKL"),
                                items: simklRails.items.map {
                                    RailItem(id: $0.id, type: $0.type, name: $0.name,
                                             poster: $0.poster, progress: 0)
                                },
                                onTap: handleTap, showWatchedBadges: true))
        }
    }

    @ViewBuilder
    private var mediaServerHomeRails: some View {
        // "Recently added on <server>": client-side rails from the user's own Plex/Jellyfin/Emby
        // servers, imdb-keyed cards that open the normal detail page. Hidden with no server.
        ServerLibraryLinks()
            .padding(.horizontal, Theme.Space.screenInset)
        ForEach(mediaServerRails.notices) { notice in
            Text("\(notice.name) · \(notice.state.message)").font(Theme.Typography.label)
        }
        ForEach(mediaServerRails.rails) { rail in
            homeRail(PosterRail(title: rail.title,
                                items: rail.items.map {
                                    RailItem(id: $0.id, type: $0.type, name: $0.name,
                                             poster: $0.poster, progress: 0, permitsFocusLookup: false)
                                },
                                onTap: handleTap, serverRow: true))
        }
    }

    @ViewBuilder
    private var upcomingEpisodesHomeRail: some View {
        // "Upcoming Episodes": the next-airing episode of each series in the library within the next 45
        // days, soonest first. Each card is the SERIES with an "S2E5 · Jun 30" caption. Empty renders nothing.
        if releaseCalendar.isCurrent, !releaseCalendar.visibleEpisodes.isEmpty {
            homeRail(PosterRail(title: String(localized: "Upcoming Episodes"),
                                eyebrow: String(localized: "Coming soon"),
                                items: releaseCalendar.visibleEpisodes.map {
                                    RailItem(id: $0.seriesId, type: "series", name: $0.seriesName,
                                             poster: $0.video.thumbnail, progress: 0,
                                             caption: "\($0.episodeLabel) · \($0.airDateLabel)")
                                },
                                onTap: handleTap, upcomingCalendar: releaseCalendar))
        }
    }

    @ViewBuilder
    private var upcomingMoviesHomeRail: some View {
        // "Upcoming Movies": library movies with a future release date in the next 45 days, soonest first;
        // hidden when nothing is upcoming. Each card routes to the movie detail like any card.
        if releaseCalendar.isCurrent, !releaseCalendar.visibleMovies.isEmpty {
            homeRail(PosterRail(title: String(localized: "Upcoming Movies"),
                                eyebrow: String(localized: "Coming soon"),
                                items: releaseCalendar.visibleMovies.map {
                                    RailItem(id: $0.id, type: "movie", name: $0.name,
                                             poster: $0.poster, progress: 0, caption: $0.releaseDateLabel)
                                },
                                onTap: handleTap, upcomingCalendar: releaseCalendar))
        }
    }

    @ViewBuilder
    private func addonCatalogHomeRails(_ watchHistory: HomeWatchHistory) -> some View {
        HomeCatalogueRows(presentation: cataloguePresentation, isActive: isActive, watchHistory: watchHistory,
                          watchRequest: homeWatchSnapshot?.request, onRelease: { route in
            continueWatchingRequestID = nil
            resumeHoardTask?.cancel()
            resumeHoardTask = nil
            homeSurpriseRoute = route
        }) { row, projected, needsPage in
            let history = LiveTypes.contains(row.type) ? HomeWatchHistory() : watchHistory
            let cards = projected ?? history.visible(row.items)
            if LiveGuideChannel.isLinearType(row.type) {
                LiveStationShelf(source: .provider(row.id), active: isActive,
                                 loadMore: { core.loadBoardRowNextPage(row) }) { path.append($0) }
                    .onAppear {
                        if !cataloguePresentation.customised, row.id == core.boardRows.last?.id {
                            core.loadBoardNextPage()
                        }
                    }
            } else if !cards.isEmpty {
                homeRail(PosterRail(title: row.title,
                                    items: cards.map {
                                        RailItem(id: $0.id, type: $0.type, name: $0.name,
                                                 poster: $0.poster, progress: 0,
                                                 background: $0.background, description: $0.description,
                                                 releaseInfo: $0.releaseInfo, imdbRating: $0.imdbRating,
                                                 genres: $0.genres)
                                    },
                                    onTap: handleTap,
                                    onSeeAll: {
                                        path.append(CinemaBoardCatalogTarget(rowID: row.id, title: row.title,
                                                                             engineIndex: row.engineIndex,
                                                                             viewer: homeLayout.owner?.id))
                                    },
                                    showWatchedBadges: true,
                                    onReachEnd: { core.loadBoardRowNextPage(row) }), dimming: history,
                         catalogueID: HomeCatalogueLayout.catalogue(row.id))
                    .onAppear {
                        if !cataloguePresentation.customised, row.id == core.boardRows.last?.id {
                            core.loadBoardNextPage()
                        }
                    }
            }
            if needsPage || history.needsPageControl(row.items) {
                HomeWatchPageControl(row: row, lastBoardRow: cards.isEmpty && !cataloguePresentation.customised
                    && row.id == core.boardRows.last?.id, owner: homeLayout.owner)
            }
            if row.pageFailed {
                Button { core.loadBoardRowNextPage(row, retry: true) } label: {
                    Label("Retry \(row.title.addonDisplayText)", systemImage: "arrow.clockwise")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .padding(.horizontal, Theme.Space.md)
                .onAppear {
                    if !cataloguePresentation.customised, row.items.isEmpty, row.id == core.boardRows.last?.id {
                        core.loadBoardNextPage()
                    }
                }
            }
        }
        .environment(\.homeGenreHistory, watchHistory)
        #if os(macOS)
        .environment(\.homeGenreFocus, $macFocus)
        #endif
    }

    @ViewBuilder
    private func editorialCollectionHomeRails(_ watchHistory: HomeWatchHistory) -> some View {
        // Editorial collections (B3, Nuvio-style): hand-curated Cinemeta-backed rails below the add-on
        // rows. Each fails soft (an empty collection is dropped). Gated on the existing showCuratedRails.
        if showCuratedRails {
            ForEach(curated.collections) { collection in
                let items = watchHistory.visible(collection.items)
                if !items.isEmpty {
                    homeRail(PosterRail(title: collection.title, items: items.map(forYouRailItem),
                                        onTap: handleTap, showWatchedBadges: true), dimming: watchHistory)
                }
            }
        }
    }

    @ViewBuilder
    private func importedListHomeRails(_ watchHistory: HomeWatchHistory) -> some View {
        // Imported lists (Integrations -> Import a list): each public Letterboxd / MDBList / Trakt list
        // paints as its own Home row. Items are engine-safe ids, so a tap routes through the engine.
        ForEach(imported.catalogs) { catalog in
            let items = watchHistory.visible(catalog.items)
            if !items.isEmpty {
                homeRail(PosterRail(title: catalog.title,
                                    items: items.map {
                                        RailItem(id: $0.id, type: $0.type, name: $0.name,
                                                 poster: $0.poster, progress: 0)
                                    },
                                    onTap: handleTap, showWatchedBadges: true), dimming: watchHistory)
            }
        }
    }

    /// Inject the macOS keyboard-focus binding into a Home rail so its cards become arrow-navigable
    /// (`.focusable()` + native traversal). On iOS this is a transparent pass-through, so iPhone / iPad
    /// rails are byte-for-byte unchanged. Returns the (possibly reconfigured) `PosterRail` directly so
    /// the `@ViewBuilder` parents see a plain View, not a `()` from a mutating statement.
    private func homeRail(_ rail: PosterRail, dimming history: HomeWatchHistory? = nil,
                          catalogueID: String? = nil) -> PosterRail {
        var configured = rail
        if let history, history.dimsArtwork {
            configured.items = rail.items.map { item in
                var card = item
                card.dimHomeArtwork = history.dims(item)
                return card
            }
        }
        if rail.upcomingCalendar == nil { configured.onWatch = watchFromQuickView }
        #if os(macOS)
        configured.macFocus = $macFocus
        configured.macCatalogueID = catalogueID
        #endif
        return configured
    }

    private func watchFromQuickView(_ item: RailItem) {
        hero.noteInteraction()
        path.append(CinemaDetailTarget(item: FeaturedHeroItem.from(rail: item), autoPlay: true))
    }

    /// Tapping a poster opens that title's detail through normal navigation; it does NOT "feature" it
    /// in the hero. The hero is a decoupled ambient billboard (#53); the only side effect of a tap is
    /// quieting its rotation for a beat.
    private func handleTap(_ item: RailItem) {
        hero.noteInteraction()
        path.append(FeaturedHeroItem.from(rail: item))
    }

    /// Non-secret account identity for personalized rails. The email publisher catches a Stremio
    /// same-slot replacement even when `isSignedIn` remains true; a settled Stremio UID or explicit
    /// nil-UID local-owner generation becomes authoritative once that history context settles.
    private var becauseYouWatchedOwnerKey: String {
        let binding = core.settledActiveAccountBinding()
        let localOwner = core.acceptedLocalRecommendationHistory()?.receipt.owner
        return BecauseYouWatchedModel.recommendationOwnerKey(
            profileKeychainAccount: profiles.activeKeychainAccount,
            isSignedIn: account.isSignedIn,
            usesEngineHistory: profiles.activeUsesEngineHistory,
            accountEmail: account.email,
            principal: binding?.uid ?? localOwner?.uid,
            authorityGeneration: binding?.generation ?? localOwner?.generation,
            credentialBoundaryGeneration: account.credentialBoundaryGeneration
        )
    }

    /// The engine snapshot is usable only after a settled binding and a newer published history
    /// revision. `BecauseYouWatchedModel` owns the post-boundary revision latch; this value carries the
    /// exact non-secret binding and the durable publication receipt into that model. `changedFields` is
    /// only the newest engine event, so it is intentionally not used as owner-history evidence here.
    private var becauseYouWatchedHistorySnapshot: BecauseYouWatchedHistoryPolicy.Snapshot {
        let binding = core.settledActiveAccountBinding()
        let localSource = core.acceptedLocalRecommendationHistory()
        let localOwner = localSource?.receipt.owner
        let receipt = binding == nil ? localSource?.receipt : core.lastAcceptedHistoryReceipt
        let validReceipt: BecauseYouWatchedHistoryPolicy.Snapshot? = receipt.flatMap { candidate in
            guard let owner = candidate.owner else { return nil }
            if let binding {
                return owner.profileID == binding.profileID &&
                    owner.keychainAccount == binding.keychainAccount &&
                    owner.uid == binding.uid &&
                    owner.generation == binding.generation ? candidate : nil
            }
            return owner == localOwner ? candidate : nil
        }
        return .init(
            owner: validReceipt?.owner ?? binding.map {
                .init(profileID: $0.profileID, keychainAccount: $0.keychainAccount,
                      uid: $0.uid, generation: $0.generation)
            } ?? localOwner,
            revision: validReceipt?.revision ?? 0,
            changedFields: validReceipt?.changedFields ?? []
        )
    }

    /// Rank only the authenticated rows in their current display order.
    private var homeSuggestions: HomeTaste.Visible {
        let top = topPicks.currentItems(profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey)
        let watched = becauseYouWatched.currentRail(profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey)
        guard !top.isEmpty || watched != nil else { return .init() }
        let interests = forYouEnabled && !railPrefs.isHidden(.forYou)
            ? forYouRows.currentInterestItems(profileID: profiles.activeID, interests: forYou.interests) : []
        return feedback.visibleSuggestions(homeTaste.visible(top: top, watched: watched, interests: interests,
                                 editorial: showCuratedRails ? curated.collections : [],
                                 order: railPrefs.arrange(HomeRail.iOSDefaultOrder)))
    }

    private func refreshTopPicks() {
        refreshForYou()
        // These independently owned rails do not require the engine-history recommendation receipt.
        // Keep their throttled refreshes live even while personalized history admission is settling.
        traktRails.refresh()
        simklRails.refresh()
        mediaServerRails.refresh()
        refreshHistorySuggestions()
    }

    private func refreshHistorySuggestions() {
        guard homeTaste.permit(.topPicks, profile: profiles.activeID) != nil ||
              homeTaste.permit(.becauseYouWatched, profile: profiles.activeID) != nil else {
            topPicks.clear()
            becauseYouWatched.clear()
            return
        }
        let usesEngineHistory = profiles.activeUsesEngineHistory
        let activeKeychainAccount = profiles.activeKeychainAccount
        let historySnapshot = becauseYouWatchedHistorySnapshot
        if usesEngineHistory {
            // A selected B profile may coexist briefly with engine A while authentication settles. Do
            // not even hand A's arrays to a personalized recommender; retire both personalized rails now.
            guard let owner = historySnapshot.owner,
                  owner.profileID == profiles.activeID,
                  owner.keychainAccount == activeKeychainAccount else {
                topPicks.clear()
                becauseYouWatched.retireForUnsettledHistory(
                    profileID: profiles.activeID,
                    ownerKey: becauseYouWatchedOwnerKey,
                    historySnapshot: historySnapshot
                )
                return
            }
        }

        let cw: [CoreCWItem]
        let library: [CoreCWItem]
        if !usesEngineHistory {
            // The models bound their seeds internally, but need every owned title for
            // recommendation exclusion. These full arrays were built at the watch edge.
            cw = overlayHistory.value(for: profiles.activeID)?.cw ?? []
            library = overlayHistory.value(for: profiles.activeID)?.library ?? []
        } else if core.settledActiveAccountBinding() != nil {
            cw = core.continueWatching
            library = core.library?.catalog ?? []
        } else {
            // A local VortX account's resident engine may still contain another owner's rows. Only
            // consume the values carried by its current source-owned receipt, never that resident union.
            guard let source = core.acceptedLocalRecommendationHistory(),
                  source.receipt.owner == historySnapshot.owner else {
                topPicks.clear()
                becauseYouWatched.retireForUnsettledHistory(
                    profileID: profiles.activeID, ownerKey: becauseYouWatchedOwnerKey,
                    historySnapshot: historySnapshot
                )
                return
            }
            cw = source.continueWatching
            library = source.library
        }
        becauseYouWatched.refresh(
            profileID: profiles.activeID,
            cw: cw,
            library: library,
            ownerKey: becauseYouWatchedOwnerKey,
            usesEngineHistory: usesEngineHistory,
            activeKeychainAccount: activeKeychainAccount,
            historySnapshot: historySnapshot
        )   // "Because you watched <title>" rail; no-ops on an unchanged seed set
        if becauseYouWatched.historyInputReady {
            topPicks.refresh(profileID: profiles.activeID, cw: cw, library: library, ownerKey: becauseYouWatchedOwnerKey)
        } else {
            topPicks.clear()
        }
    }

    private func refreshReleaseCalendar() {
        releaseCalendar.refreshUpcoming(core: core, account: account, profiles: profiles)
    }

    /// Keep the rendered producer and position throughout the press, including a cold source lookup.
    private func permitsDisplayedCard(_ item: RailItem, provenance: iOSCWProducerProvenance) -> Bool {
        guard !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              let rendered = cachedContinueWatching?.render, rendered.provenance.intent == provenance.intent,
              rendered.items.contains(where: { $0.resumeCard == item.resumeCard }) else { return false }
        return provenance.source != .local || item.resumeCard.isLocalHistoryCurrent(core: core, profiles: profiles)
    }

    private func handleContinueWatchingTap(
        _ item: RailItem,
        provenance: iOSCWProducerProvenance
    ) {
        hero.noteInteraction()
        guard provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID) else { return }
        guard isActive, path.isEmpty, player == nil, !playbackGate.playerActive, !profiles.needsPicker,
              profiles.pickerPresentation().pinChallenge == nil, !showSignIn, !showCustomizeHome,
              homeSurpriseRoute == nil, interestsPresentation == nil else { return }
        if let reason = provenance.intent.unavailableReason(id: item.id, type: item.type, videoID: item.cwVideoId) {
            resumeTask?.cancel()
            continueWatchingRequestID = nil
            unavailableContinueWatching = reason
            return
        }
        guard let action = homeLayout.watchingDisplay.action(local: provenance.source == .local,
            knownType: item.type == "movie" || item.type == "series",
            permitted: permitsDisplayedCard(item, provenance: provenance))
        else { return }
        if case .play = action, provenance.source == .local,
           pendingPlay?.matches(continueWatchingRequestID, card: item.resumeCard, owner: provenance.intent) == true { return }
        resumeTask?.cancel()
        continueWatchingRequestID = nil
        switch action {
        case .details:
            if let target = cwDetailTarget(for: item, provenance: provenance) { path.append(target) }
            return
        case .sources:
            guard let owner = provenance.intent.context.nativeTarget else { return }
            let request = CWManualSourceRequest(card: item.resumeCard, title: item.name, owner: owner, intent: provenance.intent)
            if request.isCurrent { path.append(request) }
            return
        case .play: break
        }
        if provenance.source == .simkl {
            if let target = cwDetailTarget(for: item, provenance: provenance) { path.append(target) }
            return
        }
        // The offset may require the account. Revalidate the card before offering
        // its exact sources when automatic selection cannot resume it.
        let requestID = UUID()
        continueWatchingRequestID = requestID
        pendingPlay = .init(requestID: requestID, card: item.resumeCard, owner: provenance.intent)
        let start = iOSContinueWatchingStart(for: item, profiles: profiles)
        let stillCurrent: @MainActor () -> Bool = {
            !Task.isCancelled && continueWatchingRequestID == requestID
                && start.isCurrent(profiles: profiles, playerPresented: player != nil)
                && provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID)
                && (provenance.source != .local || item.resumeCard.isLocalHistoryCurrent(core: core, profiles: profiles))
                && path.isEmpty && !playbackGate.playerActive && !showSignIn && !showCustomizeHome
                && homeSurpriseRoute == nil && interestsPresentation == nil
        }
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            defer { if continueWatchingRequestID == requestID { continueWatchingRequestID = nil } }
            guard stillCurrent() else { return }
            let launch = await iOSDirectResume(
                for: item,
                core: core,
                account: account,
                expectedTraktSession: provenance.traktSessionID,
                isCurrentLocalDownloadTarget: { target in
                    guard provenance.source == .local else { return false }
                    let rendered = continueWatchingRenderSnapshot
                    let localItems = core.usesNativeProfileState || profiles.activeUsesEngineHistory
                        ? core.continueWatching : profiles.cwItems
                    return rendered.provenance.intent == provenance.intent
                        && rendered.items.contains { $0.offlineDownloadTarget == target }
                        && localItems.contains { DownloadedContinueWatchingTarget(item: $0) == target }
                },
                stillCurrent: stillCurrent
            )
            guard stillCurrent() else { return }
            continueWatchingRequestID = nil
            if let launch {
                player = launch
                resumeHoardTask?.cancel()
                if let contentID = launch.resumeHoardContentID,
                   let streamID = launch.resumeHoardStreamID {
                    resumeHoardTask = Task(priority: .utility) {
                        await SourceIndexClient.hoardResumedGroupsAfterPlayback(
                            contentID: contentID
                        ) {
                            CoreBridge.shared.streamGroups(forStreamId: streamID)
                        }
                    }
                } else {
                    resumeHoardTask = nil
                }
            } else if provenance.source == .local, let owner = provenance.intent.context.nativeTarget {
                let fallback = CWManualSourceRequest(card: item.resumeCard, title: item.name,
                                                     owner: owner, intent: provenance.intent, afterAutomaticLookup: true)
                if fallback.isCurrent { unavailableSource = fallback }
            } else if provenance.source != .local, let target = cwDetailTarget(for: item, provenance: provenance) {
                path.append(target)
            }
        }
    }

    private func cwDetailTarget(
        for item: RailItem,
        provenance: iOSCWProducerProvenance
    ) -> iOSCWDetailTarget? {
        guard provenance.isCurrent(traktSessionID: TraktAuth.storedSessionID),
              permitsDisplayedCard(item, provenance: provenance) else { return nil }
        if let reason = provenance.intent.unavailableReason(id: item.id, type: item.type, videoID: item.cwVideoId) {
            unavailableContinueWatching = reason
            return nil
        }
        guard provenance.intent.permitsDetails(id: item.id, type: item.type, videoID: item.cwVideoId) else { return nil }
        return iOSCWDetailTarget(
            item: FeaturedHeroItem.from(rail: item),
            resumeSeconds: item.resumeSeconds,
            videoID: item.cwVideoId,
            traktSessionID: provenance.traktSessionID,
            intent: provenance.intent
        )
    }

    @ViewBuilder private var emptyState: some View {
        // Route through the shared compat empty state for one consistent layout (#44). Signed-out gets
        // a primary Sign In CTA (the in-house PrimaryActionStyle, not the stock .borderedProminent, #42);
        // signed-in is the bare loading line while catalogs hydrate.
        if account.isSignedIn || vortxSync.isSignedIn {
            ContentUnavailableViewCompat(title: "Loading your catalogs…", systemImage: "popcorn",
                message: "Your add-ons' rows fill in as the engine hydrates.")
                .frame(minHeight: 420)
        } else {
            ContentUnavailableViewCompat(title: "Sign in to get started", systemImage: "person.crop.circle",
                message: "Sign in to load your add-ons and library.",
                cta: (title: "Sign In", action: { showSignIn = true }))
                .frame(minHeight: 420)
        }
    }
}

/// Reorder + hide the Home rows (iPhone / iPad / Mac). Drag to reorder, tap the eye to hide. Mirrors the
/// look of `iOSReorderServicesView` (forced edit mode on iOS, native drag on macOS) and writes straight to
/// `HomeRailPreferences`, so the live Home re-lays out as the user edits. Continue Watching is pinned first
/// and is intentionally not listed. Presented as a sheet, so it carries its own NavigationStack + Done.
struct HomeRailEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var homeTaste = HomeTaste.shared
    @ObservedObject private var prefs = HomeRailPreferences.shared
    private let defaults = HomeRail.iOSDefaultOrder

    var body: some View {
        NavigationStack {
            List {
                HomeCatalogueEditorLink()
                    .listRowBackground(Color.clear)
                if let viewer = homeTaste.viewer {
                    Section {
                        Toggle("Use my history and Library for recommendations", isOn: Binding(
                            get: { homeTaste.enabled(viewer) },
                            set: { homeTaste.setEnabled($0, for: viewer) }
                        ))
                        .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                    } footer: {
                        Text("Uses title IDs with TMDB and Cinemeta, plus Kitsu for anime, on this device. Top Picks requires your TMDB key.")
                    }
                }
                Section {
                    ForEach(prefs.arrange(defaults)) { rail in
                        railRow(rail)
                            .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                            .listRowSeparator(.hidden)
                    }
                    .onMove { prefs.moveRails(fromOffsets: $0, toOffset: $1, defaults: defaults) }
                } header: {
                    Text("Home rows")
                } footer: {
                    #if os(macOS)
                    Text("Drag to reorder. Tap the eye to hide a row. Continue Watching always stays at the top.")
                    #else
                    Text("Drag the handle to reorder. Tap the eye to hide a row. Continue Watching always stays at the top.")
                    #endif
                }

                Section {
                    Button(role: .destructive) { prefs.reset() } label: {
                        Label("Reset to default", systemImage: "arrow.counterclockwise")
                    }
                    .listRowBackground(Color.clear.vortxGlassListRow(in: RoundedRectangle(cornerRadius: Theme.Radius.control)))
                }
            }
            .scrollContentBackground(.hidden)
            .vortxDialogSurface()
            #if os(iOS)
            .navigationTitle("Customize Home")
            .navigationBarTitleDisplayMode(.inline)
            .environment(\.editMode, .constant(.active))   // always show drag handles (matches the services editor)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            #endif
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 560)
        .overlay(alignment: .topTrailing) {
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .padding(Theme.Space.md)
        }
        #endif
    }

    private func railRow(_ rail: HomeRail) -> some View {
        let hidden = prefs.isHidden(rail)
        return HStack(spacing: Theme.Space.md) {
            Image(systemName: rail.systemImage)
                .foregroundStyle(hidden ? Theme.Palette.textTertiary : Theme.Palette.accent)
                .frame(width: 26)
            Text(rail.title)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(hidden ? Theme.Palette.textTertiary : Theme.Palette.textPrimary)
            Spacer(minLength: 0)
            Button { prefs.setHidden(rail, !hidden) } label: {
                Image(systemName: hidden ? "eye.slash" : "eye")
                    .foregroundStyle(hidden ? Theme.Palette.textTertiary : Theme.Palette.accent)
            }
            .buttonStyle(.borderless)   // stays tappable while the list is in edit mode
            .accessibilityLabel(Text(hidden ? "Show row" : "Hide row"))
        }
    }
}

/// Client-side type segmentation for the Library (Movies / TV / Anime). The engine's own type filter
/// only knows movie vs. series and cannot surface Anime, so the type row is derived here from each saved
/// title's meta type, a pure presentation grouping that leaves the engine's SORT chips and every
/// per-item action (open / remove / watched) untouched.
private enum LibrarySegment: String, CaseIterable, Identifiable {
    case all, movies, tv, anime
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return String(localized: "All")
        case .movies: return String(localized: "Movies")
        case .tv: return String(localized: "TV")
        case .anime: return String(localized: "Anime")
        }
    }

    /// Type segmentation stays structural: Anime uses an explicit "anime" type or an anime-catalog
    /// id scheme (Kitsu / AniList / MAL / AniDB); accepted genre facts are a separate local filter.
    /// everything else splits on movie vs. the rest (series / channel / tv fold into TV).
    static func bucket(id: String, type: String) -> LibrarySegment {
        if type == "anime" { return .anime }
        let lower = id.lowercased()
        if ["kitsu:", "anilist:", "mal:", "anidb:"].contains(where: lower.hasPrefix) { return .anime }
        return type == "movie" ? .movies : .tv
    }
}

/// Client-side SMART filters for the Library: saved "smart lists" (Unwatched / In Progress / Watched /
/// Short) evaluated as predicates over each saved title, auto-updating as the library and its watch state
/// change. They read ONLY fields a library entry already carries (the read-only watched signal, engine
/// watch `progress`, and the engine's stored media runtime), so nothing here touches the account or the
/// engine's own type/sort filters. Multi-select and AND-combined, so combinations read as one smart list
/// ("Unwatched" + "Short" = unwatched short films). A field the entry does not carry (e.g. runtime for a
/// title never played) simply does not match, it never crashes.
private enum LibrarySmartFilter: String, CaseIterable, Identifiable {
    case unwatched, inProgress, watched, short
    var id: String { rawValue }
    var label: String {
        switch self {
        case .unwatched:  return String(localized: "Unwatched")
        case .inProgress: return String(localized: "In Progress")
        case .watched:    return String(localized: "Watched")
        case .short:      return String(localized: "Short")
        }
    }

    /// Runtime strictly under this many milliseconds counts as "Short" (100 minutes).
    private static let shortRuntimeMs: Double = 100 * 60 * 1000
    /// The actively-resumable band: played into, but below the engine's own 0.9 finished ceiling.
    private static let inProgressCeil = 0.9

    /// Whether a saved title matches this filter. `watched` is the platform's read-only watched signal;
    /// `progress` is 0…1 watch progress; `durationMs` is the engine's stored media duration (0 when the
    /// title was never played, so its runtime is unknown, so "Short" cannot match it and the title is
    /// simply left out rather than crashing).
    func matches(watched: Bool, progress: Double, durationMs: Double) -> Bool {
        switch self {
        case .unwatched:  return !watched
        case .watched:    return watched
        case .inProgress: return progress > 0 && progress < Self.inProgressCeil
        case .short:      return durationMs > 0 && durationMs < Self.shortRuntimeMs
        }
    }
}

/// Library: the user's saved titles from the engine, as a poster grid, under the interactive featured
/// hero. Refreshes as the library changes; reloads while empty since it syncs asynchronously after
/// sign-in.
struct iOSLibraryView: View {
    @ObservedObject private var watchingLayout = HomeCatalogueStore.shared
    /// True only when this is the visible tab; gates the macOS window-titlebar wordmark (#46).
    var isActive: Bool = true
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @EnvironmentObject private var profiles: ProfileStore   // gate the Library on the active profile's own history
    @EnvironmentObject private var account: StremioAccount  // progress-recording wiring for play-from-local (#30)
    @EnvironmentObject private var vortxSync: VortXSyncManager
    @ObservedObject private var watchedIndex = WatchedIndex.shared   // read-only watched signal for the smart filters (#143 set refreshes reactively)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var hero = FeaturedHeroModel()
    // NavigationPath (not `[FeaturedHeroItem]`): the Downloads pill pushes a `LibraryRoute` VALUE, and a
    // heterogeneous path needs the type-erased container. A typed `[FeaturedHeroItem]` binding also
    // DISABLES any view-destination `NavigationLink` in the subtree (SwiftUI can't encode it into the
    // typed path); that is the root cause of the dead Downloads pill (#25).
    @State private var path = NavigationPath() {
        didSet { if path != oldValue { continueWatchingRequestID = nil } }
    }
    private var pathBinding: Binding<NavigationPath> {
        Binding(get: { path }, set: { path = $0 })
    }
    @State private var continueWatchingRequestID: UUID?
    @State private var resumeTask: Task<Void, Never>?
    @State private var pendingPlay: AppleCWPendingPlay<PlaybackMutationTarget>?
    @State private var unavailableSource: CWManualSourceRequest?
    /// Active client-side type segment (Movies / TV / Anime); `.all` keeps the flat, mixed grid.
    @State private var segment: LibrarySegment = .all
    @State private var showAccountRecovery = false
    /// Active client-side smart filters (Unwatched / In Progress / Watched / Short); empty = no filtering.
    /// Multi-select and AND-combined; applied on top of the type segment and the engine's sort.
    @State private var activeFilters: Set<LibrarySmartFilter> = []
    @State private var genreChoice: LibraryGenreFilter.Choice = .all
    @State private var genreOwner: PlaybackMutationTarget?
    @State private var finishWithin: FinishWithin = .off

    // BEGIN RANDOM PICK LIBRARY STATE
    @State private var randomLibrarySession = RandomPickPolicy.Session()
    @State private var randomLibraryPreview: RandomPickPolicy.Ticket?
    @State private var randomLibraryAccess: RandomPickUIAccess?
    @State private var randomLibraryRoute: RandomPickLibraryRoute?
    // END RANDOM PICK LIBRARY STATE
    /// The overlay profile's library is derived from an unbounded watch dictionary. Keep the bounded
    /// hero projection local to this view and refresh it from ProfileStore's published watch mutation,
    /// instead of sorting the entire dictionary while SwiftUI evaluates every body/signature pass.
    @State private var overlayHeroCandidates: [FeaturedHeroItem] = []
    #if !os(tvOS)
    @ObservedObject private var downloads = DownloadStore.shared   // offline downloads section (#30)
    @ObservedObject private var offlineFeedback = RecommendationFeedback.shared
    @ObservedObject private var serverDownloads = ServerOriginalStore.shared
    private var savedCount: Int {
        downloads.permitsLibrary ? downloads.records.count + serverDownloads.copies.count : 0
    }
    @State private var downloadPlayer: iOSPlayerLaunch? {
        didSet { if downloadPlayer?.id != oldValue?.id { continueWatchingRequestID = nil } }
    }
    private var downloadPlayerBinding: Binding<iOSPlayerLaunch?> {
        Binding(get: { downloadPlayer }, set: { downloadPlayer = $0 })
    }
    #endif

    /// Non-detail Library pushes (value-routed so they work alongside the typed detail destinations).
    enum LibraryRoute: Hashable {
        case downloads
        case readyDownloads(ReadyDownloadsViewer)
        case offline(OfflineViewer)
        case peerSource(DownloadManager.PeerReturn)
        case queue        // the download-queue manager (reorder / pause / concurrency), pushed from Downloads
        case watchlist
        case smartCollections
        case seriesMixes
        case videos(VideoShelfViewer)
        case networkShares   // Network shares (NAS / WebDAV / web folder), saved on this device
    }

    #if !os(tvOS)
    /// One-shot handoff from the offline LAUNCH routing (#120): the Downloads screen lives inside THIS
    /// tab's NavigationStack, which the shell cannot reach directly, so iOSRootView stages the push
    /// here and switches to the Library tab; the freshly-mounted stack consumes it in onAppear.
    /// Main-thread only (set and read on the SwiftUI update path).
    static var pendingDownloadsPush = false
    #endif

    /// The owner profile's Library is the account library (engine); an overlay profile's Library is its
    /// own private watch overlay (every watched title), never the account.
    private var libraryItems: [RailItem] {
        let source = core.usesNativeProfileState || profiles.activeUsesEngineHistory ? (core.library?.catalog ?? []) : profiles.libraryItems
        let residentCatalog = core.boardRows.flatMap(\.items)
        return source.map { cinemaHistoryRailItem($0, catalog: residentCatalog, residentMeta: core.metaDetails?.meta,
                                                  includesResume: false) }
    }

    /// True when there is at least one offline download; keeps the empty-Library placeholder from
    /// showing when a user has downloads but no saved titles. Always false on tvOS (downloads deferred).
    private var hasDownloads: Bool {
        #if os(tvOS)
        return false
        #else
        return savedCount > 0 || (downloads.permitsLibrary && (serverDownloads.transfer != nil || serverDownloads.interrupted != nil))
        #endif
    }

    /// The hero pool: the first few saved titles. Library entries carry no backdrop field, so (like
    /// tvOS) the hero derives 16:9 art from metahub for IMDB ids and enriches the rest in the background.
    private var heroCandidates: [FeaturedHeroItem] {
        if usesOverlayLibrary {
            return overlayHeroCandidates
        }
        // Native/engine library models already publish their ordered catalog. Keep this projection bounded
        // to the visible hero pool; no overlay dictionary sort is needed on the ordinary body path.
        return (core.library?.catalog ?? []).prefix(5).map(FeaturedHeroItem.from(cw:))
    }

    private var usesOverlayLibrary: Bool {
        !core.usesNativeProfileState && !profiles.activeUsesEngineHistory
    }

    /// Rebuild only after an overlay watch/profile mutation. `ProfileStore.libraryItems` intentionally
    /// retains every saved title for the grid, so this is the one bounded hero projection that is allowed
    /// to pay its full dictionary sort cost, and only on a genuine published change.
    @discardableResult
    private func refreshOverlayHeroCandidates() -> [FeaturedHeroItem] {
        guard usesOverlayLibrary else {
            overlayHeroCandidates = []
            return []
        }
        let refreshed = profiles.libraryItems.prefix(5).map(FeaturedHeroItem.from(cw:))
        overlayHeroCandidates = refreshed
        return refreshed
    }

    /// Library's hero pool is bounded to the first five saved titles. Observe that exact ordered identity
    /// set so a real insert/remove/reorder reseeds the hero, while unrelated engine revisions (metadata,
    /// source, or progress events) do not walk the library and rebuild the pool.
    private var heroCandidateSignature: [String] {
        heroCandidates.map { "\($0.type):\($0.id)" }
    }

    /// The Library's compact Continue Watching shelf uses the same owner/profile source and the same
    /// direct-resume primitive as Home. It is a second entry point, not a second history model.
    private var libraryContinueWatching: (items: [RailItem], owner: PlaybackMutationTarget)? {
        let owner = PlaybackMutationTarget.capture(core: core)
        guard owner.stillOwnsCurrentContext(core: core) else { return nil }
        let source = core.usesNativeProfileState || profiles.activeUsesEngineHistory
            ? core.continueWatching
            : profiles.cwItems
        let residentCatalog = core.boardRows.flatMap(\.items)
        let items = source.map { cinemaHistoryRailItem($0, catalog: residentCatalog, residentMeta: core.metaDetails?.meta) }
        guard owner.stillOwnsCurrentContext(core: core) else { return nil }
        return (items, owner)
    }

    var body: some View {
        NavigationStack(path: pathBinding) {
            ScrollView {
                Color.clear.frame(height: 0).scrollToTopAnchor()   // re-tap Library tab -> scroll here
                #if !os(tvOS)
                // Cinema Library leads with durable destinations before the saved-title grid. They retain
                // the existing value route / local filters: nothing here creates a second data source.
                VStack(spacing: Theme.Space.sm) {
                    if let viewer = OfflineViewer.current {
                        NavigationLink(value: LibraryRoute.offline(viewer)) {
                            iOSLibraryHubCard(title: String(localized: "Offline"),
                                              subtitle: String(localized: "Watch saved videos and check storage on this device"),
                                              systemImage: "play.rectangle.on.rectangle.fill")
                        }
                        .buttonStyle(.plain)
                    }
                    NavigationLink(value: LibraryRoute.downloads) {
                        iOSLibraryHubCard(
                            title: "Downloads",
                            subtitle: savedCount == 0
                                ? "Saved episodes available offline appear here."
                                : "\(savedCount) saved \(savedCount == 1 ? "item" : "items")",
                            systemImage: "arrow.down.circle.fill",
                            badge: savedCount == 0 ? nil : "\(savedCount)"
                        )
                    }
                    .buttonStyle(.plain)
                    .task(id: serverDownloads.viewer) { serverDownloads.refresh() }
                    NavigationLink(value: LibraryRoute.watchlist) {
                        iOSLibraryHubCard(title: "Watchlist", subtitle: "Titles bookmarked to watch later", systemImage: "bookmark.fill")
                    }
                    .buttonStyle(.plain)
                    if let viewer = VideoShelfViewer.current {
                        NavigationLink(value: LibraryRoute.videos(viewer)) {
                            iOSLibraryHubCard(title: String(localized: "Videos"),
                                              subtitle: String(localized: "YouTube videos, channels and playlists saved on this device"),
                                              systemImage: "play.square.stack")
                        }
                        .buttonStyle(.plain)
                    }
                    if profiles.active?.isKids != true {
                        NavigationLink(value: LibraryRoute.seriesMixes) {
                            iOSLibraryHubCard(title: String(localized: "Series Mixes"),
                                              subtitle: String(localized: "Take turns watching episodes from your saved shows"),
                                              systemImage: "rectangle.stack.play.fill")
                        }
                        .buttonStyle(.plain)
                        NavigationLink(value: LibraryRoute.smartCollections) {
                            iOSLibraryHubCard(title: "Collections", subtitle: "VortX, your rules, folders and optional imports",
                                              systemImage: "line.3.horizontal.decrease.circle.fill")
                        }
                        .buttonStyle(.plain)
                        NavigationLink(value: LibraryRoute.networkShares) {
                            iOSLibraryHubCard(title: "Network shares", subtitle: "Play videos from a NAS or computer on your network",
                                              systemImage: "externaldrive.connected.to.line.below.fill")
                        }
                        .buttonStyle(.plain)
                    }
                    Button {
                        segment = .all
                        activeFilters = [.watched]
                    } label: {
                        iOSLibraryHubCard(title: "Previously Watched", subtitle: "Titles marked watched in this profile",
                                          systemImage: "checkmark.circle.fill")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.lg)
                .background(VortXProfileGlassCanvas(tint: Theme.Palette.accent).viewerBackground())
                #endif
                if let shelf = libraryContinueWatching, !shelf.items.isEmpty {
                    let display = CWDisplayProjection(source: .local, target: shelf.owner, active: isActive && path.isEmpty)
                    let grouped = display.groups(shelf.items)
                    CWDisplayBar(display: display, hasMatches: !grouped.items.isEmpty)
                    ForEach(HomeContinueSection.sections(items: grouped.items, split: false)
                            + display.unknownSections(grouped.unknown)) { group in
                        PosterRail(title: group.title, eyebrow: String(localized: "Pick up where you left off"),
                                   items: group.items, onTap: { resumeLibraryContinueWatching($0, producer: shelf.owner) },
                                   menu: .continueWatching, onDetails: { item in
                            guard shelf.owner.stillOwnsCurrentContext(core: core),
                                  item.resumeCard.isLocalHistoryCurrent(core: core, profiles: profiles) else { return }
                            path.append(iOSLibraryCWDetailTarget(item, owner: shelf.owner))
                        })
                        .environment(\.cwDisplay, display)
                        .posterTrailerWhile { shelf.owner.stillOwnsCurrentContext(core: core) }
                    }
                }
                // The owner profile's Library is the account library (engine), with its type/sort filter
                // chips; an overlay profile's Library is its own private watch overlay, with no engine
                // `selectable` so the filter chips are omitted. Both gate on the profile-aware
                // `libraryItems`, so an overlay profile WITH history shows its grid (not "empty").
                if !libraryItems.isEmpty {
                    // Hero is an ambient billboard scroll-header above the grid (shown only when there
                    // are saved titles), so its Play / Trailer buttons stay tappable. The client-side
                    // type segment (Movies / TV / Anime) and the engine sort chip row (#15) sit between
                    // the hero and the grid, mirroring the tvOS Library; long-press on a card offers the
                    // engine's library actions (#14). A clean gap separates the hero from the chips (#52).
                    // LazyVStack (not VStack): the nested horizontal filter-chip ScrollView would let a
                    // plain VStack adopt the chips' wider-than-screen content width and shift the whole
                    // column left/clipped (the beta7 "weird viewport"). Greedy-width LazyVStack pins it
                    // to the viewport, matching Home. See the iOSDiscoverView note for the full rationale.
                    // In-flow hero: FIRST scrolling child of the column, not a pinned section header.
                    // Pinning put it on top of the grid on macOS and ate every tap; as a normal first
                    // child it scrolls with the content and its own controls stay hit-tested.
                    LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                        FeaturedHeroView(model: hero, onOpen: { path.append($0) })
                            .trailerAutoplayCovered(!isActive || !path.isEmpty || showAccountRecovery
                                                    || randomLibraryPreview != nil || randomLibraryRoute != nil
                                                    || continueWatchingRequestID != nil || downloadPlayer != nil)
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            // Client-side type segment (Movies / TV / Anime) for BOTH owner and overlay
                            // profiles, replacing the engine's type chips; the engine's SORT chips stay
                            // owner-only (they need the engine `selectable`).
                            segmentBar(libraryItems)
                            if core.usesNativeProfileState || profiles.activeUsesEngineHistory, let lib = core.library {
                                sortChips(lib.selectable)
                            }
                            // Smart filters (Unwatched / In Progress / Watched / Short) sit below the type
                            // segment and sort row. The grid's `RailItem` drops the runtime + watched signal
                            // the predicates need, so they are evaluated on the source `CoreCWItem`s and the
                            // RailItem grid is then narrowed to the matching ids.
                            let source = segmentedSource()
                            let genres = genreProjection(source)
                            genreFilterBar(genres)
                            smartFilterBar(source)
                            let rows = smartFiltered(genres.filter(segmented(libraryItems), selected: genreChoice,
                                                                  key: { .init(id: $0.id, type: $0.type) }), pass: smartPassIDs(source))
                            timedGrid(rows)
                        }
                    }
                    .padding(.bottom, Theme.Space.md)
                    // Pin the column to the viewport width (same fix as Discover): the adaptive PosterGrid
                    // can report an over-wide ideal that the LazyVStack adopts, shifting the column left.
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else if !hasDownloads {
                    // A rejected VortX session is a terminal recovery state, not an empty account library.
                    if vortxSync.isSignedIn, vortxSync.accountReconnectRequired {
                        VStack(spacing: Theme.Space.md) {
                            ContentUnavailableViewCompat(title: "Reconnect VortX", systemImage: "person.crop.circle",
                                message: "The server did not accept this VortX session. Open Settings, then VortX account & sync, to sign in again. This device's saved data was not replaced.")
                            Button("Account settings") { showAccountRecovery = true }
                                .buttonStyle(ChipButtonStyle())
                            DiagnosticLogExportButton(recoveryOnly: true)
                        }
                        .frame(minHeight: 420)
                    } else if vortxSync.isSignedIn, vortxSync.accountRestoreState == .failed {
                        VStack(spacing: Theme.Space.md) {
                            ContentUnavailableViewCompat(title: "Couldn't load this library", systemImage: "books.vertical",
                                message: "Open VortX account & sync in Settings to retry. This device's saved data was not replaced.")
                            Button("Account settings") { showAccountRecovery = true }
                                .buttonStyle(ChipButtonStyle())
                            DiagnosticLogExportButton(recoveryOnly: true)
                        }
                        .frame(minHeight: 420)
                    } else {
                        // Only show the "Library empty" placeholder when there are ALSO no downloads, a user
                        // with downloads but no saved titles still sees their offline section above.
                        ContentUnavailableViewCompat(title: "Library", systemImage: "books.vertical",
                            message: "Titles you add to your library in Stremio show up here.")
                            .frame(minHeight: 420)
                    }
                }
            }
            .scrollDismissesHeroRotation(model: hero)
            // Re-tapping the active Library tab scrolls back to the top.
            .scrollToTopOnBump(TabScrollKeys.library)
            .disablePosterTrailers(!isActive || !path.isEmpty || showAccountRecovery
                || randomLibraryPreview != nil || randomLibraryRoute != nil
                || downloadPlayer != nil || continueWatchingRequestID != nil)
            .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
            .stremioWordmarkTitle(String(localized: "Library"), isActive: isActive, showsPhoneParty: path.isEmpty)
            .navigationDestination(for: FeaturedHeroItem.self) { item in
                // Thread the hub card's already-resolved art so the detail hero never blanks while (or if)
                // Cinemeta meta is nil for a new/unreleased title.
                iOSDetailView(id: item.id, type: item.type, title: item.name,
                              seedBackdrop: item.backdrop, seedLogo: item.logo)
            }
            .navigationDestination(for: CWManualSourceRequest.self) { CWManualSourcePage(request: $0) }
            .navigationDestination(for: iOSLibraryCWDetailTarget.self) { target in
                if target.owner.stillOwnsCurrentContext(core: core) {
                    iOSDetailView(id: target.item.id, type: target.item.type, title: target.item.name,
                                  seedBackdrop: target.item.backdrop, seedLogo: target.item.logo,
                                  initialResumeSeconds: target.resumeSeconds, initialVideoID: target.videoID)
                }
            }
            .navigationDestination(isPresented: randomLibraryPresented) { randomLibraryDestination }
            .navigationDestination(for: CinemaDetailTarget.self) { target in
                iOSDetailView(id: target.item.id, type: target.item.type, title: target.item.name,
                              seedBackdrop: target.item.backdrop, seedLogo: target.item.logo,
                              autoPlayOnAppear: target.autoPlay)
            }
            #if !os(tvOS)
            // Value-routed Downloads push (#25): the pill appends `LibraryRoute.downloads`.
            .navigationDestination(for: LibraryRoute.self) { route in
                switch route {
                case .downloads: iOSDownloadsScreen()
                case .queue: DownloadQueueView()
                case .readyDownloads(let viewer): iOSDownloadsScreen(readyViewer: viewer)
                case .offline(let viewer): OfflineHome(viewer: viewer)
                case .peerSource(let selection): PeerDownloadDestination(selection: selection)
                case .watchlist: CinemaWatchlist(onOpen: handleTap, onWatch: watchFromQuickView)
                case .smartCollections: iOSSmartCollectionsView(onOpen: handleTap)
                case .seriesMixes: SeriesMixLibraryView()
                case .videos(let viewer): VideoShelfView(viewer: viewer).id(viewer)
                case .networkShares: iOSNetworkSharesView(onPlay: { downloadPlayer = $0 })
                }
            }
            .modifier(AppleCWProgress(pending: continueWatchingRequestID != nil,
                                      unavailable: $unavailableSource, choose: { fallback in
                guard isActive, path.isEmpty, downloadPlayer == nil, !showAccountRecovery,
                      randomLibraryPreview == nil, randomLibraryRoute == nil else { return }
                path.append(fallback)
            }) {
                continueWatchingRequestID = nil
                resumeTask?.cancel()
            })
            .onValueChange(of: continueWatchingRequestID) { id in
                if id == nil { resumeTask?.cancel(); resumeTask = nil; pendingPlay = nil }
            }
            .iOSPlayerCover(downloadPlayerBinding, account: account, core: core)
            #endif
            .onAppear { if core.library?.catalog.isEmpty != false { core.loadLibrary() } }
        }

        .sheet(isPresented: $showAccountRecovery) {
            ProfileAccountRecoveryView().environmentObject(vortxSync).vortxDialogSurface()
        }

        // BEGIN RANDOM PICK LIBRARY LIFECYCLE
        .sheet(isPresented: randomLibraryPreviewPresented) {
            if let ticket = randomLibraryPreview {
                RandomPickPreviewCard(ticket: ticket,
                    onOpen: { openRandomLibraryItem(ticket, autoPlay: false) },
                    onPlay: { openRandomLibraryItem(ticket, autoPlay: true) },
                    onPickAgain: { pickRandomLibraryAgain(ticket) })
                    .id(ticket.id)
            }
        }
        .onReceive(profiles.$activeID) { profileID in
            genreChoice = .all
            finishWithin = .off
            if let ticket = randomLibrarySession.ticket, ticket.profileID != profileID { clearRandomLibraryPick() }
        }
        .onReceive(profiles.$profiles) { incoming in
            if let route = randomLibraryRoute {
                if !(route.intent?.matchesPublishedProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch)
                    ?? route.access.matchesPublishedNavigationProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch)) { clearRandomLibraryPick() }
            } else if let access = randomLibraryAccess,
               !access.matchesPublishedProfiles(incoming, pickedThisLaunch: profiles.pickedThisLaunch) { clearRandomLibraryPick() }
        }
        .onReceive(profiles.$pickedThisLaunch) { picked in
            if !picked, profiles.profiles.count > 1 { clearRandomLibraryPick() }
        }
        .onValueChange(of: account.credentialBoundaryGeneration) { _ in genreOwner = nil; genreChoice = .all; finishWithin = .off; clearRandomLibraryPick() }
        .onValueChange(of: segment) { _ in clearRandomLibraryPick() }
        .onValueChange(of: activeFilters) { _ in clearRandomLibraryPick() }
        .onValueChange(of: genreChoice) { _ in clearRandomLibraryPick() }
        .onValueChange(of: finishWithin) { _ in clearRandomLibraryPick() }
        .onReceive(core.$revision) { _ in
            resetGenreOwnerIfNeeded()
            if let route = randomLibraryRoute {
                if !(route.intent?.routeIsCurrent(core: core, profiles: profiles)
                    ?? route.access.isNavigationCurrent(profiles: profiles, core: core)) { clearRandomLibraryPick() }
            } else if let access = randomLibraryAccess, !access.isCurrent(profiles: profiles, core: core) { clearRandomLibraryPick() }
        }
        .onReceive(core.$library) { library in
            if core.usesNativeProfileState || profiles.activeUsesEngineHistory {
                invalidateRandomLibraryRecord(in: library?.catalog ?? [])
            }
        }
        .onReceive(profiles.$watch) { _ in
            // Overlay watch publishes before its value changes. Revoke its preview immediately;
            // an already-admitted detail destination owns its metadata/source lifecycle.
            if !core.usesNativeProfileState, !profiles.activeUsesEngineHistory,
               randomLibraryPreview != nil { clearRandomLibraryPick() }
        }
        .onValueChange(of: isActive) { active in if !active { clearRandomLibraryPick() } }
        .onDisappear { if randomLibraryRoute == nil { clearRandomLibraryPick() } }
        // END RANDOM PICK LIBRARY LIFECYCLE
        // Re-tapping the active Library tab pops any pushed detail/Downloads back to root (#22).
        .popToRootOnBump(TabScrollKeys.library, path: pathBinding)
        .controllerMenuShortcut(when: isActive && path.isEmpty && !showAccountRecovery
            && randomLibraryPreview == nil && randomLibraryRoute == nil
            && downloadPlayer == nil && continueWatchingRequestID == nil)
        // Quiet the ambient hero while this tab is hidden (mounted but opacity 0, so onDisappear never
        // fires); re-arm on return. Reseeds below are gated the same way so re-emits can't re-arm it.
        .onValueChange(of: isActive) { active in
            #if !os(tvOS)
            if !active { continueWatchingRequestID = nil }
            // Offline launch routing handoff (#120), already-mounted case: hidden tabs stay mounted
            // forever (opacity-switched, #24), so a Library visited earlier in the session gets NO
            // fresh onAppear when the shell routes back to it; without this, the staged push would be
            // swallowed silently and the flag stranded true. The onAppear consume below still covers
            // the fresh first mount; the flag flips false on whichever consumes first, so the push
            // can never fire twice.
            if active, Self.pendingDownloadsPush {
                Self.pendingDownloadsPush = false
                if let viewer = OfflineViewer.current, !OfflineLibrary.shared.copies(for: viewer).isEmpty {
                    path.append(LibraryRoute.offline(viewer))
                } else {
                    path.append(LibraryRoute.downloads)
                }
            }
            #endif
            if active { hero.seed(heroCandidates, reduceMotion: reduceMotion) } else { hero.stop() }
        }
        .onAppear {
            resetGenreOwnerIfNeeded()
            #if !os(tvOS)
            // Offline launch routing handoff (#120), fresh-mount case: land directly on the Downloads
            // screen when the shell staged it (the app opened offline and a completed download exists).
            if Self.pendingDownloadsPush {
                Self.pendingDownloadsPush = false
                if let viewer = OfflineViewer.current, !OfflineLibrary.shared.copies(for: viewer).isEmpty {
                    path.append(LibraryRoute.offline(viewer))
                } else {
                    path.append(LibraryRoute.downloads)
                }
            }
            #endif
            let refreshed = refreshOverlayHeroCandidates()
            hero.seed(usesOverlayLibrary ? refreshed : heroCandidates, reduceMotion: reduceMotion)
        }
        .onValueChange(of: heroCandidateSignature) { _ in
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        }
        // Overlay watch is the only unbounded source here. Its @Published dictionary is the existing
        // mutation signal; sort the full overlay once per real watch update, then keep the signature path
        // on the five-item local projection above. Engine/native profile switches clear or replace it.
        .onReceive(profiles.$watch) { _ in
            _ = refreshOverlayHeroCandidates()
        }
        .onValueChange(of: profiles.activeID) { _ in
            let refreshed = refreshOverlayHeroCandidates()
            if isActive { hero.seed(usesOverlayLibrary ? refreshed : heroCandidates, reduceMotion: reduceMotion) }
        }
        // A replacement provider registry may have the same count. Read it after publication.
        .onReceive(core.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        }
        .onDisappear {
            #if !os(tvOS)
            continueWatchingRequestID = nil
            resumeTask?.cancel()
            resumeTask = nil
            #endif
            hero.stop()
        }
    }

    /// Tapping a card opens its detail (decoupled hero, #53); it only quiets the billboard rotation.
    private func handleTap(_ item: RailItem) {
        hero.noteInteraction()
        path.append(FeaturedHeroItem.from(rail: item))
    }

    private func watchFromQuickView(_ item: RailItem) {
        hero.noteInteraction()
        path.append(CinemaDetailTarget(item: FeaturedHeroItem.from(rail: item), autoPlay: true))
    }


    @ViewBuilder private func timedGrid(_ rows: [RailItem]) -> some View {
        let timed = watchTime.library(rows, limit: finishWithin, key: { ($0.id, $0.type) })
        let shown = timed.matches
        FinishWithinBar(limit: $finishWithin, timedTitles: timed.matches.count)
            .padding(.horizontal, Theme.Space.md)
        Button(action: selectRandomLibraryItem) {
            Label("Random pick", systemImage: "shuffle")
        }
        .buttonStyle(ChipButtonStyle())
        .disabled(finishWithin != .off && shown.isEmpty)
        .padding(.horizontal, Theme.Space.md)
        if finishWithin == .off && shown.isEmpty {
            Text("Nothing matches these filters.").foregroundStyle(Theme.Palette.textSecondary)
                .padding(.horizontal, Theme.Space.md)
        }
        LibraryFranchiseGrid(items: shown, key: { ($0.id, $0.type) }) { titles in
            PosterGrid(items: titles, onTap: handleTap, onWatch: watchFromQuickView, menu: .library)
        }
        if !timed.unknown.isEmpty {
            UnknownDurationHeading(count: timed.unknown.count)
            PosterGrid(items: timed.unknown, onTap: handleTap, onWatch: watchFromQuickView, menu: .library)
        }
    }

    private var watchTime: WatchTimePlan {
        .current(core: core, profiles: profiles, enabled: finishWithin != .off)
    }

    // BEGIN RANDOM PICK LIBRARY HELPERS
    private var randomLibraryScope: String {
        "library:\(segment.rawValue):\(activeFilters.map(\.rawValue).sorted().joined(separator: ",")):\(genreChoice.id):\(finishWithin.rawValue)"
    }

    /// Runs on an explicit pick/revalidation, never as a body signature.
    private func randomLibraryCandidates() -> [CoreCWItem] {
        let source = segmentedSource()
        let items = genreProjection(source).filter(source, selected: genreChoice, key: genreKey)
        let pass = smartPassIDs(source)
        let filtered = items.filter { pass?.contains(genreKey($0)) ?? true }
        return RandomPickPolicy.eligibleLibraryItems(watchTime.library(filtered, limit: finishWithin, key: { ($0.id, $0.type) }).matches)
    }

    private func selectRandomLibraryItem() {
        guard let access = RandomPickUIAccess.capture(profiles: profiles, core: core) else { clearRandomLibraryPick(); return }
        let records = randomLibraryCandidates().map(RandomPickPolicy.libraryRecord)
        var generator = SystemRandomNumberGenerator()
        randomLibraryAccess = access
        randomLibraryPreview = randomLibrarySession.select(records, profileID: profiles.activeID,
                                                           scope: randomLibraryScope, using: &generator)
        if randomLibraryPreview == nil { clearRandomLibraryPick() }
    }

    private func currentRandomLibraryItem(_ origin: RandomPickPolicy.Ticket) -> CoreCWItem? {
        // An old sheet closure may not revoke or borrow the newer sheet's ticket.
        guard randomLibrarySession.ticket == origin else { return nil }
        let current = randomLibraryCandidates().first {
            $0.id == origin.record.identity.id && $0.type == origin.record.identity.type
        }
        guard randomLibrarySession.accepts(origin, profileID: profiles.activeID, scope: randomLibraryScope,
                ownerIsCurrent: randomLibraryAccess?.isCurrent(profiles: profiles, core: core) == true,
                currentRecord: current.map(RandomPickPolicy.libraryRecord)) else {
            clearRandomLibraryPick(); return nil
        }
        return current
    }

    private func pickRandomLibraryAgain(_ origin: RandomPickPolicy.Ticket) {
        guard currentRandomLibraryItem(origin) != nil else { return }
        selectRandomLibraryItem()
    }

    private func openRandomLibraryItem(_ origin: RandomPickPolicy.Ticket, autoPlay: Bool) {
        guard let current = currentRandomLibraryItem(origin), let access = randomLibraryAccess else { return }
        randomLibraryRoute?.intent?.revoke()
        let intent = autoPlay ? RandomPickPlayIntent(ticketID: origin.id, access: access) {
            randomLibraryRoute?.ticket == origin && currentRandomLibraryItem(origin) != nil
        } : nil
        randomLibraryRoute = RandomPickLibraryRoute(ticket: origin, item: current, access: access, autoPlay: autoPlay, intent: intent)
        randomLibraryPreview = nil
    }

    private func invalidateRandomLibraryRecord(in items: [CoreCWItem]) {
        // Inventory owns the pending preview, not the normal Detail route it already admitted.
        guard randomLibraryPreview != nil, randomLibraryRoute == nil,
              let ticket = randomLibrarySession.ticket else { return }
        let current = items.first { $0.id == ticket.record.identity.id && $0.type == ticket.record.identity.type }
        guard let current, !RandomPickPolicy.eligibleLibraryItems([current]).isEmpty,
              RandomPickPolicy.libraryRecord(current) == ticket.record else { clearRandomLibraryPick(); return }
    }

    private var randomLibraryPreviewPresented: Binding<Bool> {
        Binding(get: { randomLibraryPreview != nil }, set: { presented in
            guard !presented else { return }
            if randomLibraryRoute == nil { clearRandomLibraryPick() }
            else { randomLibraryPreview = nil }
        })
    }

    private var randomLibraryPresented: Binding<Bool> {
        Binding(get: { randomLibraryRoute != nil }, set: { if !$0 { clearRandomLibraryPick() } })
    }

    @ViewBuilder private var randomLibraryDestination: some View {
        if let route = randomLibraryRoute,
           randomLibrarySession.ticket == route.ticket, profiles.activeID == route.ticket.profileID,
           (route.intent?.routeIsCurrent(core: core, profiles: profiles)
            ?? route.access.isNavigationCurrent(profiles: profiles, core: core)) {
            iOSDetailView(id: route.item.id, type: route.item.type, title: route.item.name,
                          autoPlayOnAppear: route.autoPlay, randomPickPlayIntent: route.intent)
        }
    }

    private func clearRandomLibraryPick() {
        randomLibraryRoute?.intent?.revoke()
        randomLibraryPreview = nil
        randomLibraryRoute = nil
        randomLibraryAccess = nil
        randomLibrarySession.clear()
    }
    // END RANDOM PICK LIBRARY HELPERS

    private func resumeLibraryContinueWatching(_ item: RailItem, producer: PlaybackMutationTarget) {
        let owner = PlaybackMutationTarget.capture(core: core)
        guard isActive, owner == producer, owner.stillOwnsCurrentContext(core: core),
              path.isEmpty, downloadPlayer == nil, !FullscreenPlaybackGate.shared.playerActive,
              !profiles.needsPicker, profiles.pickerPresentation().pinChallenge == nil,
              !showAccountRecovery, randomLibraryPreview == nil, randomLibraryRoute == nil,
              let action = watchingLayout.watchingDisplay.action(local: true,
                knownType: item.type == "movie" || item.type == "series",
                permitted: item.resumeCard.isLocalHistoryCurrent(core: core, profiles: profiles)) else { return }
        hero.noteInteraction()
        if case .play = action,
           pendingPlay?.matches(continueWatchingRequestID, card: item.resumeCard, owner: owner) == true { return }
        resumeTask?.cancel()
        continueWatchingRequestID = nil
        switch action {
        case .details:
            path.append(iOSLibraryCWDetailTarget(item, owner: owner))
            return
        case .sources:
            let request = CWManualSourceRequest(card: item.resumeCard, title: item.name, owner: owner, intent: nil)
            if request.isCurrent { path.append(request) }
            return
        case .play: break
        }
        #if !os(tvOS)
        let requestID = UUID()
        let profileID = profiles.activeID
        let accountBoundary = account.credentialBoundaryGeneration
        continueWatchingRequestID = requestID
        pendingPlay = .init(requestID: requestID, card: item.resumeCard, owner: owner)
        let start = iOSContinueWatchingStart(for: item, profiles: profiles)
        let stillCurrent: @MainActor () -> Bool = {
            !Task.isCancelled && continueWatchingRequestID == requestID
                && start.isCurrent(profiles: profiles, playerPresented: downloadPlayer != nil)
                && owner.stillOwnsCurrentContext(core: core) && profiles.activeID == profileID
                && account.credentialBoundaryGeneration == accountBoundary
                && item.resumeCard.isLocalHistoryCurrent(core: core, profiles: profiles)
                && path.isEmpty && !FullscreenPlaybackGate.shared.playerActive && !showAccountRecovery
                && randomLibraryPreview == nil && randomLibraryRoute == nil
        }
        resumeTask?.cancel()
        resumeTask = Task { @MainActor in
            defer { if continueWatchingRequestID == requestID { continueWatchingRequestID = nil } }
            guard stillCurrent() else { return }
            let launch = await iOSDirectResume(
                for: item, core: core, account: account, expectedTraktSession: nil,
                isCurrentLocalDownloadTarget: { target in
                    let localItems = core.usesNativeProfileState || profiles.activeUsesEngineHistory
                        ? core.continueWatching : profiles.cwItems
                    return localItems.contains { DownloadedContinueWatchingTarget(item: $0) == target }
                },
                stillCurrent: stillCurrent
            )
            guard stillCurrent() else { return }
            continueWatchingRequestID = nil
            if let launch {
                downloadPlayer = launch
            } else {
                let fallback = CWManualSourceRequest(card: item.resumeCard, title: item.name, owner: owner,
                                                     intent: nil, afterAutomaticLookup: true)
                if fallback.isCurrent { unavailableSource = fallback }
            }
        }
        #else
        path.append(iOSLibraryCWDetailTarget(item, owner: owner))
        #endif
    }

    /// The engine's SORT chip row (#15), mirroring the tvOS `LibraryView.sortChips`: each chip carries
    /// the engine's own `request` and dispatches it back via `core.selectLibrary` on tap. The library
    /// re-emits and the grid + hero refresh on their own. The type row is now the client-side
    /// `segmentBar`, so only the sorts are dispatched through the engine here.
    @ViewBuilder private func sortChips(_ selectable: CoreLibrarySelectable) -> some View {
        // Route through the shared ChipButtonStyle (like Search's link button): a selected chip is a
        // soft-accent pill with accent ink, so on-chip text follows onAccent and stays legible on
        // light accents (#39); the old solid-accent + hardcoded-white chip went invisible.
        chipScroll { ForEach(selectable.sorts) { s in
            Button(AddonTerms.localize(s.label)) { core.selectLibrary(s.request) }
                .buttonStyle(ChipButtonStyle(selected: s.selected)) } }
    }

    /// The client-side type segment chips (All / Movies / TV / Anime), rendered with the shared
    /// `ChipButtonStyle` so they match every other filter chip. Shown only when the library actually
    /// spans two or more buckets, a single-type library keeps the flat grid with no redundant control.
    @ViewBuilder private func segmentBar(_ items: [RailItem]) -> some View {
        let segs = availableSegments(items)
        if !segs.isEmpty {
            let active = effectiveSegment(segs)
            chipScroll { ForEach(segs) { seg in
                Button(seg.label) { segment = seg }
                    .buttonStyle(ChipButtonStyle(selected: seg == active)) } }
        }
    }

    /// `All` plus each bucket that actually holds titles, in a stable Movies / TV / Anime order. Returns
    /// empty (hiding the control) when fewer than two buckets are present.
    private func availableSegments(_ items: [RailItem]) -> [LibrarySegment] {
        var present: Set<LibrarySegment> = []
        for it in items { present.insert(LibrarySegment.bucket(id: it.id, type: it.type)) }
        let ordered = [LibrarySegment.movies, .tv, .anime].filter(present.contains)
        return ordered.count >= 2 ? [.all] + ordered : []
    }

    /// The selected segment clamped to what's on offer, so removing the last title of a kind falls back
    /// to `All` instead of stranding the grid on an empty, now-unavailable segment.
    private func effectiveSegment(_ available: [LibrarySegment]) -> LibrarySegment {
        available.contains(segment) ? segment : .all
    }

    /// Filter the library items to the active segment (`All` passes everything through unchanged).
    private func segmented(_ items: [RailItem]) -> [RailItem] {
        let seg = effectiveSegment(availableSegments(items))
        guard seg != .all else { return items }
        return items.filter { LibrarySegment.bucket(id: $0.id, type: $0.type) == seg }
    }

    /// The owner profile's saved titles are the account library (engine `CoreCWItem`s); an overlay
    /// profile's are its own private watch overlay. This is the SOURCE the smart filters read: the grid's
    /// `RailItem` drops the media runtime + watched signal the predicates need, so they are evaluated here.
    private var sourceItems: [CoreCWItem] {
        core.usesNativeProfileState || profiles.activeUsesEngineHistory ? (core.library?.catalog ?? []) : profiles.libraryItems
    }

    /// The source titles filtered to the active type segment, so the smart-filter chips + predicate track
    /// the current Movies / TV / Anime tab (mirrors what `segmented(libraryItems)` does for the grid).
    private func segmentedSource() -> [CoreCWItem] {
        let seg = effectiveSegment(availableSegments(libraryItems))
        guard seg != .all else { return sourceItems }
        return sourceItems.filter { LibrarySegment.bucket(id: $0.id, type: $0.type) == seg }
    }

    private func genreKey(_ item: CoreCWItem) -> LibraryGenreFilter.Key { .init(id: item.id, type: item.type) }
    private func genreProjection(_ items: [CoreCWItem]) -> LibraryGenreFilter.Projection {
        .init(items.map { .init(key: genreKey($0), genres: $0.genres) }, selected: genreChoice)
    }
    private func resetGenreOwnerIfNeeded() {
        let owner = PlaybackMutationTarget.capture(core: core)
        if genreOwner != owner { genreOwner = owner; genreChoice = .all; finishWithin = .off }
    }
    private func genreFilterBar(_ genres: LibraryGenreFilter.Projection) -> some View {
        chipScroll { ForEach(genres.choices) { choice in
            Button(choice.label) { genreChoice = choice }
                .buttonStyle(ChipButtonStyle(selected: choice == genreChoice))
        } }
        .accessibilityElement(children: .contain).accessibilityLabel(Text("Genres"))
    }

    /// The client-side SMART filter chips (Unwatched / In Progress / Watched / Short), rendered with the
    /// shared `ChipButtonStyle` so they match every other filter chip. Only chips that actually SPLIT the
    /// current grid (match some but not all titles) are shown, so there are never dead or no-op controls.
    @ViewBuilder private func smartFilterBar(_ items: [CoreCWItem]) -> some View {
        let applicable = applicableFilters(items)
        if !applicable.isEmpty {
            let active = Set(effectiveFilters(items))
            chipScroll { ForEach(applicable) { f in
                Button(f.label) { toggle(f) }
                    .buttonStyle(ChipButtonStyle(selected: active.contains(f))) } }
        }
    }

    /// The per-profile watched signal, honoring the history invariant: the owner reads the engine's own
    /// watched bookkeeping (plus the derived series-completion set), an overlay reads only its private
    /// overlay, never the account. Read-only.
    private func isWatched(_ item: CoreCWItem) -> Bool {
        if core.usesNativeProfileState { return item.isWatched }
        if watchedIndex.ids.contains(item.id) { return true }
        return profiles.activeUsesEngineHistory
            ? item.isWatched
            : !profiles.watchedVideoIds(forMeta: item.id).isEmpty
    }

    /// Does a title match this smart filter, reading its already-present fields (the read-only watched
    /// signal, engine watch progress, and the engine's stored media runtime in ms)?
    private func matches(_ f: LibrarySmartFilter, _ item: CoreCWItem) -> Bool {
        f.matches(watched: isWatched(item), progress: item.progress, durationMs: item.state.duration)
    }

    /// Smart filters that meaningfully split the given (type-segmented) list: each matches at least one
    /// title but not all. A filter matching every title, or none, would be a no-op, so it is hidden.
    private func applicableFilters(_ items: [CoreCWItem]) -> [LibrarySmartFilter] {
        let total = items.count
        guard total > 0 else { return [] }
        return LibrarySmartFilter.allCases.filter { f in
            let n = items.reduce(0) { $0 + (matches(f, $1) ? 1 : 0) }
            return n > 0 && n < total
        }
    }

    /// The active filters clamped to what still splits the current grid, so switching type segment (or the
    /// library changing under a selection) never strands the grid on a filter that no longer applies.
    private func effectiveFilters(_ items: [CoreCWItem]) -> [LibrarySmartFilter] {
        applicableFilters(items).filter { activeFilters.contains($0) }
    }

    /// The typed keys of source titles matching EVERY active-and-applicable smart filter (AND-combined), or nil
    /// when none is active, so the grid then passes through untouched.
    private func smartPassIDs(_ items: [CoreCWItem]) -> Set<LibraryGenreFilter.Key>? {
        let eff = effectiveFilters(items)
        guard !eff.isEmpty else { return nil }
        var ids = Set<LibraryGenreFilter.Key>()
        for it in items where eff.allSatisfy({ matches($0, it) }) { ids.insert(genreKey(it)) }
        return ids
    }

    /// Narrow the RailItem grid to typed keys that passed the smart filters. `nil` = no active filter, so the
    /// grid is unchanged.
    private func smartFiltered(_ items: [RailItem], pass: Set<LibraryGenreFilter.Key>?) -> [RailItem] {
        guard let pass else { return items }
        return items.filter { pass.contains(.init(id: $0.id, type: $0.type)) }
    }

    /// Toggle a smart filter. Unwatched and Watched are mutually exclusive, so enabling one clears the
    /// other and the combined predicate never asks for the impossible (a permanently empty grid).
    private func toggle(_ f: LibrarySmartFilter) {
        if activeFilters.contains(f) {
            activeFilters.remove(f)
        } else {
            activeFilters.insert(f)
            if f == .watched { activeFilters.remove(.unwatched) }
            if f == .unwatched { activeFilters.remove(.watched) }
        }
    }

    private func chipScroll<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) { content() }
                .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs)
        }
    }
}

#if !os(tvOS)
/// The three Library doorway cards are intentionally local to the Library surface: their routes remain
/// owned by `iOSLibraryView`, while this presentation keeps the profile accent inside the same dark glass
/// material used by Settings. It does not change card actions or introduce a second library source.
private struct iOSLibraryHubCard: View {
    let title: String
    let subtitle: String
    let systemImage: String
    var badge: String? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        iOSLibraryHubCardSurface(title: title, subtitle: subtitle, systemImage: systemImage, badge: badge,
                                 reduceTransparency: reduceTransparency, highContrast: contrast == .increased)
    }
}

/// Presentation-only inputs; the doorway's navigation/filter action remains with iOSLibraryView.
private struct iOSLibraryHubCardSurface: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let badge: String?
    let reduceTransparency: Bool
    let highContrast: Bool

    var body: some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: systemImage)
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(highContrast ? Theme.Palette.textPrimary : Theme.Palette.accent.opacity(0.85))
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(subtitle)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            if let badge {
                Text(badge)
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(highContrast ? Theme.Palette.textPrimary : Theme.Palette.accent)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.Palette.textTertiary)
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
        .vortxGlassTintedSurface(
            in: RoundedRectangle(cornerRadius: Theme.Radius.card + 4, style: .continuous),
            fillAlpha: VortXGlass.cardFillAlpha,
            tint: Theme.Palette.accent,
            tintAlpha: VortXInlineGlassPolicy.tintAlpha(
                reduceTransparency: reduceTransparency, highContrast: highContrast),
            shadow: .card,
            contained: true,
            forceOpaque: reduceTransparency || highContrast)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card + 4, style: .continuous))
    }
}
#endif

#if !os(tvOS)
/// The offline-downloads section shown at the top of the Library tab (#30). Lists every download with
/// live progress, plays a completed one from its LOCAL file (so it works offline), and offers
/// pause/resume/cancel/delete plus a total-storage footer. Device-local only; nothing here syncs or
/// touches the account library.
struct DownloadsView: View {
    /// The presenter owns resume lookup and account/profile fencing before opening the local file.
    let onPlay: (DownloadRecord) -> Void
    var readyOnly = false
    @State private var readyGroups: [DownloadGroup] = []
    @State private var missingDownload = false

    @VisibleCore private var core
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var serverDownloads = ServerOriginalStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.engineObservationActive) private var visible
    @State private var finishWithin: FinishWithin = .off
    @State private var readyFor: DownloadTimeQuery?
    @ObservedObject private var store = DownloadStore.shared
    @ObservedObject private var manager = DownloadManager.shared
    #if os(macOS)
    @State private var showsUnavailableExternalDownload = false
    @ObservedObject private var downloadLocations = MacDownloadLocations.shared
    #endif

    var body: some View {
        let query = DownloadTimeQuery(core: core, profiles: profiles, store: store, active: visible && scenePhase == .active)
        let checked = readyFor == query && query.enabled
        let available = checked ? readyGroups : []
        let plan = WatchTimePlan.current(core: core, profiles: profiles, enabled: !available.isEmpty)
        let offline = plan.offline(ready: available, serverCount: readyOnly ? 0 : serverDownloads.copies.count, checked: checked)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack {
                Text(readyOnly ? "Ready to watch" : "Downloads")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Spacer(minLength: 0)
                #if os(macOS)
                if !readyOnly {
                    MacDownloadFolderButton()
                        .buttonStyle(ChipButtonStyle(profileTinted: true))
                }
                #endif
                if !readyOnly {
                    Text(store.formattedTotalSize())
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            if !readyOnly { DownloadDiskButton() }
            // Grouped: each series is ONE folder holding its episodes sorted season-then-episode (regardless
            // of download order); a movie renders as a standalone row. The grouping is derived from the shared
            // store, so this iOS/Mac screen renders the SAME per-show folders as the Apple TV downloads screen.
            if query.enabled {
                DownloadTimeSummary(offline: offline, limit: $finishWithin, checking: !checked && !query.completed.isEmpty)
                if !readyOnly { DownloadTripLink(list: .device) }
            }
            if !readyOnly { ServerOriginalDownloads(onPlay: onPlay) }
            if readyOnly && available.isEmpty {
                if checked {
                    Text("No downloads are ready to watch on this device.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    ProgressView()
                }
            }
            ForEach(offline.groups(readyOnly ? available : store.groupedDownloads(), limit: finishWithin)) { group in
                if group.isShow {
                    showFolder(group, offline: offline)
                } else if let movie = group.records.first {
                    row(movie, offline: offline)
                }
            }
        }
        .onValueChange(of: query.owner) { _ in finishWithin = .off }
        .onValueChange(of: query.profile) { _ in finishWithin = .off }
        .task(id: query) {
            guard !Task.isCancelled else { return }
            readyFor = nil
            readyGroups = []
            guard query.enabled else { return }
            let available = await store.readyDownloads()
            guard !Task.isCancelled else { return }
            readyGroups = available
            readyFor = query
        }
        .onDisappear { readyFor = nil; readyGroups = [] }
        .alert("Download unavailable", isPresented: $missingDownload) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Open Manage storage to check this file. Its download entry has been kept.")
        }
        #if os(macOS)
        .alert("Download unavailable", isPresented: $showsUnavailableExternalDownload) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Reconnect the download drive or check that the file is still in its download folder.")
        }
        #endif
    }

    // MARK: Show folder

    /// One show's downloads as a folder (iOS/Mac): a folder header (title + episode count + size) with its
    /// episodes listed beneath, already sorted season-then-episode by the shared store. Mirrors
    /// `TVDownloadsView` so both surfaces render the same per-show folders from `groupedDownloads()`. Each
    /// episode reuses the standard row, titled "S1E2" (the header carries the show name), so the existing
    /// per-item play / retry / delete actions stay intact.
    @ViewBuilder private func showFolder(_ group: DownloadGroup, offline: WatchTimePlan.Offline) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            folderHeader(group)
            VStack(spacing: Theme.Space.sm) {
                ForEach(group.records) { record in
                    row(record, title: episodeTitle(record), offline: offline)
                }
            }
            .padding(.leading, Theme.Space.md)   // indent the episodes under their folder
        }
    }

    /// The folder's header: a folder glyph, the show title, and a "N episodes · size" caption. A static label
    /// (the tappable targets are the per-episode rows below it).
    private func folderHeader(_ group: DownloadGroup) -> some View {
        HStack(alignment: .center, spacing: Theme.Space.sm) {
            Image(systemName: "folder.fill")
                .font(.system(size: 20))
                .foregroundStyle(Theme.Palette.accent)
            VStack(alignment: .leading, spacing: 2) {
                Text(group.title)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Text(folderCaption(group))
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Theme.Space.xs)
    }

    private func folderCaption(_ group: DownloadGroup) -> String {
        let episodes = group.count == 1
            ? String(localized: "1 episode")
            : String(localized: "\(group.count) episodes")
        return "\(episodes)  ·  \(store.recordedSize(of: group.records))"
    }

    /// The per-episode title inside a folder: "S1E2" (or "E2" with no season), falling back to the full
    /// display title for a record with no episode numbering.
    private func episodeTitle(_ record: DownloadRecord) -> String {
        if let s = record.season, let e = record.episode { return "S\(s)E\(e)" }
        if let e = record.episode { return "E\(e)" }
        return record.displayTitle
    }

    // MARK: Row

    /// `title` overrides the row heading (a show folder titles each episode "S1E2" instead of repeating the
    /// show name); nil uses the record's own display title (movies + standalone rows).
    @ViewBuilder private func row(_ record: DownloadRecord, title: String? = nil, offline: WatchTimePlan.Offline) -> some View {
        HStack(alignment: .top, spacing: Theme.Space.md) {
            leadingGlyph(record)
            VStack(alignment: .leading, spacing: 4) {
                Text(title ?? record.displayTitle)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2)
                subtitle(record)
                DownloadTimeLabel(record: record, offline: offline)
                if !readyOnly, record.state == .completed {
                    DownloadSubtitleButton(record: record)
                }
                if record.state == .downloading { DownloadRateLabel(record: record) }
                if record.state == .downloading || record.state == .paused {
                    ProgressView(value: record.fractionComplete)
                        .tint(Theme.Palette.accent)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
            if readyOnly {
                iconButton("play.fill", "Play") { onPlay(record) }
            } else {
                controls(record)
            }
        }
        .padding(Theme.Space.sm)
        // glass-Browse: a bespoke card row, not routed through a shared row style, so it flips straight
        // to the glass card preset instead of the flat surface1 fill.
        .vortxSettingsCard()
        // No whole-row .onTapGesture: it swallowed the taps meant for the Play / Pause / Resume / Delete
        // buttons inside the row (none of them fired). The dedicated Play button handles playback.
    }

    @ViewBuilder private func leadingGlyph(_ record: DownloadRecord) -> some View {
        let symbol: String = {
            switch record.state {
            case .completed: return "play.circle.fill"
            case .failed:    return "exclamationmark.triangle.fill"
            case .paused:    return "pause.circle"
            default:         return "arrow.down.circle"
            }
        }()
        let glyph = Image(systemName: symbol)
            .font(.system(size: 26))
            .foregroundStyle(record.state == .failed ? Theme.Palette.textTertiary : Theme.Palette.accent)
            .frame(width: 34, height: 34)
            .contentShape(Rectangle())
        // For a finished download the leading glyph is a real Play affordance (it read as the obvious
        // tap target but did nothing before); other states keep it decorative.
        if record.state == .completed {
            Button { play(record) } label: { glyph }
                .buttonStyle(.plain)
                .accessibilityLabel("Play")
        } else {
            glyph
        }
    }

    @ViewBuilder private func subtitle(_ record: DownloadRecord) -> some View {
        let parts: [String] = {
            switch record.state {
            case .completed:
                #if os(macOS)
                if let location = record.macDownloadLocationID,
                   downloadLocations.directory(for: location) == nil {
                    return [String(localized: "Reconnect download drive"), record.qualityText].compactMap { $0 }
                }
                #endif
                let size = store.recordedSize(of: [record])
                return [record.qualityText, size].compactMap { $0 }
            case .downloading:
                let pct = Int(record.fractionComplete * 100)
                return [String(localized: "Downloading \(pct)%"), record.retryNote].compactMap { $0 }
            case .paused:
                // Held for the account that started it: resume waits for that account, so say so.
                return [record.heldForOwner == true ? DownloadManager.heldForAccountNote : (record.errorText ?? String(localized: "Paused")),
                        record.retryNote].compactMap { $0 }
            case .failed:
                // Keep the honest retry note alongside the failure, so a doubly-failed batch episode reads
                // "Failed · Retried with next-best source", not a bare "Failed" that hides the auto-swap (#119).
                return [record.errorText ?? String(localized: "Failed"), record.retryNote].compactMap { $0 }
            case .queued:
                return [String(localized: "Queued"), record.retryNote].compactMap { $0 }
            }
        }()
        if !parts.isEmpty {
            Text(parts.joined(separator: "  ·  "))
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textTertiary)
                .lineLimit(1)
        }
        if let note = manager.retryAction(for: record)?.note {
            Text(note)
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder private func controls(_ record: DownloadRecord) -> some View {
        HStack(spacing: Theme.Space.sm) {
            switch record.state {
            case .downloading:
                iconButton("pause.fill", "Pause") { manager.pause(id: record.id) }
            case .paused, .failed:
                if let action = manager.retryAction(for: record) {
                    iconButton("arrow.clockwise", action.rawValue) {
                        manager.perform(action, for: record)
                    }
                } else if let selection = manager.peerReturn(for: record) {
                    PeerDownloadLink(selection: selection)
                }
            case .completed:
                iconButton("play.fill", "Play") { play(record) }
            case .queued:
                EmptyView()
            }
            if record.state == .completed {
                DownloadDiskButton(record: record)
            } else {
                iconButton("trash", "Delete") {
                    #if os(macOS)
                    if let location = record.macDownloadLocationID, downloadLocations.directory(for: location) == nil {
                        showsUnavailableExternalDownload = true
                        return
                    }
                    #endif
                    manager.cancelPending(record)
                }
            }
        }
    }

    private func iconButton(_ symbol: String, _ label: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
                .frame(width: 34, height: 34)
                .contentShape(Rectangle())   // hit-test the full 34x34 box, not the glyph silhouette (the Mac/iOS dead-zone that ate Play/Delete taps)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// Play a completed download from its LOCAL file. Rebuilds the engine `PlaybackMeta` so progress /
    /// Continue Watching record exactly as for a streamed source; `isTorrent: false` because a finished
    /// file plays directly (never back through the loopback torrent server).
    private func play(_ record: DownloadRecord) {
        guard store.permitsLibrary, record.state == .completed else { return }
        guard store.fileExists(for: record) else {
            #if os(macOS)
            if record.macDownloadLocationID != nil {
                showsUnavailableExternalDownload = true
                return
            }
            #endif
            missingDownload = true
            return
        }
        onPlay(record)
    }
}

/// The single Downloads entry point: a full-width pill inside the Library tab (owner's final directive).
/// Shown only when there is at least one download. Replaces both the old top-of-Library inline mount and
/// the Home/Discover hub tile. VALUE-based link (#25): Library's NavigationStack drives an explicit path
/// binding, and a view-destination `NavigationLink { destination }` under an explicit typed path is
/// silently DISABLED by SwiftUI (untappable, the "Downloads can't be opened" report). The value routes
/// through `iOSLibraryView`'s `navigationDestination(for: LibraryRoute.self)`.
#if !os(tvOS)
struct iOSLibraryDownloadsPill: View {
    let count: Int
    var body: some View {
        NavigationLink(value: iOSLibraryView.LibraryRoute.downloads) {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(Theme.Palette.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Downloads")
                        .font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text(count == 1 ? "1 item" : "\(count) items")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .frame(maxWidth: .infinity)
            // glass-Browse: the Downloads pill is bespoke chrome, so it flips straight to the glass card
            // preset instead of the flat surface1 fill.
            .vortxSettingsCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif

/// A standalone Downloads screen: the same `DownloadsView` list, plus its own player cover, so it can be
/// pushed from the Library tab's Downloads pill. Pulls account/core from the environment to host the
/// local-file player.
struct iOSDownloadsScreen: View {
    var readyViewer: ReadyDownloadsViewer?
    @State private var readyRetired = false
    @ObservedObject private var profiles = ProfileStore.shared

    private var readyViewerIsCurrent: Bool {
        guard let readyViewer else { return true } // existing manual Downloads route
        return !readyRetired && ReadyDownloadsViewer.capture(profiles: profiles, core: core) == readyViewer
    }

    @EnvironmentObject private var account: StremioAccount
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @State private var downloadPlayer: iOSPlayerLaunch?
    @State private var downloadLaunchTask: Task<Void, Never>?
    @State private var downloadLaunchRequest: UUID?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                if !DownloadStore.shared.permitsLibrary {
                    Text("Choose an adult profile to view downloads on this device.")
                } else if readyViewer != nil {
                    if readyViewerIsCurrent {
                        DownloadsView(onPlay: playDownload, readyOnly: true)
                    } else {
                        Text("Return to the queue to check downloads for this profile.")
                    }
                } else {
                    // Header entry into the download-queue manager (reorder / pause / concurrency). VALUE-based
                    // link (#25): routes through iOSLibraryView's navigationDestination(for: LibraryRoute.self),
                    // never a view-destination NavigationLink (silently disabled under the explicit typed path).
                    NavigationLink(value: iOSLibraryView.LibraryRoute.queue) {
                        HStack(spacing: Theme.Space.sm) {
                            Image(systemName: "arrow.up.arrow.down.circle.fill")
                                .font(.system(size: 22, weight: .semibold))
                                .foregroundStyle(Theme.Palette.accent)
                            VStack(alignment: .leading, spacing: 1) {
                                Text("Download Queue")
                                    .font(Theme.Typography.cardTitle)
                                    .foregroundStyle(Theme.Palette.textPrimary)
                                Text("Reorder, pause, and set how many run at once")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(Theme.Palette.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                        .padding(.horizontal, Theme.Space.md)
                        .padding(.vertical, Theme.Space.sm)
                        .frame(maxWidth: .infinity)
                        .vortxSettingsCard()
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    DownloadsView(onPlay: playDownload)
                }
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.lg)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        #if os(iOS)
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .macBackAffordance()   // macOS in-content Back + Esc / Cmd-[ (no toolbar back exists)
        .iOSPlayerCover($downloadPlayer, account: account, core: core)
        .onReceive(profiles.$activeID) { id in
            checkReadyViewer(id, kids: profiles.active?.isKids, needsPicker: profiles.needsPicker)
        }
        .onReceive(profiles.$profiles) { incoming in
            let viewer = incoming.first { $0.id == profiles.activeID }
            checkReadyViewer(viewer?.id, kids: viewer?.isKids, needsPicker: profiles.needsPicker)
        }
        .onReceive(profiles.$pickedThisLaunch.dropFirst()) { picked in
            // A manual picker also publishes false for a single-profile device.
            checkReadyViewer(profiles.activeID, kids: profiles.active?.isKids, needsPicker: !picked)
        }
        .onDisappear {
            downloadLaunchTask?.cancel()
            downloadLaunchTask = nil
            downloadLaunchRequest = nil
        }
    }

    // Consume the published value, even when a rapid A → B → A switch coalesces into a single render.
    @MainActor private func checkReadyViewer(_ id: UUID?, kids: Bool?, needsPicker: Bool) {
        guard let readyViewer, !readyViewer.accepts(profileID: id, kids: kids, needsPicker: needsPicker) else { return }
        readyRetired = true
        downloadLaunchTask?.cancel()
        downloadLaunchTask = nil
        downloadLaunchRequest = nil
    }

    @MainActor private func readyFileIsCurrent(_ item: AppleDownloadedPlayback) async -> Bool {
        guard readyViewer != nil else { return true }
        guard await DownloadStore.shared.isAvailableInReady(item.record) else { return false }
        return !Task.isCancelled && readyViewerIsCurrent && item.revalidated()?.url == item.url
    }

    @MainActor private func playDownload(_ record: DownloadRecord) {
        guard readyViewerIsCurrent,
              readyViewer == nil || DownloadStore.shared.record(id: record.id) == record else { return }
        downloadLaunchTask?.cancel()
        let request = UUID()
        downloadLaunchRequest = request
        let owner = PlaybackMutationTarget.capture(core: core)
        let activeProfileID = ProfileStore.shared.activeID
        let meta = record.playbackMeta
        downloadLaunchTask = Task { @MainActor in
            guard !Task.isCancelled, downloadLaunchRequest == request,
                  readyViewerIsCurrent, ProfileStore.shared.activeID == activeProfileID,
                  owner.stillOwnsCurrentContext(core: core) else { return }
            guard let candidate = DownloadStore.shared.playableDownload(id: record.id, expected: meta),
                  await readyFileIsCurrent(candidate),
                  let prepared = await candidate.prepareForPlayback(core: core),
                  await readyFileIsCurrent(prepared.copy),
                  !Task.isCancelled, downloadLaunchRequest == request,
                  readyViewerIsCurrent, ProfileStore.shared.activeID == activeProfileID,
                  owner.stillOwnsCurrentContext(core: core) else { return }
            downloadPlayer = iOSPlayerLaunch.downloaded(prepared.copy, resume: prepared.resume)
            downloadLaunchTask = nil
            downloadLaunchRequest = nil
        }
    }
}
#endif

/// A shell or merged field can stay mounted while two accounts use the same profile ID.
private struct SearchViewerObserver: ViewModifier {
    @EnvironmentObject private var profiles: ProfileStore
    @State private var viewer: SearchHistoryStore.Viewer?
    @State private var initialized = false
    let retire: () -> Void

    init(retire: @escaping () -> Void) { self.retire = retire }

    func body(content: Content) -> some View {
        content
            .onAppear { refresh() }
            .onValueChange(of: profiles.activeID) { _ in refresh() }
            .onValueChange(of: profiles.needsPicker) { _ in refresh() }
            .onReceive(CoreBridge.shared.homeProfilePublished) { _ in refresh() }
            .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)
                .merge(with: NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote))
                .receive(on: DispatchQueue.main)) { _ in refresh() }
    }

    private func refresh() {
        let next = SearchHistoryStore.currentViewer(includingKids: true)
        guard !initialized || viewer != next else { return }
        let previous = initialized
        viewer = next
        initialized = true
        if previous { retire() }
    }
}

/// One shared presentation subscriber for both Apple search surfaces. CoreBridge owns query/
/// owner fencing; only its accepted result publisher can rebuild the card projection.
@MainActor
final class AppleSearchPresentation: ObservableObject {
    @Published private(set) var results = AppleSearchResultProjection([])
    @Published private(set) var isLoading = false
    @Published private(set) var suggestionTitles: [String] = []
    private var subscriptions = Set<AnyCancellable>()
    private weak var core: CoreBridge?
    private var query = ""
    private var lastResultInput: [AppleSearchResultProjection.Input]?
    private var suggestionsRefreshScheduled = false
    private let projectResults: ([CoreMeta]) -> AppleSearchResultProjection

    init(projectResults: @escaping ([CoreMeta]) -> AppleSearchResultProjection = { AppleSearchResultProjection($0) }) {
        self.projectResults = projectResults
    }

    func bind(to core: CoreBridge) {
        guard self.core !== core else { return }
        subscriptions.removeAll()
        lastResultInput = nil
        self.core = core
        core.$searchResults.sink { [weak self] items in
            guard let self else { return }
            let input = AppleSearchResultProjection.inputKey(items)
            guard self.lastResultInput != input else { return }
            self.lastResultInput = input
            self.results = self.projectResults(items)
            self.scheduleSuggestionsRefresh()
        }.store(in: &subscriptions)
        core.$searchIsLoading.removeDuplicates().sink { [weak self] in self?.isLoading = $0 }
            .store(in: &subscriptions)
        core.$searchSuggestions.sink { [weak self] _ in self?.scheduleSuggestionsRefresh() }
            .store(in: &subscriptions)
        core.$continueWatching.sink { [weak self] _ in self?.scheduleSuggestionsRefresh() }
            .store(in: &subscriptions)
        core.$boardRows.sink { [weak self] _ in self?.scheduleSuggestionsRefresh() }
            .store(in: &subscriptions)
    }

    func setQuery(_ query: String) {
        self.query = query
        refreshSuggestions()
    }

    private func scheduleSuggestionsRefresh() {
        // @Published delivers before storage commits. Suggestions use the committed source
        // snapshot; accepted result cards above use the publication payload directly. Keep one
        // main-queue refresh for a burst of results/suggestions/history/board publications, and
        // read the current binding/query when that refresh runs so a surface switch in the same
        // run loop cannot refresh a stale owner.
        guard !suggestionsRefreshScheduled else { return }
        suggestionsRefreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.suggestionsRefreshScheduled = false
            self.refreshSuggestions()
        }
    }

    private func refreshSuggestions() {
        let titles = core?.searchSuggestionTitles(for: query) ?? []
        if titles != suggestionTitles { suggestionTitles = titles }
    }
}

private extension AppleSearchPresentation {
    // Station cards need the exact provider. Keep unbound IDs out of both generic
    // result grids at their shared publication edge, before converting any cards.
    static let shared = AppleSearchPresentation { items in
        AppleSearchResultProjection(items.filter { !LiveGuideChannel.isLinearType($0.type) })
    }
}

/// Search across every installed add-on, on the engine (debounced). Mirrors the tvOS `SearchView`:
/// results are grouped into Movies / Series / Other rail sections (#16) rather than one flat grid, a
/// "Play a link or magnet" entry sits at the top (the touch/Mac `OpenLinkView`), inline suggestions
/// reuse the engine's search inventory, and the empty / "No results" state is gated at ≥2 characters (the
/// engine's `CoreBridge.search` hard-gates at 2 chars, so a single-char query would otherwise read as
/// a misleading empty state).
struct iOSSearchView: View {
    /// True only when this is the visible tab; gates the macOS window-titlebar wordmark (#46).
    var isActive: Bool = true
    private let core: CoreBridge
    @StateObject private var searchPresentation = AppleSearchPresentation.shared
    @EnvironmentObject private var account: StremioAccount   // passed to the lifted paste-a-link player
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @EnvironmentObject private var profiles: ProfileStore   // per-profile recent searches (#90, ported from tvOS)
    @State private var query = ""
    @State private var submittedSuggestion: String?
    @State private var stationMatches: String?
    #if os(iOS)
    @FocusState private var searchFocused: Bool
    #elseif os(macOS)
    @FocusState private var macInlineSearchFocused: Bool
    #endif
    @State private var searchTask: Task<Void, Never>?
    @State private var searchDebouncePending = false
    @State private var path = NavigationPath()
    @State private var showOpenLink = false
    @State private var pastedPlayer: iOSPlayerLaunch?   // paste-a-link player, presented from here (not the sheet)
    @State private var pendingLaunch: iOSPlayerLaunch?  // staged while the link sheet dismisses, presented in onDismiss
    @State private var recentSearches = SearchHistoryStore()
    private var history: [String] { recentSearches.terms }
    @AppStorage(PlaybackSettings.Key.directLinksOnly) private var directLinksOnly = false

    init(isActive: Bool = true, core: CoreBridge = .shared) {
        self.isActive = isActive
        self.core = core
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                // LazyVStack: greedy on width so result rails / the link button can't push the column
                // past the viewport and clip both edges (systemic fix S1).
                LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                    Color.clear.frame(height: 0).scrollToTopAnchor()   // re-tap Search tab -> scroll here
                    quickActions

                    // The dedicated Search route always owns a visible field. The global Mac search
                    // popover remains a shortcut, not a substitute for the page's primary action.
                    // Keep both out of NSToolbar: native searchable reconciliation crashed this shell.

                    if isTyping && !suggestionTitles.isEmpty { touchSearchSuggestions }
                    if !history.isEmpty && !isTyping { historySection }

                    results
                }
                .padding(.vertical, Theme.Space.md)
            }
            // Re-tapping the active Search tab scrolls back to the top.
            .scrollToTopOnBump(TabScrollKeys.search)
            .liveTVProfileBinding()
            .navigationDestination(for: LiveStationChoice.self) { choice in
                LiveChannelPage(choice: choice, title: choice.channel.guideName)
            }
            .disablePosterTrailers(!isActive || !path.isEmpty || showOpenLink || pendingLaunch != nil || pastedPlayer != nil)
            #if os(iOS)
            // Own the field's position instead of letting searchable place it in an OS bottom
            // accessory, where it competes with our custom navigation on newer iOS versions.
            .safeAreaInset(edge: .top, spacing: 0) { touchSearchField }
            .scrollDismissesKeyboard(.interactively)
            #elseif os(macOS)
            .safeAreaInset(edge: .top, spacing: 0) { macInlineSearchField }
            #endif
            .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
            .stremioWordmarkTitle(String(localized: "Search"), isActive: isActive, showsPhoneParty: path.isEmpty)
            .navigationDestination(for: FeaturedHeroItem.self) { item in
                // Thread the hub card's already-resolved art so the detail hero never blanks while (or if)
                // Cinemeta meta is nil for a new/unreleased title.
                iOSDetailView(id: item.id, type: item.type, title: item.name,
                              seedBackdrop: item.backdrop, seedLogo: item.logo)
            }
            .navigationDestination(for: CinemaDetailTarget.self) { target in
                iOSDetailView(id: target.item.id, type: target.item.type, title: target.item.name,
                              seedBackdrop: target.item.backdrop, seedLogo: target.item.logo,
                              autoPlayOnAppear: target.autoPlay)
            }
            .navigationDestination(for: HubTarget.self) { target in
                iOSCategoryBrowse(target: target, path: $path)
            }
            .navigationDestination(for: PersonRoute.self) { person in
                PersonView(personID: person.id, name: person.name, profileURL: person.profileURL)
                    .macBackAffordance()
            }
            .onAppear {
                searchPresentation.bind(to: core)
                searchPresentation.setQuery(query)
                if !isTyping { core.loadSearchSuggestions() }
                refreshRecentSearches()
                if searchDebouncePending { scheduleSearch(query) }
            }
            .onValueChange(of: query) { value in
                searchPresentation.setQuery(value)
                let alreadySubmitted = submittedSuggestion == value
                submittedSuggestion = nil
                if alreadySubmitted { return }
                scheduleSearch(value)
            }
            #if os(iOS)
            .onValueChange(of: isActive) { active in if !active { searchFocused = false } }
            .onValueChange(of: path.count) { count in if count > 0 { searchFocused = false } }
            #elseif os(macOS)
            .onValueChange(of: isActive) { active in if !active { macInlineSearchFocused = false } }
            .onValueChange(of: path.count) { count in if count > 0 { macInlineSearchFocused = false } }
            #endif
            .onValueChange(of: profiles.activeID) { _ in refreshRecentSearches() }
            .onValueChange(of: profiles.needsPicker) { _ in refreshRecentSearches() }
            .onReceive(core.homeProfilePublished) { _ in refreshRecentSearches() }
            .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)
                .merge(with: NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote))
                .receive(on: DispatchQueue.main)) { _ in refreshRecentSearches() }
            .onDisappear { searchTask?.cancel() }
            .sheet(isPresented: $showOpenLink, onDismiss: {
                // Present the player only AFTER the link sheet has fully dismissed. On macOS a still-open
                // sheet draws over the window-root player; on iOS presenting mid-dismiss silently drops the
                // cover. Driving it from onDismiss (not a timed delay) is race-free across devices/OS.
                if let launch = pendingLaunch {
                    pendingLaunch = nil
                    pastedPlayer = launch
                }
            }) {
                iOSOpenLinkView { launch in
                    pendingLaunch = launch
                    showOpenLink = false   // triggers onDismiss above, which presents the player
                }
            }
            // Present the paste-a-link player HERE (the Search tab is not a sheet) so the macOS root player
            // fills the window cleanly. On iOS this is a fullScreenCover; on macOS it hoists to MacPlayerHost.
            .iOSPlayerCover($pastedPlayer, account: account, core: core)
        }
        // Re-tapping the active Search tab pops a pushed detail back to root (#22).
        .popToRootOnBump(TabScrollKeys.search, path: $path)
        #if os(macOS)
        // Consume a query submitted from the persistent top bar (a published value, not a notification,
        // so a submit that lazily mounts this screen still lands: onReceive gets the pending value on
        // subscribe). Runs the engine search exactly like a local submit, then clears the handoff.
        .onReceive(MacSearchBridge.shared.$pending) { pending in
            guard let q = SearchHistoryStore.currentQuery(pending), !q.isEmpty else { return }
            searchTask?.cancel()
            searchDebouncePending = false
            if query != q {
                // The state mutation below is followed by SwiftUI's onChange callback. Mark only
                // a real value change as already submitted so the callback skips its ordinary
                // debounce; a same-query handoff must not leave a stamp that consumes later input.
                submittedSuggestion = q
                query = q
            } else {
                submittedSuggestion = nil
            }
            submitTouchSearch(q)
            MacSearchBridge.shared.pending = nil
        }
        #endif
    }

    #if os(macOS)
    private var macInlineSearchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField("Movies or series", text: $query)
                .textFieldStyle(.plain)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($macInlineSearchFocused)
                .onSubmit { submitTouchSearch() }
                .accessibilityLabel("Search movies or series")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .frame(minHeight: 52)
        .vortxGlassField(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .frame(maxWidth: 900)
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        .frame(maxWidth: .infinity)
    }
    #endif

    #if os(iOS)
    private var touchSearchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField("Movies or series", text: $query)
                .textFieldStyle(.plain)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .focused($searchFocused)
                .onSubmit { submitTouchSearch() }
                .accessibilityLabel("Search movies or series")
            if !query.isEmpty {
                Button { query = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.leading, Theme.Space.md)
        .padding(.trailing, query.isEmpty ? Theme.Space.md : 4)
        .frame(minHeight: 52)
        .vortxGlassField(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.xs)
    }

    #endif

    private var touchSearchSuggestions: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.xs) {
                ForEach(suggestionTitles, id: \.self) { title in
                    Button {
                        submittedSuggestion = title == query ? nil : title
                        query = title
                        submitTouchSearch(title)
                    } label: {
                        Label(title.addonDisplayText, systemImage: "magnifyingglass").lineLimit(1)
                    }
                    .buttonStyle(ChipButtonStyle())
                    .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, Theme.Space.md)
        }
    }

    private func submitTouchSearch(_ submittedQuery: String? = nil) {
        let value = (submittedQuery ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        searchDebouncePending = false
        searchPresentation.setQuery(value)
        core.suggestSearch(value)
        core.search(value)
        #if os(iOS)
        searchFocused = false
        #elseif os(macOS)
        macInlineSearchFocused = false
        #endif
    }

    /// Playback actions live together at the top of Search. The compact phone width stacks them while
    /// iPad and Mac keep Debrid Cloud directly beside Play Link.
    private var quickActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.sm) { quickActionButtons }
            VStack(alignment: .leading, spacing: Theme.Space.sm) { quickActionButtons }
        }
        .padding(.horizontal, Theme.Space.md)
    }

    @ViewBuilder private var quickActionButtons: some View {
        Button { showOpenLink = true } label: {
            Label(directLinksOnly ? "Play a direct link" : "Play a link or magnet", systemImage: "link")
                .lineLimit(1)
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .fixedSize(horizontal: true, vertical: false)

        NavigationLink { DebridLibraryView() } label: {
            Label("Debrid Cloud", systemImage: "cloud")
                .lineLimit(1)
        }
        .buttonStyle(ChipButtonStyle(selected: false))
        .fixedSize(horizontal: true, vertical: false)
    }

    /// Local prefix matches appear immediately. Add-ons and People start at two characters.
    @ViewBuilder private var results: some View {
        let owner = recentSearches.viewer, term = query
        if hasSearchQuery && !searchDebouncePending {
            TitleSearchRefinementLink(query: term)
                .padding(.horizontal, Theme.Space.md)
            LiveStationShelf(source: .search(term), active: isActive, matched: { stationMatches = $0 ? term : nil }) {
                path.append($0)
            }
            .id(term)
        }
        if hasSearchQuery { CinemaSearchCollections(query: query) { path.append($0) } }
        if !isTyping || (!hasSearchQuery && searchPresentation.results.isEmpty) {
            ContentUnavailableViewCompat(title: "Search", systemImage: "magnifyingglass",
                message: isTyping ? "Keep typing to search your add-ons." : "Search across everything your add-ons cover.").frame(minHeight: 360)
        } else if searchPresentation.results.isEmpty && stationMatches != query {
            let unavailable = core.needsTitleSearchRetry(for: query) || core.searchPages(for: query).contains(where: \.retry)
            ContentUnavailableViewCompat(
                title: isWaitingForCurrentQuery ? "Searching…" : (unavailable ? "Search incomplete" : "No results"),
                systemImage: "magnifyingglass",
                message: isWaitingForCurrentQuery ? "" : (unavailable ? "Some catalogs could not load. Retry below." : "Nothing matched what you typed."))
                .frame(minHeight: 360)
        } else {
            // Search has no hero; cards tap straight through to detail and long-press offers the
            // catalog actions (#14).
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                ForEach(resultSections, id: \.title) { section in
                    PosterRail(title: section.title, items: section.items, onTap: { item in
                            recentSearches.add(term, for: owner)
                            path.append(FeaturedHeroItem.from(rail: item))
                        }, onWatch: { item in
                            recentSearches.add(term, for: owner)
                            watchFromQuickView(item)
                        }, menu: .catalog, showWatchedBadges: true)
                }
            }
        }
        if hasSearchQuery {
            CinemaPeopleResults(query: query) { person in
                recentSearches.add(term, for: owner)
                path.append(person)
            }
        }
        if hasSearchQuery && !searchDebouncePending { SearchCatalogActions(query: query) }
    }

    /// Group results into Movies / Series / Other, dropping empty sections, the tvOS `resultSections`.
    private var resultSections: [(title: String, items: [RailItem])] {
        searchPresentation.results.ordered(for: query).map { section in
            let title: String
            switch section.id {
            case .movies: title = String(localized: "Movies")
            case .series: title = String(localized: "Series")
            case .collections: title = String(localized: "Collections")
            case .other: title = String(localized: "Other")
            }
            return (title: title, items: section.items)
        }
    }

    private var suggestionTitles: [String] { searchPresentation.suggestionTitles }

    /// Recent searches for this viewer on this device shown when the field is empty, the touch/Mac twin of
    /// the tvOS SearchView history row (#90). Tap a chip to re-run it; Clear wipes the list.
    private var historySection: some View {
        let owner = recentSearches.viewer
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Recent Searches")
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, Theme.Space.md)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(history, id: \.self) { term in
                        Button {
                            if recentSearches.isCurrent(owner) { query = term }
                        } label: { Label(term, systemImage: "clock") }
                        .buttonStyle(ChipButtonStyle(selected: false))
                    }
                    Button {
                        recentSearches.clear(for: owner)
                    } label: { Label("Clear", systemImage: "trash") }
                        .buttonStyle(ChipButtonStyle(selected: false))
                }
                .padding(.horizontal, Theme.Space.md)
            }
        }
    }

    /// True while the user is typing a query, so the recent-searches row hides during an active search.
    private var isTyping: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func refreshRecentSearches() {
        guard recentSearches.refresh() else { return }
        searchTask?.cancel()
        searchDebouncePending = false
        submittedSuggestion = nil
        query = ""
        searchPresentation.setQuery("")
    }

    private func watchFromQuickView(_ item: RailItem) {
        path.append(CinemaDetailTarget(item: FeaturedHeroItem.from(rail: item), autoPlay: true))
    }

    private var hasSearchQuery: Bool {
        query.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
    }

    private var isWaitingForCurrentQuery: Bool {
        hasSearchQuery && (searchDebouncePending || searchPresentation.isLoading)
    }

    private func scheduleSearch(_ value: String) {
        searchTask?.cancel()
        let q = value.trimmingCharacters(in: .whitespaces)
        let current = core.prepareSearch(q)
        core.suggestSearch(q)
        searchDebouncePending = q.count >= 2
        guard !q.isEmpty else { searchDebouncePending = false; core.search(""); return }
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            guard current() else { searchDebouncePending = false; return }
            core.search(q)
            searchDebouncePending = false
        }
    }
}

/// Retains Discover's hero for the view identity without forwarding its output publications.
/// The hero leaf observes the model; catalog/filter work only follows its own inputs.
@MainActor
private final class DiscoverHeroOwner: ObservableObject {
    let model = FeaturedHeroModel()
}

/// Discover, driven by the stremio-core engine (CatalogWithFilters): type, catalog, and genre
/// chips carrying the engine's own request, dispatched back on tap, over a poster grid, under the
/// interactive featured hero (shown once a catalog has loaded).
struct iOSDiscoverView: View {
    /// True only when this is the visible tab; gates the macOS window-titlebar wordmark (#46).
    var isActive: Bool = true
    var onNavigationDepthChanged: ((Int) -> Void)? = nil
    @VisibleCore private var core   // not observed while the player covers it (EngineObservation.swift)
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks the tabs even with no Stremio account connected
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false   // also hide Live types from the Discover type filter (#117 per-tab key)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var heroOwner = DiscoverHeroOwner()
    private var hero: FeaturedHeroModel { heroOwner.model }
    @ObservedObject private var collectionsHub = CollectionsHubModel.shared
    private var showCollectionsHub: Bool { catalogPrefs.showCollectionsDiscover }
    /// Merge Discover + Search into one surface (Settings toggle, default OFF, reversible). When ON the root
    /// drops the Search tab and Discover shows an inline search field at the top; an active query (≥2 chars)
    /// swaps the catalog browse for grouped search results. OFF = Discover is unchanged and Search is its own tab.
    @AppStorage("vortx.mergeDiscoverSearch") private var mergeDiscoverSearch = false
    @State private var searchQuery = ""
    @FocusState private var controllerSearchFocused: Bool
    @State private var submittedSuggestion: String?
    @State private var stationMatches: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var searchDebouncePending = false
    @StateObject private var searchPresentation = AppleSearchPresentation.shared
    @State private var path = NavigationPath()
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    /// Presents the advanced filter panel (genre / year / age rating / duration / seasons / upcoming).
    @State private var showTogether = false
    @StateObject private var draws = DiscoverDrawSession()
    private var showFilters: Bool { draws.editor != nil }
    private var query: DiscoverQuery { draws.query }
    @State private var filteredFill = CoreDiscover.FilteredFill()
    /// The hero pool: the first few items of the currently selected catalog. Catalog metas carry their
    /// own `background` + preview fields, so the hero is rich immediately and enriches for logo/trailer.
    private var heroCandidates: [FeaturedHeroItem] {
        (core.discover?.items.prefix(5).map(FeaturedHeroItem.from(meta:))) ?? []
    }

    /// Discover's hero pool is bounded to the first five visible catalog items. Observe that exact ordered
    /// identity set so a real page/selection/order change updates the hero, while unrelated engine revisions
    /// (metadata, source, or progress events) do not reseed the pool.
    private var heroCandidateSignature: [String] {
        heroCandidates.map { "\($0.type):\($0.id)" }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                // LazyVStack (not VStack): a vertical ScrollView proposes the viewport width, but a
                // plain VStack sizes to its WIDEST child, and the nested horizontal chip ScrollViews
                // below let it adopt their (wider-than-screen) content width, pushing the whole column
                // off-axis so the hero + chips + grid render shifted-left and clipped on both edges
                // (the intermittent beta7 "weird viewport" on Discover/Library). LazyVStack is greedy
                // on the cross axis; it always takes the full viewport width, so it can't overflow.
                // Home already uses LazyVStack and never exhibited the shift.
                // S4: Discover stacks its rails at lg (32) so its vertical rhythm matches Home / Library /
                // Search; it was the lone surface at md (20), reading as a tighter, inconsistent column.
                LazyVStack(alignment: .leading, spacing: Theme.Space.lg) {
                    // In-flow hero: FIRST scrolling child so it leads UNCONDITIONALLY (the model tolerates
                    // an empty pool and re-seeds on addons/revision) and scrolls with the chips/grid. Not a
                    // pinned section header: pinning put it on top on macOS and ate every tap.
                    Color.clear.frame(height: 0).scrollToTopAnchor()   // re-tap Discover tab -> scroll here
                    // Merged mode: an inline search field sits above the Discover browse so the two surfaces
                    // share one tab (owner: less clutter on mobile). Fail-soft; the flag defaults OFF, so the
                    // field is absent and Discover is byte-for-byte unchanged unless the user opts in.
                    if mergeDiscoverSearch { mergedSearchField }
                    if mergeDiscoverSearch, hasSearchQuery {
                        mergedSearchResults
                    } else {
                    FeaturedHeroView(model: hero, onOpen: { path.append($0) }, fadesWhenIdle: true)
                        .trailerAutoplayCovered(!isActive || !path.isEmpty || showFilters || showTogether || draws.route != nil)
                    // Below the hero: once this marker scrolls away the back-to-top button appears (#8).
                    // This marker lives only in the browse branch, so `active: isActive` suffices here.
                    Color.clear.frame(height: 0).backToTopMarker(key: TabScrollKeys.discover, active: isActive)
                    if showCollectionsHub, CollectionsHubModel.isAvailable {
                        iOSCollectionsHub(model: collectionsHub)
                    }
                    if let discover = core.discover {
                        // The filter rows are their own vertically-stacked band: each chip row gets its
                        // own line with consistent spacing so a row's pills can never be drawn on top
                        // of the row above it (#7).
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            filterBar(discover)
                            chipScroll { ForEach(hideLiveTab ? discover.selectable.types.filter { !LiveTypes.contains($0.type) } : discover.selectable.types) { t in
                                Button(t.type.capitalized) { core.selectDiscover(t.request) }
                                    .buttonStyle(ChipButtonStyle(selected: t.selected)) } }
                            chipScroll { ForEach(discover.selectable.catalogs) { c in
                                Button(c.catalog) { core.selectDiscover(c.request) }
                                    .buttonStyle(ChipButtonStyle(selected: c.selected)) } }
                            if let genre = discover.selectable.extra.first(where: { $0.name.caseInsensitiveCompare("genre") == .orderedSame }),
                               !genre.options.isEmpty {
                                chipScroll { ForEach(genre.options) { o in
                                    Button(AddonTerms.localize(o.label)) { core.selectDiscover(o.request) }
                                        .buttonStyle(ChipButtonStyle(selected: o.selected)) } }
                            }
                        }
                        discoverResults(discover)
                    } else if account.isSignedIn || vortxSync.isSignedIn {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 100)
                    } else {
                        ContentUnavailableViewCompat(title: "Discover", systemImage: "safari",
                            message: "Sign in to browse your add-ons' catalogs.").frame(minHeight: 420)
                    }
                    }   // end !hasSearchQuery browse branch (merged mode)
                }
                .padding(.top, core.discover != nil ? 0 : Theme.Space.md)
                .padding(.bottom, Theme.Space.md)
                // Pin the column to the viewport width. The adaptive PosterGrid can report an over-wide
                // ideal that the LazyVStack adopts (LazyVStack is NOT inherently viewport-pinned as the
                // note above assumed), shifting the hero/chips/grid off the left edge, the Discover
                // clipping report. Home has only self-bounding horizontal rails, so it never needed this.
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollDismissesHeroRotation(model: hero)
            // Re-tapping the active Discover tab scrolls back to the top.
            .scrollToTopOnBump(TabScrollKeys.discover)
            .disablePosterTrailers(!isActive || !path.isEmpty || showFilters || showTogether || draws.route != nil)
            // Floating back-to-top button once you scroll past the fold (#8); bumps the same signal.
            // Suppressed while the inline-search results are up (that mode drops the browse marker), so the
            // button can't strand over search results.
            .backToTopButton(key: TabScrollKeys.discover,
                             active: isActive && !(mergeDiscoverSearch && hasSearchQuery))
            .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
            .stremioWordmarkTitle(String(localized: "Discover"), isActive: isActive, showsPhoneParty: path.isEmpty)
            .modifier(DiscoverDrawDestination(draws: draws))
            .liveTVProfileBinding()
            .navigationDestination(for: LiveStationChoice.self) { choice in
                LiveChannelPage(choice: choice, title: choice.channel.guideName)
            }
            .navigationDestination(for: FeaturedHeroItem.self) { item in
                // Thread the hub card's already-resolved art so the detail hero never blanks while (or if)
                // Cinemeta meta is nil for a new/unreleased title.
                iOSDetailView(id: item.id, type: item.type, title: item.name,
                              seedBackdrop: item.backdrop, seedLogo: item.logo)
            }
            .navigationDestination(for: CinemaDetailTarget.self) { target in
                iOSDetailView(id: target.item.id, type: target.item.type, title: target.item.name,
                              seedBackdrop: target.item.backdrop, seedLogo: target.item.logo,
                              autoPlayOnAppear: target.autoPlay)
            }
            .navigationDestination(for: HubTarget.self) { target in
                iOSCategoryBrowse(target: target, path: $path)
            }
            .navigationDestination(for: PersonRoute.self) { person in
                PersonView(personID: person.id, name: person.name, profileURL: person.profileURL)
                    .macBackAffordance()
            }
            .onAppear {
                searchPresentation.bind(to: core)
                searchPresentation.setQuery(searchQuery)
                if mergeDiscoverSearch && searchDebouncePending { scheduleMergedSearch(searchQuery) }
                if core.discover == nil { core.loadDiscover() }
            }
            // Advanced filter panel. Presented as a sheet (never a `.toolbar` item, which realizes on the
            // single shared macOS window toolbar and crashes in _insertNewItemWithItemIdentifier, the same
            // NSToolbar-insert crash class the wordmark/search items are gated for).
            .sheet(item: $draws.editor) { draft in
                if let discover = core.discover {
                    DiscoverFilterEditor(draft: draft, draws: draws) { filters in
                        iOSDiscoverFilterPanel(f: filters, genreOptions: genreOptions(discover), showSeasons: isSeriesContext(discover))
                    }
                }
            }
        }
        // Re-tapping the active Discover tab pops a pushed detail/category browse back to root (#22).
        .popToRootOnBump(TabScrollKeys.discover, path: $path)
        .controllerMenuShortcut(when: isActive && path.isEmpty
            && !showFilters && !showTogether && draws.route == nil && !controllerSearchFocused && searchQuery.isEmpty)
        .onValueChange(of: path.count) { onNavigationDepthChanged?($0) }
        .onValueChange(of: draws.route?.id) { _ in onNavigationDepthChanged?(draws.route == nil ? path.count : 1) }
        .onAppear { onNavigationDepthChanged?(path.count) }
        // Keep the filtered grid full: when a page settles or the filter set changes, pull the next page
        // while too few cards match and more pages exist (loadDiscoverNextPage self-guards duplicate loads).
        .onValueChange(of: core.discover?.pageGeneration) { generation in
            guard generation != nil else { return }
            if core.discover?.catalog.count == 1 { filteredFill = .init() }
            autoFillFilteredGrid()
        }
        .onValueChange(of: query) { _ in
            filteredFill = .init()
            autoFillFilteredGrid()
        }
        // Quiet the ambient hero while this tab is hidden (mounted but opacity 0, so onDisappear never
        // fires); re-arm on return. Reseeds below are gated the same way so re-emits can't re-arm it.
        .onValueChange(of: isActive) { active in
            if active { hero.seed(heroCandidates, reduceMotion: reduceMotion) } else { hero.stop() }
        }
        .onAppear {
            hero.seed(heroCandidates, reduceMotion: reduceMotion)
            if showCollectionsHub { collectionsHub.load() }
        }
        .onValueChange(of: showCollectionsHub) { show in if show { collectionsHub.load() } }   // no clear() on toggle-off: the render is already gated on showCollectionsHub, and clear() blanked the shared hub for the OTHER surface (Home vs Discover)
        // The visible catalog's bounded candidate signature changes whenever a different type/catalog/
        // genre/page selection changes its first five items. Unrelated core revisions stay off this path.
        .onValueChange(of: heroCandidateSignature) { _ in
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        }
        // A replacement provider registry may have the same count. Read it after publication.
        .onReceive(core.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if isActive { hero.seed(heroCandidates, reduceMotion: reduceMotion) }
        }
        #if os(macOS)
        // Merged Discover+Search mode: the Search tab is dropped, so the persistent top bar's submit
        // routes here. Consume the pending query into the inline merged search (same engine contract).
        .onReceive(MacSearchBridge.shared.$pending) { pending in
            guard mergeDiscoverSearch, let q = SearchHistoryStore.currentQuery(pending), !q.isEmpty else { return }
            searchTask?.cancel()
            searchDebouncePending = false
            if searchQuery != q {
                // The state mutation below is followed by SwiftUI's onChange callback. Mark only
                // a real value change as already submitted so the callback skips its ordinary
                // debounce; a same-query handoff must not leave a stamp that consumes later input.
                submittedSuggestion = q
                searchQuery = q
            } else {
                submittedSuggestion = nil
            }
            submitMergedSearch(q)
            MacSearchBridge.shared.pending = nil
        }
        #endif
        .modifier(SearchViewerObserver {
            searchTask?.cancel()
            searchDebouncePending = false
            submittedSuggestion = nil
            searchQuery = ""
            if mergeDiscoverSearch { searchPresentation.setQuery("") }
        })
        // Merged search: debounce the query into the engine (same contract as iOSSearchView), and clear the
        // field/results when the user turns the merge off so Discover returns to the plain catalog browse.
        .onValueChange(of: searchQuery) { value in
            searchPresentation.setQuery(value)
            let alreadySubmitted = submittedSuggestion == value
            submittedSuggestion = nil
            if mergeDiscoverSearch, !alreadySubmitted { scheduleMergedSearch(value) }
        }
        .onValueChange(of: mergeDiscoverSearch) { on in
            if !on {
                searchTask?.cancel()
                searchDebouncePending = false
                searchQuery = ""
                core.search("")
            }
        }
        .onDisappear { hero.stop(); searchTask?.cancel() }
    }

    // MARK: Merged Discover + Search (opt-in)

    /// Match the dedicated tab, including local titles from the first letter.
    private var hasSearchQuery: Bool {
        !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Inline search field shown at the top of Discover in merged mode. Mirrors the macOS search field in
    /// iOSSearchView: a magnifier glyph + plain TextField on a surface capsule, submit + clear.
    private var mergedSearchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField(text: $searchQuery) {
                Text("Search movies or series").foregroundStyle(Theme.Palette.textTertiary)
            }
            .focused($controllerSearchFocused)
            .textFieldStyle(.plain)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .onSubmit { submitMergedSearch() }
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .font(.system(size: 16, weight: .semibold))
                        .padding(8).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
        // glass-Browse: the merged Discover search field is bespoke chrome (not routed through a shared
        // row/chip style), so it flips straight to the glass field preset instead of the flat surface1 fill.
        .vortxGlassField(in: Capsule())
        .padding(.horizontal, Theme.Space.md)
    }

    /// Grouped Movies / Series / Other rails for the merged-mode query, reusing the same engine results +
    /// rail layout as iOSSearchView so behavior is identical whether search lives in its own tab or here.
    @ViewBuilder private var mergedSearchResults: some View {
        let term = searchQuery
        let remote = term.trimmingCharacters(in: .whitespacesAndNewlines).count >= 2
        if remote && !searchDebouncePending {
            TitleSearchRefinementLink(query: term)
                .padding(.horizontal, Theme.Space.md)
            LiveStationShelf(source: .search(term), active: isActive, matched: { stationMatches = $0 ? term : nil }) {
                path.append($0)
            }
            .id(term)
        }
        if remote { CinemaSearchCollections(query: searchQuery) { path.append($0) } }
        if !remote && searchPresentation.results.isEmpty {
            ContentUnavailableViewCompat(title: "Search", systemImage: "magnifyingglass",
                message: "Keep typing to search your add-ons.").frame(minHeight: 360)
        } else if searchPresentation.results.isEmpty && stationMatches != term {
            let waiting = searchDebouncePending || searchPresentation.isLoading
            let unavailable = core.needsTitleSearchRetry(for: searchQuery) || core.searchPages(for: searchQuery).contains(where: \.retry)
            ContentUnavailableViewCompat(
                title: waiting ? "Searching…" : (unavailable ? "Search incomplete" : "No results"),
                systemImage: "magnifyingglass",
                message: waiting ? "" : (unavailable ? "Some catalogs could not load. Retry below." : "Nothing matched what you typed."))
                .frame(minHeight: 360)
        } else {
            let sections = searchPresentation.results.ordered(for: term).map { section -> (String, [RailItem]) in
                let title: String
                switch section.id {
                case .movies: title = String(localized: "Movies")
                case .series: title = String(localized: "Series")
                case .collections: title = String(localized: "Collections")
                case .other: title = String(localized: "Other")
                }
                return (title, section.items)
            }
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                ForEach(sections, id: \.0) { section in
                    PosterRail(title: section.0,
                               items: section.1,
                               onTap: { path.append(FeaturedHeroItem.from(rail: $0)) },
                               onWatch: watchFromQuickView,
                               menu: .catalog, showWatchedBadges: true)
                }
            }
        }
        if remote && !searchDebouncePending { SearchCatalogActions(query: searchQuery) }
    }

    /// Submit the merged query immediately, matching iOSSearchView.submitTouchSearch.
    private func submitMergedSearch(_ submittedQuery: String? = nil) {
        let value = (submittedQuery ?? searchQuery).trimmingCharacters(in: .whitespacesAndNewlines)
        searchTask?.cancel()
        searchDebouncePending = false
        searchPresentation.setQuery(value)
        core.suggestSearch(value)
        core.search(value)
    }

    /// Debounce the merged query into the engine (350ms), matching iOSSearchView.scheduleSearch.
    private func scheduleMergedSearch(_ value: String) {
        searchTask?.cancel()
        let q = value.trimmingCharacters(in: .whitespaces)
        let current = core.prepareSearch(q)
        core.suggestSearch(q)
        searchDebouncePending = q.count >= 2
        guard !q.isEmpty else { searchDebouncePending = false; core.search(""); return }
        searchTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            guard current() else { searchDebouncePending = false; return }
            core.search(q)
            searchDebouncePending = false
        }
    }

    /// Tapping a card opens its detail (decoupled hero, #53); it only quiets the billboard rotation.
    private func handleTap(_ item: RailItem) {
        hero.noteInteraction()
        path.append(FeaturedHeroItem.from(rail: item))
    }

    private func watchFromQuickView(_ item: RailItem) {
        hero.noteInteraction()
        path.append(CinemaDetailTarget(item: FeaturedHeroItem.from(rail: item), autoPlay: true))
    }

    private func chipScroll<C: View>(@ViewBuilder _ content: () -> C) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) { content() }
                .padding(.horizontal, Theme.Space.md).padding(.vertical, Theme.Space.xs)
        }
    }

    // MARK: Advanced filters (shared DiscoverFilters model)

    /// The Filters entry: an active-count badge, plus a one-tap Clear when a filter is on. Sits above the
    /// engine type/catalog/genre chip rows so it reads as the "advanced" layer over the catalog's own extras.
    private func filterBar(_ discover: CoreDiscover) -> some View {
        let filters = query
        return chipScroll {
            Button { draws.edit() } label: {
                Label(filters.isActive ? "Filters (\(filters.activeCount))" : "Filters",
                      systemImage: "line.3.horizontal.decrease.circle")
            }
            .buttonStyle(ChipButtonStyle(selected: filters.isActive))
            PickTogetherButton(presented: $showTogether, draws: draws, isActive: isActive && path.isEmpty && !showFilters && draws.route == nil && !hasSearchQuery) { item in
                guard isActive, path.isEmpty else { return }
                hero.noteInteraction()
                path.append(FeaturedHeroItem.from(meta: item))
            }
            DiscoverPickButton(draws: draws, page: discover.pageGeneration, query: filters,
                               isActive: isActive && path.isEmpty && !showFilters && !showTogether && !hasSearchQuery)
            DiscoverReviewButton(draws: draws, page: discover.pageGeneration, query: filters,
                                 isActive: isActive && path.isEmpty && !showFilters && !showTogether && !hasSearchQuery && draws.route == nil)
        }
    }

    /// The visible catalog cards: `discover.items` narrowed by the active filters (shared
    /// `DiscoverFilters.matches`), then de-duped by id (paginated catalogs repeat titles across pages, and a
    /// grid `ForEach` keyed by id would warn and drop later cells). Identical to the old path when no filter
    /// is active, so the unfiltered browse is byte-for-byte unchanged.
    private func shownMetas(_ discover: CoreDiscover) -> [CoreMeta] {
        dedupedMetasById(draws.matching(discover))
    }

    /// The results band: a "N shown / Clear" summary while a filter is on, a clear empty state when a filter
    /// matches none of the loaded items, otherwise the poster grid. Mirrors the tvOS Discover results.
    @ViewBuilder private func discoverResults(_ discover: CoreDiscover) -> some View {
        let filters = query
        let shown = shownMetas(discover)
        if filters.isActive {
            let viewer = SearchHistoryStore.currentViewer(includingKids: true)
            HStack(spacing: Theme.Space.sm) {
                Text("\(shown.count) shown").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Button { draws.clear(for: viewer) } label: { Text("Clear filters") }
                    .buttonStyle(ChipButtonStyle(selected: false))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Theme.Space.md)
            .task(id: draws.expiration) { await draws.refreshAtBoundary() }
        }
        if filters.isActive, shown.isEmpty, !discover.items.isEmpty {
            ContentUnavailableViewCompat(title: "No matches", systemImage: "line.3.horizontal.decrease.circle",
                message: "No results match your filters.").frame(minHeight: 360)
        } else {
            PosterGrid(items: shown.map {
                RailItem(id: $0.id, type: $0.type, name: $0.name, poster: $0.poster, progress: 0,
                         background: $0.background, description: $0.description,
                         releaseInfo: $0.releaseInfo, imdbRating: $0.imdbRating, genres: $0.genres)
            }, onTap: handleTap, onWatch: watchFromQuickView, showWatchedBadges: true,
               onReachEnd: {
                   if query.permitsAutomaticPaging { core.loadDiscoverNextPage(for: discover) }
               })
        }
        if discover.hasFailedPage, !discover.isLoadingPage {
            Button("Retry") { core.retryDiscover(discover) }
                .buttonStyle(ChipButtonStyle(selected: false))
        } else if filters.isActive, core.discoverHasNextPage {
            Button("Load more") {
                filteredFill = .init()
                core.loadDiscoverNextPage(for: discover)
            }
            .buttonStyle(ChipButtonStyle(selected: false))
        }
    }

    /// Load another Discover page when an active filter has left the visible grid thin and the catalog still
    /// has pages. No-op with no filters, at the catalog end, or while a page is already loading.
    private func autoFillFilteredGrid() {
        let filters = query
        guard filters.isActive, filters.permitsAutomaticPaging, let discover = core.discover, core.discoverHasNextPage else { return }
        let shownCount = draws.matching(discover).count
        if filteredFill.claim(visibleCount: shownCount) { core.loadDiscoverNextPage(for: discover) }
    }

    /// The genre labels offered by the filter panel: the engine's declared genre extra first, then genres
    /// present in the loaded items, then a curated anime supplement when the catalog is anime. Deduped
    /// case-insensitively, first-seen order. Mirrors the tvOS `genreOptions`.
    private func genreOptions(_ discover: CoreDiscover) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ g: String) {
            let trimmed = g.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return }
            out.append(trimmed)
        }
        if let extra = discover.selectable.extra.first(where: { $0.name.caseInsensitiveCompare("genre") == .orderedSame }) {
            for opt in extra.options { if let v = opt.value { add(AddonTerms.localize(v)) } }
        }
        for item in discover.items { for g in (item.genres ?? []) { add(g) } }
        if isAnimeContext(discover) { for g in DiscoverFilterOptions.animeGenres { add(g) } }
        return out
    }

    /// Whether the current catalog is anime (explicit type, an anime id scheme, or an "Anime" genre tag);
    /// drives the anime-genre supplement. Mirrors the tvOS `isAnimeContext`.
    private func isAnimeContext(_ discover: CoreDiscover) -> Bool {
        if discover.selectable.types.first(where: { $0.selected })?.type.caseInsensitiveCompare("anime") == .orderedSame { return true }
        let animeSchemes = ["kitsu:", "anilist:", "mal:", "anidb:"]
        if discover.items.prefix(16).contains(where: { m in animeSchemes.contains { m.id.lowercased().hasPrefix($0) } }) { return true }
        return discover.items.prefix(24).contains { ($0.genres ?? []).contains { $0.caseInsensitiveCompare("anime") == .orderedSame } }
    }

    /// Whether to show the season-count section (series / anime catalogs).
    private func isSeriesContext(_ discover: CoreDiscover) -> Bool {
        guard let t = discover.selectable.types.first(where: { $0.selected })?.type.lowercased() else { return false }
        return t == "series" || t == "anime"
    }
}

// MARK: - Discover filter panel (iOS / macOS)

/// Classic chips participate in the same cancellable draft as terms and metadata.
struct iOSDiscoverFilterPanel: View {
    @Binding var f: DiscoverFilters
    let genreOptions: [String]
    let showSeasons: Bool

    private func update(_ change: (inout DiscoverFilters) -> Void) {
        var next = f
        change(&next)
        f = next
    }

    var body: some View {
        if !genreOptions.isEmpty { genreSection }
        yearSection
        ageSection
        durationSection
        if showSeasons { seasonSection }
    }

    private var genreSection: some View {
        section("Genres", caption: "Tap to include, tap again to exclude.") {
            ForEach(genreOptions, id: \.self) { g in
                let state = f.genreState(g)
                Button { update { $0.cycleGenre(g) } } label: {
                    HStack(spacing: 6) {
                        Text(g).lineLimit(1)
                        if state == .include { Image(systemName: "plus") }
                        else if state == .exclude { Image(systemName: "minus") }
                    }
                }
                .buttonStyle(ChipButtonStyle(
                    selected: state != .off,
                    accent: state == .exclude ? Theme.Palette.danger : Theme.Palette.accent,
                    accentText: state == .exclude ? Theme.Palette.danger : Theme.Palette.accent))
            }
        }
    }

    private var yearSection: some View {
        section("Release years", caption: "Pick a decade, or two to span a range. Upcoming requires a known future release date.") {
            ForEach(DiscoverFilterOptions.decades) { d in
                Button { toggleDecade(d) } label: { Text(d.label) }
                    .buttonStyle(ChipButtonStyle(selected: selectedDecades.contains(d.id)))
            }
            Button { update { $0.upcomingOnly.toggle() } } label: {
                Label("Upcoming only", systemImage: "clock")
            }
            .buttonStyle(ChipButtonStyle(selected: f.upcomingOnly))
        }
    }

    private var ageSection: some View {
        section("Age rating", caption: nil) {
            ForEach(DiscoverFilterOptions.ageRatings, id: \.self) { r in
                Button {
                    update { if $0.ageRatings.contains(r) { $0.ageRatings.remove(r) } else { $0.ageRatings.insert(r) } }
                } label: { Text(r) }
                    .buttonStyle(ChipButtonStyle(selected: f.ageRatings.contains(r)))
            }
        }
    }

    private var durationSection: some View {
        section("Duration", caption: nil) {
            ForEach(DiscoverFilterOptions.durationBuckets) { b in
                Button { toggleDuration(b) } label: { Text(b.label) }
                    .buttonStyle(ChipButtonStyle(selected: f.minMinutes == b.min && f.maxMinutes == b.max && (b.min != nil || b.max != nil)))
            }
        }
    }

    private var seasonSection: some View {
        section("Seasons", caption: nil) {
            ForEach(DiscoverFilterOptions.seasonBuckets) { b in
                Button { toggleSeasons(b) } label: { Text(b.label) }
                    .buttonStyle(ChipButtonStyle(selected: f.minSeasons == b.min && f.maxSeasons == b.max && (b.min != nil || b.max != nil)))
            }
        }
    }

    /// A titled block: an eyebrow label + optional caption over a horizontal chip scroller (the established
    /// Discover chip idiom, so the panel matches the type / catalog / genre rows behind it).
    @ViewBuilder private func section<Content: View>(_ title: String, caption: String?, @ViewBuilder _ chips: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(LocalizedStringKey(title)).eyebrowStyle()
            if let caption {
                Text(LocalizedStringKey(caption)).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) { chips() }
                    .padding(.vertical, Theme.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: decade + bucket selection

    /// Decades fully inside the current [minYear, maxYear] window read as selected, so two far-apart picks
    /// light up the whole span between them (a range).
    private var selectedDecades: Set<Int> {
        guard let lo = f.minYear, let hi = f.maxYear else { return [] }
        return Set(DiscoverFilterOptions.decades.filter { $0.start >= lo && $0.end <= hi }.map(\.id))
    }
    private func toggleDecade(_ d: DiscoverFilterOptions.Decade) {
        var sel = selectedDecades
        if sel.contains(d.id) { sel.remove(d.id) } else { sel.insert(d.id) }
        let chosen = DiscoverFilterOptions.decades.filter { sel.contains($0.id) }
        update {
            $0.minYear = chosen.map(\.start).min()
            $0.maxYear = chosen.map(\.end).max()
        }
    }
    private func toggleDuration(_ b: DiscoverFilterOptions.Bucket) {
        let on = f.minMinutes == b.min && f.maxMinutes == b.max
        update { $0.minMinutes = on ? nil : b.min; $0.maxMinutes = on ? nil : b.max }
    }
    private func toggleSeasons(_ b: DiscoverFilterOptions.Bucket) {
        let on = f.minSeasons == b.min && f.maxSeasons == b.max
        update { $0.minSeasons = on ? nil : b.min; $0.maxSeasons = on ? nil : b.max }
    }
}

/// One catalog row's tappable poster. Beyond the poster + progress the card needs, it carries the
/// catalog preview fields (`background`, `description`, `releaseInfo`, `imdbRating`, `genres`) so the
/// detail route opened on tap arrives with rich seed data; they're present on `CoreMeta` but were
/// previously dropped at the `.map`. Continue Watching / Library entries lack a `background`, so the
/// hero derives 16:9 art from metahub-by-IMDB-id (see `FeaturedHeroItem.from`).
/// Keep the first occurrence of each meta id, dropping later duplicates. Paginated catalogs can repeat a
/// title across pages, and a grid `ForEach` keyed by id would otherwise warn and silently drop the later
/// cells (the search path already de-dups the same way).
private func dedupedMetasById(_ metas: [CoreMeta]) -> [CoreMeta] {
    var seen = Set<[String]>()
    return metas.filter { seen.insert($0.catalogIdentity).inserted }
}

struct RailItem: Identifiable {
    var catalogIdentity: [String] { [type, id] }
    let id: String
    let type: String
    let name: String
    let poster: String?
    let progress: Double
    var background: String? = nil
    var description: String? = nil
    var releaseInfo: String? = nil
    var imdbRating: String? = nil
    var genres: [String]? = nil
    /// The Continue-Watching entry's in-progress video id (`state.video_id`), carried so a
    /// direct resume can confirm the remembered link still matches the episode the engine
    /// is parked on (mirrors the tvOS `directResume` series guard). Nil for catalog/library cards.
    var cwVideoId: String? = nil
    /// The Continue-Watching entry is a series whose latest episode is finished (`CoreCWItem.isUpNext`): a tap
    /// requests the next verified episode instead of resuming the remembered link.
    var cwUpNext: Bool = false
    /// A small secondary caption shown UNDER the card title (e.g. "S2E5 · Jun 30" on the Upcoming
    /// Episodes rail). Nil on every other rail, so their cards are byte-for-byte unchanged.
    var caption: String? = nil
    /// The saved resume position in seconds, so a Continue Watching card can show the "1:03" resume
    /// timecode badge. Nil on every non-CW rail, so their cards are byte-for-byte unchanged.
    var resumeSeconds: Double? = nil
    /// Private history and media server rows stay excluded when a preview leaves its rail.
    var permitsFocusLookup = true

    var dimHomeArtwork = false
    var recentFocusID: String? = nil
    var cwState: CoreLibState? = nil

    var resumeCard: AppleCWCard {
        AppleCWCard(id: id, type: type, videoID: cwVideoId, seconds: resumeSeconds, upNext: cwUpNext)
    }

    var offlineDownloadTarget: DownloadedContinueWatchingTarget? {
        DownloadedContinueWatchingTarget(libraryID: id, type: type, cardVideoID: cwVideoId,
                                         resumeSeconds: resumeSeconds, progress: progress, isUpNext: cwUpNext)
    }
}

/// Reuses only metadata the current UI has already received. History membership, artwork identity, and
/// resume offsets remain owned by the history entry; catalog facts never create a metadata/network join.
private func cinemaHistoryRailItem(_ item: CoreCWItem, catalog: [CoreMeta], residentMeta: CoreMetaItem?,
                                   includesResume: Bool = true) -> RailItem {
    let preview = catalog.first { $0.id == item.id && $0.type == item.type }
    let meta = residentMeta.flatMap { $0.id == item.id && $0.type == item.type ? $0 : nil }
    let measuredMinutes = item.state.duration.isFinite && item.state.duration >= 60_000 && item.state.duration <= 86_400_000
        ? Int((item.state.duration / 60_000).rounded()) : nil
    let runtime = measuredMinutes.map { minutes in
        minutes >= 60 ? "\(minutes / 60)h \(minutes % 60)m" : "\(minutes)m"
    } ?? meta?.runtime
    var facts: [String] = []
    for value in [runtime, preview?.releaseInfo ?? meta?.releaseInfo] {
        if let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty,
           !facts.contains(value) { facts.append(value) }
    }
    let video = item.state.videoId.flatMap { id in meta?.videos?.first { $0.id == id } }
    let coordinate = video.flatMap { video -> String? in
        guard let episode = video.episode else { return nil }
        if let season = video.season { return "S\(season) · E\(episode)" }
        return "E\(episode)"
    }
    return RailItem(id: item.id, type: item.type, name: item.name, poster: item.poster, progress: item.progress,
                    background: preview?.background ?? meta?.background,
                    description: preview?.description ?? meta?.description,
                    releaseInfo: facts.isEmpty ? nil : facts.joined(separator: " · "),
                    imdbRating: preview?.imdbRating ?? meta?.imdbRating,
                    genres: item.genres ?? preview?.genres ?? meta?.genres,
                    cwVideoId: includesResume ? item.state.videoId : nil,
                    cwUpNext: includesResume && item.isUpNext,
                    caption: includesResume ? coordinate : nil,
                    resumeSeconds: includesResume ? item.resumeSeconds : nil,
                    cwState: includesResume ? item.state : nil)
}

// MARK: - Poster context menu (#14, ported from tvOS PosterCard.menuItems)

/// Which long-press (context) menu a `PosterCardiOS` shows, mirroring the tvOS `PosterMenu`.
/// `.continueWatching` offers a dismiss; `.catalog` offers add-to-library plus mark watched /
/// unwatched; `.library` swaps add for remove-from-library; `.none` omits all engine actions. The
/// actions fire straight at the engine (`CoreBridge.shared`); Continue Watching and the catalogs
/// both refresh on their own when the engine re-emits the affected fields.
enum iOSPosterMenu { case none, continueWatching, catalog, library }

// MARK: - Direct resume + paste-a-link playback (#11 / #16, the iOS player launch path)

/// A resolved stream ready to hand to `PlayerScreen`, the value the iOS browse screens pass into
/// `iOSPlayerCover`. Mirrors `iOSDetailView.PlayerLaunch` so the launch path is identical: the same
/// native `PlayerScreen` over the same `platformFullScreenCover`, with progress saved through the
/// account just like the detail page. Used by Continue-Watching direct resume and the paste-a-link
/// flow (both reach playback WITHOUT routing through the detail page / re-resolving sources).
struct iOSPlayerLaunch: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
    var headers: [String: String]? = nil
    var shareCaptions: NetworkShareCaptions? = nil
    var resume: Double = 0
    /// nil for a paste-a-link play (no library item to record progress against).
    var meta: PlaybackMeta? = nil
    /// Quality signature + torrent flag of the launching stream, re-recorded into LastStreamStore on
    /// playback start so a CW resume refreshes its memory. Carried from the remembered entry on a CW
    /// direct-resume; nil for paste-a-link (which has no `meta`, so nothing is recorded anyway).
    var qualityText: String? = nil
    /// The launching stream's release group (behaviorHints.bingeGroup), carried from the remembered CW
    /// entry so a resume's prev/next keeps the same release across episodes (binge continuity).
    var bingeGroup: String? = nil
    var isTorrent: Bool = false
    /// When a natively-resolved debrid link launched this, its provenance so the play-record can store enough
    /// to reresolve a fresh link on a later CW resume. Carried on a CW debrid-reresolve; nil for torrent/direct.
    var debridRef: DebridPlaybackRef? = nil
    var sourceStream: CoreStream? = nil
    var sourceAddon: String? = nil
    var sourceInstallation: String? = nil
    /// Exact series engine identity confirmed by the launch path. nil keeps engine writes closed.
    var enginePlayerVideoId: String? = nil
    /// True when this launch is the user's exact chosen source (a CW-card-tap that reresolved the SAME debrid
    /// file), so PlayerScreen HONORS it on a start-timeout (retries in place) instead of silently hopping to a
    /// different, lower-quality source. False for a stale-url replay / paste-a-link (which may hop normally).
    var wasExplicitPick: Bool = false
    /// True when this launch is a Continue-Watching RESUME (directResume). Plays the exact stored source first
    /// but hops to a fresh source on a HARD load failure (a stale debrid link) instead of dead-ending.
    var wasResume: Bool = false
    var preparedUpNext: Bool = false
    var preparedChoice: SeriesSourceSticky.Snapshot? = nil
    var preparedUnproven: Bool = false
    /// Series only: all-series episodes ordered across every season + a resolver, so a Continue-Watching resume gets the
    /// same in-player Next / Prev / episode-list as the detail page. Empty/nil for movies + paste-a-link.
    var episodes: [PlayerEpisodeRef] = []
    var loadEpisode: ((String) async -> PlayerEpisodeStream?)? = nil
    /// Resolver for an exact CoreVideo admitted by PlayerScreen's request-owned authoritative refresh. This
    /// remains available even when the launch inventory was empty, so a newly surfaced successor can play.
    var loadEpisodeWithMetadata: ((CoreVideo) async -> PlayerEpisodeStream?)? = nil
    /// The same bounded E+1 preparation contract used by the detail player. nil remains correct for movies,
    /// downloads, and pasted links; a CW series launch supplies a per-launch owner below.
    var warmNextEpisode: ((NextEpisodePreparationRequest) async -> PlayerEpisodeStream?)? = nil
    /// Same-source re-warm of the retained next-episode value, owned by the same per-launch preparer.
    var rewarmNextEpisode: ((PlayerEpisodeStream, NextEpisodePreparationRequest) async -> PreparedEpisodeRewarm)? = nil
    /// Releases the per-launch preparation owner when this player is dismissed. Nil for non-series launches.
    var cancelNextEpisodePreparation: (() -> Void)? = nil
    /// A Continue-Watching launch carries the identity needed for one owned,
    /// deferred source contribution after the player exits.
    var resumeHoardContentID: String? = nil
    var resumeHoardStreamID: String? = nil
    /// yt-direct adaptive pair (pasted YouTube links): the separate AUDIO stream mpv mounts alongside the
    /// video-only `url` (`--audio-file` sidecar). Forces the libmpv engine in PlayerScreen.
    var audioSidecarURL: URL? = nil
    var downloadedPlayback: AppleDownloadedPlayback? = nil

    static func downloaded(_ playback: AppleDownloadedPlayback, resume: Double) -> Self {
        .init(url: playback.url, title: playback.record.displayTitle,
              resume: resume.isFinite ? max(0, resume) : 0, meta: playback.record.playbackMeta,
              qualityText: playback.record.qualityText, isTorrent: false, wasExplicitPick: true,
              downloadedPlayback: playback)
    }
}

extension View {
    /// Present `PlayerScreen` for an `iOSPlayerLaunch` over the browse screen (the same wiring
    /// `iOSDetailView` uses). The account progress write happens inside PlayerScreen
    /// (saveAccountProgress, keyed on the CURRENT episode), not here; `account` stays in the
    /// signature for call-site symmetry with the detail covers and any future account-side wiring.
    @ViewBuilder func iOSPlayerCover(_ launch: Binding<iOSPlayerLaunch?>,
                                     account: StremioAccount, core: CoreBridge) -> some View {
        episodePlayerCover(item: launch) { item in
            PlayerScreen(
                url: item.url, title: item.title, headers: item.headers, shareCaptions: item.shareCaptions, resumeSeconds: item.resume,
                recordMeta: item.meta, recordQualityText: item.qualityText,
                recordBingeGroup: item.bingeGroup, recordIsTorrent: item.isTorrent,
                // Carry native-debrid provenance + the explicit-pick flag so a CW-card-tap that reresolved the
                // SAME source resumes it as the user's chosen pick (honored on a start-timeout, re-recorded for
                // the next resume), not a stale replay that hops across every source. Defaults keep other
                // launch paths (paste-a-link, downloads) unchanged.
                recordDebridRef: item.debridRef,
                initialSourceStream: item.sourceStream,
                initialSourceAddon: item.sourceAddon,
                initialSourceInstallation: item.sourceInstallation,
                initialEnginePlayerVideoId: item.enginePlayerVideoId,
                startedFromExplicitPick: item.wasExplicitPick,
                startedFromResume: item.wasResume, startedPreparedUpNext: item.preparedUpNext,
                initialPreparedChoice: item.preparedChoice, initialPreparedUnproven: item.preparedUnproven,
                audioSidecarURL: item.audioSidecarURL,
                episodes: item.episodes, loadEpisode: item.loadEpisode,
                loadEpisodeWithMetadata: item.loadEpisodeWithMetadata,
                warmNextEpisode: item.warmNextEpisode,
                rewarmNextEpisode: item.rewarmNextEpisode,
                // Feed the engine Player so Continue Watching updates live + watched time is tracked (the
                // direct-resume / paste-a-link path was missing this, like the detail covers). It's keyed off
                // the engine's loaded Player, so it runs regardless of `item.meta` and no-ops if none is loaded.
                // The ACCOUNT write moved into PlayerScreen.saveAccountProgress (keyed on curMeta): capturing
                // item.meta here attributed every in-player binge advance's saves to the LAUNCH episode.
                onProgress: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                onSeek: { pos, dur, target in core.reportProgress(timeSeconds: pos, durationSeconds: dur, target: target) },
                downloadedPlayback: item.downloadedPlayback,
                ownsDownloadedPresentation: { launch.wrappedValue?.id == item.id },
                onDownloadedAdvance: { candidate, onFailure in
                    guard launch.wrappedValue?.id == item.id else { return }
                    core.unloadEnginePlayer()
                    Task { @MainActor in
                        let prepared = await candidate.prepareForPlayback(core: core, refreshSeasonBoundary: false)
                        guard launch.wrappedValue?.id == item.id else { return }
                        guard let prepared else {
                            onFailure()
                            launch.wrappedValue = nil
                            return
                        }
                        launch.wrappedValue = .downloaded(prepared.copy, resume: prepared.resume)
                    }
                },
                onClose: {
                    guard launch.wrappedValue?.id == item.id else { return }
                    item.cancelNextEpisodePreparation?()
                    core.unloadEnginePlayer()
                    launch.wrappedValue = nil
                }
            )
            .ignoresSafeArea()
            .id(item.id)
        }
    }
}

/// Home and Library recheck this press after each wait and before presenting either a player or detail.
/// Every press requires the same unlocked profile. Up next also requires the live keep-source choice.
@MainActor private struct iOSContinueWatchingStart {
    private let lock: PreparedEpisodePickPolicy.ProfileLock?
    private let choice: SeriesSourceSticky.Snapshot?

    init(for item: RailItem, profiles: ProfileStore) {
        choice = item.cwUpNext ? SeriesSourceSticky.currentSnapshot(for: item.id) : nil
        lock = !profiles.needsPicker ? Self.currentLock(profiles) : nil
    }

    private static func currentLock(_ profiles: ProfileStore) -> PreparedEpisodePickPolicy.ProfileLock? {
        guard let profile = profiles.active, profiles.activeID == profile.id,
              profile.isKids == ProfileStore.activeIsKids() else { return nil }
        return PreparedEpisodePickPolicy.ProfileLock(profileID: profile.id, pin: profile.pin, isKids: profile.isKids)
    }

    func isCurrent(profiles: ProfileStore, playerPresented: Bool) -> Bool {
        return PreparedEpisodePickPolicy.admitsUpNextStart(
            captured: lock, current: Self.currentLock(profiles),
            pickerOwed: profiles.needsPicker, playerPresented: playerPresented
        ) && (choice == nil || SeriesSourceSticky.admits(choice))
    }
}

/// The successor a player prepared before exiting, in the remembered-link shape the direct resume plays.
/// Nil (with one diagnostics line) keeps the Up next detail-page path.
@MainActor
private func iOSPreparedUpNextEntry(for item: RailItem, profileID pid: UUID?) -> PreparedEpisodeLaunch? {
    let pick = PreparedEpisodePickStore.pick(for: item.id, profileID: pid)
    let sticky = SeriesSourceSticky.currentSnapshot(for: item.id)
    let decision = PreparedEpisodePickPolicy.upNextDecision(
        pick: pick, seriesID: item.id,
        finishedVideoID: item.cwVideoId ?? LastStreamStore.entry(for: item.id, profileID: pid)?.videoId,
        choice: PreparedEpisodePickPolicy.KeepSourceChoice(
            addon: sticky.addon, bingeGroup: sticky.bingeGroup, audioLanguage: sticky.audioLanguage,
            resolution: sticky.resolution, watchedClass: sticky.watchedClass?.rawValue,
            installation: sticky.installation, measuredResolution: sticky.measuredResolution,
            displayedHeight: sticky.displayedHeight
        ),
        torrentsDisabled: PlaybackSettings.torrentsDisabled,
        now: Date(),
        activeIsKids: ProfileStore.activeIsKids()
    )
    guard decision == .startDirectly, let pick,
              CoreBridge.shared.metaDetails?.appleCWLaunchEpisodes(for: item.id).contains(where: {
                  $0.id == pick.videoID && !ReleaseAgenda.episodeHasAired($0.released)
              }) != true,
              EpisodeSourceOwner(legacySources: [], legacyIsCurrent: { true }).admitsPick(pick, choice: sticky) else {
        if case .fallback(let reason) = decision {
            LastStreamStore.logResume("upNext:\(reason)", libraryId: item.id, profileID: pid)
        } else {
            LastStreamStore.logResume("upNext:unverified", libraryId: item.id, profileID: pid)
        }
        return nil
    }
    LastStreamStore.logResume("upNextPrepared", libraryId: item.id, profileID: pid)
    let entry = LastStreamStore.Entry(
        videoId: pick.videoID, url: pick.url, title: pick.title,
        season: pick.season, episode: pick.episode, name: pick.name,
        poster: pick.poster, type: pick.type, qualityText: pick.qualityText,
        bingeGroup: pick.bingeGroup, torrent: pick.torrent, savedAt: pick.preparedAt,
        headers: pick.headers, debridService: pick.debridService, debridOrigin: pick.debridOrigin, infoHash: pick.infoHash,
        debridFileId: pick.debridFileId, debridTorrentId: pick.debridTorrentId,
        fileIdx: pick.fileIdx, linkSavedAt: pick.debridService != nil ? pick.preparedAt : nil
    )
    return PreparedEpisodeLaunch(entry: entry, choice: sticky)
}

/// Both resume paths must supply the same Next, Prev and request-owned preparation callbacks.
@MainActor
private struct iOSCWNavigation {
    var episodes: [PlayerEpisodeRef] = []
    var loadEpisode: ((String) async -> PlayerEpisodeStream?)? = nil
    var loadEpisodeWithMetadata: ((CoreVideo) async -> PlayerEpisodeStream?)? = nil
    var warmNextEpisode: ((NextEpisodePreparationRequest) async -> PlayerEpisodeStream?)? = nil
    var rewarmNextEpisode: ((PlayerEpisodeStream, NextEpisodePreparationRequest) async -> PreparedEpisodeRewarm)? = nil
    var cancelNextEpisodePreparation: (() -> Void)? = nil

    init() {}

    init(item: RailItem, entry: PlaybackMeta, qualityText: String?, bingeGroup: String?,
         launchVideos: [CoreVideo], expectedTraktSession: TraktSessionID?, core: CoreBridge,
         account: StremioAccount, pid: UUID?) {
        let accountBoundary = account.credentialBoundaryGeneration
        let season = entry.season ?? 1
        let allSeriesVideos = launchVideos.orderedBySeasonEpisode
        // Keep this exact-metadata path alive even when the launch inventory is empty or partial. PlayerScreen
        // supplies only a CoreVideo admitted by its request-owned authoritative refresh, so a later S2E1 cannot
        // be rejected merely because this direct-resume snapshot was mounted before that backfill arrived.
        loadEpisodeWithMetadata = { video in
            guard expectedTraktSession == nil
                    || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
            let resolved = await iOSResolveEpisodeStream(
                videoId: video.id,
                in: [video],
                seriesId: item.id,
                seriesName: entry.name,
                defaultSeason: season,
                fallbackPoster: entry.poster,
                continuity: qualityText,
                binge: bingeGroup,
                preserveChosenRelease: true,
                core: core,
                account: account
            )
            guard expectedTraktSession == nil
                    || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
            return resolved
        }
        if !allSeriesVideos.isEmpty {
            episodes = allSeriesVideos.map {
                PlayerEpisodeRef(
                    id: $0.id,
                    label: "S\($0.season ?? 1)E\($0.episodeNumber) · \($0.episodeTitle)",
                    season: $0.season,
                    episode: $0.episode, released: $0.released,
                    thumbnail: $0.thumbnail, overview: $0.overview, labelScope: $0.labelScope
                )
            }
            loadEpisode = { vid in
                guard expectedTraktSession == nil
                        || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
                let resolved = await iOSResolveEpisodeStream(
                    videoId: vid,
                    in: allSeriesVideos,
                    seriesId: item.id,
                    seriesName: entry.name,
                    defaultSeason: season,
                    fallbackPoster: entry.poster,
                    continuity: qualityText,
                    binge: bingeGroup,
                    preserveChosenRelease: true,
                    core: core,
                    account: account
                )
                guard expectedTraktSession == nil
                        || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
                return resolved
            }
        }
        // Do not freeze `allSeriesVideos`: a direct-resume player can mount before the series inventory
        // settles, then run for many minutes before PlayerScreen reaches its preparation threshold. The
        // supplier reads the exact current title metadata at THAT point and the captured owner/profile/
        // credential fence rejects a replacement account or profile before and after every async stage.
        let preparer = iOSNextEpisodePreparer()
        cancelNextEpisodePreparation = { preparer.cancel() }
        // Built fresh for every request, so its fence captures the account and add-on inventory of that moment.
        func preparationContext() -> iOSNextEpisodePreparationContext {
            let expectedSources = account.streamSources
            let expectedAddonCapabilities = EpisodeSourceInventory(legacyAddons: account.addons)
            let valid = {
                ProfileStore.shared.activeID == pid
                    && account.credentialBoundaryGeneration == accountBoundary
                    && account.streamSources == expectedSources
                    && EpisodeSourceInventory(legacyAddons: account.addons) == expectedAddonCapabilities
                    && (expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession)
            }
            return iOSNextEpisodePreparationContext(
                seriesID: item.id, seriesName: entry.name, defaultSeason: season,
                poster: entry.poster, sources: expectedSources,
                legacyAddons: account.addons,
                continuity: qualityText, binge: bingeGroup, pin: SourcePinStore.shared.effectivePin(
                    SourcePinContext(metaId: item.id, isSeries: true)), cachedHashes: [],
                videos: {
                    // CW navigation has a request-owned alias payload. It is authoritative even when the
                    // global active meta slot has moved, and it proves both library and current video identity.
                    let navigation = core.appleCWMetaRefreshDetails?.appleCWNavigationMeta(
                        for: item.id, streamID: entry.videoId
                    ) ?? core.metaDetails?.appleCWNavigationMeta(for: item.id, streamID: entry.videoId)
                    guard let navigation else {
                        return []
                    }
                    return (navigation.videos ?? []).orderedBySeasonEpisode
                },
                resumeOffset: { playbackMeta in
                    if let engine = core.engineResumeSeconds(for: playbackMeta) { return engine }
                    return await account.resumeOffset(for: playbackMeta)
                },
                isCurrent: valid
            )
        }
        warmNextEpisode = { (request: NextEpisodePreparationRequest) async -> PlayerEpisodeStream? in
            let context = preparationContext()
            guard context.isCurrent() else { return nil }
            return await preparer.warm(request, context: context)
        }
        // A refresh re-warms the retained value's own source; it never re-runs fetch or ranking.
        rewarmNextEpisode = { (retained: PlayerEpisodeStream, request: NextEpisodePreparationRequest) async
            -> PreparedEpisodeRewarm in
            let context = preparationContext()
            guard context.isCurrent() else { return .unconfirmed(failureStatus: nil) }
            return await preparer.rewarm(retained, request: request, context: context)
        }
    }
}

/// Prefer a managed download or exact remembered request. A local press can also
/// resolve its own episode when this device never held the original request.
@MainActor
private func iOSDirectResume(for item: RailItem, core: CoreBridge,
                             account: StremioAccount,
                             expectedTraktSession: TraktSessionID?,
                             isCurrentLocalDownloadTarget: @MainActor (DownloadedContinueWatchingTarget) -> Bool,
                             stillCurrent: @MainActor () -> Bool) async -> iOSPlayerLaunch? {
    guard stillCurrent(), expectedTraktSession == nil
            || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
    let pid = ProfileStore.shared.activeID
    let accountBoundary = account.credentialBoundaryGeneration
    let saved = LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid)
    @MainActor func resolveFresh() async -> iOSPlayerLaunch? {
        guard expectedTraktSession == nil, stillCurrent(), account.credentialBoundaryGeneration == accountBoundary,
              ProfileStore.shared.activeID == pid, LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid) == saved,
              let launch = await AppleCWSourceResolver.resolve(item.resumeCard, core: core, stillCurrent: stillCurrent)
        else { return nil }
        var handedOff = false
        defer { if !handedOff { launch.ref?.nativeUsenetLease?.close() } }
        let meta = launch.meta
        let resume: Double
        if let seconds = launch.seconds { resume = seconds }
        else if let engine = core.engineResumeSeconds(for: meta) { resume = engine }
        else { resume = await account.resumeOffset(for: meta) }
        guard stillCurrent(), account.credentialBoundaryGeneration == accountBoundary, launch.isCurrent(),
              resume.isFinite, resume >= 0 else { return nil }
        let stream = ServerEditionPlayback.shared.launch(launch.stream, meta: meta)
        let quality = StreamRanking.signature(stream)
        let binge = stream.behaviorHints?.bingeGroup
        let engineID = launch.bind(core)
        if launch.ref == nil, stream.isTorrent { _ = prepareTorrentStream(stream) }
        let nav = meta.usesSeriesLifecycle ? iOSCWNavigation(item: item, entry: meta, qualityText: quality,
            bingeGroup: binge, launchVideos: launch.videos, expectedTraktSession: nil,
            core: core, account: account, pid: pid) : iOSCWNavigation()
        let contentID = SourceIndexClient.resumeContentID(itemID: item.id, videoID: meta.videoId,
                                                          season: meta.season, episode: meta.episode)
        handedOff = true
        return iOSPlayerLaunch(url: launch.url, title: launch.title, headers: launch.ref == nil ? stream.requestHeaders : nil,
            resume: resume, meta: meta, qualityText: quality, bingeGroup: binge,
            isTorrent: launch.ref == nil && stream.isTorrent, debridRef: launch.ref,
            sourceStream: stream, sourceAddon: launch.origin.addon, sourceInstallation: launch.installation,
            enginePlayerVideoId: engineID, wasResume: launch.seconds != nil, preparedUpNext: launch.successorChoice != nil,
            preparedChoice: launch.successorChoice, preparedUnproven: launch.successorUnproven, episodes: nav.episodes,
            loadEpisode: nav.loadEpisode, loadEpisodeWithMetadata: nav.loadEpisodeWithMetadata,
            warmNextEpisode: nav.warmNextEpisode, rewarmNextEpisode: nav.rewarmNextEpisode,
            cancelNextEpisodePreparation: nav.cancelNextEpisodePreparation,
            resumeHoardContentID: contentID, resumeHoardStreamID: contentID == nil ? nil : meta.videoId)
    }
    // The remembered link of an Up next card belongs to the completed episode.
    var startsPreparedUpNext = false
    var preparedChoice: SeriesSourceSticky.Snapshot?
    let remembered: LastStreamStore.Entry?
    if item.cwUpNext {
        guard let upNext = iOSPreparedUpNextEntry(for: item, profileID: pid) else { return await resolveFresh() }
        remembered = upNext.entry
        preparedChoice = upNext.choice
        startsPreparedUpNext = true
    } else {
        remembered = LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid)
    }
    let rememberedURL = remembered.flatMap { $0.url.isEmpty ? nil : URL(string: $0.url) }
    if expectedTraktSession == nil, ConnectivityMonitor.shared.hasConfirmedOfflinePath,
       rememberedURL?.isFileURL != true,
       let target = item.offlineDownloadTarget, isCurrentLocalDownloadTarget(target) {
        guard let candidate = DownloadStore.shared.offlineContinueWatchingDownload(for: target) else { return nil }
        let prepared = await candidate.prepareForPlayback(
            core: core, displayedResume: target.resumeSeconds, refreshSeasonBoundary: false
        )
        guard stillCurrent(), ProfileStore.shared.activeID == pid,
              account.credentialBoundaryGeneration == accountBoundary,
              candidate.ownsCurrentContext(core: core),
              LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid) == remembered,
              isCurrentLocalDownloadTarget(target) else { return nil }
        if ConnectivityMonitor.shared.hasConfirmedOfflinePath {
            guard let prepared, prepared.copy.record == candidate.record,
                  prepared.copy.url == candidate.url else { return nil }
            return .downloaded(prepared.copy.requiringConfirmedOfflineAtInitialMount(), resume: prepared.resume)
        }
    }
    guard let entry = remembered else {
        LastStreamStore.logResume("noEntry", libraryId: item.id, profileID: pid)
        return await resolveFresh()
    }
    guard !entry.url.isEmpty || entry.canRenew else {
        LastStreamStore.logResume("renewLink", libraryId: item.id, profileID: pid)
        return await resolveFresh()
    }
    if let url = rememberedURL, url.isFileURL {
        let meta = PlaybackMeta(libraryId: item.id, videoId: entry.videoId, type: entry.type,
                                name: entry.name, poster: entry.poster,
                                season: entry.season, episode: entry.episode)
        guard item.type == entry.type,
              let candidate = DownloadStore.shared.rememberedPlayableDownload(
                  for: meta, cardVideoID: item.cwVideoId, file: url
              ) else { return await resolveFresh() }
        let displayedResume = item.resumeSeconds.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        guard let prepared = await candidate.prepareForPlayback(core: core, displayedResume: displayedResume)
        else { return await resolveFresh() }
        guard stillCurrent(), ProfileStore.shared.activeID == pid,
              account.credentialBoundaryGeneration == accountBoundary,
              expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession,
              prepared.copy.ownsCurrentContext(core: core),
              LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid) == entry else { return nil }
        return .downloaded(prepared.copy, resume: prepared.resume)
    }
    if !startsPreparedUpNext, !item.resumeCard.acceptsRemembered(entry) || item.resumeSeconds == 0 {
        LastStreamStore.logResume(item.resumeSeconds == 0 ? "zeroOffset" : "recheckSource",
                                  libraryId: item.id, profileID: pid)
        return await resolveFresh()
    }
    if PlaybackSettings.torrentsDisabled && entry.torrent == true {
        LastStreamStore.logResume("torrentDisabled", libraryId: item.id, profileID: pid); return await resolveFresh()
    }
    let hasEpisodicPhysicalIdentity = EpisodePlaybackIdentity.isEpisodicContext(
        type: entry.type, season: entry.season, episode: entry.episode,
        videoID: entry.videoId
    )
    let usesSeriesLifecycle = EpisodePlaybackIdentity.usesSeriesLifecycle(type: entry.type)
    if hasEpisodicPhysicalIdentity, let cwVideo = item.cwVideoId, !startsPreparedUpNext, cwVideo != entry.videoId {
        LastStreamStore.logResume("episodeMoved", libraryId: item.id, profileID: pid); return await resolveFresh()
    }
    LastStreamStore.logResume("hit", libraryId: item.id, profileID: pid)
    // Seed the community pool with the FULL assembled source groups this resume produces. A card resume never
    // opens the detail view, so the detail-view hoard never runs for it; this resume kicks a background loadMeta
    // (below, for both movie and series) that fills streamGroups, and this polls for that then fires the same
    // full-group hoard the detail view uses. The older single-source hoard no-op'd for debrid/direct resumes
    // (the common case), so those playbacks seeded nothing. Fire-and-forget, deduped per content, gated inside
    // SourceIndexClient (consent + fleet flag). No-op when the library id is not a real imdb id or no groups
    // assemble.
    // IDENTITY FENCE (REQ-260721-38): the key is built from the library item id while the groups below are
    // polled by the STORED entry's videoId, and those are two independent ids. The old guard compared episode
    // NUMBERS, which cannot catch a title mismatch: item tt1375666 with a stored video tt0903747:1:1 published
    // the latter's groups under tt1375666:1:1. `resumeContentID` compares canonical TITLE HEADS and returns nil
    // when they disagree, which SKIPS the pool contribution only. Playback below is untouched: a mismatch never
    // blocks the user's own resume.
    let resumeHoardContentID = expectedTraktSession == nil
        ? SourceIndexClient.resumeContentID(
            itemID: item.id,
            videoID: entry.videoId,
            season: entry.season,
            episode: entry.episode
        )
        : nil
    // Reresolve the EXACT stored source FIRST (same debrid file, fresh link) so the card tap resumes the source
    // the user chose instead of replaying a stale, expired URL and dead-ending into the cross-source auto-pick
    // ("Tried N sources / this source didn't load"). CWResume mints a fresh link for the SAME file when the
    // entry carries debrid provenance; a non-debrid entry returns the stored url unchanged (refreshed == false),
    // so torrent / plain-direct resumes are byte-identical to before.
    let (resolvedURL, refreshed, verifiedTorrentId, verifiedFileId) = await CWResume.resolvedURL(for: entry)
    guard stillCurrent(), (expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession),
          ProfileStore.shared.activeID == pid,
          account.credentialBoundaryGeneration == accountBoundary else { return nil }
    guard startsPreparedUpNext || (LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid) == entry
        && item.resumeCard.acceptsRemembered(entry)) else { return nil }
    guard AppleCWCard.permitsPlaybackURL(resolvedURL), refreshed || !entry.canRenew,
          AppleCWCard.permitsMediaLocation(resolvedURL, season: entry.season, episode: entry.episode) else { return await resolveFresh() }
    let playURL = resolvedURL
    if EpisodePlaybackIdentity.needsMovieFileSelection(torrent: entry.torrent, fileIdx: entry.fileIdx,
                                                       isEpisode: hasEpisodicPhysicalIdentity, refreshed: refreshed) {
        return await resolveFresh()
    }
    if hasEpisodicPhysicalIdentity, entry.torrent == true, entry.fileIdx == nil, !refreshed {
        LastStreamStore.logResume("episodeTorrentMissingFileIdx", libraryId: item.id, profileID: pid)
        return await resolveFresh()
    }
    let hashShort = (entry.infoHash?.prefix(8)).map(String.init) ?? "-"
    var explicitDebridRef: DebridPlaybackRef? = nil
    var wasExplicitPick = false
    if refreshed, let service = entry.debridService.flatMap(DebridService.init(rawValue:)),
       let hash = entry.infoHash, !hash.isEmpty {
        // Fresh link for the SAME source: resume it as an EXPLICIT pick (no silent hop), carrying the debrid
        // provenance so the play-record re-stores it and the NEXT resume can reresolve again.
        explicitDebridRef = DebridPlaybackRef(url: resolvedURL, service: service, infoHash: hash,
                                              torrentId: verifiedTorrentId, fileId: verifiedFileId,
                                              fileIdx: entry.fileIdx, installedServiceID: entry.installedServiceID)
        wasExplicitPick = true
        NSLog("[cw-probe] ios directResume: svc=%@ hash=%@ fileIdx=%@ reresolve=FRESH path=exact-source", service.rawValue, hashShort, entry.fileIdx.map(String.init) ?? "-")
    } else {
        NSLog("[cw-probe] ios directResume: svc=%@ hash=%@ fileIdx=%@ reresolve=NIL path=fallback-stored-url", entry.debridService ?? "-", hashShort, entry.fileIdx.map(String.init) ?? "-")
    }
    // Re-prime the torrent engine before resuming: the stored loopback URL carries NO trackers, so without
    // this the server opens a peerless DHT-only engine that never sends data (the "sources didn't load" red
    // triangle on most CW torrent resumes). POST /{hash}/create with reachable trackers first; /create is
    // idempotent, so an already-warm engine is untouched. Only loopback torrents (debrid/direct skip it).
    if entry.torrent == true, let hash = playURL.pathComponents.dropFirst().first, hash.count == 40 {
        StremioServer.primeTorrent(hash: hash.lowercased())
    }
    let meta = PlaybackMeta(libraryId: item.id, videoId: entry.videoId, type: entry.type,
                            name: entry.name, poster: entry.poster,
                            season: entry.season, episode: entry.episode)
    // Resume at the offset printed on the tapped card. This is load-bearing for a Trakt-sourced row:
    // consulting the engine/account instead would display one remote offset and play from another.
    // Older/non-CW callers with no card offset retain the existing engine/account fallback.
    let resume: Double
    if let displayed = item.resumeSeconds, !startsPreparedUpNext, displayed.isFinite, displayed > 0 {
        resume = displayed
    } else if let engine = core.engineResumeSeconds(for: meta) {
        resume = engine
    } else {
        resume = await account.resumeOffset(for: meta)
        guard stillCurrent(), expectedTraktSession == nil
                || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
    }
    // For a MOVIE, kick off loading the title's streams in the background so a stale stored link (debrid URLs
    // are time-limited and expire between sessions) can AUTO-HOP to a freshly-resolved source instead of
    // dead-ending on the "sources didn't load" overlay (the debrid CW-resume failure). Non-blocking: the
    // stored link still plays immediately; if it fails, the player's failover now has FRESH sources to pick.
    // (Series loads its episode streams below; this gives movies the same hop-on-failure safety net.)
    if !usesSeriesLifecycle,
       (core.metaDetails?.meta?.id != item.id || core.streamGroups(forStreamId: entry.videoId).isEmpty) {
        core.loadMeta(type: entry.type, id: item.id, streamType: entry.type, streamId: entry.videoId)
    }
    // For a series, give the player the full all-season episode list + a resolver so the CW resume has the same
    // in-player Next / Prev / episode-list as the detail page. The CW item's videos may not be resident,
    // so wait a moment for the launch meta; if it doesn't arrive, the recorded stream still resumes
    // and the exact-metadata resolver remains available for a later request-owned authoritative backfill.
    var navigation = iOSCWNavigation()
    var enginePlayerVideoId: String? = nil
    var launchSource: CoreStream? = nil
    var launchAddon: String?
    if usesSeriesLifecycle {
        // Load the series meta (for the episode list) AND the CURRENT episode's streams, so the in-player
        // Sources button has this episode's alternates. Loading meta-only here had wiped the resident
        // episode streams the Sources list relied on, the "Sources button gone from CW resume" regression.
        // Both stream surfaces count as resident: an episode whose sources are meta-embedded (metaStreams,
        // the HTTP/HLS add-on shape, #122) must not force a redundant re-dispatch here.
        let hasEpStreams = core.metaDetails?.allStreamGroups.contains { $0.request.path.id == entry.videoId } ?? false
        let launchVideos: [CoreVideo]
        let needsLaunchMetadata = core.metaDetails?.meta?.id != item.id
            || (core.metaDetails?.meta?.videos?.isEmpty ?? true) || !hasEpStreams
        if needsLaunchMetadata {
            core.loadMeta(type: "series", id: item.id, streamType: "series", streamId: entry.videoId)
        }
        // A resident group can still be loading, or belong to a different provider.
        if needsLaunchMetadata || startsPreparedUpNext {
            let proof = startsPreparedUpNext ? EpisodeSourceOwner(core: core, account: account).watchedRelease(preparedChoice) : nil
            // The saved link is ready to play. The player fills in the episode list behind it.
            let deadline = ContinuousClock.now + .milliseconds(startsPreparedUpNext ? 1_500 : 300)
            guard let videos = await core.awaitCWLaunchEpisodes(for: item.id, deadline: deadline, isCurrent: {
                stillCurrent() && ProfileStore.shared.activeID == pid && account.credentialBoundaryGeneration == accountBoundary
                    && (expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession)
            }, sourceReady: {
                guard startsPreparedUpNext else { return true }
                let groups = core.streamGroups(forStreamId: entry.videoId)
                guard let exact = proof?.preparedRow(in: groups, url: playURL, season: entry.season, episode: entry.episode)
                else { return false }
                return (exact.streams.first?.requestHeaders ?? [:]) == (entry.headers ?? [:])
            }) else { return nil }
            guard stillCurrent(), !Task.isCancelled, ProfileStore.shared.activeID == pid,
                  account.credentialBoundaryGeneration == accountBoundary,
                  expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession else { return nil }
            launchVideos = videos
        } else {
            launchVideos = core.metaDetails?.appleCWLaunchEpisodes(for: item.id) ?? []
        }
        navigation = iOSCWNavigation(item: item, entry: meta, qualityText: entry.qualityText,
            bingeGroup: entry.bingeGroup, launchVideos: launchVideos, expectedTraktSession: expectedTraktSession,
            core: core, account: account, pid: pid)
    }
    guard AppleCWCard.permitsPlaybackURL(playURL) else { return await resolveFresh() }
    if hasEpisodicPhysicalIdentity {
        var groups = core.streamGroups(forStreamId: entry.videoId)
        let origin = startsPreparedUpNext ? nil : entry.directEpisodeOrigin(
            url: playURL, profileID: pid, groups: groups,
            installed: EpisodeSourceOwner(core: core, account: account).installed)
        launchAddon = origin?.addon
        if startsPreparedUpNext {
            guard stillCurrent(), ProfileStore.shared.activeID == pid,
                  account.credentialBoundaryGeneration == accountBoundary,
                  let details = core.metaDetails, let next = item.resumeCard.target(in: details, core: core),
                  next.id == entry.videoId, next.episode?.season == entry.season, next.episode?.episode == entry.episode,
                  let fresh = iOSPreparedUpNextEntry(for: item, profileID: pid),
                  fresh.entry == entry, fresh.choice == preparedChoice,
                  let proof = EpisodeSourceOwner(core: core, account: account).watchedRelease(preparedChoice),
                  let exact = proof.preparedRow(in: groups, url: playURL, season: entry.season, episode: entry.episode),
                  item.resumeCard.acceptsPrepared(exact, target: next),
                  (exact.streams.first?.requestHeaders ?? [:]) == (entry.headers ?? [:]) else { return await resolveFresh() }
            groups = [exact]
        } else {
            groups = entry.resumeGroups(groups, profileID: pid)
        }
        let flattened = groups.flatMap(\.streams)
        let source: CoreStream? = {
            if let origin { return origin.stream }
            if let hash = entry.infoHash {
                let sameHash = flattened.filter {
                    $0.infoHash?.caseInsensitiveCompare(hash) == .orderedSame
                }
                if let fileIdx = entry.fileIdx,
                   let exact = sameHash.first(where: { $0.fileIdx == fileIdx }) {
                    return exact
                }
                if refreshed { return iOSDirectStream(url: playURL, name: entry.title) }
                return entry.fileIdx.flatMap {
                    iOSRawTorrentStream(infoHash: hash, fileIdx: $0, name: entry.title)
                }
            }
            return flattened.first { $0.url == entry.url || $0.url == playURL.absoluteString }
                ?? iOSDirectStream(url: playURL, name: entry.title)
        }()
        launchSource = source
        if let source {
            let base = iOSEngineAddonBase(for: source, in: groups)
            let succeeded = core.loadEnginePlayer(
                for: source, videoId: entry.videoId, libraryId: item.id, base: base,
                resolvedURL: explicitDebridRef?.url
            )
            enginePlayerVideoId = EpisodePlaybackIdentity.boundVideoID(
                requestedVideoID: entry.videoId, bindingSucceeded: succeeded
            )
        }
    }
    guard startsPreparedUpNext || (LastStreamStore.entry(for: item.id, videoID: item.cwVideoId, profileID: pid) == entry
        && item.resumeCard.acceptsRemembered(entry)) else { return nil }
    guard stillCurrent(), (expectedTraktSession == nil || TraktAuth.storedSessionID == expectedTraktSession),
          ProfileStore.shared.activeID == pid,
          account.credentialBoundaryGeneration == accountBoundary else { return nil }
    return iOSPlayerLaunch(url: playURL, title: entry.title,
                           headers: entry.debridService == nil && !refreshed ? entry.headers : nil,
                           resume: resume, meta: meta,
                           qualityText: entry.qualityText, bingeGroup: entry.bingeGroup,
                           isTorrent: refreshed ? false : (entry.torrent ?? false),
                           debridRef: explicitDebridRef, sourceStream: launchSource, sourceAddon: launchAddon,
                           sourceInstallation: preparedChoice?.installation ?? entry.releaseInstallation,
                           enginePlayerVideoId: enginePlayerVideoId,
                           wasExplicitPick: !startsPreparedUpNext && wasExplicitPick,
                           wasResume: !startsPreparedUpNext, preparedUpNext: startsPreparedUpNext,
                           preparedChoice: preparedChoice,
                           episodes: navigation.episodes, loadEpisode: navigation.loadEpisode,
                           loadEpisodeWithMetadata: navigation.loadEpisodeWithMetadata,
                           warmNextEpisode: navigation.warmNextEpisode,
                           rewarmNextEpisode: navigation.rewarmNextEpisode,
                           cancelNextEpisodePreparation: navigation.cancelNextEpisodePreparation,
                           resumeHoardContentID: resumeHoardContentID,
                           resumeHoardStreamID: resumeHoardContentID == nil ? nil : entry.videoId)
}

private func iOSDirectStream(url: URL, name: String) -> CoreStream? {
    let json: [String: Any] = ["url": url.absoluteString, "name": name]
    guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
    return try? JSONDecoder().decode(CoreStream.self, from: data)
}

private func iOSRawTorrentStream(infoHash: String, fileIdx: Int, name: String) -> CoreStream? {
    let json: [String: Any] = [
        "infoHash": infoHash,
        "fileIdx": fileIdx,
        "name": name,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: json) else { return nil }
    return try? JSONDecoder().decode(CoreStream.self, from: data)
}

/// Stremio's "paste a link" feature on touch / Mac (#16), the twin of the tvOS `OpenLinkView`. Plays
/// a direct video URL or a magnet: magnets ride the embedded torrent engine (the `/create` call blocks
/// until the torrent's metadata arrives, then the largest video file plays). The tvOS `OpenLinkView`
/// and its `LinkOpener` live in the tvOS-only target (they depend on `PlayerPresenter`), so this brings
/// its own small parse/resolve built on the shared `TorrentTrackers` + `StremioServer`, and launches
/// the same native `PlayerScreen` the rest of the iOS app uses.
private struct iOSOpenLinkView: View {
    /// Hand the ready-to-play launch to the PARENT (the Search tab), which dismisses this sheet and then
    /// presents the player. On macOS the player is hoisted to the window root (MacPlayerHost); presenting
    /// it from inside this still-open sheet drew the sheet ON TOP of the video. Launching from the parent
    /// (not a sheet) lets the root player fill the window with nothing above it.
    let onPlay: (iOSPlayerLaunch) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var working = false
    @State private var status: String?
    @State private var resolveTask: Task<Void, Never>?   // in-flight magnet resolution; cancelled if the sheet closes
    @StateObject private var magnetFiles = MovieFileChooser()
    @State private var magnetLink: String? = nil                         // the magnet the open picker belongs to (#81)
    @State private var saved: [SavedLinksStore.Entry] = []               // saved magnets/links for this profile (#81)
    @AppStorage(PlaybackSettings.Key.directLinksOnly) private var directLinksOnly = false

    var body: some View {
        Group {
            if let choices = magnetFiles.linkFiles {
                filePicker(choices)
            } else {
                inputForm
            }
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .vortxDialogSurface()
        .onAppear { saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID) }
        // Closing the sheet mid-resolve must stop the magnet fetch, otherwise it would fire onPlay and
        // present the player after the user already backed out.
        .onDisappear { resolveTask?.cancel(); magnetFiles.cancel() }
    }

    private var inputForm: some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("Play a link")
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(directLinksOnly
                 ? "A direct video URL (mp4, mkv, m3u8 and friends), a debrid or usenet link your service resolved to http(s), a live Twitch channel link, or a YouTube link."
                 : "A direct video URL (mp4, mkv, m3u8 and friends), a debrid or usenet link your service resolved to http(s), a live Twitch channel link, a YouTube link, or a magnet link.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            TextField(directLinksOnly ? "https://..." : "https://...  or  magnet:?xt=...", text: $input)
                .font(Theme.Typography.body)
                .disableAutocorrection(true)
                .textFieldStyle(.roundedBorder)
            if !working, let preview = LinkResolver.playLinkPreview(
                input, torrentsDisabled: PlaybackSettings.torrentsDisabled, validMagnet: { OpenLinkMagnet.parse($0) != nil }
            ) {
                Text(preview)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            HStack(spacing: Theme.Space.md) {
                Button(working ? "Working…" : "Play") { play() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(working || input.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Save") { saveCurrent() }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .disabled(working || input.trimmingCharacters(in: .whitespaces).isEmpty)
                Button("Cancel") { resolveTask?.cancel(); dismiss() }
                    .buttonStyle(ChipButtonStyle(selected: false))
            }
            if let status {
                Text(status)
                    .font(Theme.Typography.label)
                    .foregroundStyle(working ? Theme.Palette.textSecondary : Theme.Palette.danger)
            }
            if !saved.isEmpty { savedSection }
            Spacer()
        }
    }

    /// Saved magnets and links (#81): tap one to play it again; a pack reopens its file picker.
    private var savedSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Saved")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            ScrollView {
                VStack(spacing: Theme.Space.sm) {
                    ForEach(saved) { entry in
                        HStack(spacing: Theme.Space.md) {
                            Button { playSaved(entry) } label: {
                                HStack(spacing: Theme.Space.md) {
                                    Image(systemName: entry.isMagnet ? "bolt.horizontal.circle" : "link")
                                    Text(entry.name).lineLimit(1)
                                    Spacer(minLength: Theme.Space.md)
                                    Image(systemName: "play.fill")
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            Button { removeSaved(entry) } label: { Image(systemName: "trash") }
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }
                }
            }
            .frame(maxHeight: 280)
        }
    }

    private func saveCurrent() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let isMagnet = text.lowercased().hasPrefix("magnet:")
        let last = URL(string: text)?.lastPathComponent ?? ""
        let name = isMagnet ? (OpenLinkMagnet.parse(text)?.name ?? "Magnet link") : (last.isEmpty ? text : last)
        SavedLinksStore.save(.init(id: text, link: text, name: name, poster: nil, isMagnet: isMagnet, savedAt: Date()),
                             profileID: ProfileStore.shared.activeID)
        saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID)
        status = "Saved."
    }

    private func playSaved(_ entry: SavedLinksStore.Entry) {
        // #81: a magnet bound to an exact file replays THAT file directly, skipping re-resolution and the
        // Cinemeta re-match (which could land on a different show / re-show the picker / play the biggest
        // file). Direct/debrid links and not-yet-bound magnets fall through to the normal resolve path.
        if entry.isMagnet, !PlaybackSettings.torrentsDisabled,
           let infoHash = entry.infoHash, let fileIdx = entry.fileIdx,
           let url = URL(string: "\(StremioServer.base)/\(infoHash)/\(fileIdx)") {
            if let magnet = OpenLinkMagnet.parse(entry.link) {
                OpenLinkMagnet.warmUp(magnet)   // re-create the torrent on the server so the file endpoint is ready
            }
            onPlay(iOSPlayerLaunch(url: url, title: entry.name, isTorrent: true))
            return
        }
        input = entry.link
        play()
    }

    private func removeSaved(_ entry: SavedLinksStore.Entry) {
        SavedLinksStore.remove(entry.id, profileID: ProfileStore.shared.activeID)
        saved = SavedLinksStore.all(profileID: ProfileStore.shared.activeID)
    }

    private func play() {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("magnet:") {
            guard !PlaybackSettings.torrentsDisabled else {
                status = "Torrenting is disabled. Use a direct or debrid http(s) link."
                return
            }
            guard let magnet = OpenLinkMagnet.parse(text) else {
                status = "That magnet link has no usable info hash."
                return
            }
            playMagnet(magnet, link: text)
            return
        }
        // Recognise a streaming-service link (0.3.9 Phase 1: Twitch resolves in-app to HLS; YouTube is
        // detected but not yet resolved). Everything else falls through to the existing direct-link path.
        switch LinkResolver.detect(text) {
        case .twitch(let channel):
            playTwitch(channel: channel)
            return
        case .youtube(let videoID):
            playYouTube(videoID: videoID)
            return
        case .unsupported(let note):
            if let note { status = note; return }
            // Fall through: an unsupported classification just means "not a service link"; try it as a
            // plain http(s) / bare-host link below so existing direct-link behaviour is unchanged.
        case .direct:
            break
        }
        guard let url = LinkResolver.directURL(text) else {
            status = directLinksOnly
                ? "Not a playable link. Paste a direct http(s) stream link (debrid and usenet links count)."
                : "Not a playable link. Paste a direct http(s) stream link (debrid and usenet links count) or a magnet."
            return
        }
        let title = url.lastPathComponent.isEmpty ? (url.host ?? "Stream") : url.lastPathComponent
        onPlay(iOSPlayerLaunch(url: url, title: title))
    }

    /// Play a pasted YouTube link. DEVICE-DIRECT FIRST (yt-direct: InnerTube resolved on the user's own IP,
    /// full streamingData on a residential IP; an adaptive 1080p+ pair rides mpv's audio-file sidecar), then
    /// the remote resolver (trailer.vortx.tv/yt) EXACTLY as before when the direct resolve misses.
    private func playYouTube(videoID: String) {
        working = true
        status = "Resolving YouTube video…"
        resolveTask = Task { @MainActor in
            defer { working = false }
            let resolved = await YouTubeDirectResolver.resolve(videoID: videoID, maxHeight: 1080)
            guard !Task.isCancelled else { return }   // sheet closed mid-resolve → don't present the player
            if let resolved {
                NSLog("[yt-direct] iOS paste-link: %@ h=%d", resolved.isMuxed ? "direct-muxed" : "direct-pair", resolved.height)
                onPlay(iOSPlayerLaunch(url: resolved.videoURL, title: "YouTube",
                                       audioSidecarURL: resolved.audioURL))
            } else if let url = URL(string: "\(StremioServer.trailerResolverBase)/yt/\(videoID)") {
                NSLog("[yt-direct] iOS paste-link: fallback-worker")
                onPlay(iOSPlayerLaunch(url: url, title: "YouTube"))
            } else {
                status = "Couldn't open that YouTube link."
            }
        }
    }

    /// Resolve a live Twitch channel to its HLS master playlist (best-effort, off-main) and launch the
    /// existing player. A Twitch channel is LIVE, so the resolved `.m3u8` rides the same adaptive-HLS
    /// path as any live stream: PlayerScreen's runtime non-seekable detection treats it as live, and the
    /// paste-a-link launch carries no `meta`, so no Continue Watching entry or progress is ever written.
    private func playTwitch(channel: String) {
        working = true
        status = "Resolving Twitch channel…"
        resolveTask = Task { @MainActor in
            defer { working = false }
            let resolved = await LinkResolver.resolveTwitch(channel: channel)
            guard !Task.isCancelled else { return }   // sheet closed mid-resolve → don't present the player
            guard let url = resolved else {
                status = "Couldn't open that Twitch channel. It may be offline, or Twitch changed its API."
                return
            }
            onPlay(iOSPlayerLaunch(url: url, title: "Twitch: \(channel)"))
        }
    }

    private func playMagnet(_ magnet: OpenLinkMagnet.Magnet, link: String) {
        working = true
        status = "Fetching torrent info… this can take up to a minute"
        let request = magnetFiles.beginMagnet()
        resolveTask = Task { @MainActor in
            defer { working = false }
            let result = await magnetFiles.magnet(request, hash: magnet.infoHash, name: magnet.name, trackers: magnet.trackers)
            guard magnetFiles.permits(request) else {
                if !Task.isCancelled { status = String(localized: "The selection changed. Select the link again.") }
                return
            }
            guard let file = result else {
                status = magnetFiles.message
                magnetLink = magnetFiles.linkFiles == nil ? nil : link
                return
            }
            let savedName = magnet.name ?? file.name
            SavedLinksStore.bindPlayedFile(magnetLink: link, playURL: file.url, profileID: ProfileStore.shared.activeID)
            guard magnetFiles.consume(request) else { return }
            onPlay(iOSPlayerLaunch(url: file.url, title: savedName))
            Task { await PlayedLinkLibrary.savePlayedTorrent(displayName: savedName) }
        }
    }

    /// The multi-file magnet picker: each video file in the pack as a tappable row (name + size).
    @ViewBuilder private func filePicker(_ files: [MovieFileChooser.MagnetFile]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            Text("Pick a file")
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            Text("Check the file and quality before playing.")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
            ScrollView {
                VStack(spacing: Theme.Space.sm) {
                    ForEach(files) { file in
                        Button {
                            guard magnetFiles.owns(file.request) else { return }
                            guard magnetFiles.permits(file.request) else {
                                status = String(localized: "The selection changed. Select the link again.")
                                magnetFiles.cancel()
                                return
                            }
                            if let link = magnetLink {   // #81: bind the saved magnet to this chosen file
                                SavedLinksStore.bindPlayedFile(magnetLink: link, playURL: file.url,
                                                               profileID: ProfileStore.shared.activeID)
                            }
                            guard magnetFiles.consume(file.request) else { return }
                            onPlay(iOSPlayerLaunch(url: file.url, title: file.name))
                            Task { await PlayedLinkLibrary.savePlayedTorrent(displayName: file.name) }   // #81
                        } label: {
                            HStack(spacing: Theme.Space.md) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("File \(file.id + 1) · \(file.name)\(file.qualityHint)")
                                        .font(Theme.Typography.body)
                                        .foregroundStyle(Theme.Palette.textPrimary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    if file.sizeBytes > 0 {
                                        Text(ByteCountFormatter.string(fromByteCount: file.sizeBytes, countStyle: .file))
                                            .font(Theme.Typography.label)
                                            .foregroundStyle(Theme.Palette.textSecondary)
                                    }
                                }
                                Spacer(minLength: Theme.Space.sm)
                                Image(systemName: "play.fill").foregroundStyle(Theme.Palette.accent)
                            }
                            .padding(Theme.Space.md)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            // glass-Browse: a bespoke file-picker card row, not routed through a shared row
                            // style, so it flips straight to the glass card preset instead of the flat
                            // surface1 fill (matches the Downloads rows).
                            .vortxSettingsCard()
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            Button("Back") {
                guard let request = files.first?.request, magnetFiles.owns(request) else { return }
                magnetFiles.cancel()
                magnetLink = nil
            }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
    }
}

/// Magnet parsing + resolution for the iOS `iOSOpenLinkView`, ported from the tvOS-only `LinkOpener`
/// (which can't be shared because it lives in the tvOS target). Builds on the shared `TorrentTrackers`
/// + `StremioServer`, both compiled into the iOS target.
private enum OpenLinkMagnet {
    struct Magnet { let infoHash: String; let name: String?; let trackers: [String] }

    static func parse(_ text: String) -> Magnet? {
        guard let comps = URLComponents(string: text), comps.scheme?.lowercased() == "magnet" else { return nil }
        var hash: String?
        var name: String?
        var trackers: [String] = []
        for item in comps.queryItems ?? [] {
            switch item.name.lowercased() {
            case "xt":
                guard let value = item.value, value.lowercased().hasPrefix("urn:btih:") else { break }
                let raw = String(value.dropFirst("urn:btih:".count))
                if raw.count == 40, raw.allSatisfy(\.isHexDigit) {
                    hash = raw.lowercased()
                } else if raw.count == 32 {
                    hash = base32ToHex(raw)
                }
            case "dn": name = item.value
            case "tr": if let t = item.value, !t.isEmpty { trackers.append("tracker:\(t)") }
            default: break
            }
        }
        guard let hash else { return nil }
        return Magnet(infoHash: hash, name: name, trackers: trackers)
    }

    /// #81: re-create the torrent on the embedded server (fire-and-forget) so a saved magnet's already
    /// bound file endpoint `/{infoHash}/{fileIdx}` is ready to serve. The engine ignores peerSearch on a
    /// torrent it already has, so this is a no-op if it's still alive and a cheap re-arm if it was reaped.
    static func warmUp(_ magnet: Magnet) {
        guard !PlaybackSettings.torrentsDisabled,
              let url = URL(string: "\(StremioServer.base)/\(magnet.infoHash)/create") else { return }
        let sources = TorrentTrackers.sources(forHash: magnet.infoHash, streamSources: nil,
                                              addonTrackers: magnet.trackers)
        let payload: [String: Any] = [
            "torrent": ["infoHash": magnet.infoHash],
            "peerSearch": ["sources": sources, "min": 40, "max": 150],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        URLSession.shared.dataTask(with: request).resume()
    }

    /// RFC 4648 base32 (the older magnet info-hash encoding) to lowercase hex.
    private static func base32ToHex(_ raw: String) -> String? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var bits = 0, value = 0
        var bytes: [UInt8] = []
        for ch in raw.uppercased() {
            guard let idx = alphabet.firstIndex(of: ch) else { return nil }
            value = (value << 5) | idx
            bits += 5
            if bits >= 8 {
                bytes.append(UInt8((value >> (bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        guard bytes.count == 20 else { return nil }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

/// A poster grid (Library, Search, Discover) of tappable cards. Cards are `Button`s wired to an
/// `onTap(item)` router (instead of pushing a `NavigationLink` directly), so the SCREEN decides what a
/// tap means: across all three surfaces it now opens the title's detail (the hero is a decoupled
/// ambient billboard, #53), so there is no featured ring here.
///
/// Centering (#47): the adaptive columns are CENTER-aligned and the grid is constrained to the same
/// row width that gives even, balanced columns; a `.leading`-aligned adaptive grid bunched cards to
/// the left and left a ragged right gutter, which read as "left-aligned". Centering the columns and
/// the trailing remainder keeps the grid even across the width at every breakpoint (iPhone → Mac).
struct PosterGrid: View {
    @Environment(\.movieWatchCounts) private var movieCounts
    @Environment(\.homeCatalogueShape) private var homeCatalogueShape
    let items: [RailItem]
    let onTap: (RailItem) -> Void
    /// Explicit Watch is distinct from Details: callers can route it through the detail owner's
    /// authoritative autoplay/source-selection contract.
    var onWatch: ((RailItem) -> Void)? = nil
    /// Which long-press context menu each card shows on this surface (#14). `.none` for surfaces
    /// where no engine action applies.
    var menu: iOSPosterMenu = .none
    /// #111 (iOS mirror of tvOS): show the per-profile watched check badge + 55% dim on each card. Opt-in so
    /// only catalog/discovery surfaces badge (Home catalog rails, Discover grid), exactly as tvOS scopes it;
    /// Continue Watching and the Library grid keep it off (their cards carry progress / their own treatment).
    /// Declared before `onReachEnd` so the synthesized memberwise init accepts the call-site argument order.
    var showWatchedBadges: Bool = false
    /// Called when the LAST card appears: the infinite-scroll hook for paginated grids (Discover).
    /// The grid stays generic; the caller decides whether and what to load next. nil = no pagination.
    var onReachEnd: (() -> Void)? = nil
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    // Watched check + dim on catalog covers (#111): one shared per-profile id set, O(1) per card.
    @ObservedObject private var watchedIndex = WatchedIndex.shared
    /// Catalog cards open a compact, reversible preview before the full detail route. Continue Watching
    /// remains outside this component's quick-view path and therefore keeps its one-tap resume contract.
    @AppStorage("vortx.quickViewEnabled") private var quickViewEnabled = true
    @State private var quickViewItem: RailItem?
    @Environment(\.cinemaQuickViewPresenter) private var quickViewPresenter
    @Environment(\.cinemaCardViewportWidth) private var viewportWidth
    @Environment(\.horizontalSizeClass) private var hSize
    // Center the adaptive tracks so the cards distribute evenly across the available width.
    private var columns: [GridItem] {
        // Track width must match the card width (PosterCardiOS.cardW) so grid + cards stay in lockstep and
        // the adaptive column count recomputes from the user's Poster Style preset and viewport.
        #if os(iOS)
        let compact = hSize == .compact
        #else
        let compact = false
        #endif
        let minTrack = iOSPillMetrics.gridPosterWidth(preset: catalogPrefs.posterWidth, compact: compact,
                                                    container: viewportWidth,
                                                    landscape: homeCatalogueShape.landscape(default: catalogPrefs.landscapeCards))
        return [GridItem(.adaptive(minimum: minTrack), spacing: Theme.Space.sm, alignment: .center)]
    }
    var body: some View {
        LazyVGrid(columns: columns, alignment: .center, spacing: Theme.Space.md) {
            ForEach(items, id: \.catalogIdentity) { item in
                let moviePlays = movieCounts.count(type: item.type, id: item.id)
                Button {
                    if shouldPresentQuickView(for: item) { presentQuickView(item) }
                    else { onTap(item) }
                } label: {
                    PosterCardiOS(id: item.id, type: item.type, name: item.name, poster: item.poster, fallbackArt: item.background, imdbRating: item.imdbRating,
                                  releaseInfo: item.releaseInfo, progress: item.progress, resumeSeconds: item.resumeSeconds,
                                  isWatched: showWatchedBadges && watchedIndex.ids.contains(item.id),
                                  moviePlays: moviePlays, homeCatalogueShape: homeCatalogueShape)
                }
                // S3: the shared card treatment (resting depth shadow, Mac pointer-hover lift, designed
                // press, Reduce-Motion aware) instead of a flat button. scale 1.04 is touch-tuned, gentler
                // than the tvOS 1.08. This is the same style tvOS poster cards use, so the resting shadow
                // comes from the style (no separate shadow, which would double it and diverge from tvOS).
                .buttonStyle(CardFocusStyle(scale: 1.04))
                .environment(\.cinemaCardHasExternalLift, true)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(Text(MovieWatchBadge.title(item.name.addonDisplayText, count: moviePlays)))
                .accessibilityHint("Opens details")
                .accessibilityValue(item.progress > 0 ? "\(Int(item.progress * 100)) percent watched" : "")
                .modifier(PosterContextMenu(item: item, menu: menu))
                // Infinite scroll: when the last card materializes (LazyVGrid only builds visible
                // cells), ask the caller to load the next page. The engine + CoreBridge guards make
                // this a no-op at the end or while a page is already in flight.
                .onAppear { if item.catalogIdentity == items.last?.catalogIdentity { onReachEnd?() } }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, Theme.Space.md)
        .sheet(item: $quickViewItem) { item in
            CinemaQuickView(item: item, onWatch: {
                if let onWatch { onWatch(item) } else { onTap(item) }
            }, onDetails: { onTap(item) })
        }
    }

    private func shouldPresentQuickView(for item: RailItem) -> Bool {
        quickViewEnabled && menu != .continueWatching && item.cwVideoId == nil && item.resumeSeconds == nil
    }

    private func presentQuickView(_ item: RailItem) {
        if let quickViewPresenter {
            quickViewPresenter.present(item, onWatch: {
                if let onWatch { onWatch(item) } else { onTap(item) }
            }, onDetails: { onTap(item) })
        } else { quickViewItem = item }
    }
}

/// The BIG header for a nested collection GROUP (Streaming / Genres / Top New / New) on iOS / Mac: an
/// optional accent eyebrow over a screen-title-weight name with a short accent rule beneath, so a group
/// reads as a tier ABOVE its child rails (whose own headers use `PosterRail`'s `cardTitle`). Mirrors the
/// tvOS `GroupHeader`. `@EnvironmentObject theme` so the fonts repaint live with the text-scale setting.
struct iOSGroupHeader: View {
    var eyebrow: String? = nil
    let title: String
    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let eyebrow {
                Text(eyebrow)
                    .font(Theme.Typography.eyebrow).tracking(1.5).textCase(.uppercase)
                    .foregroundStyle(Theme.Palette.accent)
            }
            Text(verbatim: title.addonDisplayText)
                .accessibilityAddTraits(.isHeader)
                .font(Theme.Typography.screenTitle).tracking(-1)
                .foregroundStyle(Theme.Palette.textPrimary)
            Rectangle()
                .fill(Theme.Palette.accent)
                .frame(width: 48, height: 3)
                .clipShape(Capsule())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Space.md)
        .padding(.top, Theme.Space.sm)
    }
}

#if os(macOS)
private struct MacPosterSourceLookup: ViewModifier {
    let item: RailItem
    let focused: Bool
    let eligible: Bool
    @State private var ticket: UUID?
    @State private var pointerEntered = false
    @Environment(\.sourceFocusVisible) private var visible

    func body(content: Content) -> some View {
        content
            .onChange(of: focused) { _, active in
                if active { begin(.navigation) } else { leave() }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    // A scroll can move a new card under a stationary pointer.
                    if !pointerEntered, NSApp.currentEvent?.type == .mouseMoved {
                        pointerEntered = true
                        begin(.pointer)
                    }
                case .ended:
                    if pointerEntered { leave() }
                    pointerEntered = false
                }
            }
            .onChange(of: visible && eligible) { _, active in if !active { leave() } }
            .onChange(of: item.cwVideoId) { _, _ in leave() }
            .onDisappear(perform: leave)
    }

    private func begin(_ interest: SourceFocus.Interest) {
        guard visible, eligible else { return }
        if let next = SourceFocus.shared.begin(interest, type: item.type, id: item.id, videoID: item.cwVideoId) {
            ticket = next
        }
    }
    private func leave() {
        SourceFocus.shared.leave(ticket)
        ticket = nil
    }
}
#endif

private struct PosterRailBody: View {
    @Environment(\.homeCatalogueShape) private var homeCatalogueShape
    @Environment(\.accessibilityReduceMotion) private var reduceRailMotion
    @Environment(\.cwDisplay) private var cwDisplay
    @Environment(\.movieWatchCounts) private var movieCounts
    let title: String
    /// An optional dim uppercase kicker above the shelf title (the redesign mockup's "Pick up where you left
    /// off" style eyebrow). Tertiary-toned to match the mockup's shelf eyebrows and the tvOS RailHeader
    /// treatment. Nil on rails that carry no kicker, so their headers are byte-for-byte unchanged.
    var eyebrow: String? = nil
    let items: [RailItem]
    let onTap: (RailItem) -> Void
    var onWatch: ((RailItem) -> Void)? = nil
    /// A catalog shelf can expose the same live row as a full, paginated grid. Nil keeps personal and
    /// editorial rails compact (and avoids presenting an action that cannot represent their source).
    var onSeeAll: (() -> Void)? = nil
    var upcomingCalendar: ReleaseCalendarModel? = nil
    /// Which long-press context menu each card shows on this surface (#14).
    var menu: iOSPosterMenu = .none
    /// Opens a card's detail page (used by the Continue Watching menu's Details item, since a CW tap resumes).
    var onDetails: ((RailItem) -> Void)? = nil
    /// Remote row provenance repeated in VoiceOver so account-private rows are never mistaken for
    /// local engine history.
    var accessibilityProvenance: String? = nil
    var serverRow = false
    /// #111 (iOS mirror of tvOS): show the per-profile watched check badge + 55% dim on each card. Opt-in so
    /// only catalog/discovery rails badge, exactly as tvOS scopes it; Continue Watching keeps it off (its
    /// cards carry the resume timecode + progress stripe, not a watched badge).
    /// Declared before `onReachEnd` so the synthesized memberwise init accepts the call-site argument order.
    var showWatchedBadges: Bool = false
    var recommendation: RecommendationActions? = nil
    /// Live wrappers pass the active-profile watched set; fixture callers pass an inert empty set.
    let watchedIDs: Set<String>
    /// Supplying a static presentation bypasses the live preference/localization/card owners.
    var fixtureCardPresentation: ((RailItem) -> CinemaPosterCardPresentation)? = nil
    /// Horizontal infinite scroll: fired when the LAST card appears, so a Home catalog row loads its next
    /// page of items (#95). nil on rails that do not paginate (Continue Watching, editorial collections).
    var onReachEnd: (() -> Void)? = nil
    #if os(macOS)
    /// macOS keyboard browse: when Home passes its `@FocusState` binding, the rail's cards become
    /// `.focusable()` and join the native focus traversal (arrows move within / between rails, Enter
    /// fires the card's tap). Other callers (Search) and all of iOS leave this nil, so their cards are
    /// byte-for-byte unchanged (no `.focusable`, no ring). The rail is keyed by its `title`.
    var macFocus: FocusState<MacBrowseFocus?>.Binding? = nil
    var macCatalogueID: String?
    #endif
    @Environment(\.cinemaQuickViewPresenter) private var quickViewPresenter
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @AppStorage("vortx.quickViewEnabled") private var quickViewEnabled = true
    @State private var quickViewItem: RailItem?
    /// Pointer hovering the rail (#3). Never fires on pure-touch iPhone, so the
    /// scroll arrows reveal only on Mac / iPad-with-trackpad, where swiping a long
    /// row is awkward. On touch the row stays swipe-only.
    @State private var hovering = false
    /// Left-edge index the arrows have paged to, so we can hide the back arrow at the start.
    @State private var pageIndex = 0
    private static let pageStride = 4

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            // S2: rail headers read as a section tier ABOVE the card titles below them. cardTitle sat at
            // the same size/weight as a card caption; sectionTitle (via the shared style helper: tracking
            // + textPrimary) restores the hierarchy for Home / Search / Library rails. An optional dim
            // uppercase eyebrow above the title matches the redesign mockup's shelf headers (and tvOS
            // RailHeader), so a shelf like Continue Watching reads "Pick up where you left off / Continue
            // Watching" exactly as the mockup and the tvOS home do.
            HStack(alignment: .lastTextBaseline, spacing: Theme.Space.sm) {
                VStack(alignment: .leading, spacing: 4) {
                    if let eyebrow { Text(verbatim: eyebrow.addonDisplayText).eyebrowStyle() }
                    Text(verbatim: title.addonDisplayText).sectionTitleStyle()
                }
                Spacer(minLength: Theme.Space.sm)
                if let upcomingCalendar {
                    UpcomingCalendarLink(model: upcomingCalendar)
                } else if let onSeeAll {
                    Button(action: onSeeAll) {
                        Label("See all", systemImage: "chevron.forward")
                            .font(Theme.Typography.label.weight(.semibold))
                            .foregroundStyle(Theme.Palette.accent)
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("Opens the full \(title.addonDisplayText) catalog")
                }
            }
            .padding(.horizontal, Theme.Space.md)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: Theme.Space.sm) {
                        ForEach(items, id: \.catalogIdentity) { item in
                            railCard(item, proxy: proxy)
                                // #95: horizontal infinite scroll. The last card pages the catalog (no-op
                                // on rails without onReachEnd: Continue Watching, editorial collections).
                                .onAppear { if item.catalogIdentity == items.last?.catalogIdentity { onReachEnd?() } }
                        }
                    }
                    .padding(.horizontal, Theme.Space.md)
                    .padding(.vertical, Theme.Space.xs)
                }
                .overlay(alignment: .leading) {
                    if showArrows && pageIndex > 0 { railArrow(forward: false) { page(by: -1, proxy) } }
                }
                .overlay(alignment: .trailing) {
                    if showArrows && pageIndex < items.count - 1 { railArrow(forward: true) { page(by: 1, proxy) } }
                }
            }
            // NOTE: the per-rail `.focusSection()` (MacRailFocusSection) was removed - it grouped cards for
            // NATIVE geometric arrow nav, which CONSUMED arrows before they could bubble to the ScrollView's
            // `.onMoveCommand` (advanceMacFocus). With it gone, advanceMacFocus is the single arrow-movement
            // authority and cards stay `.focusable()` only to show the ring. (Mac arrow-key nav; device-verify.)
        }
        .onHover { hovering = $0 }
        .sheet(item: $quickViewItem) { item in
            CinemaQuickView(item: item, onWatch: {
                if let onWatch { onWatch(item) } else { onTap(item) }
            }, onDetails: { onTap(item) })
        }
    }

    /// One rail card. The touch/iOS body is identical across platforms; on macOS, when the rail opts in,
    /// the card additionally becomes `.focusable()` + shows the accent ring while focused and auto-scrolls
    /// into view, all additive modifiers so touch / VoiceOver / the existing tap + long-press are unchanged.
    @ViewBuilder private func railCard(_ item: RailItem, proxy: ScrollViewProxy) -> some View {
        let titleOnly = serverRow && item.poster == nil
        let watching = cwDisplay?.decoration(item)
        let moviePlays = movieCounts.count(type: item.type, id: item.id,
            privateArtwork: accessibilityProvenance != nil || serverRow || fixtureCardPresentation != nil)
        let base = Button {
            // Continue Watching carries a concrete resumed source and must never be interposed by a
            // generic preview. Catalog and Library cards can use the quick view, which routes back to
            // this exact `onTap` closure for the existing detail path.
            let isUpcoming = upcomingCalendar != nil
            #if os(macOS)
            if !isUpcoming && accessibilityProvenance == nil && !serverRow && !item.cwUpNext {
                SourceFocus.shared.adopt(type: item.type, id: item.id, videoID: item.cwVideoId)
            }
            #endif
            if !isUpcoming && shouldPresentQuickView(for: item) {
                if let quickViewPresenter {
                    quickViewPresenter.present(item, onWatch: {
                        if let onWatch { onWatch(item) } else { onTap(item) }
                    }, onDetails: { onTap(item) })
                } else { quickViewItem = item }
            }
            else { onTap(item) }
        } label: {
            Group {
                if let fixtureCardPresentation {
                    CinemaPosterCardBody(id: item.id, type: item.type, name: item.name, poster: item.poster,
                                         fallbackArt: item.background, caption: item.caption, imdbRating: item.imdbRating,
                                         releaseInfo: item.releaseInfo, progress: item.progress,
                                         resumeSeconds: item.resumeSeconds,
                                         isWatched: showWatchedBadges && watchedIDs.contains(item.id),
                                         privateArtwork: accessibilityProvenance != nil || titleOnly, serverTitleOnly: titleOnly,
                                         presentation: fixtureCardPresentation(item))
                } else {
                    PosterCardiOS(id: item.id, type: item.type, name: item.name, poster: item.poster, fallbackArt: item.background, caption: item.caption, imdbRating: item.imdbRating,
                                  releaseInfo: item.releaseInfo, progress: item.progress, resumeSeconds: item.resumeSeconds,
                                  isWatched: showWatchedBadges && watchedIDs.contains(item.id),
                                  dimHomeArtwork: item.dimHomeArtwork, moviePlays: moviePlays,
                                  privateArtwork: accessibilityProvenance != nil || titleOnly, serverTitleOnly: titleOnly,
                                  watching: watching, homeCatalogueShape: homeCatalogueShape)
                }
            }
        }
        // S3: shared card treatment (resting shadow, Mac hover lift, designed press, Reduce-Motion aware),
        // matching the browse grid and tvOS poster cards. scale 1.04 is touch-tuned.
        .buttonStyle(CardFocusStyle(scale: 1.04))
        .environment(\.cinemaCardHasExternalLift, true)
        .id(item.catalogIdentity)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(MovieWatchBadge.title(
            accessibilityProvenance.map { "\(item.name.addonDisplayText), \($0)" } ?? item.name.addonDisplayText, count: moviePlays
        )))
        .accessibilityHint(watching?.hint(play: menu == .continueWatching)
            ?? (menu == .continueWatching
                ? (item.cwUpNext ? Text("Plays the next episode") : Text("Resumes playback")) : Text("Opens details")))
        .accessibilityValue(watching?.value(item.progress)
            ?? (item.progress > 0 ? "\(Int(item.progress * 100)) percent watched" : ""))
        .modifier(PosterContextMenu(item: item, menu: menu,
                                    restricted: accessibilityProvenance != nil || serverRow || fixtureCardPresentation != nil,
                                    onDetails: onDetails.map { od in { od(item) } },
                                    onNotInterested: recommendation.map { actions in
            { actions.hide(MetaPreview(id: item.id, type: item.type, name: item.name,
                                       poster: nil, posterShape: nil, popularity: nil)) }
        }))

        #if os(macOS)
        if let macFocus {
            let target = MacBrowseFocus.card(rail: macCatalogueID ?? title, item: item.recentFocusID ?? item.id)
            // Compare the shared focus once while constructing the cell, then give this poster a plain value.
            // The ring and scroll observer no longer subscribe every realized poster to the shared binding.
            let isFocused = macFocus.wrappedValue == target
            base
                .focusable()
                .focused(macFocus, equals: target)
                .macCardFocus(isFocused)
                .modifier(MacPosterSourceLookup(item: item, focused: isFocused,
                    eligible: accessibilityProvenance == nil && !serverRow && upcomingCalendar == nil && !item.cwUpNext))
                // Only the old and new focused cells receive a changed Bool as focus walks the row.
                .onValueChange(of: isFocused) { focused in
                    if focused { withAnimation(reduceRailMotion ? nil : .easeOut(duration: 0.2)) { proxy.scrollTo(item.catalogIdentity, anchor: .center) } }
                }
        } else {
            base
        }
        #else
        base
        #endif
    }

    private func shouldPresentQuickView(for item: RailItem) -> Bool {
        quickViewEnabled && item.recentFocusID == nil && menu != .continueWatching && item.cwVideoId == nil && item.resumeSeconds == nil
    }

    /// Arrows matter only when a pointer is present and the row actually overflows a page.
    private var showArrows: Bool { hovering && items.count > Self.pageStride }

    private func page(by direction: Int, _ proxy: ScrollViewProxy) {
        let next = max(0, min(items.count - 1, pageIndex + direction * Self.pageStride))
        pageIndex = next
        withAnimation(reduceRailMotion ? nil : .easeOut(duration: 0.28)) {
            proxy.scrollTo(items[next].catalogIdentity, anchor: .leading)
        }
    }

    @ViewBuilder
    private func railArrow(forward: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // The pointer-reveal scroll affordance floats OVER poster art, so it rides VortX's warm
            // liquid-glass material (redesign) instead of a flat black plate. White chevron for contrast on
            // the warm-dark glass; under Reduce Transparency the primitive stands down to an opaque warm
            // surface, so the control stays legible. Appearance only: the paging action is unchanged.
            Image(systemName: forward ? "chevron.forward" : "chevron.backward")
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 60)
                .vortxGlass(in: RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous), shadow: .disc)
        }
        .buttonStyle(.plain)
        .padding(.horizontal, Theme.Space.xs)
        .transition(.opacity)
        .accessibilityLabel(forward ? Text("Scroll forward") : Text("Scroll back"))
    }
}

/// Live rail wrapper. The only watched-index subscription remains here, so normal catalog reactivity is
/// unchanged while the fixture can render the same body with a static watched set.
/// Internal so the smart collections screen (iOSSmartCollectionsView.swift) shows the same rail.
struct PosterRail: View {
    let title: String
    var eyebrow: String? = nil
    var items: [RailItem]
    let onTap: (RailItem) -> Void
    var onWatch: ((RailItem) -> Void)? = nil
    var onSeeAll: (() -> Void)? = nil
    var upcomingCalendar: ReleaseCalendarModel? = nil
    var menu: iOSPosterMenu = .none
    var onDetails: ((RailItem) -> Void)? = nil
    var accessibilityProvenance: String? = nil
    var serverRow = false
    var showWatchedBadges: Bool = false
    var recommendation: RecommendationActions? = nil
    var onReachEnd: (() -> Void)? = nil
    #if os(macOS)
    var macFocus: FocusState<MacBrowseFocus?>.Binding? = nil
    var macCatalogueID: String?
    #endif
    @ObservedObject private var watchedIndex = WatchedIndex.shared

    var body: some View {
        #if os(macOS)
        PosterRailBody(title: title, eyebrow: eyebrow, items: items, onTap: onTap, onWatch: onWatch,
                       onSeeAll: onSeeAll, upcomingCalendar: upcomingCalendar, menu: menu, onDetails: onDetails,
                       accessibilityProvenance: accessibilityProvenance, serverRow: serverRow,
                       showWatchedBadges: showWatchedBadges, recommendation: recommendation, watchedIDs: watchedIndex.ids,
                       onReachEnd: onReachEnd, macFocus: macFocus, macCatalogueID: macCatalogueID
        )
        #else
        PosterRailBody(title: title, eyebrow: eyebrow, items: items, onTap: onTap, onWatch: onWatch,
                       onSeeAll: onSeeAll, upcomingCalendar: upcomingCalendar, menu: menu, onDetails: onDetails,
                       accessibilityProvenance: accessibilityProvenance, serverRow: serverRow,
                       showWatchedBadges: showWatchedBadges, recommendation: recommendation, watchedIDs: watchedIndex.ids,
                       onReachEnd: onReachEnd)
        #endif
    }
}

// MARK: - Debug-only Cinema fixture seam

#if DEBUG
/// An inert entry point to the shipping shelf.  The UI smoke host deliberately owns only static
/// `RailItem` values and no `CoreBridge`/account lifecycle, so it can exercise Cinema card geometry
/// without booting an engine, resolving artwork, or issuing a catalog request.
struct CinemaFixturePosterRail: View {
    let title: String
    var eyebrow: String? = nil
    let items: [RailItem]
    var continueWatching = false
    var includesSeeAll = false

    var body: some View {
        PosterRailBody(
            title: title,
            eyebrow: eyebrow,
            items: items,
            onTap: { _ in },
            onSeeAll: includesSeeAll ? {} : nil,
            menu: continueWatching ? .continueWatching : .none,
            onDetails: { _ in },
            watchedIDs: [],
            fixtureCardPresentation: { .fixture(name: $0.name, poster: $0.poster) }
        )
    }
}
#endif

// The old image-only `iOSHeroBackdrop` was replaced by the interactive `FeaturedHeroView`
// (FeaturedHeroView.swift) on all three browse screens; its 16:9-art helpers now live on
// `FeaturedHeroItem`.

#if canImport(UIKit)
private typealias PlatformPosterImage = UIImage
#elseif canImport(AppKit)
private typealias PlatformPosterImage = NSImage
#endif

/// Cached, self-retrying poster image for the iPhone / iPad / Mac rails and grids. Raw `AsyncImage` keeps
/// no cache and CANCELS its request when a Lazy cell recycles on scroll, without retrying, which is exactly
/// the on-device "some posters load, others stay blank" report. This loads via the shared `PosterImageLoader`
/// (dedicated large URLCache, bounded concurrency, OFF-MAIN ImageIO decode), re-runs on every reappear via
/// `.task(id:)` (instant + synchronous on a decoded-cache hit, so a re-scrolled card never flashes blank),
/// treats a cancel as not-a-failure so the next appear retries, and shows a film placeholder only on a real
/// failure. The caller keeps its own frame / crop / clip so the fill-crop framing (F37) is unchanged.
struct CachedPosterImage: View {
    @Environment(\.browseRendering) private var rendering
    let url: String?
    var fallbackURLs: [String?] = []
    @State private var result: LoadResult?
    @Environment(\.cinemaFixtureDisablesArtworkLoading) private var disablesArtworkLoading

    private struct Request: Equatable {
        let candidates: [String]
        let pixels: Int
    }

    private struct LoadResult {
        let request: Request
        let image: VXPosterImage?
    }

    /// Paint instantly (no task hop, no blank frame) when the decoded image is already in memory. The
    /// `.task` still runs to load a cold poster; on a warm one it returns immediately.
    private func synchronousCache(_ candidates: [String]) -> VXPosterImage? {
        candidates.lazy.compactMap(URL.init(string:)).compactMap {
            PosterImageLoader.cached($0, maxPixel: CGFloat(rendering.posterPixels))
        }.first
    }

    var body: some View {
        let candidates = fallbackURLs.isEmpty
            ? [url].compactMap { $0 }.filter { !$0.isEmpty }
            : ArtworkFallbackPolicy.candidates([url] + fallbackURLs)
        let request = Request(candidates: candidates, pixels: rendering.posterPixels)
        let current = result.flatMap { $0.request == request ? $0 : nil }
        let renderedImage = Group {
            if let image = current?.image ?? synchronousCache(candidates) {
                imageView(image).resizable().scaledToFill()
            } else if current != nil || candidates.isEmpty {
                Theme.Palette.surface1.overlay(
                    Image(systemName: "film").font(.system(size: 28)).foregroundStyle(Theme.Palette.textTertiary))
            } else {
                Theme.Palette.surface1
            }
        }
        if disablesArtworkLoading {
            renderedImage
        } else {
            renderedImage.task(id: request) { await load(request) }
        }
    }

    private func imageView(_ img: VXPosterImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }

    private func load(_ request: Request) async {
        let candidates = request.candidates
        if let cached = synchronousCache(candidates) {
            result = .init(request: request, image: cached)
            return
        }
        guard !candidates.isEmpty, await rendering.readyForArtwork() else { return }
        var image = await ArtworkFallbackPolicy.firstAvailable(candidates) {
            await PosterImageLoader.load($0, maxPixel: CGFloat(request.pixels))
        }
        guard !Task.isCancelled else { return }
        if image == nil, !candidates.isEmpty {
            // Keep one bounded retry for a card that stays visible after a short network interruption.
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            image = await ArtworkFallbackPolicy.firstAvailable(candidates) {
                await PosterImageLoader.load($0, maxPixel: CGFloat(request.pixels))
            }
        }
        guard !Task.isCancelled else { return }
        result = .init(request: request, image: image)
    }
}

/// Privacy-preserving image for account-private remote rows. It paints only an already-decoded local
/// poster and never starts a request or writes the shared artwork caches.
private struct WarmCachedPosterImage: View {
    @Environment(\.browseRendering) private var rendering
    @Environment(\.browseDecorations) private var decorations
    let url: String?
    var landscape = false

    private var image: VXPosterImage? {
        guard let url, let parsed = URL(string: url) else { return nil }
        return PosterImageLoader.cached(parsed, maxPixel: CGFloat(rendering.posterPixels))
    }

    var body: some View {
        Group {
            if let image {
                #if canImport(UIKit)
                let poster = Image(uiImage: image)
                #else
                let poster = Image(nsImage: image)
                #endif
                if landscape {
                    LandscapePosterFallback(image: poster, background: Theme.Palette.surface1,
                                            blurRadius: decorations ? 18 : nil, posterInset: 6)
                } else {
                    poster.resizable().scaledToFill()
                }
            } else {
                Theme.Palette.surface1.overlay(
                    Image(systemName: "film")
                        .font(.system(size: 28))
                        .foregroundStyle(Theme.Palette.textTertiary)
                )
            }
        }
    }
}

/// iOS/Mac cinematic landscape (16:9) catalog art, the touch twin of tvOS `LandscapeArt`: a clean
/// TEXTLESS TMDB backdrop resolved by id via `LandscapeBackdropCache`. The card can paint its supplied
/// art while the backdrop lookup is pending or unavailable, using a blurred fill behind a fit copy.
private struct LandscapeArtiOS: View {
    @Environment(\.browseRendering) private var rendering
    @Environment(\.browseDecorations) private var decorations
    let id: String
    let type: String
    let title: String
    let posters: [String?]
    var fallbackIMDb: String? = nil
    @State private var posterResult: ArtworkResult?
    @State private var backdropResult: ArtworkResult?
    @State private var titleLogo: ArtworkResult?

    private struct Request: Hashable {
        let id: String
        let type: String
        let posters: [String]
        let ratedPoster: String?
        let pixels: Int
    }

    private struct ArtworkResult {
        let request: Request
        let image: PlatformPosterImage?
        var url: String? = nil
    }

    private var request: Request {
        let candidates = PosterArtwork.landscapePosters(id: id, originals: posters)
        return .init(id: id, type: type, posters: candidates.urls, ratedPoster: candidates.ratedPoster,
                     pixels: rendering.landscapePixels)
    }

    var body: some View {
        let request = request
        let backdrop = backdropResult.flatMap { $0.request == request ? $0 : nil }
        let poster = posterResult.flatMap { $0.request == request ? $0 : nil }
        let logo = titleLogo.flatMap { $0.request == request ? $0.image : nil }
        let cached = request.posters.lazy.compactMap { raw -> ArtworkResult? in
            guard let url = URL(string: raw),
                  let image = PosterImageLoader.cached(url, maxPixel: CGFloat(request.pixels)) else { return nil }
            return ArtworkResult(request: request, image: image, url: raw)
        }.first
        let visiblePoster = poster?.image == nil ? cached : poster
        let usesRatedPoster = backdrop?.image == nil && request.ratedPoster != nil
            && visiblePoster?.url == request.ratedPoster
        Theme.Palette.surface1
            .overlay {
                if let image = backdrop?.image {
                    imageView(image).resizable().scaledToFill()
                } else if let image = visiblePoster?.image {
                    LandscapePosterFallback(image: imageView(image), background: Theme.Palette.surface1,
                                            blurRadius: decorations ? 18 : nil)
                } else if backdrop != nil, poster != nil {
                    Image(systemName: "film").font(.system(size: 24)).foregroundStyle(Theme.Palette.textTertiary)
                }
            }
            .clipped()
            .overlay { if backdrop?.image != nil { titleLayer(logo: logo) } }
            .overlay(alignment: .topLeading) {
                CardRatingBadge(id: id, type: type,
                                active: PosterArtwork.bakesRatings(forID: id) && !usesRatedPoster,
                                textSize: 10, reservedTrailing: 28, fallbackIMDb: fallbackIMDb)
                    .padding(6)
            }
            .task(id: request) {
                if !rendering.lightweight { await loadPoster(request) }
            }
            .task(id: request) {
                guard await rendering.readyForArtwork() else { return }
                await loadBackdrop(request)
                // Only fetch fallback art after a real miss in lightweight mode.
                if rendering.lightweight, !Task.isCancelled { await loadPoster(request) }
            }
    }

    /// The title ON the backdrop: the clean TMDB clearlogo when one resolves, else styled text, over a
    /// bottom scrim. GeometryReader so the logo scales to the (small) card.
    private func titleLayer(logo: PlatformPosterImage?) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .bottomLeading) {
                LinearGradient(colors: [.clear, .black.opacity(0.75)], startPoint: .center, endPoint: .bottom)
                if let logo {
                    imageView(logo).resizable().scaledToFit()
                        .frame(maxWidth: geo.size.width * 0.62, maxHeight: geo.size.height * 0.44, alignment: .bottomLeading)
                        .padding(8)
                } else {
                    Text(verbatim: title.addonDisplayText)
                        .font(.system(size: 13, weight: .bold)).lineLimit(2)
                        .foregroundStyle(.white).shadow(color: .black.opacity(0.6), radius: 3, y: 1)
                        .padding(8)
                }
            }
        }
    }

    private func imageView(_ img: PlatformPosterImage) -> Image {
        #if canImport(UIKit)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }

    private func loadPoster(_ request: Request) async {
        if backdropResult?.request == request, backdropResult?.image != nil { return }
        if posterResult?.request == request, posterResult?.image != nil { return }
        let loaded: ArtworkResult? = await ArtworkFallbackPolicy.firstAvailable(request.posters) { url in
            guard let image = await PosterImageLoader.load(url, maxPixel: CGFloat(request.pixels)) else { return nil }
            return ArtworkResult(request: request, image: image, url: url)
        }
        guard !Task.isCancelled else { return }
        posterResult = loaded ?? .init(request: request, image: nil)
    }

    private func loadBackdrop(_ request: Request) async {
        if backdropResult?.request != request || backdropResult?.image == nil {
            let backdrop = await LandscapeBackdropCache.backdrop(id: request.id, type: request.type)
            guard !Task.isCancelled else { return }
            let image: PlatformPosterImage? = if let backdrop {
                await PosterImageLoader.load(backdrop, maxPixel: CGFloat(request.pixels))
            } else {
                nil
            }
            guard !Task.isCancelled else { return }
            backdropResult = .init(request: request, image: image)
        }
        // A scroll-away may have cancelled the logo after the backdrop was already painted.
        guard !rendering.lightweight else { return }
        if titleLogo?.request == request, titleLogo?.image != nil { return }
        guard backdropResult?.request == request, backdropResult?.image != nil, !Task.isCancelled,
              let logo = await LandscapeBackdropCache.logo(id: request.id, type: request.type),
              !Task.isCancelled else { return }
        let loadedLogo = await PosterImageLoader.load(logo, maxPixel: CGFloat(request.pixels))
        guard !Task.isCancelled else { return }
        titleLogo = .init(request: request, image: loadedLogo)
    }
}

/// Reused across rails on every surface: catalog rows, Continue Watching, the browse grid, and the detail
/// page's "More Like This" rail. Because it reads `CatalogPreferences` directly, every rail that uses it
/// honors the poster-orientation (landscape/portrait) and hide-labels settings consistently.
/// Immutable presentation inputs for the shared card body. The live wrapper observes preferences and
/// localized metadata; the renderer supplies this value directly so no credential or metadata singleton
/// is constructed merely to draw a fixture card.
struct CinemaPosterCardPresentation {
    let landscape: Bool
    let width: PosterWidthPreset
    let radius: PosterRadiusPreset
    let hidesLabels: Bool
    let displayName: String
    let displayPoster: String?
    var usesInertArtwork = false

    static func fixture(name: String, poster: String?) -> Self {
        .init(landscape: true, width: .balanced, radius: .rounded, hidesLabels: false,
              displayName: name, displayPoster: poster, usesInertArtwork: true)
    }
}

private struct CinemaCardExternalLiftKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var cinemaCardHasExternalLift: Bool {
        get { self[CinemaCardExternalLiftKey.self] }
        set { self[CinemaCardExternalLiftKey.self] = newValue }
    }
}

private struct CinemaPosterCardBody: View {
    let id: String
    let type: String
    let name: String
    let poster: String?
    /// Backdrop to fall back to when an add-on item carries no `poster` (AIOMetadata sometimes omits it),
    /// so the tile shows the title's art cropped to the card instead of a blank surface. Nil = no fallback.
    var fallbackArt: String? = nil
    /// A small secondary caption under the title (e.g. "S2E5 · Jun 30" on Upcoming Episodes). Nil hides it,
    /// so every other rail's card is unchanged.
    var caption: String? = nil
    /// IMDb rating to show as a small star badge on the poster, when the catalog item carries one. Nil hides it.
    var imdbRating: String? = nil
    /// Release / year data carried by engine catalog previews. It is rendered only when present; never
    /// infer a year, runtime, or episode count from a title string.
    var releaseInfo: String? = nil
    let progress: Double
    /// The saved resume position in seconds, shown as a small "1:03" timecode badge on the poster (above
    /// the progress stripe) so Continue Watching cards say where playback resumes. Nil on every non-CW
    /// card, so their tiles are byte-for-byte unchanged.
    var resumeSeconds: Double? = nil
    /// Watched state (#111, iOS mirror of the tvOS PosterCard): 55% opacity plus a check badge, exactly the
    /// tvOS treatment. Data-bearing catalog callers (Home rails + browse grids) pass it from the shared
    /// per-profile `WatchedIndex` set; the default keeps every other card pixel-identical.
    var isWatched: Bool = false
    var dimHomeArtwork = false
    var moviePlays: Int? = nil
    var onNotInterested: (() -> Void)? = nil
    /// Account-private remote rows may reuse only already-warm local art. They must not enrich, resolve,
    /// fetch, or persist artwork based on private playback history.
    var privateArtwork = false
    var serverTitleOnly = false
    var watching: CWDisplayDecoration? = nil
    let presentation: CinemaPosterCardPresentation
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @Environment(\.horizontalSizeClass) private var hSize
    @Environment(\.cinemaCardViewportWidth) private var viewportWidth
    @Environment(\.cinemaCardHasExternalLift) private var hasExternalLift

    /// The title to show: the pooled localized title in the user's language when available, else the add-on's.
    private var displayName: String { presentation.displayName }
    /// The poster to show: the pooled localized (language-matched) poster when available, else the add-on's.
    private var displayPoster: String? { presentation.displayPoster }
    private var publicPoster: String? { PosterArtwork.poster(id: id, fallback: displayPoster ?? fallbackArt) }
    private var publicPosterFallbacks: [String?] { [displayPoster, poster, fallbackArt] }

    /// The existing Appearance control remains authoritative. When Landscape is selected it applies to
    /// every card, including private history rows; those rows use an already-warm-only renderer below.
    private var landscape: Bool { presentation.landscape }
    // Card WIDTH comes from the user's Poster Style preset (default `.balanced` = today's 224 / 116). The
    // grid derives its adaptive column width from the SAME preset (iOSPillMetrics.gridPosterWidth), so grid
    // + cards stay in lockstep and the responsive column count recomputes from the chosen width. The height
    // follows the card's own aspect (16:9 landscape, 2:3 portrait) so posters aren't distorted.
    private var cardW: CGFloat {
        iOSPillMetrics.gridPosterWidth(preset: presentation.width, compact: isCompactWidth,
                                      container: viewportWidth, landscape: landscape)
    }
    /// True on a compact-width class (iPhone portrait), where the preset uses its narrower compact widths.
    private var isCompactWidth: Bool {
        #if os(iOS)
        return hSize == .compact
        #else
        return false
        #endif
    }
    private var cardH: CGFloat { landscape ? cardW * 9.0 / 16.0 : cardW * 3.0 / 2.0 }
    /// The poster clip radius from the user's preset (default `.rounded` = Theme.Radius.card).
    private var cornerRadius: CGFloat { presentation.radius.radius }
    private var cinemaFacts: [String] {
        [releaseInfo, imdbRating.map { "★ \($0)" }, caption]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        // Grid and rail buttons own their menu outside their accessibility grouping.
        // Plain detail and filmography links keep it on the shared label.
        if hasExternalLift {
            card
        } else {
            card.modifier(PosterContextMenu(item: RailItem(id: id, type: type, name: name, poster: poster, progress: progress),
                                            menu: .none, restricted: privateArtwork || serverTitleOnly || presentation.usesInertArtwork,
                                            onNotInterested: onNotInterested))
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack(alignment: .bottom) {
                // Cached, self-retrying loader (not raw AsyncImage, which cancels on cell recycle and never
                // retries, the blank-poster cause). Landscape uses a clean TMDB backdrop (LandscapeArtiOS);
                // portrait crops the poster to the card so non-2:3 add-on posters fill cleanly (F37).
                Group {
                    if serverTitleOnly || watching?.options.art == .title {
                        ServerTitleArt(title: displayName.addonDisplayText, type: type, accent: Theme.Palette.accent,
                                       showTitle: presentation.hidesLabels)
                    } else if presentation.usesInertArtwork {
                        WarmCachedPosterImage(url: nil)
                    } else if landscape {
                        if privateArtwork {
                            WarmCachedPosterImage(url: displayPoster ?? fallbackArt, landscape: true)
                        } else {
                            LandscapeArtiOS(id: id, type: type, title: displayName,
                                            posters: publicPosterFallbacks,
                                            fallbackIMDb: imdbRating)
                        }
                    } else if privateArtwork, TraktArtworkPolicy.isFirstPartyArtwork(displayPoster ?? fallbackArt) {
                        // Trakt's documented first-party CDN art may use the normal cache-backed loader.
                        // Preserve the exact validated row URL and skip PosterArtwork enrichment: private
                        // playback rows must never trigger a third-party metadata/image join.
                        CachedPosterImage(url: displayPoster ?? fallbackArt)
                    } else if privateArtwork {
                        WarmCachedPosterImage(url: displayPoster ?? fallbackArt)
                    } else {
                        CachedPosterImage(url: publicPoster, fallbackURLs: publicPosterFallbacks)
                    }
                }
                    .frame(width: cardW, height: cardH)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .overlay(alignment: .topTrailing) {
                        // When a poster service bakes the rating into the image (VortX/XRDB or ERDB), skip
                        // the native overlay to avoid a double badge. Also skipped on a watched card, whose
                        // topTrailing corner carries the check badge instead (mirror of tvOS PosterCard).
                        if !presentation.usesInertArtwork,
                           !isWatched, moviePlays == nil, let rating = imdbRating, !rating.isEmpty,
                           (landscape && privateArtwork || !PosterArtwork.bakesRatings(forID: id)) {
                            HStack(spacing: 2) {
                                Image(systemName: "star.fill").font(.system(size: 8))
                                Text(rating).font(.system(size: 10, weight: .semibold))
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5).padding(.vertical, 2)
                            // glass-Browse: the on-poster badge alpha (never the poster image itself), so
                            // the rating badge reads as VortX chrome instead of a flat black pill.
                            // SCRIM, not lift: this badge sits ON the poster art with a WHITE label, so its
                            // job is to hold the artwork back, not to rise off it. `.lift` would drag a
                            // 72%-alpha mid veil over bright art and cost the white label its contrast. The
                            // tvOS twin (SharedUI) reaches the same place via `opaqueTVFill`, which is pinned
                            // to `.scrim`; iOS renders the real glass, so it has to say so explicitly.
                            .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat,
                                        tone: .scrim, role: .badge)
                            .padding(5)
                        }
                    }
                    .overlay(alignment: .topLeading) {
                        CWStatusBadge(decoration: watching).padding(.top, landscape && !privateArtwork ? 28 : 0)
                    }
                    .overlay(alignment: .bottomTrailing) {
                        // Continue Watching: the resume timecode ("1:03") sits just above the progress
                        // stripe so the card says where playback picks up, not only how far it got.
                        if watching?.showsTimecode != false, let resumeSeconds, let timecode = resumeTimecode(resumeSeconds) {
                            Text(timecode)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(.white)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                // glass-Browse: same on-poster badge alpha as the rating badge above, and
                                // `.scrim` for the same reason: white timecode laid straight on poster art.
                                .vortxGlass(in: Capsule(), fillAlpha: VortXGlass.badgeFillAlpha, shadow: .flat,
                                            tone: .scrim, role: .badge)
                                .padding(5)
                                // Lift clear of the 4pt progress stripe pinned to the very bottom.
                                .padding(.bottom, 4)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        // Watched check badge (#111, exact mirror of tvOS PosterCard's treatment): a filled
                        // accent checkmark in the topTrailing corner. The whole poster dims to 55% below.
                        if isWatched, moviePlays == nil {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.title3).foregroundStyle(Theme.Palette.accent)
                                .padding(6).shadow(radius: 3)
                                .accessibilityLabel("Watched")
                        }
                    }
                    .opacity(isWatched ? 0.55 : 1)   // mirror tvOS: a watched poster (and its badges) reads at 55%
                    .opacity(dimHomeArtwork ? 0.62 : 1)
                    .overlay(alignment: .topTrailing) {
                        if let moviePlays { MovieWatchBadge(count: moviePlays) }
                    }
                if !isWatched, progress > 0.01 {
                    // A rounded progress track inset from the card edges (a capsule, not a square-cornered
                    // bar flush to the rounded poster) so it reads as an intentional part of the card.
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.black.opacity(0.45))
                            Capsule().fill(Theme.Palette.accent)
                                .frame(width: max(4, geo.size.width * progress))
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 6)
                    .padding(.bottom, 6)
                }
            }
            .frame(width: cardW, height: cardH)
            // Styled grid/rail Buttons own the resting/focus lift. Plain detail/person Buttons
            // keep this original depth, so consolidating one owner does not flatten those surfaces.
            .shadow(color: .black.opacity(hasExternalLift ? 0 : 0.28),
                    radius: hasExternalLift ? 0 : 10, y: hasExternalLift ? 0 : 5)
            // The title label is hidden when the user turns off poster labels in Poster Style (default:
            // shown). The caption (Upcoming Episodes "S2E5 · Jun 30") is a functional date, not a title, so
            // it stays visible even with labels hidden.
            if !presentation.hidesLabels {
                Text(verbatim: displayName.addonDisplayText)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1).frame(width: cardW, alignment: .leading)
            }
            if let episode = watching?.episodeLabel {
                Text(verbatim: episode.addonDisplayText).font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true).frame(width: cardW, alignment: .leading)
            }
            if !cinemaFacts.isEmpty {
                Text(verbatim: cinemaFacts.map(\.addonDisplayText).joined(separator: "  ·  "))
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .lineLimit(1).frame(width: cardW, alignment: .leading)
            }
            // Optional secondary caption (Upcoming Episodes: "S2E5 · Jun 30"); absent on every other rail.
            if let caption, !cinemaFacts.contains(caption) {
                Text(verbatim: caption.addonDisplayText)
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1).frame(width: cardW, alignment: .leading)
            }
        }
        // One contiguous tap + long-press target over the whole card (poster, the 6pt gap, and title).
        // Without it the .buttonStyle(.plain) label hit-tests as the UNION of its subview shapes, so the
        // inter-child gap and rounded-corner regions are dead zones that fall through to the adjacent
        // grid cell, the reported "tap a card in row 1, the row-2 item opens". Rectangle (not the
        // poster's RoundedRectangle) so the title and gap are inside the target and corners aren't dead.
            .frame(width: cardW, alignment: .leading)
        .contentShape(Rectangle())
    }

}

/// Live card wrapper. Keeping the observed preference/localization owners here preserves normal app
/// reactivity while allowing the smoke renderer to reuse `CinemaPosterCardBody` without constructing them.
struct PosterCardiOS: View {
    let id: String
    let type: String
    let name: String
    let poster: String?
    var fallbackArt: String? = nil
    var caption: String? = nil
    var imdbRating: String? = nil
    var releaseInfo: String? = nil
    let progress: Double
    var resumeSeconds: Double? = nil
    var isWatched: Bool = false
    var dimHomeArtwork = false
    var moviePlays: Int? = nil
    var onNotInterested: (() -> Void)? = nil
    var privateArtwork = false
    var serverTitleOnly = false
    var watching: CWDisplayDecoration? = nil
    var homeCatalogueShape = HomeCatalogueLayout.RowStyle.Shape.profile
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var l10n = LocalizedMetadataStore.shared
    @EnvironmentObject private var theme: ThemeManager

    var body: some View {
        CinemaPosterCardBody(
            id: id, type: type, name: name, poster: poster, fallbackArt: fallbackArt, caption: caption,
            imdbRating: imdbRating, releaseInfo: releaseInfo, progress: progress, resumeSeconds: resumeSeconds,
            isWatched: isWatched, dimHomeArtwork: dimHomeArtwork, moviePlays: moviePlays,
            onNotInterested: onNotInterested, privateArtwork: privateArtwork,
            serverTitleOnly: serverTitleOnly, watching: watching,
            presentation: .init(
                landscape: watching?.options.art != .poster && homeCatalogueShape.landscape(default: catalogPrefs.landscapeCards),
                width: catalogPrefs.posterWidth,
                radius: catalogPrefs.posterRadius,
                hidesLabels: watching?.hidesLabels(catalogPrefs.hidePosterLabels) ?? catalogPrefs.hidePosterLabels,
                displayName: privateArtwork ? name : (l10n.title(for: id) ?? name),
                displayPoster: privateArtwork ? poster : (l10n.poster(for: id) ?? poster)
            )
        )
    }
}

/// The long-press (`.contextMenu`) actions for a poster, ported from the tvOS `PosterCard.menuItems`.
/// Actions fire straight at the engine (`CoreBridge.shared`), exactly like tvOS; the affected rails
/// (Continue Watching / Library / catalog) refresh on their own when the engine re-emits the changed
/// fields. Rows with no mutation menu can still offer the explicit trailer action.
private struct PosterContextMenu: ViewModifier {
    let item: RailItem
    let menu: iOSPosterMenu
    var restricted = false
    private var id: String { item.id }
    @State private var pendingLibraryRemoval: TrackerLibrarySelection?
    private var catalogPreview: LibraryWatchedMutationPolicy.MetaPreview {
        .init(id: item.id, type: item.type, name: item.name, poster: item.poster)
    }
    /// Opens the title's detail page. On a Continue Watching card a tap RESUMES the remembered stream,
    /// so the menu offers "Details" to reach the detail page instead (to pick a different episode or
    /// source), the touch/Mac twin of what the user expects from a long-press on the tvOS row.
    var onDetails: (() -> Void)? = nil
    var onNotInterested: (() -> Void)? = nil

    func body(content: Content) -> some View {
        content.posterTitleMenu(type: item.type, id: item.id, title: item.name,
                                restricted: restricted || !item.permitsFocusLookup || item.recentFocusID != nil,
                                hasItems: menu != .none, onNotInterested: onNotInterested) { items }
        .trackerLibraryConfirmation($pendingLibraryRemoval, id: id, type: item.type) { routes in
            guard routes == librarySelection(removing: true) else { return }
            TrackerLibrarySelection.$intent.withValue(routes) {
                CoreBridge.shared.removeFromLibraryFromMenu(catalogPreview)
            }
        }
    }

    private func librarySelection(removing: Bool) -> TrackerLibrarySelection {
        let watchedOnly = removing && CoreBridge.shared.library?.catalog.first { $0.id == id }?.previouslyWatched == true
        return .capture(id: id, type: item.type, removing: removing,
                        localOnly: watchedOnly || restricted || !item.permitsFocusLookup || item.recentFocusID != nil)
    }

    @ViewBuilder private var items: some View {
        switch menu {
        case .none:
            EmptyView()
        case .continueWatching:
            if let onDetails {
                Button { onDetails() } label: {
                    Label("Details", systemImage: "info.circle")
                }
            }
            Divider()
            Button(role: .destructive) {
                CoreBridge.shared.removeFromContinueWatching(id: id)
            } label: {
                Label("Remove from Continue Watching", systemImage: "minus.circle")
            }
        case .catalog:
            let routes = librarySelection(removing: false)
            Button {
                guard routes == librarySelection(removing: false), routes.current else { return }
                TrackerLibrarySelection.$intent.withValue(routes) {
                    CoreBridge.shared.addToLibraryFromMenu(catalogPreview)
                }
            } label: {
                Label(routes.menuLabel, systemImage: "plus.circle")
            }
            Button {
                CoreBridge.shared.setCatalogWatched(metaId: id, true, fallbackPreview: catalogPreview)
            } label: {
                Label("Mark as Watched", systemImage: "checkmark.circle")
            }
            Button {
                CoreBridge.shared.setCatalogWatched(metaId: id, false, fallbackPreview: catalogPreview)
            } label: {
                Label("Mark as Unwatched", systemImage: "circle")
            }
        case .library:
            Button {
                CoreBridge.shared.setLibraryItemWatched(id: id, true)
            } label: {
                Label("Mark as Watched", systemImage: "checkmark.circle")
            }
            Button {
                CoreBridge.shared.setLibraryItemWatched(id: id, false)
            } label: {
                Label("Mark as Unwatched", systemImage: "circle")
            }
            Divider()
            let routes = librarySelection(removing: true)
            Button(role: .destructive) {
                guard routes == librarySelection(removing: true), routes.current else { return }
                pendingLibraryRemoval = routes
            } label: {
                Label(routes.menuLabel, systemImage: "trash")
            }
        }
    }
}

// MARK: - Browse-screen chrome helpers (#46 wordmark, #53 scroll quiets the ambient hero)

#if os(iOS)
private struct CompactBrowseWordmark: ViewModifier {
    @Environment(\.cinemaNavigationArtworkInset) private var shellBarHeight

    func body(content: Content) -> some View {
        if shellBarHeight == 0 { content }
    }
}
#endif

extension View {
    /// The accent-tinted brand wordmark in the navigation bar's principal slot, warm-white "Stremio"
    /// with an ember "X", in the serif wordmark face, replacing the plain stock `.navigationTitle`
    /// that fell back to flat white in dark mode (#46). Mirrors the tvOS `HomeView.header` wordmark.
    /// The wide iPad shell already shows the wordmark, so its native bar keeps the page name.
    /// Compact layouts use the wordmark here and retain the page title for Back and accessibility.
    /// `isActive` is the macOS guard: a `.principal` item is hoisted into the shared window titlebar,
    /// and all seven tab screens stay mounted at once (opacity-switched to preserve state), so without
    /// this gate every browse screen stamps its own wordmark and they tile ("StremioX"×4). The
    /// conditional lives *inside* `@ToolbarContentBuilder`, branching the whole view instead would
    /// change the NavigationStack's structural identity and reset its scroll/path on every tab switch.
    @ViewBuilder
    func stremioWordmarkTitle(_ pageTitle: String, isActive: Bool = true, showsPhoneParty: Bool = true) -> some View {
        // navigationTitle itself bridges into the single shared window toolbar on macOS, and with all
        // seven tab screens mounted at once (opacity-switched to preserve state) every browse screen
        // stamps its own title, so NSToolbar crashes inserting duplicate items (EXC_BREAKPOINT in
        // _insertNewItemWithItemIdentifier, the Beta 7 Mac crash). So the WHOLE title+toolbar path is
        // compile-gated to iOS. A compile-time gate (not a runtime branch) leaves the NavigationStack's
        // structural identity unchanged, so there is no scroll/path reset. On macOS the wordmark moves
        // into content (see FeaturedHeroView's macOS overlay); the title is dropped entirely here.
        #if os(iOS)
        navigationTitle(pageTitle)
            .navigationBarTitleDisplayModeInlineCompat()
            .toolbar {
                ToolbarItem(placement: .principal) {
                    if isActive {
                        // Brand lockup: serif "Vort" + the gold vortex mark as the "X" (follows the theme
                        // accent). Sized down for the nav bar; the horizontal padding widens the measured
                        // bounds so the chrome capsule clears the lockup.
                        VortXWordmark(fontSize: 26)
                            .padding(.horizontal, Theme.Space.xs)
                            .accessibilityAddTraits(.isHeader)
                            .modifier(CompactBrowseWordmark())
                    }
                }
                if isActive, showsPhoneParty, UIDevice.current.userInterfaceIdiom == .phone {
                    ToolbarItem(placement: .primaryAction) {
                        WatchPartyBrowseButton(iconOnly: true)
                    }
                }
            }
            // #4 / glass-Browse: a translucent top bar, so the hero and content read as scrolling under
            // a blurred chrome rather than a flat opaque strip. Tinted with the SAME warm VortXGlass fill
            // as the bottom tab bar (VortXGlass.toolbarAppearance()), not a raw system .ultraThinMaterial,
            // so top and bottom chrome read as one glass system. Re-skin only: SwiftUI's
            // `.toolbarBackground` only accepts a ShapeStyle, so the glass tint goes on via the same
            // UIKit appearance-proxy idiom RootTabView already uses for the tvOS tab bar.
            .toolbarBackground(.visible, for: .navigationBar)
        #else
        self
        #endif
    }

    #if os(iOS)
    @ViewBuilder
    func phonePartyTitle(_ title: String) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            stremioWordmarkTitle(title)
        } else {
            self
        }
    }
    #endif

    /// A scroll/drag on a browse screen quiets the ambient hero rotation; the model resumes it after a
    /// spell of inactivity (#53). Implemented as a non-blocking `simultaneousGesture` so it observes
    /// the drag without intercepting the ScrollView's own scrolling.
    @ViewBuilder
    func scrollDismissesHeroRotation(model: FeaturedHeroModel) -> some View {
        // Arm the drag-observer only on iOS. On AppKit a ScrollView-level simultaneousGesture wins click
        // arbitration over the small .plain Buttons in the subtree (download play/icon buttons, hub /
        // streaming / Discover cards) and swallows their clicks. The hero is already quieted on macOS by
        // focus/move interaction, so dropping the gesture there costs nothing and restores card clicks.
        #if os(macOS)
        self
        #else
        simultaneousGesture(
            DragGesture(minimumDistance: 8)
                .onChanged { _ in model.noteInteraction() }
        )
        #endif
    }

    /// `.navigationBarTitleDisplayMode(.inline)` is unavailable on macOS; no-op there.
    @ViewBuilder fileprivate func navigationBarTitleDisplayModeInlineCompat() -> some View {
        #if os(iOS)
        navigationBarTitleDisplayMode(.inline)
        #else
        self
        #endif
    }

    /// macOS pushed/detail views have NO toolbar back button (the whole window NSToolbar is removed to
    /// dodge the Beta 7 crash), so a Mac user had no way to go back and the keyboard did nothing. This
    /// overlays an in-content Back affordance in the top-leading corner AND wires Escape + Cmd-[ to pop the
    /// NavigationStack. iOS keeps the system back button, so this is a no-op there.
    @ViewBuilder func macBackAffordance(reservingSpace: Bool = false) -> some View {
        #if os(macOS)
        modifier(MacBackAffordance(reservingSpace: reservingSpace))
        #else
        self
        #endif
    }
}

/// A push whose destination carries the Mac in-content Back button and Escape / Cmd-[ (the Mac window has
/// no toolbar back button; the VortX top bar replaces it), so a nested settings page can always be left.
/// Identical to `NavigationLink` on iPhone / iPad.
struct PushLink<Label: View, Destination: View>: View {
    private let destination: Destination
    private let label: Label
    init(@ViewBuilder destination: () -> Destination, @ViewBuilder label: () -> Label) {
        self.destination = destination()
        self.label = label()
    }
    var body: some View {
        NavigationLink { destination.macBackAffordance() } label: { label }
    }
}

extension PushLink where Label == Text {
    init(_ titleKey: LocalizedStringKey, @ViewBuilder destination: () -> Destination) {
        self.init(destination: destination) { Text(titleKey) }
    }
}

#if os(macOS)
/// The macOS in-content Back button + Escape / Cmd-[ shortcuts, factored into a modifier so it can read
/// `@Environment(\.dismiss)` (which pops the enclosing NavigationStack on a `navigationDestination`-pushed
/// view). The shortcut buttons are zero-size + hidden so they only register the key equivalents.
private struct MacBackAffordance: ViewModifier {
    @Environment(\.dismiss) private var dismiss
    let reservingSpace: Bool

    @ViewBuilder private func withBackButton(_ content: Content) -> some View {
        if reservingSpace {
            VStack(alignment: .leading, spacing: 0) {
                backButton
                content
            }
        } else {
            content.overlay(alignment: .topLeading) { backButton }
        }
    }

    func body(content: Content) -> some View {
        withBackButton(content)
            .navigationBarBackButtonHidden(true)
            .background(
                // Hidden key-equivalent buttons: Escape and Cmd-[ both pop, matching macOS conventions.
                Group {
                    Button("") { dismiss() }.keyboardShortcut(.cancelAction).hidden()
                    Button("") { dismiss() }.keyboardShortcut("[", modifiers: .command).hidden()
                }
                .frame(width: 0, height: 0)
            )
    }

    private var backButton: some View {
        Button { dismiss() } label: {
            Label("Back", systemImage: "chevron.backward")
                .labelStyle(.titleAndIcon)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(.white)
                .vortxGlassInk()
                .padding(.horizontal, Theme.Space.sm)
                .padding(.vertical, 6)
                .vortxNavigationGlass(in: Capsule(), shadow: .disc)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .padding(.leading, Theme.Space.md)
        .padding(.top, Theme.Space.md)
    }
}
#endif

/// Cross-version empty state (ContentUnavailableView is iOS 17+; the deployment target is 16). An
/// optional `cta` adds a primary action button below the message so empty states across the browse
/// screens share one layout + button treatment (#44).
struct ContentUnavailableViewCompat: View {
    let title: String; let systemImage: String; let message: String
    /// Optional call to action: the button title plus its tap handler. nil = no button (the default).
    var cta: (title: String, action: () -> Void)? = nil
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    var body: some View {
        VStack(spacing: Theme.Space.md) {
            Image(systemName: systemImage).font(.system(size: 48)).foregroundStyle(Theme.Palette.textTertiary)
            Text(title).font(Theme.Typography.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
            Text(message).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center)
            if let cta {
                Button(cta.title, action: cta.action).buttonStyle(PrimaryActionStyle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, Theme.Space.xl)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }
}
