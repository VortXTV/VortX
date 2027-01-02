import SwiftUI
#if os(tvOS)
import UIKit
#endif

extension TVSettingsCategory: SettingsSectionItem {
    var mayHide: Bool {
        switch self {
        case .account, .backupAbout: return false
        default: return true
        }
    }
}

/// Settings: who you're signed in as, the embedded streaming-server status, subtitles, and app info.
/// Mirrors the official tvOS app's Settings sections, on the StremioX design system.
struct SettingsView: View {
    @EnvironmentObject private var account: StremioAccount
    // VortX-sync account (api.vortx.tv): the identity that mints the moat token which un-gates the Singularity
    // SERVE read. The Singularity toggle gates on THIS, not the Stremio `account` -- a Stremio-only sign-in
    // mints no token, so the toggle must require the VortX sign-in that the helper text already names.
    @EnvironmentObject private var vortxSync: VortXSyncManager
    @VisibleCore private var core   // observed only while this tab is on screen (EngineObservation.swift)
    @EnvironmentObject private var theme: ThemeManager
    @ObservedObject private var updates = UpdateChecker.shared
    @FocusState private var updateCheckFocused: Bool
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @EnvironmentObject private var profiles: ProfileStore
    @State private var serverOnline: Bool?
    @State private var serverStatusOwner = StreamingServerConnectionPolicy.StatusOwner()
    /// Empty shows the category landing page. A query searches every section, across all categories.
    @State private var settingsQuery = ""
    @Environment(\.simpleViewOptions) private var simpleViewOptions
    @Environment(\.simpleViewVisit) private var simpleViewVisit
    @State private var showAllSettings = false
    @AppStorage(SettingsSectionLayout<TVSettingsCategory>.key) private var sectionLayout = SettingsSectionLayout<TVSettingsCategory>()
    @AppStorage("stremiox.hdrToneMapMode") private var hdrToneMapMode = "auto"   // auto / on / off
    // Match Frame Rate: HDRDisplayMode owns both the key and the display-mode behavior it drives, so the key
    // string lives there rather than being duplicated as a literal across the Settings screens.
    @AppStorage(HDRDisplayMode.matchFrameRateKey) private var matchFrameRate = HDRDisplayMode.defaultMatchFrameRate
    @State private var editingProfile: UserProfile?
    /// In-app UI language (tvOS had no picker before). "system" follows the Apple TV language.
    @State private var langSelection: String = AppLanguage.current ?? "system"
    @State private var showLangRestart = false
    // Diagnostic-log export over the LAN: the QR overlay flag + the started (url, qr) payload.
    @State private var showDiagExport = false
    // Clear Continue Watching (Advanced): a durable, tombstoned bulk clear needs an explicit confirm.
    @State private var showClearCWConfirm = false
    @State private var diagExport: (url: String, qr: Image)?
    // True while the LAN listener + QR are being generated: the sheet shows a spinner instead of a blank
    // screen, then publishes the QR when startAsync() resolves (fixes the first-open-blank race).
    @State private var diagExportGenerating = false
    // Per-tab bar visibility (#117): the four hideable tabs, one key each (TabBarPrefs). Home,
    // Add-ons, and Settings have no toggle so the app can never lose its anchor or this screen.
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false
    // Ambient screen (AmbientIdle): this television only, off until turned on.
    @AppStorage(AmbientIdle.enabledKey) private var ambientEnabled = AmbientIdle.enabledDefault
    @AppStorage(AmbientIdle.delayKey) private var ambientDelayMinutes = AmbientIdle.delayDefaultMinutes
    @AppStorage(AmbientIdle.genericArtKey) private var ambientGenericArt = AmbientIdle.genericArtDefault
    @AppStorage(TabBarPrefs.hideDiscover) private var hideDiscoverTab = false
    @AppStorage(TabBarPrefs.hideLibrary) private var hideLibraryTab = false
    @AppStorage(TabBarPrefs.hideSearch) private var hideSearchTab = false
    // Top Shelf mirror of Continue Watching (the tvOS Home screen row). The writer reads this same key,
    // and the change handler below republishes so a toggle takes effect without waiting for a re-seed.
    @AppStorage(TopShelfSnapshotWriter.showKey) private var topShelfCW = TopShelfSnapshotWriter.showDefault
    // The same Continue Watching key as stored, nil while never set: the default of the recommended setting follows
    // a Hide stored there. Then the shelf's two other synced settings, through the writer's own keys.
    @AppStorage(TopShelfSnapshotWriter.showKey) private var topShelfCWStored: Bool?
    @AppStorage(TopShelfSnapshotWriter.showRecommendedKey) private var topShelfRecommended: Bool?
    @AppStorage(TopShelfSnapshotWriter.styleKey) private var topShelfStyle = TopShelfSnapshot.Layout.spotlight.rawValue
    // Bumped when a PIN profile's shelf choice is stored. That choice lives under a per-profile key no @AppStorage
    // observes, so the row reads this to redraw with the value just stored.
    @State private var topShelfPinRevision = 0
    @AppStorage("vortx.collections.refreshCadence") private var hubCadence = "daily"
    @AppStorage("vortx.detail.showFinancials") private var showFinancials = true
    @AppStorage("vortx.spoilerBlur") private var spoilerBlur = true
    // Spoiler-safe mode (SourcePreferences.spoilerSafeKey) supersets the legacy thumbnail-only blur: the ONE
    // visible row below drives both keys together so the detail views' `(spoilerSafe || spoilerBlur)` gate has
    // a single source of truth (no leftover legacy default-on blur when the user turns spoiler-safe off).
    @AppStorage(SourcePreferences.spoilerSafeKey) private var spoilerSafe = SourcePreferences.defaultSpoilerSafe
    @AppStorage(SubtitleStyle.Key.font) private var subFont = SubtitleStyle.defaultFont
    @AppStorage(SubtitleStyle.Key.size) private var subSize = SubtitleStyle.defaultSize
    @AppStorage(SubtitleStyle.Key.sizeScale) private var subSizeScale = 1.0
    @AppStorage(SubtitleStyle.Key.color) private var subColor = SubtitleStyle.defaultColor
    @AppStorage(SubtitleStyle.Key.brightness) private var subBrightness = SubtitleStyle.defaultBrightness
    @AppStorage(SubtitleStyle.Key.background) private var subBackground = SubtitleStyle.defaultBackground
    @AppStorage(TrackPreferences.Key.forced) private var prefForced = TrackPreferences.ForcedPolicy.forced.rawValue
    @AppStorage(TrackPreferences.Key.audio) private var prefAudioLang = TrackPreferences.deviceLanguages.first ?? "en"
    @AppStorage(TrackPreferences.Key.subtitle) private var prefSubLang = TrackPreferences.deviceLanguages.first ?? "en"
    @AppStorage(TrackPreferences.Key.subOnlyPreferred) private var subOnlyPreferred = false
    @AppStorage(TrackPreferences.Key.preferAddonSubtitles) private var preferAddonSubtitles = false
    @AppStorage(TrackPreferences.Key.autoSubtitleTiming) private var autoSubtitleTiming = SubtitleTimingContract.AUTO_TIMING_DEFAULT
    @AppStorage(PGSOCRPolicy.overrideKey) private var recogniseImageSubtitles = true
    // When "1", the audio language chain mirrors the subtitle chain (the audio pickers hide); "0" = independent.
    @AppStorage("stremiox.matchAudioSub") private var matchAudioSubRaw = "0"
    @AppStorage(PlaybackSettings.Key.directLinksOnly) private var directLinksOnly = false
    @AppStorage(PlaybackSettings.Key.customMpvOptions) private var customMpvOptions = ""
    @AppStorage(VXProbe.defaultsKey) private var probeLogging = false   // gated diagnostic logging + heartbeat
    @AppStorage(PerformanceMode.overrideKey) private var perfMode = "auto"
    @AppStorage(BrowseRendering.lightKey) private var lightweightBrowsing = false
    @AppStorage(BrowseRendering.ambientKey) private var ambientEffects = "auto"
    @AppStorage(BrowseRendering.delayKey) private var trailerDelay = "auto"
    @AppStorage(BrowseRendering.framingKey) private var trailerFraming = "fill"
    @AppStorage(BrowseRendering.focalKey) private var trailerFocal = "center"
    @AppStorage(VisualEffects.backdropKey) private var effectsBackdrop = VisualEffects.auto
    @AppStorage(VisualEffects.glassKey) private var effectsGlass = VisualEffects.auto
    @AppStorage(VisualEffects.motionKey) private var effectsMotion = VisualEffects.auto
    @AppStorage(VisualEffects.artworkKey) private var effectsArtwork = VisualEffects.auto
    @AppStorage(AudioOutputMode.key) private var audioOutput = AudioOutputMode.auto.rawValue
    @AppStorage(PlaybackSettings.Key.videoUpscaling) private var videoUpscaling = PerformanceMode.isConstrainedDevice
        ? VideoUpscaling.performance.rawValue : VideoUpscaling.standard.rawValue
    // Streaming/seek cache budget, raw byte count (0 = Off, -1 = Unlimited). Int-typed @AppStorage; Int
    // is 64-bit on Apple TV, so the byte budgets are exact.
    @AppStorage(DiskCacheSetting.key) private var diskCacheBytes = 0   // Off by default, matching DiskCacheSetting.storedBytes; the cache is opt-in
    @AppStorage("stremiox.seekStep") private var seekStep = "10"   // skip step in seconds, shared with the player
    @AppStorage(PlayerEngineRouter.overrideKey) private var playerEngine = PlayerEngineRouter.Override.auto.rawValue
    // Dolby Vision for MKV (Beta): in-app remux -> AVPlayer. Stored as an OPTIONAL Bool on purpose. The key is
    // ABSENT until the viewer touches the row, and the router's absent-key default is ON for a DV-capable
    // display (PlayerEngineRouter.dvRemuxEnabled). A plain `= false` binding therefore rendered "Off" on a
    // virgin Apple TV while the remux lane was actually running: the row lied, and a viewer "turning it on"
    // wrote a real Off that killed Dolby Vision fleet-silently. nil = never set, so render what the ROUTER
    // resolves (see dvRemuxSelection); a set value is the user's own answer and is shown verbatim.
    @AppStorage(PlayerEngineRouter.dvRemuxKey) private var dvRemuxStored: Bool?
    /// The "Play in" menu, resolved once per appearance (see refreshExternalPlayerChoices).
    @State private var externalPlayerChoices: [(String, String)] = []
    @State private var autoSkipDelaySeconds = AutoSkipSettings.delaySeconds()
    // Trailer language (D11): the ISO-639-1 code the trailer picker prefers when choosing the YouTube id. Empty
    // = follow the app UI language (the default). Read by TMDBClient.preferredTrailerLanguages / trailerLanguageBaseCode.
    @AppStorage("stremiox.trailerLanguage") private var trailerLanguage = ""
    @AppStorage(CommunityTrickplay.settingKey) private var communityTrickplay = true  // share/fetch scrub previews
    // Give-to-get master switch: contribute + consume the whole community data pool. Default ON. Off = out of
    // the pool entirely (no contribute, no consume of any moat feature). See MoatConsent.
    @AppStorage(MoatConsent.key) private var moatContribute = true
    // "Singularity" community source index SERVE opt-in (per device). Default ON; requires sign-in to use.
    @AppStorage(SourceIndexClient.serveKey) private var singularityServe = true
    @AppStorage(SkipTimestampService.providerKey) private var skipProvider = "both"
    @AppStorage(ExternalPlayers.defaultKey) private var defaultExternalPlayer = ""   // "" == built-in libmpv
    // Stremio mirror (account-owns-everything): default OFF = VortX keeps its own copy of each category;
    // ON = VortX tracks Stremio (adds and removes) for that category.
    @AppStorage(MirrorSettings.addonsKey) private var mirrorAddons = false
    @AppStorage(MirrorSettings.libraryKey) private var mirrorLibrary = false
    @AppStorage(MirrorSettings.continueWatchingKey) private var mirrorCW = false
    @ObservedObject private var sourcePrefs = SourcePreferences.shared
    @ObservedObject private var pinStore = SourcePinStore.shared
    // Autoplay trailers (the "hero" master switch): the autoplay trailer in the featured hero /
    // detail hero. Default ON. SAME key the iOS/Mac view binds. Read by the hero + trailer paths.
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @AppStorage("stremiox.trailerAutoplaySound") private var trailerAutoplaySound = true
    @AppStorage("stremiox.trailerAutoplayOrder") private var trailerAutoplayOrder = "any"
    @AppStorage("stremiox.trailerAutoplayTeasersOnly") private var trailerAutoplayTeasersOnly = false
    // Auto-add watched to Library (D8): a title is added to the Library once ~60s of it has played.
    // Default ON. SAME key iOS/Mac binds; read at the 60s progress tick in the player.
    @AppStorage("stremiox.autoAddLibrary") private var autoAddLibrary = true
    /// "Still watching?" prompt (#200): default ON = current behavior. Off disables both the idle-timeout
    /// guard and the binge-boundary guard in TVPlayerView (and PlayerScreen, same key), so playback never
    /// pauses to ask and auto-advance always proceeds straight through. SAME key iOS/Mac binds.
    @AppStorage("vortx.stillWatchingPrompt") private var stillWatchingPromptEnabled = true
    @AppStorage(BadSourceAutoRetrySetting.key) private var badSourceAutoRetry = BadSourceAutoRetrySetting.defaultEnabled
    @AppStorage("vortx.stillWatchingAfterEpisodes") private var stillWatchingAfterEpisodes = 4
    /// Time label and Show clock: the time beside the progress bar (Total, Time left or Ends at) and the time of
    /// day on the player bar. Kept on this device under the same keys as iPhone, iPad, Mac, Android and the web
    /// (PlayerTimeLabel.swift). Apple TV has no press and hold, so its hold speed row lives on the other screens.
    @AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode) private var timeLabelModeRaw = PlayerTimeLabelCore.defaultMode.rawValue
    @AppStorage(PlayerTimeLabelCore.Keys.showClock) private var showPlayerClock = PlayerTimeLabelCore.defaultShowClock
    /// Use a game controller: a controller's buttons in the player. Off by default and kept on this device under the
    /// same key as Android and the web (ControllerActionTable). The description names the buttons of the
    /// controller in use, read when it shows and whenever a controller connects or disconnects.
    @AppStorage(ControllerActionTable.settingKey) private var controllerEnabled = ControllerActionTable.settingDefault
    @State private var controllerFamily: ControllerGlyphFamily?
    // Default player volume 0-100 (D5): the level a new playback starts at. The in-player volume slider
    // writes this same key, so the last level persists; this picker sets it explicitly. SAME key as iOS/Mac.
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0
    // Compact source rows (#117): parsed quality line instead of the raw release name. SAME key as iOS/Mac.
    @AppStorage("vortx.streams.compactLabels") private var compactStreamLabels = false
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    // Remember filters: the source list's chips carry to the next title for this profile on this device.
    // Device-local (SettingsBackup.deviceLocalKeys). SAME key iOS/Mac and Android bind.
    @AppStorage(SourceQuickFilterMemory.enabledKey) private var rememberQuickFilters = true
    /// Deterministic Down-chain insurance across the three top account rows so the spatial focus
    /// engine cannot skip Log Out (it stranded far-right before 80fb9d2 and the owner could not reach it).
    private enum AccountFocus: Hashable { case vortx, importStremio }
    @FocusState private var accountFocus: AccountFocus?

    private var settingsNavigation: some View {
        NavigationStack {
            settingsLanding
                .background(TVTabStackAnchor(tab: 5))
                .navigationDestination(for: TVSettingsCategory.self) { category in
                    settingsCategoryPage(category)
                }
                .navigationDestination(for: TVSettingsSearch.Destination.self) { destination in
                    settingsSearchPage(destination)
                }
        }
        .onValueChange(of: simpleViewVisit) { _ in
            settingsQuery = ""
            showAllSettings = false
        }
        .onValueChange(of: simpleViewOptions.simple) { _ in
            settingsQuery = ""
            showAllSettings = false
        }
        .onValueChange(of: showAllSettings) { _ in
            if simpleViewOptions.simple { settingsQuery = "" }
        }
        .onChange(of: profiles.activeID) { settingsQuery = "" }
        .onChange(of: account.credentialBoundaryGeneration) { settingsQuery = "" }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in
            settingsQuery = ""
        }
    }

    var body: some View {
        settingsNavigation
        .fullScreenCover(isPresented: $showDiagExport, onDismiss: {
            VXDiagExport.shared.stop()
            diagExport = nil
            diagExportGenerating = false
        }) {
            diagExportSheet
        }
        // Track-language and subtitle-style edits belong to the ACTIVE profile: fold every
        // flat-key change back into it (the captureTheme pattern, RootTabView does the same for
        // the theme). The equality guard inside capturePlayback stops a profile switch's own
        // flat-key writes from echoing back as roster edits.
        .onChange(of: prefAudioLang) { StreamRanking.invalidateCaches(); ProfileStore.shared.capturePlayback() }
        .onChange(of: prefSubLang) { if matchAudioSubRaw == "1", prefAudioLang != prefSubLang { prefAudioLang = prefSubLang }; ProfileStore.shared.capturePlayback() }
        .onChange(of: matchAudioSubRaw) { if matchAudioSubRaw == "1", prefAudioLang != prefSubLang { prefAudioLang = prefSubLang } }
        .onChange(of: prefForced) { ProfileStore.shared.capturePlayback() }
        .onChange(of: subFont) { ProfileStore.shared.capturePlayback() }
        .onChange(of: subSize) { ProfileStore.shared.capturePlayback() }
        .onChange(of: subColor) { ProfileStore.shared.capturePlayback() }
        .onChange(of: subBrightness) { ProfileStore.shared.capturePlayback() }
        .onChange(of: subBackground) { ProfileStore.shared.capturePlayback() }
        // Source-ranking taste AND the 13 stream filters are per-profile, but they bind DIRECTLY to
        // the SourcePreferences singleton (no @AppStorage mirror), so without a capture a filter
        // edit lived ONLY in the flat keys: the roster stayed nil and the first profile switch's
        // resetUnset apply wiped it (b176 review finding). ONE aggregate trigger instead of a
        // per-field chain: rankingSignature already folds every ranking/filter knob (type order,
        // add-on order, all 13 filters) into a single string by design, so any change re-fires it,
        // and 13 chained onChange modifiers blew this body's type-check budget (b176 gate). The
        // equality guard inside capturePlayback keeps a switch's own reload() echo from becoming a
        // roster edit unless it genuinely materializes new values.
        .onChange(of: sourcePrefs.playbackSignature) { ProfileStore.shared.capturePlayback() }
        .onAppear {
            refreshExternalPlayerChoices()   // canOpenURL probes, once per appearance
        }
        // I-settings: ONE centralized hook records every preference write on the [settings] channel (see
        // SettingsChangeLog), only while this tab is on screen. This covers all the @AppStorage controls without
        // ~120 scattered .onChange modifiers, which would also blow this body's type-check budget.
        .modifier(SettingsChangeRecorder())
        .task {
            // Live server monitor that NEVER gives up. The embedded server cold-starts well after
            // launch on a real Apple TV (node boots while the engine and sync are also busy), and
            // the old 24-second window could expire first, showing "Offline" until a relaunch.
            // Retries fast while offline, keeps the badge fresh once up; restarts on each visit.
            while !Task.isCancelled {
                if effectiveDirectLinksOnly {
                    serverOnline = nil
                    try? await Task.sleep(for: .seconds(12))
                    continue
                }
                let online = await refreshServerStatus()
                try? await Task.sleep(for: .seconds(online ? 12 : 3))
            }
        }
    }

    // MARK: Category navigation

    @MainActor @discardableResult private func refreshServerStatus() async -> Bool {
        await StremioServer.refreshStatus(serverStatusOwner, enabled: { !effectiveDirectLinksOnly }) { serverOnline = $0 }
    }

    private var settingsLanding: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Settings").screenTitleStyle()
                RestartAppButton()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .focusSection()
                searchSection
                SettingsSectionControls(layout: $sectionLayout, showAll: $showAllSettings, searching: isSearching)
                    .focusSection()
                if isSearching {
                    let destinations = settingsSearch?.matches(settingsQuery) ?? []
                    if destinations.isEmpty && matchingSettingsSections.isEmpty { noSettingsMatchSection }
                    ForEach(destinations, id: \.self) { destination in
                        NavigationLink(value: destination) {
                            Label(searchTitle(destination.action), systemImage: "arrow.right.circle")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(Theme.Space.md)
                        }
                        .buttonStyle(RowFocusStyle())
                    }
                    ForEach(matchingSettingsSections, id: \.self) { id in
                        settingsSection(id)
                    }
                } else {
                    settingsCategories
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
    }

    /// Native links keep remote Back and focus restoration on the existing navigation stack.
    private var settingsCategories: some View {
        let sectionLayout = simpleViewOptions.settingsLayout(self.sectionLayout, showingAll: showAllSettings,
                                                             keep: [.playback, .audioSubtitles])
        return VStack(alignment: .leading, spacing: Theme.Space.md) {
            ForEach(sectionLayout.sections(showingAll: showAllSettings)) { category in
                NavigationLink(value: category) {
                    HStack(spacing: Theme.Space.md) {
                        Image(systemName: category.systemImage)
                            .font(Theme.Typography.cardTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .frame(width: 46)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: Theme.Space.xs) {
                            Text(category.title)
                                .font(simpleViewOptions.comfortable ? Theme.Typography.body.bold() : Theme.Typography.cardTitle)
                                .foregroundStyle(Theme.Palette.textPrimary)
                            Text(category.summary)
                                .font(simpleViewOptions.comfortable ? Theme.Typography.body : Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                        Spacer(minLength: 0)
                        if sectionLayout.pinned.contains(category) {
                            Image(systemName: "pin.fill")
                                .foregroundStyle(Theme.Palette.textPrimary)
                                .accessibilityHidden(true)
                        }
                        Image(systemName: "chevron.forward")
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .accessibilityHidden(true)
                    }
                    .padding(Theme.Space.lg)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(RowFocusStyle())
                .accessibilityLabel(category.title)
                .accessibilityValue(sectionLayout.pinned.contains(category) ? String(localized: "Pinned") : "")
                .accessibilityHint(category.summary)
            }
        }
        .focusSection()
    }

    private func settingsCategoryPage(_ category: TVSettingsCategory) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text(category.title).screenTitleStyle()
                ForEach(category.sections, id: \.self) { id in
                    settingsSection(id)
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
    }

    // Keep routing type-erased like section(); avoid a sixteen-case opaque SwiftUI return type.
    // Both navigation and global search reuse the same controls, bindings and presentation owners.
    private func settingsSection(_ id: SettingsSearchSection) -> AnyView {
        switch id {
        case .profiles: return AnyView(profilesSection)
        case .account: return AnyView(accountSection)
        case .stremioMirror: return AnyView(stremioMirrorSection)
        case .playback: return AnyView(playbackSection)
        case .downloads: return AnyView(downloadsSection)
        case .notifications: return AnyView(notificationsSection)
        case .streams: return AnyView(streamsSection)
        case .community: return AnyView(communitySection)
        case .server: return AnyView(serverSection)
        case .tabBar: return AnyView(tabBarSection)
        case .appearance: return AnyView(appearanceSection)
        case .audioSubtitle: return AnyView(audioSubtitleSection)
        case .subtitle: return AnyView(subtitleSection)
        case .advanced: return AnyView(advancedSection)
        case .backup: return AnyView(backupSection)
        case .about: return AnyView(aboutSection)
        }
    }

    // MARK: Settings search

    /// The normalized query determines whether the landing page shows categories or global results.
    private var trimmedSettingsQuery: String {
        SettingsSearchSection.normalizedQuery(settingsQuery)
    }

    /// Whether the user is actively filtering. An empty (or whitespace-only) field is treated as no filter.
    private var isSearching: Bool { !trimmedSettingsQuery.isEmpty }

    /// Search starts from the complete section inventory, independently of the category routes.
    private var matchingSettingsSections: [SettingsSearchSection] {
        SettingsSearchSection.matchingSections(for: settingsQuery)
    }

    private var settingsSearch: TVSettingsSearch? {
        TVSettingsSearch(profileID: profiles.active?.id, accountGeneration: account.credentialBoundaryGeneration,
                         vortxGeneration: CredentialScopeRegistry.shared.capture().generation,
                         unlocked: !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil,
                         isKids: profiles.active?.isKids != false || ProfileStore.activeIsKids(),
                         canAddServer: MediaServerOwner.current != nil, shipsTopShelf: Self.shipsTopShelf)
    }

    private func searchTitle(_ action: TVSettingsSearch.Action) -> String {
        switch action {
        case .topShelf: return String(localized: "Top Shelf")
        case .addServer: return String(localized: "Add a server")
        case .watchParty: return String(localized: "Watch Party")
        case .subtitleTiming: return SubtitleTimingContract.S_NAME.text
        case .subtitleStyle: return String(localized: "Subtitle Style")
        }
    }

    // Keep the query on the landing page. Remote Back pops only the control.
    @ViewBuilder private func settingsSearchPage(_ destination: TVSettingsSearch.Destination) -> some View {
        if isSearching, settingsSearch?.admits(destination) == true {
            switch destination.action {
            case .addServer:
                MediaServersSettingsView(addFirst: true)
            case .topShelf:
                searchControl { section("Appearance") { topShelfSettings } }
            case .watchParty:
                searchControl { section("Appearance") { WatchPartySettingsToggle() } }
            case .subtitleTiming:
                searchControl {
                    section("Audio & Subtitles") {
                        Text("To adjust the current track during playback, open Subtitles → Subtitle Settings → Timing. Choose Earlier or Later if available.")
                            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        subtitleTimingControls(isOn: $autoSubtitleTiming, name: SubtitleTimingContract.S_NAME.text,
                                               detail: SubtitleTimingContract.S_DESCRIPTION.text)
                    }
                }
            case .subtitleStyle:
                searchControl { subtitleSection }
            }
        } else {
            Text("This setting is no longer available.")
        }
    }

    private func searchControl<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        ScrollView {
            content()
                .padding(.horizontal, Theme.Space.screenEdge)
                .padding(.vertical, Theme.Space.xl)
        }
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
    }

    /// The focusable search field at the top of Settings. Focusing it opens the tvOS keyboard; typing
    /// filters all sections and the Clear chip (or emptying the field) restores the categories. Sits
    /// on the same settings-card glass as every section so it reads as part of the same surface.
    private var searchSection: some View {
        HStack(spacing: Theme.Space.md) {
            Image(systemName: "magnifyingglass")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textTertiary)
            VortXDialogField(title: "Search settings", text: $settingsQuery)
                .font(Theme.Typography.body)
                .autocorrectionDisabled(true)
                .accessibilityLabel("Search all settings")
            if !settingsQuery.isEmpty {
                Button { settingsQuery = "" } label: {
                    Label("Clear", systemImage: "xmark.circle.fill")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .accessibilityLabel("Clear settings search")
            }
        }
        .padding(Theme.Space.lg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
        .focusSection()
    }

    /// Shown in place of the settings tree when a query matches nothing, so the screen is never blank.
    private var noSettingsMatchSection: some View {
        section("No matches") {
            Text("No settings match \"\(settingsQuery)\".")
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    // MARK: Profiles

    private var profilesSection: some View {
        section("Profiles") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(profiles.profiles) { profile in
                        Button {
                            editingProfile = profile
                        } label: {
                            HStack(spacing: 8) {
                                Text(profile.avatar)
                                Text(profile.name)
                                if profile.hasPin { Image(systemName: "lock.fill") }
                            }
                        }
                        .buttonStyle(ChipButtonStyle(selected: profile.id == profiles.activeID))
                    }
                    Button {
                        editingProfile = ProfilePreferenceCopy.newDraft()
                    } label: {
                        Label("Add Profile", systemImage: "plus")
                    }
                    .buttonStyle(ChipButtonStyle())
                    Button {
                        profiles.requestPicker()
                    } label: {
                        Label("Profiles & Tools", systemImage: "person.2.fill")
                    }
                    .buttonStyle(ChipButtonStyle())
                    .disabled(!profiles.canRequestPicker)
                }
                .padding(.vertical, Theme.Space.xs / 2)
            }
            Text("Select a profile to edit it. Each profile keeps its own look, languages, PIN, and optionally its own Stremio account. A profile with a PIN asks for it before it can be edited.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
        }
        .fullScreenCover(item: $editingProfile) { profile in
            ProfileEditorView(original: profile).vortxDialogSurface()
        }
    }

    // Keep the live sync state with the backup actions, including changes still pending.
    @ViewBuilder private var backupStatus: some View {
        if let warning = vortxSync.syncWarningMessage {
            Label(warning, systemImage: "exclamationmark.icloud.fill")
                .foregroundStyle(.orange)
                .font(Theme.Typography.body.weight(.semibold))
            NavigationLink { SyncSettingsView() } label: {
                Text(vortxSync.accountSignInAgainRequired ? "Sign in again" : "Review sync")
            }
            .buttonStyle(PrimaryActionStyle())
        } else if vortxSync.hasCompletedFirstSync {
            HStack(spacing: Theme.Space.md) {
                Image(systemName: "checkmark.icloud.fill")
                    .font(.system(size: 40)).foregroundStyle(Theme.Palette.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(MoveSeeding.backedUpLine(
                        synchronizationIsComplete: vortxSync.synchronizationIsComplete,
                        pendingSettingsMessage: vortxSync.pendingSettingsMessage
                    ))
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text(MoveSeeding.lastSyncLine(vortxSync.lastSyncAt))
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
                Spacer(minLength: 0)
            }
        } else if vortxSync.isSignedIn {
            Text(MoveSeeding.backedUpLine(
                synchronizationIsComplete: false,
                pendingSettingsMessage: vortxSync.pendingSettingsMessage
            ))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Button {
                Task { @MainActor () async -> Void in _ = await vortxSync.pushThisDeviceForSyncNow() }
            } label: {
                Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
            }
            .buttonStyle(PrimaryActionStyle())
        } else {
            Label(MoveSeeding.headline, systemImage: "icloud")
                .font(Theme.Typography.body.weight(.semibold))
                .foregroundStyle(Theme.Palette.textPrimary)
            Text(MoveSeeding.message)
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            NavigationLink { LoginView(account: account) } label: {
                Label("Sign in / Create account", systemImage: "person.crop.circle")
            }
            .buttonStyle(PrimaryActionStyle())
        }
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        section(String(localized: "Account")) {
            // The whole account block is one focus section so Down keeps stepping DOWN through its
            // stacked rows instead of leaving after the first hit. Every focusable row (including the
            // Log Out button below) is left-aligned and full-width, so the spatial focus engine's
            // downward beam stays in-column and never skips a row.
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                // LEAD with the VortX account: the app's own identity, shown prominently at the very top.
                // Its state is `vortxSync` (api.vortx.tv), NOT the Stremio `account`. Stremio, Trakt, and
                // SIMKL are optional and now live behind the Integrations screen.
                if vortxSync.isSignedIn, let vx = vortxSync.account {
                    // Identity is a non-focusable info row; the account/sync row below is the focus target.
                    HStack(spacing: Theme.Space.md) {
                        Image(systemName: "person.crop.circle.fill")
                            .font(.system(size: 52)).foregroundStyle(Theme.Palette.accent)
                        VStack(alignment: .leading, spacing: 6) {
                            Text(vx.email).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                            Text("VortX · @\(vx.username) · end-to-end encrypted sync")
                                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        }
                        Spacer(minLength: 0)
                    }
                    if let warning = vortxSync.syncWarningMessage {
                        Label(warning, systemImage: "exclamationmark.icloud.fill")
                            .font(Theme.Typography.label).foregroundStyle(.orange)
                    }
                    NavigationLink { SyncSettingsView() } label: {
                        if vortxSync.accountSignInAgainRequired {
                            Label("Sign in again", systemImage: "person.crop.circle")
                        } else {
                            Label("VortX account & sync", systemImage: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .focused($accountFocus, equals: .vortx)
                } else {
                    Text("Sign in to VortX to sync your profiles, settings, and library across your devices.")
                        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    // LoginView is VortX-primary (its QR joiner defaults to the VortX account), so it is
                    // labelled and routed as the VortX sign-in, correcting the old "Sign in to your Stremio
                    // account" mislabel that opened this same VortX-primary screen.
                    NavigationLink { LoginView(account: account) } label: {
                        Label("Sign in to VortX", systemImage: "person.crop.circle")
                    }
                    .buttonStyle(PrimaryActionStyle())
                    .focused($accountFocus, equals: .vortx)
                    NavigationLink { SyncSettingsView() } label: {
                        Label("VortX account & sync", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                }
                // Optional imports and services that enrich VortX (Stremio, Trakt, SIMKL, Nuvio).
                NavigationLink { IntegrationsSettingsView() } label: {
                    Label("Integrations", systemImage: "square.stack.3d.up")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                ServiceHealthView.SettingsLink()
                NavigationLink { StremioImportView() } label: {
                    Label("Import from Stremio", systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                .focused($accountFocus, equals: .importStremio)
                NavigationLink { MetadataKeysView() } label: {
                    Label("Metadata (TMDB, MDBList, fanart)", systemImage: "sparkles")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { DebridKeysView() } label: {
                    Label("Debrid services", systemImage: "bolt.horizontal.circle")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { UsenetProviderView() } label: {
                    Label("Usenet provider", systemImage: "network")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                // VortX Lite has no streaming server, so it plays usenet through TorBox only.
                if let note = UsenetProviderCopy.settingsNote {
                    Text(note)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                NavigationLink { NZBIndexerSettingsView() } label: {
                    Label("NZB indexers", systemImage: "newspaper")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { XRDBSettingsView() } label: {
                    Label("Poster artwork (ERDB, ratings)", systemImage: "star.circle")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { IPTVSettingsView() } label: {
                    Label("Live TV (IPTV playlists)", systemImage: "tv")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { MediaServersSettingsView() } label: {
                    Label("Media servers (Plex, Jellyfin, Emby)", systemImage: "externaldrive.connected.to.line.below")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
    }

    // MARK: Stremio mirror

    /// Per-category control of whether VortX mirrors a connected Stremio account. Off (the default) keeps
    /// a VortX copy of each category so a Stremio removal never removes it from VortX; On makes VortX
    /// track Stremio (adds and removes) for that category. Hydration always keeps the VortX-owned set
    /// alive even when signed out of Stremio, independent of these.
    @ViewBuilder private var stremioMirrorSection: some View {
        section(String(localized: "Stremio mirror")) {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                choiceRow(String(localized: "Two-way sync add-ons with Stremio"), [("0", "Off"), ("1", "On")],
                          selection: Binding(get: { mirrorAddons ? "1" : "0" }, set: { mirrorAddons = ($0 == "1") }))
                choiceRow(String(localized: "Mirror library from Stremio"), [("0", "Off"), ("1", "On")],
                          selection: Binding(get: { mirrorLibrary ? "1" : "0" }, set: { mirrorLibrary = ($0 == "1") }))
                choiceRow(String(localized: "Mirror Continue Watching from Stremio"), [("0", "Off"), ("1", "On")],
                          selection: Binding(get: { mirrorCW ? "1" : "0" }, set: { mirrorCW = ($0 == "1") }))
                Text("Off (recommended) is one-way: VortX pulls your Stremio add-ons, library, and Continue Watching in, but never lets Stremio take them back out. Removing an add-on in VortX hides it here only and leaves your Stremio account untouched, your library keeps titles Stremio no longer has, and a resume position never rolls back to an older or finished Stremio copy. On makes VortX track Stremio for that category, so a removal, a rewind, or a finish there applies here too. Your add-ons, library, and Continue Watching always stay even when you are signed out of Stremio.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .focusSection()
        }
    }

    // MARK: Playback

    private var playbackSection: some View {
        section("Playback") {
            if PlayerActionSettings.canEdit {
                NavigationLink { PlaybackCheckView() } label: {
                    Label("Device playback check", systemImage: "play.rectangle.on.rectangle")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            if PlaybackSettings.directLinksOnlyForced {
                directLinksOnlyRow
                    .vortxSettingsCard()
            } else {
                Button { setDirectLinksOnly(!directLinksOnly) } label: {
                    directLinksOnlyRow
                }
                .buttonStyle(RowFocusStyle())
            }
            choiceRow(String(localized: "Audio output"), AudioOutputMode.settingsChoices.map { ($0.settingsTag(selected: audioOutput), $0.label) }, selection: $audioOutput)
                .accessibilityLabel(String(localized: "Audio output"))
                .accessibilityHint(String(localized: "Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture), with the full player controls, and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv."))
            Text(String(localized: "Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture), with the full player controls, and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv."))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Text(AudioOutputMode(rawValue: audioOutput)?.detail ?? "")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Video upscaling"), VideoUpscaling.allCases.map { ($0.rawValue, $0.label) }, selection: $videoUpscaling.manualPlaybackEdit(.scaling))
            Text(VideoUpscaling(rawValue: videoUpscaling)?.detail ?? "")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if VortXCacheShedPolicy.diskCacheSizeSelectionAvailable {
                choiceRow(String(localized: "Streaming cache"),
                          DiskCacheSetting.pickerOptions.map { (String($0.id), $0.label) },
                          selection: Binding(get: { String(diskCacheBytes) },
                                             set: { diskCacheBytes = Int($0) ?? Int(DiskCacheSetting.defaultBytes) }))
            } else {
                HStack {
                    Text("Streaming cache")
                    Spacer()
                    Label(VortXCacheShedPolicy.unavailableDiskCacheState, systemImage: "lock.fill")
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Streaming cache unavailable"))
                .accessibilityValue(VortXCacheShedPolicy.unavailableDiskCacheState)
                .accessibilityHint(VortXCacheShedPolicy.unavailableDiskCacheAccessibilityHint)
            }
            Text(diskCacheFooter)
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Player engine"), PlayerEngineRouter.offeredOverrides.map { ($0.rawValue, $0.label) }, selection: $playerEngine)
            Text("Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture), with the full player controls, and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #if VORTX_AETHER_ENGINE
            AetherPlaybackOptions()
            #endif
            choiceRow(String(localized: "Dolby Vision for MKV (Beta)"), [("0", "Off"), ("1", "On")],
                      selection: dvRemuxSelection)
            Text("Plays Dolby Vision .mkv from debrid via an in-app remux. Experimental; falls back automatically if it fails.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Text("Off forces HDR10 tone-mapping for every Dolby Vision MKV.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Text("Using a Mac for this lives under Streaming Server.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Skip step"), [("10", "10s"), ("15", "15s"), ("30", "30s")], selection: $seekStep)
            choiceRow(String(localized: "Auto-skip intro, recap & credits"),
                      AutoSkipSettings.choices.map { value in
                          (id: String(value), label: AutoSkipSettings.choiceLabels[value] ?? "\(value)s")
                      },
                      selection: Binding(
                          get: { String(Int(autoSkipDelaySeconds)) },
                          set: { value in
                              guard let seconds = Int(value) else { return }
                              autoSkipDelaySeconds = Double(seconds)
                              AutoSkipSettings.setDelaySeconds(Double(seconds))
                          }
                      ))
            Text("The countdown runs only during playback. Off keeps the manual Skip button. Intro and recap choices apply to this profile on this device.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if autoSkipDelaySeconds > 0, let choices = AutoSkipKindToggles(core: core) {
                choices.id(profiles.activeID)
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    .toggleStyle(.switch).tint(Theme.Palette.accent)
            }
            if let timing = IntroPromptControl(core: core) {
                timing.id(profiles.activeID)
            }
            CinemaIntroSettings()
            choiceRow(String(localized: "Skip timestamps source"), [("theintrodb", "TheIntroDB"), ("skipdb", "SkipDB"), ("both", "Both")],
                      selection: $skipProvider)
            NavigationLink { SkipKeysView() } label: {
                Label("Skip database key", systemImage: "checkmark.bubble")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NetworkUseSettings()
            // Autoplay trailers: the master switch for the autoplay trailer in the featured hero /
            // detail hero (the "hero" setting). Default ON. SAME key iOS/Mac binds.
            choiceRow(String(localized: "Autoplay trailers"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { autoplayTrailers ? "1" : "0" }, set: { autoplayTrailers = ($0 == "1") }))
            if autoplayTrailers {
                choiceRow(String(localized: "Autoplay trailer sound"), [("0", "Off"), ("1", "On")],
                          selection: Binding(get: { trailerAutoplaySound ? "1" : "0" }, set: { trailerAutoplaySound = $0 == "1" }))
                choiceRow(String(localized: "Which trailer to play"), [("any", "Any"), ("oldest", "Oldest"), ("latest", "Latest")],
                          selection: $trailerAutoplayOrder)
                choiceRow(String(localized: "Teasers only"), [("0", "Off"), ("1", "On")],
                          selection: Binding(get: { trailerAutoplayTeasersOnly ? "1" : "0" }, set: { trailerAutoplayTeasersOnly = $0 == "1" }))
                choiceRow(String(localized: "Trailer delay"), [
                    ("auto", String(localized: "Auto")), ("1", String(localized: "1 second")),
                    ("3", String(localized: "3 seconds")), ("5", String(localized: "5 seconds")),
                    ("10", String(localized: "10 seconds"))], selection: $trailerDelay)
                choiceRow(String(localized: "Preview framing"), [
                    ("fit", String(localized: "Fit")), ("fill", String(localized: "Fill")),
                    ("zoom", String(localized: "Zoom"))], selection: $trailerFraming)
                if trailerFraming != "fit" {
                    choiceRow(String(localized: "Focal point"), [
                        ("center", String(localized: "Center")), ("top", String(localized: "Top")),
                        ("bottom", String(localized: "Bottom")), ("left", String(localized: "Left")),
                        ("right", String(localized: "Right"))], selection: $trailerFocal)
                }
                Text("Press Play/Pause on a moving preview to expand it. Press Back to return.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                Text("Oldest and Latest use the trailer's publication date. If no trailer matches, the artwork stays visible. You can still play trailers manually.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            // Trailer language (D11): the language the trailer picker prefers when choosing the YouTube id.
            // "App language" (the empty tag, the default) follows the app UI language; a set value becomes the
            // highest-priority trailer language in TMDBClient.preferredTrailerLanguages. Mirrors iOS/Mac.
            choiceRow(String(localized: "Trailer language"), trailerLanguageOptions, selection: $trailerLanguage)
            choiceRow(String(localized: "Play in"), externalPlayerChoices, selection: $defaultExternalPlayer)
            Text(defaultExternalPlayer == VidHubHandoff.name ? VidHubHandoff.explanation
                 : String(localized: "Direct and debrid streams open in your chosen player automatically. Torrents and the built-in player are unaffected."))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if PlayerActionSettings.canEdit {
                NavigationLink { PlayerShortcutSettings() } label: {
                    Label("Remote and keyboard shortcuts", systemImage: "keyboard")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
                NavigationLink { PlayerActionSettings() } label: {
                    Label("Customize player controls", systemImage: "slider.horizontal.3")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            NavigationLink { SeekBarStylePicker() } label: {
                Label("Seek bar style", systemImage: "slider.horizontal.below.rectangle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NavigationLink { SeekPreviewSettings() } label: {
                Label("Seek previews", systemImage: "rectangle.stack")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NavigationLink { HostedPreviewSettings() } label: {
                Label("Your preview server", systemImage: "photo.on.rectangle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            choiceRow(String(localized: "Community scrub previews"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { communityTrickplay ? "1" : "0" }, set: { communityTrickplay = ($0 == "1") }))
            Text("When sharing is enabled, use saved previews for the same movie or episode and contribute missing thumbnails and timing. Different cuts may vary.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            PlayerSoundSettingsLink(core: core)
            // Default player volume (D5): the level a new playback starts at. The in-player volume slider
            // writes the same key, so this also reflects the last level used. Coarse 0/25/50/75/100 steps,
            // plus the exact current level as its own chip when the in-player slider left it off-step (e.g.
            // 60%), so the picker never snap-misreports the real starting level. SAME key as iOS/Mac.
            choiceRow(String(localized: "Default volume"), playerVolumeOptions,
                      selection: Binding(get: { String(Int(playerVolume.rounded())) },
                                         set: { playerVolume = Double(Int($0) ?? 100) }))
            // Auto-add a title to the Library once ~60s of it has played (D8). Default ON. The engine adds it
            // through the account library on the main profile; overlay profiles are skipped. SAME key as iOS/Mac.
            choiceRow(String(localized: "Auto-add watched to Library"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { autoAddLibrary ? "1" : "0" }, set: { autoAddLibrary = ($0 == "1") }))
            Text("Adds a title to your Library once about a minute of it has played, so it is easy to find again.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Automatically retry failed sources"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { badSourceAutoRetry ? "1" : "0" }, set: { badSourceAutoRetry = ($0 == "1") }))
            Text("Retry a failed load and try another eligible source if needed. Turn off to retry or choose a source yourself.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if let choices = EpisodeEndSettings(core: core) {
                choices.id(profiles.activeID)
            }
            WholeEpisodeSettingsLink(core: core)
            PostPlaySettings()
            choiceRow(String(localized: "Still watching prompt"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { stillWatchingPromptEnabled ? "1" : "0" }, set: { stillWatchingPromptEnabled = ($0 == "1") }))
            Text("Pauses and asks if you are still watching after a long idle stretch or many auto-played episodes. Turn off to keep playing.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if stillWatchingPromptEnabled {
                choiceRow(String(localized: "Ask after this many episodes"),
                          [("2", "2"), ("3", "3"), ("4", "4"), ("5", "5"), ("6", "6"), ("8", "8"), ("10", "10")],
                          selection: Binding(get: { String(max(1, stillWatchingAfterEpisodes)) },
                                             set: { stillWatchingAfterEpisodes = Int($0) ?? 4 }))
            }
            choiceRow(PlayerTimeChrome.text("SETTING_TIME_LABEL"),
                      PlayerTimeLabelCore.Mode.allCases.map { (id: $0.rawValue, label: PlayerTimeChrome.modeTitle($0)) },
                      selection: Binding(get: { PlayerTimeLabelCore.parseTimeLabelMode(timeLabelModeRaw).rawValue },
                                         set: { timeLabelModeRaw = $0 }))
            Text(PlayerTimeChrome.text("SETTING_TIME_LABEL_DESCRIPTION"))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(PlayerTimeChrome.text("SETTING_CLOCK"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { showPlayerClock ? "1" : "0" }, set: { showPlayerClock = ($0 == "1") }))
            Text(PlayerTimeChrome.text("SETTING_CLOCK_DESCRIPTION"))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            // The focus engine already moves, chooses and goes back with a controller; this switch adds its other
            // buttons in the player.
            choiceRow(PlayerControllerCopy.toggleLabel, [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { controllerEnabled ? "1" : "0" }, set: { controllerEnabled = ($0 == "1") }))
            Text(PlayerControllerCopy.description(family: controllerFamily, platform: .appleTV))
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityLabel(PlayerControllerCopy.description(family: controllerFamily, platform: .appleTV, spoken: true))
                .onAppear { controllerFamily = PlayerControllerPad.connectedFamily() }
                .onReceive(PlayerControllerPad.changes) { _ in controllerFamily = PlayerControllerPad.connectedFamily() }
        }
    }

    /// Coarse 0/25/50/75/100 volume steps, plus the exact current level as its own chip when the in-player
    /// fine slider left `stremiox.playerVolume` off-step (e.g. 60), so the picker shows the real value
    /// instead of snapping it to a wrong neighbour. Mirrors the iOS `playerVolumeSteps`.
    private var playerVolumeOptions: [(id: String, label: String)] {
        let steps = [0, 25, 50, 75, 100]
        let current = Int(playerVolume.rounded())
        let all = steps.contains(current) ? steps : (steps + [current]).sorted()
        return all.map { (id: String($0), label: $0 == 100 ? String(localized: "Max (100%)") : "\($0)%") }
    }

    // MARK: Downloads

    private var downloadsSection: some View {
        section(String(localized: "Downloads")) {
            DownloadTripSettingsControls()
        }
    }

    // MARK: Notifications

    private var notificationsSection: some View {
        section(String(localized: "Notifications")) {
            EpisodeReminderSettings()
        }
    }

    /// Give-to-get master switch + the opt-in "Singularity" community source index. The master toggle
    /// governs whether this device both contributes anonymized metadata AND consumes every pooled feature;
    /// off = out of the whole pool. Singularity SERVE is a further per-device opt-in that also needs sign-in.
    private var communitySection: some View {
        section(String(localized: "Community")) {
            choiceRow(String(localized: "Contribute anonymized data to improve results"),
                      [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { moatContribute ? "1" : "0" }, set: {
                          let newValue = ($0 == "1")
                          SourceIndexLifecycleScope.shared.preferencesWillApply(consent: newValue)
                          moatContribute = newValue
                      }))
            Text(MoatConsent.disclosure)
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if moatContribute {
                if vortxSync.isSignedIn {
                    choiceRow(String(localized: "Singularity sources"), [("0", "Off"), ("1", "On")],
                              selection: Binding(get: { singularityServe ? "1" : "0" }, set: {
                                  let newValue = ($0 == "1")
                                  SourceIndexLifecycleScope.shared.preferencesWillApply(serve: newValue)
                                  singularityServe = newValue
                              }))
                    Text("Show extra community-corroborated sources alongside your own, pooled across signed-in VortX users.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                } else {
                    Text("Sign in to VortX to turn on Singularity sources.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                }
            }
        }
    }

    /// The Dolby Vision for MKV row's selection, resolved the way the ROUTER resolves it rather than from a
    /// bare stored Bool. With the key absent the getter reports `PlayerEngineRouter.dvRemuxEnabled`, which is
    /// what playback will actually do (ON wherever the display can present DV), so the row can no longer show
    /// Off while true Dolby Vision is running. The setter always writes an EXPLICIT value: once the viewer
    /// answers, that answer wins over the remote and display defaults, exactly as documented on the router.
    private var dvRemuxSelection: Binding<String> {
        Binding(
            get: {
                let resolved = dvRemuxStored
                    ?? PlayerEngineRouter.dvRemuxEnabled(dvDisplayCapable: DVDisplaySupport.isCapable)
                return resolved ? "1" : "0"
            },
            set: { dvRemuxStored = ($0 == "1") })
    }

    /// Built-in plus every curated external player; picking one auto-hands eligible streams to it. Rebuilt
    /// once per appearance rather than per body pass: `ExternalPlayers.menu()` probes each URL scheme through
    /// `UIApplication.canOpenURL`, and each probe is a synchronous LaunchServices IPC round trip, so this row
    /// alone cost multiple blocking IPC calls every time ANY setting on this screen changed. The installed set
    /// cannot change while Settings is on screen, so one resolve per appearance is the same answer.
    private func refreshExternalPlayerChoices() {
        externalPlayerChoices = [("", "Built-in player")] + ExternalPlayers.menu().map { ($0.id, $0.name) }
        if defaultExternalPlayer == VidHubHandoff.name && !externalPlayerChoices.contains(where: { $0.0 == VidHubHandoff.name }) {
            externalPlayerChoices.append((VidHubHandoff.name, String(localized: "VidHub (unavailable)")))
        }
    }

    /// Describes only the capability that is active on this MPVKit build. A stored disk-size preference is
    /// intentionally preserved but not shown as active until payload offload has been confirmed.
    private var diskCacheFooter: String {
        guard VortXCacheShedPolicy.diskCacheSizeSelectionAvailable else {
            return VortXCacheShedPolicy.unavailableDiskCacheAccessibilityHint
        }
        let base = String(localized: "A bigger streaming cache buffers more video on disk so you can seek minutes ahead without re-buffering. Unlimited is still capped to half your free storage and the cache clears when a title finishes, so it never fills your Apple TV.")
        guard diskCacheBytes != 0 else { return base }
        // currentUsageBytes sums the on-disk mpv-cache dir, which stays EMPTY on this MPVKit build (the
        // buffer is RAM-resident, not offloaded to disk), so it always read "0 KB" and looked broken. Show
        // the real RAM-bounded budget the player will actually use instead (floored at 64 MiB, clamped to
        // the device-safe ceiling), which is an honest non-zero number visible in Settings.
        let budget = DiskCacheSetting.humanReadable(DiskCacheSetting.resolvedMaxBytes())
        return base + " " + String(localized: "Cache budget: \(budget).")
    }

    private var effectiveDirectLinksOnly: Bool {
        PlaybackSettings.directLinksOnly
    }

    private var directLinksOnlyRow: some View {
        HStack(alignment: .center, spacing: Theme.Space.lg) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Direct Links Only")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(PlaybackSettings.directLinksOnlyForced
                     ? "This build does not bundle the torrent engine. Only direct and debrid links can play."
                     : "Hide torrent and magnet sources. Only direct and debrid links will play.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: Theme.Space.md)
            if PlaybackSettings.directLinksOnlyForced {
                UnavailableBadge(text: "Not bundled")
            } else {
                TogglePill(isOn: effectiveDirectLinksOnly)
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
    }

    private func setDirectLinksOnly(_ value: Bool) {
        directLinksOnly = value
        #if !VORTX_NO_EMBEDDED_SERVER
        if !value, !ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
            NodeServer.startIfNeeded()
        }
        #endif
    }

    // MARK: Streaming server

    private var serverSection: some View {
        section("Streaming Server") {
            HStack(spacing: Theme.Space.sm) {
                Circle().fill(serverColor).frame(width: 16, height: 16)
                Text(serverText).font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
                Spacer()
                Text(serverBadgeText)
                    .font(Theme.Typography.eyebrow).tracking(1)
                    .padding(.horizontal, 12).padding(.vertical, 5)
                    .vortxGlassControl(in: Capsule())
                    .foregroundStyle(Theme.Palette.textSecondary)
            }

            if effectiveDirectLinksOnly {
                Text(PlaybackSettings.directLinksOnlyForced
                     ? "This build does not bundle the streaming server."
                     : "Direct Links Only is enabled, so torrent streaming and server configuration are inactive.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(StremioServer.base)
                    .font(.system(size: 18, design: .monospaced)).foregroundStyle(Theme.Palette.textTertiary)
                // Show the in-process server state when the embedded endpoint is unreachable.
                if serverOnline == false && !StremioServer.isCustom {
                    #if !VORTX_NO_EMBEDDED_SERVER
                    Text(NodeServer.statusDescription)
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    ForEach(NodeServer.logTail(), id: \.self) { line in
                        Text(line).font(.system(size: 16, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                    }
                    #endif
                }
                // Offer an explicit app restart to reclaim process memory and restart the streaming server.
                RestartAppButton()
                NavigationLink {
                    ServerConfigView { Task { await refreshServerStatus() } }
                } label: {
                    Label("Configure server", systemImage: "server.rack")
                }
                .buttonStyle(PrimaryActionStyle())
            }
            // EXTERNAL ENGINE MODE, client side. Keep this beside the server rows because people
            // looking for a Mac that serves this Apple TV will look under Streaming Server first.
            NavigationLink { ExternalEngineSettingsView() } label: {
                Label("Use a Mac as the engine", systemImage: "desktopcomputer")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Text("A Mac on your network can unpack the file, rewrite the Dolby Vision layer and hold the stream on its disk, so this Apple TV spends its whole chip decoding and showing the picture. Nothing is re-encoded. Off until you pair a Mac.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    private var serverColor: Color {
        if effectiveDirectLinksOnly { return Theme.Palette.textTertiary }
        switch serverOnline {
        case .some(true): return Color(.sRGB, red: 0.45, green: 0.72, blue: 0.42)
        case .some(false): return Theme.Palette.danger
        default: return Theme.Palette.accent
        }
    }
    private var serverText: String {
        if effectiveDirectLinksOnly { return "Disabled by Direct Links Only" }
        switch serverOnline { case .some(true): return "Online"; case .some(false): return "Offline"; default: return "Checking…" }
    }
    private var serverBadgeText: String {
        if effectiveDirectLinksOnly {
            return PlaybackSettings.directLinksOnlyForced ? "NOT BUNDLED" : "DISABLED"
        }
        return StremioServer.isCustom ? "CUSTOM" : "EMBEDDED"
    }

    // MARK: Tab bar

    /// Which tabs show in the tab bar (#117), generalizing the old "Show Live TV tab" toggle into a
    /// per-tab choice (SAME TabBarPrefs keys the iOS/Mac shell binds). Home / Add-ons / Settings have
    /// no toggle: the shell must always keep its landing anchor and the way back to this screen.
    /// RootTabView heals the selection to Home when the active tab is hidden.
    private var tabBarSection: some View {
        section("Tab Bar") {
            choiceRow(String(localized: "Discover tab"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { hideDiscoverTab ? "0" : "1" }, set: { hideDiscoverTab = ($0 == "0") }))
            choiceRow(String(localized: "Live TV tab"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { hideLiveTab ? "0" : "1" }, set: { hideLiveTab = ($0 == "0") }))
            choiceRow(String(localized: "Library tab"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { hideLibraryTab ? "0" : "1" }, set: { hideLibraryTab = ($0 == "0") }))
            choiceRow(String(localized: "Search tab"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { hideSearchTab ? "0" : "1" }, set: { hideSearchTab = ($0 == "0") }))
            Text("Choose which tabs appear in the tab bar. Home, Add-ons, and Settings always stay. If the tab you are on is hidden, you land on Home.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    // MARK: Appearance (accent + chrome)

    /// "App language" (the empty tag = follow the app UI language) + every shipped language, for the Trailer
    /// language picker (D11). Distinct from `appLanguageOptions`: the empty tag matches the `stremiox.trailerLanguage`
    /// unset convention (`TMDBClient.trailerLanguageOverride` treats empty as unset), mirroring iOS/Mac.
    private var trailerLanguageOptions: [(id: String, label: String)] {
        [(id: "", label: String(localized: "App language"))] + AppLanguage.supported.map { (id: $0.code, label: $0.name) }
    }

    /// "System Default" + every shipped language, for the App Language picker on tvOS.
    private var appLanguageOptions: [(id: String, label: String)] {
        [(id: "system", label: "System Default")] + AppLanguage.supported.map { (id: $0.code, label: $0.name) }
    }

    private var appearanceSection: some View {
        section("Appearance") {
            SimpleViewLink()
            ContinueWatchingSettingsView()
            WatchPartySettingsToggle()
            ThemeAccentPicker(selection: $theme.accentID).focusSection()
            ThemeBackgroundPicker(oled: $theme.oled).focusSection()
            Text("Accent recolors focus, selection, and progress across the app. OLED Black uses true black, best on AMOLED panels.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "App Language"), appLanguageOptions, selection: Binding(
                get: { langSelection },
                set: { newValue in
                    langSelection = newValue
                    AppLanguage.set(newValue == "system" ? nil : newValue)
                    showLangRestart = true
                }))
            Text("Switches the whole app to this language. VortX must quit and reopen to apply it.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "Cinematic catalog cards"), [("1", "Landscape"), ("0", "Portrait")],
                      selection: Binding(get: { catalogPrefs.landscapeCards ? "1" : "0" }, set: { catalogPrefs.landscapeCards = ($0 == "1") }))
            Text("Show catalog posters as wide cinematic cards using clean TMDB artwork. Needs a TMDB key (set one under API keys); without it cards stay portrait. Choose Portrait for the classic poster grid.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Standalone hide-labels toggle (SAME key as the Poster Style screen's toggle), surfaced here so
            // it is discoverable without opening Poster style. Applies across every poster rail.
            choiceRow(String(localized: "Hide poster labels"), [("1", "Hide"), ("0", "Show")],
                      selection: Binding(get: { catalogPrefs.hidePosterLabels ? "1" : "0" }, set: { catalogPrefs.hidePosterLabels = ($0 == "1") }))
            NavigationLink { TVPosterStyleView() } label: {
                Label("Poster style", systemImage: "rectangle.portrait.on.rectangle.portrait")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Text("Tune poster width, corner radius, landscape 16:9 art, and labels, with a live preview.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            topShelfSettings

            ambientSettings

            choiceRow(String(localized: "Collections on Home"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { catalogPrefs.showCollectionsHome ? "1" : "0" }, set: { catalogPrefs.showCollectionsHome = ($0 == "1") }))
            choiceRow(String(localized: "Collections on Discover"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { catalogPrefs.showCollectionsDiscover ? "1" : "0" }, set: { catalogPrefs.showCollectionsDiscover = ($0 == "1") }))
            choiceRow(String(localized: "Refresh collections"), [("daily", "Daily"), ("twiceDaily", "Twice"), ("fourTimesDaily", "4x")],
                      selection: $hubCadence)
            // Home rows editor (INS-260722-02): the focusable entry point the remote can actually reach.
            // The old customize control lived as an unfocusable overlay on the Home header; it was removed
            // and re-homed here. Pushes the SAME TVHomeRailEditorView (which writes straight to
            // HomeRailPreferences), through this NavigationStack, so reorder/hide edits persist and drive
            // the Home layout exactly as before.
            NavigationLink { TVHomeRailEditorView() } label: {
                Label("Customize Home", systemImage: "slider.horizontal.3")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Text("Reorder or hide the rows on your Home screen, like Top Picks and collections. Continue Watching always stays pinned at the top.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            NavigationLink { HiddenRecommendationsSettings() } label: {
                Label("Hidden recommendations", systemImage: "hand.thumbsdown")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NavigationLink { TVReorderServicesView() } label: {
                Label("Streaming services", systemImage: "rectangle.stack.badge.plus")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NavigationLink { TVDiscoverSettingsView() } label: {
                Label("Discover & region", systemImage: "globe")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            // The full "Upcoming" calendar (next air / release dates of library + watchlisted titles).
            NavigationLink { TVUpcomingScreen() } label: {
                Label("Upcoming", systemImage: "calendar")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Text("Discover cards, Streaming-service tiles, and Genre tiles high on Home and Discover; tap a tile to browse its catalogs (Movies, Shows, New, Top week/month/year, Trending). Needs a TMDB key.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "Budget & box office"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { showFinancials ? "1" : "0" }, set: { showFinancials = ($0 == "1") }))
            Text("Show a movie's budget, box office, and profit on its detail page. Movies only; needs a TMDB key.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Spoiler-safe mode supersets the old thumbnail-only blur: it veils an unwatched episode's art AND
            // synopsis. One row drives both the new key and the legacy `vortx.spoilerBlur` so turning it off
            // fully clears the veil (no leftover legacy default-on blur). Retires the separate blur row.
            choiceRow(String(localized: "Spoiler-safe mode"), [("1", "On"), ("0", "Off")],
                      selection: Binding(get: { spoilerSafe ? "1" : "0" },
                                         set: { spoilerSafe = ($0 == "1"); spoilerBlur = ($0 == "1") }))
            Text("Veils art and synopsis for episodes you have not watched yet, to avoid spoilers.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "Dolby Vision / HDR"), [("auto", "Auto"), ("on", "Tone-map to SDR"), ("off", "Always HDR")], selection: $hdrToneMapMode)
            Text("Auto tone-maps HDR and Dolby Vision to SDR only on a TV that can't show HDR. Choose Tone-map to SDR if 4K Dolby Vision remuxes look washed out, green or purple on your TV; Always HDR forces pass-through.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Frame-rate matching is SDR-only by design: HDR and Dolby Vision titles already ask for their own
            // frame rate as part of the display-mode switch, so this row adds nothing for them and does not
            // gate them either.
            choiceRow(String(localized: "Match Frame Rate"), [("1", "On"), ("0", "Off")],
                      selection: Binding(get: { matchFrameRate ? "1" : "0" }, set: { matchFrameRate = ($0 == "1") }))
            Text("Sends a film at its own frame rate, so 24p titles play smoothly instead of juddering in slow pans. Needs Settings > Video and Audio > Match Content > Match Frame Rate turned on in tvOS. Takes effect on the next title you play.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            stepperRow(String(localized: "App text size"), value: theme.textScale,
                       range: ThemeManager.textScaleRange,
                       onMinus: { theme.adjustTextScale(-1) },
                       onPlus: { theme.adjustTextScale(1) })
            Text("Makes every screen's text larger or smaller. Changes apply instantly.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "Performance"), [("auto", "Auto"), ("full", "Full"), ("reduced", "Reduced")], selection: $perfMode)
            Text("Auto keeps the full experience on capable Apple TVs and switches to a lighter one on older models like the Apple TV HD. Reduced shrinks playback buffers and sets the effects below to their light options so the remote stays responsive on weak hardware. Restart the app after changing this.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            choiceRow(String(localized: "Lightweight browsing"), [("0", String(localized: "Off")), ("1", String(localized: "On"))],
                      selection: Binding(get: { lightweightBrowsing ? "1" : "0" }, set: { lightweightBrowsing = $0 == "1" }))
            Text("Uses smaller artwork, waits for cards to settle and turns off ambient effects on this device.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if !lightweightBrowsing {
                choiceRow(String(localized: "Ambient effects"), [
                    ("auto", String(localized: "Auto")), ("always", String(localized: "Always")),
                    ("off", String(localized: "Off"))], selection: $ambientEffects)
                Text("Auto reduces decorative fades and blur in Low Power Mode. Trailer and player settings stay the same.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }

            // Effects and performance: each one Auto (follows Performance) or an explicit choice. Applies
            // as you move around; nothing here needs a restart. Kept on this Apple TV only.
            choiceRow(String(localized: "Focus backdrop"), [("auto", "Auto"), ("animated", "Animated"), ("still", "Still"), ("off", "Off")],
                      selection: $effectsBackdrop)
            Text("The art of the title you focus fills the screen. Still swaps it without a fade; Off keeps a plain background and only the details change.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Glass and blur"), [("auto", "Auto"), ("on", "On"), ("off", "Off")], selection: $effectsGlass)
            Text("Off draws solid surfaces instead of translucent glass and blurred artwork, which is much lighter to render.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Animations"), [("auto", "Auto"), ("on", "On"), ("off", "Off")], selection: $effectsMotion)
            Text("Off removes fades, focus and layout animations, and autoplaying hero trailers.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Artwork"), [("auto", "Auto"), ("full", "Full quality"), ("hd", "HD")], selection: $effectsArtwork)
            Text("HD caps backdrops at 1080p on a 4K TV, so each one loads faster and uses less memory.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
        .confirmationDialog("Apply language?", isPresented: $showLangRestart, titleVisibility: .visible) {
            Button("Quit Now", role: .destructive) {
                DiagnosticsLog.logSync("app", "user requested app restart to apply language")
                TerminationReceipt.markTerminating()
                exit(0)
            }
            Button("Later", role: .cancel) {}
        } message: {
            Text("VortX needs to quit and reopen to display the app in the new language. Open it again from the Home Screen.")
        }
    }

    /// Settings > Appearance > Ambient screen. All three choices stay on this Apple TV.
    @ViewBuilder private var ambientSettings: some View {
        choiceRow(String(localized: "Ambient screen"), [("1", String(localized: "On")), ("0", String(localized: "Off"))],
                  selection: Binding(get: { ambientEnabled ? "1" : "0" }, set: { ambientEnabled = ($0 == "1") }))
        Text("When VortX sits untouched, show your shows full screen, slowly drifting and dimming. Select on a show you are watching resumes it; any other button just closes it. After an hour the Apple TV screen saver or sleep takes over. Never during playback.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        if ambientEnabled {
            choiceRow(String(localized: "Start ambient after"),
                      AmbientIdle.delayChoices.map { (id: String($0), label: String(localized: "\($0) min")) },
                      selection: Binding(get: { String(AmbientIdle.delayMinutes(stored: ambientDelayMinutes)) },
                                         set: { ambientDelayMinutes = AmbientIdle.delayMinutes(stored: Int($0)) }))
            choiceRow(String(localized: "Ambient artwork"),
                      [("0", String(localized: "My shows")), ("1", String(localized: "Generic"))],
                      selection: Binding(get: { ambientGenericArt ? "1" : "0" }, set: { ambientGenericArt = ($0 == "1") }))
            Text("Generic shows only the time over a plain background, so nothing you watch appears on the screen. A Kids profile only ever shows its own shows.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    /// The Top Shelf rows: what tvOS shows on its OWN Home screen when VortX is focused, above the app grid. That
    /// screen is visible to the whole room the moment the TV wakes, without opening VortX and without passing the
    /// profile picker.
    ///
    /// Each row republishes from its SETTER, not from a chained `.onChange` on a body: the Appearance section's body
    /// already sits against the type-check budget that the b176 gate hit, and one more chained modifier is how that
    /// regresses. It also has to be immediate rather than left to Home's next re-seed, because someone who just hid
    /// a row may well press the TV button straight from here, and the shelf must already match when they land.
    /// `@AppStorage` writes through synchronously, so the publish reads the value just set.
    ///
    /// VortX Lite ships no Top Shelf extension, so it shows one line saying so instead of controls that do nothing.
    @ViewBuilder private var topShelfSettings: some View {
        if Self.shipsTopShelf {
            TopShelfStatusHeader()
                .id("\(profiles.activeID?.uuidString ?? "none"):\(account.credentialBoundaryGeneration)")
            choiceRow(String(localized: "Continue Watching on the TV Home screen"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding(get: { topShelfCW ? "1" : "0" },
                                         set: { topShelfCW = ($0 == "1"); TopShelfSnapshotWriter.publishCurrent() }))
            Text("Puts what you are part-way through on the Apple TV Home screen, above the apps, so it is one press away. Hide it to keep your viewing off that screen.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Read through the plan's default, so a viewer who had hidden Continue Watching reads Hide here too.
            choiceRow(String(localized: "Recommended on the TV Home screen"), [("1", "Show"), ("0", "Hide")],
                      selection: Binding<String>(get: { () -> String in
                          TopShelfPlan.effectiveShowRecommended(stored: topShelfRecommended,
                                                                showContinueWatchingStored: topShelfCWStored) ? "1" : "0"
                      }, set: { (choice: String) -> Void in
                          topShelfRecommended = choice == "1"
                          TopShelfSnapshotWriter.publishCurrent()
                      }))
            Text("Adds titles from your For You interests, or from the built-in catalog, next to what you are watching. They show on the Apple TV Home screen without opening VortX, where anyone in the room can see them. Kids profiles never show these.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Any stored value other than rows reads as the spotlight, as the writer reads it.
            choiceRow(String(localized: "TV Home screen style"),
                      [(TopShelfSnapshot.Layout.spotlight.rawValue, String(localized: "Spotlight")),
                       (TopShelfSnapshot.Layout.rows.rawValue, String(localized: "Rows"))],
                      selection: Binding<String>(get: { () -> String in
                          topShelfStyle == TopShelfSnapshot.Layout.rows.rawValue
                              ? TopShelfSnapshot.Layout.rows.rawValue : TopShelfSnapshot.Layout.spotlight.rawValue
                      }, set: { (choice: String) -> Void in
                          topShelfStyle = choice
                          TopShelfSnapshotWriter.publishCurrent()
                      }))
            Text("Spotlight shows one large title at a time with wide artwork. Rows shows posters in a line with a progress stripe. VortX uses Rows by itself whenever it does not have wide artwork for your titles.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Only while the active profile has a PIN. Both closures read the active profile when they run: the shell
            // is mounted once and never rebuilt, so a profile captured when this view was made could be the previous one.
            if profiles.active?.hasPin == true {
                choiceRow(String(localized: "Show this profile on the TV Home screen"), [("0", "Hide"), ("1", "Show")],
                          selection: Binding<String>(get: { () -> String in
                              _ = topShelfPinRevision
                              return TopShelfSnapshotWriter.isPinnedProfileVisible(profiles.activeID) ? "1" : "0"
                          }, set: { (choice: String) -> Void in
                              TopShelfSnapshotWriter.setPinnedProfileVisible(choice == "1", profileID: profiles.activeID)
                              topShelfPinRevision &+= 1
                              TopShelfSnapshotWriter.publishCurrent()
                          }))
                Text("This profile has a PIN, and the TV Home screen is visible without it. VortX keeps this profile off that screen unless you choose Show. Changing or removing the PIN turns this off again.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
        } else {
            TopShelfStatusHeader.title
            if Self.isLite {
                Text("The TV Home screen shelf is part of VortX. VortX Lite does not include it.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            } else {
                missingShelfExtension
            }
        }
    }

    /// Whether this app ships the Top Shelf extension. VortX Lite does not, by design.
    private static let shipsTopShelf = TopShelfSnapshot.topShelfBundle(for: .main) != nil
    private static let isLite = TopShelfSnapshot.urlScheme == "vortx-lite"

    private var missingShelfExtension: some View {
        Text("This installation is missing the Top Shelf extension. It comes inside the Full Apple TV app. Top Shelf needs an installer that preserves the extension and shared storage.")
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
    }

    // MARK: Stream source preferences

    private var streamsSection: some View {
        section("Streams") {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Quality preset")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                HStack(spacing: Theme.Space.md) {
                    ForEach(SourcePreset.allCases) { preset in
                        Button(preset.label) { sourcePrefs.apply(preset) }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
                Text("A one-tap starting point; fine-tune the controls below. Your source-type order saves per profile.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            .focusSection()
            // Smart Source Selection (Lane A): the shared chip panel (Prefer / Only / Avoid + Avoid behavior +
            // Auto-pick + live preview), binding directly to the SourcePreferences singleton like the rest of
            // this section.
            SourceFilterChipsView(prefs: sourcePrefs)
                .focusSection()
            FocusedSourceSetting()
            Toggle(isOn: $sourcePrefs.useAddonOrder) {
                Text("Use add-on ranking order")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            }
            .toggleStyle(.switch)
            .tint(Theme.Palette.accent)
            Text("Turn this on to let your add-ons choose the order for automatic playback. Sources opens in Add-on order either way. Choose Best on a title to see VortX’s ranking.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            if !sourcePrefs.useAddonOrder {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("Source type priority")
                        .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    ForEach(Array(sourcePrefs.typeOrder.enumerated()), id: \.element) { index, sourceType in
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(sourceType.label)
                                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textPrimary)
                                Text(sourceType.detail)
                                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            }
                            Spacer()
                            HStack(spacing: 8) {
                                Button {
                                    sourcePrefs.moveType(at: index, direction: -1)
                                } label: {
                                    Image(systemName: "chevron.up")
                                }
                                .buttonStyle(ChipButtonStyle(selected: false))
                                .opacity(index == 0 ? 0.3 : 1)
                                .disabled(index == 0)
                                Button {
                                    sourcePrefs.moveType(at: index, direction: 1)
                                } label: {
                                    Image(systemName: "chevron.down")
                                }
                                .buttonStyle(ChipButtonStyle(selected: false))
                                .opacity(index == sourcePrefs.typeOrder.count - 1 ? 0.3 : 1)
                                .disabled(index == sourcePrefs.typeOrder.count - 1)
                            }
                        }
                        .padding(.vertical, Theme.Space.xs)
                    }
                }
                .focusSection()
                Text("Sources matching the top type are ranked first within each quality tier. Debrid and Usenet are always instant; Torrent streams require peer availability.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            choiceRow(String(localized: "Safety filter"), [("off", "Off"), ("balanced", "Balanced"), ("strict", "Strict")], selection: $sourcePrefs.safetyMode)
            Text(sourcePrefs.keywordsAreRegex
                 ? "Hides CAM and fake-quality sources. Match words as regex treats the Only / Avoid words in Smart source selection as case-insensitive regex patterns (an invalid pattern is ignored)."
                 : "Hides CAM and fake-quality sources. Turn on Match words as regex to treat the Only / Avoid words in Smart source selection as full patterns.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            // Hide / Require word fields moved to the Smart source selection chip panel above (Avoid / Only
            // words, same keys); the regex toggle stays because it governs those word fields and the panel
            // does not cover it.
            Toggle(isOn: $sourcePrefs.keywordsAreRegex) {
                Text("Match words as regex")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            }
            .toggleStyle(.switch)
            .tint(Theme.Palette.accent)
            choiceRow(String(localized: "Max file size"),
                      [(0.0, "Off"), (2.0, "2 GB"), (5.0, "5 GB"), (10.0, "10 GB"),
                       (15.0, "15 GB"), (20.0, "20 GB"), (30.0, "30 GB"), (50.0, "50 GB")],
                      selection: $sourcePrefs.maxFileSizeGB)
            Text("Hides sources larger than the cap (e.g. 1080p but not a 20 GB file). Sources with no stated size are kept.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Title match"),
                      [("0", String(localized: "Off")), ("50", "50%"), ("70", "70%"), ("90", "90%")],
                      selection: Binding(get: { String(sourcePrefs.titleMatchThreshold) },
                                         set: { sourcePrefs.titleMatchThreshold = Int($0) ?? 0 }))
            Text("Hides sources whose file name matches the title or episode you opened less than this. Sources without a file name are kept, and a title never loses every source.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Instant sources / Hide dead torrents / HDR only / Hide AV1 / Preferred audio only / Hide unknown
            // quality moved to the Smart source selection chip panel above (Cached / Dead swarms / HDR-DV /
            // AV1 / My audio / Stated quality chips, same SourcePreferences keys). The resolution caps below
            // stay because the chip panel does not cover them.
            choiceRow(String(localized: "Max quality"),
                      [("0", String(localized: "Unlimited")), ("4000", "4K"), ("1080", "1080p"), ("720", "720p")],
                      selection: Binding(get: { String(sourcePrefs.maxResolution) }, set: { sourcePrefs.maxResolution = Int($0) ?? 0 }))
            // Minimum quality (#117): the floor twin of Max quality (SAME SourcePreferences property the
            // iOS/Mac picker binds). Only drops a source whose KNOWN resolution sits below the floor.
            choiceRow(String(localized: "Minimum quality"),
                      [("0", String(localized: "Off")), ("720", "720p"), ("1080", "1080p"), ("2160", "4K")],
                      selection: Binding(get: { String(sourcePrefs.minResolution) }, set: { sourcePrefs.minResolution = Int($0) ?? 0 }))
            Text("Max quality caps the resolution shown; Minimum quality hides sources below the floor. Sources with no stated resolution are kept unless the Stated quality chip is on.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            SourceBadgeSettings()
            // Compact source rows (#117): display-only (SAME vortx.streams.compactLabels key iOS/Mac binds).
            choiceRow(String(localized: "Compact source rows"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { compactStreamLabels ? "1" : "0" }, set: { compactStreamLabels = ($0 == "1") }))
            Text("Show each source as its parsed quality line (resolution, format, size) instead of the raw release name.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            choiceRow(String(localized: "Show source explanations"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { showSourceExplanations ? "1" : "0" }, set: { showSourceExplanations = ($0 == "1") }))

            // Remember filters: device-local, per profile; turning it off forgets what was kept.
            choiceRow(String(localized: "Remember filters"), [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { rememberQuickFilters ? "1" : "0" }, set: { (value: String) in
                          rememberQuickFilters = (value == "1")
                          if !rememberQuickFilters { SourceQuickFilterMemory.forgetAll() }
                      }))
            Text("Keep your Cache, range and codec choices in the source list for the next title, for this profile on this Apple TV. The search always starts empty.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)

            // Pinned sources: long-press a source on any title to pin it; this clears them all. Shown only
            // when there is something to clear (SAME SourcePinStore the iOS/Mac view uses).
            if pinStore.pinnedCount > 0 {
                Button { pinStore.clearAll() } label: {
                    Label("Clear pinned sources (\(pinStore.pinnedCount))", systemImage: "pin.slash")
                }
                .buttonStyle(ChipButtonStyle(selected: true, accent: Theme.Palette.danger, accentText: Theme.Palette.danger))
            }
        }
    }

    // MARK: Audio & subtitle preferences

    @ViewBuilder private func subtitleTimingControls(isOn: Binding<Bool>, name: String, detail: String) -> some View {
        Toggle(isOn: isOn) {
            Text(name).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
        }
        .toggleStyle(.switch).tint(Theme.Palette.accent)
        Text(detail).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
    }

    private var audioSubtitleSection: some View {
        section("Audio & Subtitles") {
            choiceRow(String(localized: "Match audio to subtitle languages"), [("0", "Off"), ("1", "On")], selection: $matchAudioSubRaw)
            if matchAudioSubRaw != "1" {
                choiceRow(String(localized: "Audio language"), TrackPreferences.commonLanguages, selection: primaryAudioLang)
                choiceRow(String(localized: "Fallback audio language"),
                          [(id: "", label: String(localized: "None"))] + TrackPreferences.commonLanguages,
                          selection: fallbackAudioLang)
            }
            choiceRow(String(localized: "Subtitle language"), TrackPreferences.commonLanguages, selection: primarySubLang)
            choiceRow(String(localized: "Fallback subtitle language"),
                      [(id: "", label: String(localized: "None"))] + TrackPreferences.commonLanguages,
                      selection: fallbackSubLang)
            choiceRow(String(localized: "Subtitles"), TrackPreferences.ForcedPolicy.allCases.map { ($0.rawValue, $0.label) }, selection: $prefForced)
            Toggle(isOn: $subOnlyPreferred) {
                Text("Only show subtitles in my languages")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            }
            .toggleStyle(.switch)
            .tint(Theme.Palette.accent)
            Toggle(isOn: $recogniseImageSubtitles.manualPlaybackEdit(.recognition)) {
                Text("Recognize image subtitles")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            }
            .toggleStyle(.switch)
            .tint(Theme.Palette.accent)
            Toggle(isOn: $preferAddonSubtitles) {
                Text("Prefer add-on subtitles")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            }
            .toggleStyle(.switch).tint(Theme.Palette.accent)
            Text("Use a matching add-on subtitle when available. Keep the built-in track if loading fails.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if let preference = ProfileTrackSettings(core: core) {
                preference.id(profiles.activeID)
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    .toggleStyle(.switch).tint(Theme.Palette.accent)
            }
            // Subtitle timing design S1 and 5.10: the contract's name and description, nothing else. VortX and
            // VortX Lite share this screen.
            subtitleTimingControls(isOn: $autoSubtitleTiming, name: SubtitleTimingContract.S_NAME.text,
                                   detail: SubtitleTimingContract.S_DESCRIPTION.text)
            Text("The player auto-picks these when a title starts. Each language falls back to your second choice when a title has none in the first. Turn on Match audio to subtitle languages to drive both from one list. Forced shows only foreign-dialogue captions; Always shows full subtitles in your language. Foreign-language titles always get full subtitles so you can follow. Only show subtitles in my languages hides add-on and community subtitles in other languages from the in-player list (untagged-language subtitles always stay). Recognize image subtitles uses on-device text recognition to make PGS subtitles selectable during Dolby Vision playback. Turn it off if recognition affects performance. This setting stays on this device.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    /// The stored subtitle preference (`TrackPreferences.Key.subtitle`) is a comma-separated PRIORITY LIST
    /// ("tr,en") that TrackSelector already walks in order; the UI presents it as two pickers via these
    /// derived bindings. Primary = the first entry; setting it keeps the existing fallback (dropping it only
    /// when it would duplicate the new primary). The raw `prefSubLang` @AppStorage stays the storage anchor,
    /// so profile capture (.onChange(of: prefSubLang)) and cross-device sync round-trip the whole list.
    private var primarySubLang: Binding<String> {
        Binding(
            get: { prefSubLang.split(separator: ",").first.map(String.init) ?? "en" },
            set: { newPrimary in
                let parts = prefSubLang.split(separator: ",").map(String.init)
                let fallback = parts.count > 1 ? parts[1] : ""
                prefSubLang = (fallback.isEmpty || fallback == newPrimary) ? newPrimary : "\(newPrimary),\(fallback)"
            })
    }

    /// Fallback = the second entry of the stored chain ("" = none). Choosing None (or the primary itself)
    /// stores just the primary.
    private var fallbackSubLang: Binding<String> {
        Binding(
            get: {
                let parts = prefSubLang.split(separator: ",").map(String.init)
                return parts.count > 1 ? parts[1] : ""
            },
            set: { newFallback in
                let primary = prefSubLang.split(separator: ",").first.map(String.init) ?? "en"
                prefSubLang = (newFallback.isEmpty || newFallback == primary) ? primary : "\(primary),\(newFallback)"
            })
    }

    /// Audio primary / fallback: the SAME two-picker derivation as the subtitle chain, over the
    /// `TrackPreferences.Key.audio` list. Shown only when "Match audio to subtitle languages" is off.
    private var primaryAudioLang: Binding<String> {
        Binding(
            get: { prefAudioLang.split(separator: ",").first.map(String.init) ?? "en" },
            set: { newPrimary in
                let parts = prefAudioLang.split(separator: ",").map(String.init)
                let fallback = parts.count > 1 ? parts[1] : ""
                prefAudioLang = (fallback.isEmpty || fallback == newPrimary) ? newPrimary : "\(newPrimary),\(fallback)"
            })
    }

    private var fallbackAudioLang: Binding<String> {
        Binding(
            get: {
                let parts = prefAudioLang.split(separator: ",").map(String.init)
                return parts.count > 1 ? parts[1] : ""
            },
            set: { newFallback in
                let primary = prefAudioLang.split(separator: ",").first.map(String.init) ?? "en"
                prefAudioLang = (newFallback.isEmpty || newFallback == primary) ? primary : "\(primary),\(newFallback)"
            })
    }

    // MARK: Subtitle style

    private var subtitleSection: some View {
        section("Subtitle Style") {
            SubtitleAppearanceSettings(base: .init(font: subFont, size: subSize, scale: SubtitleStyle.safeScale(subSizeScale),
                                                     color: subColor, brightness: subBrightness, background: subBackground))
            choiceRow(String(localized: "Font"), SubtitleStyle.fonts.map { ($0.id, $0.label) }, selection: $subFont)
            choiceRow(String(localized: "Size"), SubtitleStyle.sizes.map { ($0.id, $0.label) }, selection: $subSize)
            stepperRow(String(localized: "Fine size"), value: SubtitleStyle.safeScale(subSizeScale),
                       range: SubtitleStyle.sizeScaleRange,
                       onMinus: { adjustSubScale(-1) },
                       onPlus: { adjustSubScale(1) })
            choiceRow(String(localized: "Color"), SubtitleStyle.colors.map { ($0.id, $0.label) }, selection: $subColor)
            choiceRow(String(localized: "Brightness"), SubtitleStyle.brightnessLevels.map { ($0.id, $0.label) }, selection: $subBrightness)
            choiceRow("Background", SubtitleStyle.backgrounds.map { ($0.id, $0.label) }, selection: $subBackground)
            Text(SubtitleAppearanceActions.limits)
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    // MARK: Advanced (mpv options)

    private var advancedSection: some View {
        section("Advanced (mpv options)") {
            Text("For power users; one option=value per line. Applied on top of VortX's defaults the next time a video starts.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            TextField("profile=gpu-hq", text: $customMpvOptions, axis: .vertical)
                .lineLimit(3...10)
                .autocorrectionDisabled(true)
                .focusSection()
            Text("To mark a playback issue, choose Record a problem in Player settings. The local report works with logging off.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            // Gated diagnostic logging: turning it on starts the once-a-second heartbeat immediately
            // (no relaunch); the same key can also be set with VORTX_PROBE=1 at launch.
            choiceRow(String(localized: "Diagnostic logging"),
                      [("0", "Off"), ("1", "On")],
                      selection: Binding(get: { probeLogging ? "1" : "0" },
                                         set: { probeLogging = ($0 == "1"); if probeLogging { VXProbeHeartbeat.start() } }))
            Text("Logs detailed activity for troubleshooting.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            // Apple TV has no share sheet, so the diagnostic log is exported over the LAN: this stands up a
            // tiny local server and shows a QR the owner scans with their phone to download the log file.
            Button {
                // Present immediately with a spinner, then generate off the main thread: the cold LAN
                // listener can take a beat to come up, so a synchronous start() here left the first open
                // blank until a re-entry warmed it. The sheet's .task publishes the QR when it is ready.
                diagExport = nil
                diagExportGenerating = true
                showDiagExport = true
            } label: { Text("Export diagnostic log") }
                .buttonStyle(ChipButtonStyle(selected: false))
            // Clear the whole Continue Watching rail, durably: tombstoned per title (LibraryTombstones)
            // exactly like the long-press per-item remove, so sync can never resurrect the rail.
            Button(role: .destructive) {
                showClearCWConfirm = true
            } label: { Label("Clear Continue Watching", systemImage: "minus.circle") }
                .buttonStyle(ChipButtonStyle(selected: false))
                .confirmationDialog("Clear Continue Watching?", isPresented: $showClearCWConfirm, titleVisibility: .visible) {
                    Button("Clear Continue Watching", role: .destructive) {
                        CoreBridge.shared.clearContinueWatching()
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("Removes every title from Continue Watching on this profile, across all your devices. Titles stay watchable from Search and Discover.")
                }
        }
    }

    /// Full-screen QR export overlay: the phone scans the code, downloads vortx-diag.log over the LAN, and
    /// sends it on. Dismissing stops the local server so the log is not left served.
    @ViewBuilder private var diagExportSheet: some View {
        VStack(spacing: Theme.Space.lg) {
            Text("Export diagnostic log")
                .font(Theme.Typography.screenTitle).foregroundStyle(Theme.Palette.textPrimary)
            if let export = diagExport {
                export.qr
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 420, height: 420)
                    .background(Color.white)
                    .padding(Theme.Space.md)
                Text(export.url)
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                Text("Scan with your phone on the same Wi-Fi to download the log, then send it over.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            } else if diagExportGenerating {
                // Never a silently blank screen: the cold listener bring-up shows a spinner until the QR
                // is ready, at which point the .task below publishes it and this branch is replaced.
                ProgressView()
                    .frame(width: 420, height: 420)
                Text("Preparing the download link…")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("Connect this device to Wi-Fi to export the diagnostic log.")
                    .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
            }
            Button {
                showDiagExport = false
                VXDiagExport.shared.stop()
                diagExport = nil
                diagExportGenerating = false
            } label: { Text("Done") }
                .buttonStyle(ChipButtonStyle(selected: true))
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        // Generate once when the sheet appears, off the main thread; publish the payload back so the QR
        // renders on this first open as soon as the listener is ready, not only on a warm re-entry.
        .task {
            guard diagExportGenerating else { return }
            let result = await VXDiagExport.shared.startAsync()
            diagExport = result
            diagExportGenerating = false
        }
    }

    private func choiceRow(_ label: String, _ options: [(id: String, label: String)],
                           selection: Binding<String>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(options, id: \.id) { opt in
                        Button { selection.wrappedValue = opt.id } label: { Text(opt.label) }
                            .buttonStyle(ChipButtonStyle(selected: selection.wrappedValue == opt.id))
                    }
                }
            }
        }
        // Each row is its own focus section so Down moves between stacked rows (e.g. Size ->
        // Color -> Background) without first leveling onto the chip beneath the focused one.
        .focusSection()
    }

    /// Numeric variant of `choiceRow` for a `Double`-backed setting (e.g. the max file-size cap).
    private func choiceRow(_ label: String, _ options: [(id: Double, label: String)],
                           selection: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(options, id: \.id) { opt in
                        Button { selection.wrappedValue = opt.id } label: { Text(opt.label) }
                            .buttonStyle(ChipButtonStyle(selected: selection.wrappedValue == opt.id))
                    }
                }
            }
        }
        .focusSection()
    }

    private func adjustSubScale(_ direction: Int) {
        let next = SubtitleStyle.safeScale(subSizeScale) + Double(direction) * SubtitleStyle.sizeScaleStep
        let clamped = min(max(next, SubtitleStyle.sizeScaleRange.lowerBound), SubtitleStyle.sizeScaleRange.upperBound)
        subSizeScale = (clamped * 100).rounded() / 100
        ProfileStore.shared.capturePlayback()
    }

    /// A label with minus / value / plus controls, for continuous settings (text and subtitle size).
    private func stepperRow(_ label: String, value: Double, range: ClosedRange<Double>,
                            onMinus: @escaping () -> Void, onPlus: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            HStack(spacing: Theme.Space.md) {
                Button(action: onMinus) { Image(systemName: "minus") }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .disabled(value <= range.lowerBound + 0.001)
                    .opacity(value <= range.lowerBound + 0.001 ? 0.3 : 1)
                Text("\(Int((value * 100).rounded()))%")
                    .font(Theme.Typography.body.monospacedDigit())
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .frame(minWidth: 90)
                Button(action: onPlus) { Image(systemName: "plus") }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .disabled(value >= range.upperBound - 0.001)
                    .opacity(value >= range.upperBound - 0.001 ? 0.3 : 1)
            }
        }
        .focusSection()
    }

    // MARK: About

    private var backupSection: some View {
        section("Backup & Restore") {
            backupStatus
            Text("A backup saves your profiles, theme, and player preferences so they travel with you and survive a future major update. On iPhone, iPad, and Mac you can save that to a file today.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
            Text("On Apple TV it is scan-with-your-phone: Back up shows a QR you scan on a device signed in to VortX to save this Apple TV's data to your account, and Restore shows a code to bring it back onto a fresh install.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, Theme.Space.xs)
            NavigationLink { BackupExportView() } label: {
                Label("Back up", systemImage: "arrow.up.circle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            NavigationLink { BackupImportView() } label: {
                Label("Restore", systemImage: "arrow.down.circle")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            Text("For CSV, JSON or Trakt history files, open Settings → Backup & Restore → Watch History on iPhone, iPad or Mac. You can also export your saved library there. Apple TV has no file picker. Choose the same profile on both devices. Imports reach this TV only if the other device uploads changes and this TV syncs them.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .padding(.top, Theme.Space.xs)
        }
    }

    private var aboutSection: some View {
        section(String(localized: "About")) {
            if let update = updates.available {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Update available: \(update.name)", systemImage: "arrow.down.circle.fill")
                        .font(Theme.Typography.body.weight(.semibold))
                        .foregroundStyle(Theme.Palette.accent)
                    Text("Sideload the new IPA from the release page, your sign-in and settings carry over.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }
                .padding(.vertical, Theme.Space.xs)
            }
            UpdateNoticeSettings(updates: updates)
            Button { updates.checkNow() } label: {
                Label(updates.isManualCheckInProgress ? "Checking for Updates…" : "Check for Updates",
                      systemImage: updates.isManualCheckInProgress ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .disabled(updates.isManualCheckInProgress)
            .focused($updateCheckFocused)
            .accessibilityLabel("Check for Updates")
            .accessibilityValue(updates.manualOutcome.accessibilityText)
            .accessibilityHint("Checks for published updates now and shows the result.")
            manualUpdateResult
            infoRow(String(localized: "Version"), appVersion)
            infoRow(String(localized: "Player"), String(localized: "libmpv · MPVKit"))
            infoRow(String(localized: "Server"), String(localized: "VortX streaming server"))
            NavigationLink { TVWhatsNewView() } label: {
                Label("What's New", systemImage: "sparkles")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            WatchStatsLink()
        }
        .task { updates.checkIfStale() }   // automatic network checks share the once-daily gate
        .onChange(of: updates.manualOutcome) { oldOutcome, outcome in
            announceManualUpdateOutcome(outcome)
            if oldOutcome.isChecking, !outcome.isChecking { updateCheckFocused = true }
            if case .updateAvailable = outcome {
                // The shell owns the only update sheet. A Settings-initiated check may present it on this tab,
                // while unattended automatic checks continue to wait for the existing Home/player safety gates.
                updates.presentAvailableIfNeeded(force: true)
            }
        }
    }

    private func announceManualUpdateOutcome(_ outcome: UpdateChecker.ManualCheckOutcome) {
        guard !outcome.accessibilityText.isEmpty else { return }
        UIAccessibility.post(notification: .announcement, argument: outcome.accessibilityText)
    }

    @ViewBuilder private var manualUpdateResult: some View {
        switch updates.manualOutcome {
        case .idle, .updateAvailable:
            EmptyView()
        case .checking:
            HStack(spacing: Theme.Space.sm) {
                ProgressView()
                Text("Checking for updates…")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            .accessibilityLabel("Checking for updates")
        case .upToDate:
            Label("You’re up to date", systemImage: "checkmark.circle.fill")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityLabel("You’re up to date")
        case .failure:
            Label("Unable to check. Try again.", systemImage: "exclamationmark.triangle.fill")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityLabel("Unable to check for updates. Try again.")
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    // MARK: Section chrome

    // Returns AnyView on purpose (do NOT change back to `some View`). SettingsView.body stacks ~20 of
    // these; with each carrying its own opaque generic Content type, body's compile-time generic type
    // grew large enough that the tvOS 26.5 runtime metadata demangler could not instantiate it,
    // crashing the app ~0.2s after launch (Beta 5, built on the SDK 26.2 lane; five paired-device logs
    // map the failing opaque reference to the outer body's playbackSection slot). Adding the com.vortx
    // `seedingBanner` grew the outer body from 19 to 20 children and crossed that threshold. Returning
    // AnyView here type-erases every section so the OUTER body metadata (the proven-failing type) stays
    // small and uniform. Note: each section's generic Content still forms as this function's parameter,
    // off body's own type, so this bounds the proven-failing outer metadata; it is not a proof against
    // every possible toolchain. The release-lane toolchain pin plus a signed-device launch gate close
    // the rest. See DIS-260720-02 / FAIL-260720-114 / XV-260720-65.
    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> AnyView {
        AnyView(
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text(title).eyebrowStyle()
                content()
            }
            .padding(Theme.Space.lg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
            // tvOS focus is spatial: "Log Out" sits far right (after a Spacer) while the next focusable
            // views are left-aligned, outside the downward beam. Making each section a focus section lets
            // the engine redirect focus into it even when it's off the movement axis.
            .focusSection()
        )
    }

    private func infoRow(_ label: String, _ value: String) -> some View {
        HStack {
            Text(label).foregroundStyle(Theme.Palette.textPrimary)
            Spacer()
            Text(value).foregroundStyle(Theme.Palette.textSecondary)
        }
        .font(Theme.Typography.body)
    }
}

private struct TopShelfStatusHeader: View {
    @Environment(\.scenePhase) private var phase
    @State private var status: String?

    static var title: some View {
        Text("Top Shelf · Apple TV Home")
            .font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            .accessibilityAddTraits(.isHeader)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            HStack {
                Self.title
                Spacer()
                Button {
                    status = TopShelfSnapshotWriter.refreshFromSettings()
                } label: {
                    Label("Refresh TV Home screen", systemImage: "arrow.clockwise")
                }
                .buttonStyle(ChipButtonStyle())
            }
            .focusSection()
            if let status {
                Text(status).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
            }
            Text("Move VortX to the top row on Apple TV Home and focus it to check the shelf.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
        }
        .task(id: phase) { updateStatus() }
        .onReceive(NotificationCenter.default.publisher(for: TopShelfSnapshotWriter.statusDidChange)
            .receive(on: RunLoop.main)) { _ in updateStatus() }
    }

    private func updateStatus() {
        guard phase == .active else { return }
        status = TopShelfSnapshotWriter.refreshFromSettings(publish: false)
    }
}

private struct TogglePill: View {
    let isOn: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(isOn ? "On" : "Off")
                .font(Theme.Typography.eyebrow)
                .tracking(1)
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .strokeBorder(isOn ? Theme.Palette.accent : Theme.Palette.textTertiary, lineWidth: 1.5)
                    .frame(width: 64, height: 34)
                Circle()
                    .fill(isOn ? Theme.Palette.accent : Theme.Palette.textTertiary)
                    .frame(width: 24, height: 24)
                    .padding(.horizontal, 5)
            }
        }
        .foregroundStyle(isOn ? Theme.Palette.accent : Theme.Palette.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .vortxGlassControl(in: Capsule(style: .continuous))
    }
}

private struct UnavailableBadge: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "lock.fill")
            .font(Theme.Typography.eyebrow)
            .tracking(1)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .vortxGlassControl(in: Capsule(style: .continuous))
    }
}

struct ThemeAccentPicker: View {
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Accent").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.md) {
                    ForEach(ThemeManager.accents) { opt in
                        Button { selection = opt.id } label: {
                            AccentCircle(color: opt.base, selected: selection == opt.id)
                        }
                        .buttonStyle(CardFocusStyle())
                        .accessibilityLabel(Text(opt.label))
                        .accessibilityAddTraits(selection == opt.id ? .isSelected : [])
                    }
                }
                .padding(.horizontal, Theme.Space.sm)
                .padding(.vertical, Theme.Space.md)   // room for the focus halo on the swatches
            }
        }
    }
}

struct ThemeBackgroundPicker: View {
    @Binding var oled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Background").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            HStack(spacing: Theme.Space.sm) {
                Button("Warm") { oled = false }
                    .buttonStyle(ChipButtonStyle(selected: !oled))
                    .accessibilityAddTraits(!oled ? .isSelected : [])
                Button("OLED Black") { oled = true }
                    .buttonStyle(ChipButtonStyle(selected: oled))
                    .accessibilityAddTraits(oled ? .isSelected : [])
            }
        }
    }
}

private struct AccentCircle: View {
    let color: Color
    let selected: Bool
    @Environment(\.isFocused) private var focused

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 58, height: 58)
            .overlay(Circle().strokeBorder(ringColor, lineWidth: ringWidth))
            .overlay {
                if selected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 26, weight: .bold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .white)
                        .accessibilityHidden(true)
                }
            }
    }

    private var ringColor: Color {
        focused ? Theme.Palette.accentBright : Theme.Palette.textPrimary
    }

    private var ringWidth: CGFloat {
        focused || selected ? 5 : 0
    }
}

struct TVUpcomingScreen: View {
    @StateObject private var releaseCalendar = ReleaseCalendarModel()

    var body: some View {
        UpcomingView(model: releaseCalendar)
    }
}

/// At the top of Settings and beside the streaming server. Each asks before it quits.
private struct RestartAppButton: View {
    @State private var confirms = false

    var body: some View {
        Button { confirms = true } label: {
            Label("Restart App", systemImage: "arrow.clockwise.circle")
        }
        .buttonStyle(ChipButtonStyle())
        .confirmationDialog("Restart VortX?", isPresented: $confirms, titleVisibility: .visible) {
            Button("Quit Now", role: .destructive) {
                DiagnosticsLog.logSync("app", "user requested app restart from Settings")
                TerminationReceipt.markTerminating()
                exit(0)
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The app quits immediately. Open it again from the Home Screen; the streaming server restarts with it.")
        }
    }
}
