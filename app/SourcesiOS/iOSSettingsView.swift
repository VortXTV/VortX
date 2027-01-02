import SwiftUI
import UniformTypeIdentifiers
import CoreTransferable
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

#if os(macOS)
/// Minimum readable typography for the dense desktop Settings form. Semantic child styles such as
/// footnote and caption inherit the same Dynamic Type floor, while larger accessibility sizes pass
/// through unchanged. This modifier is applied only to the macOS Settings form.
private struct MacSettingsTypography: ViewModifier {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .body) private var bodyPointSize: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .font(.system(size: bodyPointSize))
            .dynamicTypeSize(max(dynamicTypeSize, .xxxLarge))
    }
}
#endif

/// A lazy share-sheet payload for the rolling diagnostic log. `ShareLink` asks this representation for
/// the file only after the owner taps it, so rebuilding Settings never rereads and rewrites the entire log.
/// The produced file is still a sanitised copy rather than the live cache file.
private struct DiagnosticLogTransfer: Transferable {
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .plainText) { _ in
            let destination = try DiagnosticExportFiles.stage(VXDiagExport.exportBody(), in: FileManager.default.temporaryDirectory)
            return SentTransferredFile(destination)
        }
    }
}

/// Touch Settings at full parity with the tvOS Settings screen: profiles, account, playback,
/// stream-source ranking, the embedded streaming server, appearance, audio & subtitle preferences,
/// subtitle styling, and app info, plus the engine FFI smoke check kept off the Home page.
///
/// Same shared state the tvOS SettingsView binds (the SAME flat UserDefaults keys, the SAME
/// observed singletons), rendered with native iOS controls inside a `Form`: tvOS chip-scrollers
/// become `Picker`s, tvOS stepperRows become `Stepper`s, tvOS TogglePills become `Toggle`s, and
/// the NavigationLinks to ServerConfigView / ProfileEditorView stay. Device-scoped settings (audio
/// output, HDR tonemap, performance mode, Direct Links Only) do NOT fold into the active profile;
/// everything that follows a viewer (languages, subtitle style, source order, text size) does.
struct iOSSettingsView: View {
    @EnvironmentObject private var account: StremioAccount
    // VortX-sync account (api.vortx.tv): the identity that mints the moat token which un-gates the Singularity
    // SERVE read. The Singularity toggle gates on THIS, not the Stremio `account` -- a Stremio-only sign-in
    // mints no token, so the toggle must require the VortX sign-in that the helper text already names.
    @EnvironmentObject private var vortxSync: VortXSyncManager
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @ObservedObject private var updates = UpdateChecker.shared
    @EnvironmentObject private var profiles: ProfileStore
    @ObservedObject private var sourcePrefs = SourcePreferences.shared
    @ObservedObject private var pinStore = SourcePinStore.shared
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @State private var serverOnline: Bool?
    @State private var serverStatusOwner = StreamingServerConnectionPolicy.StatusOwner()
    /// Blank shows the local arrangement. Search always starts from the complete section inventory.
    @State private var settingsQuery = ""
    @Environment(\.simpleViewOptions) private var simpleViewOptions
    @Environment(\.simpleViewVisit) private var simpleViewVisit
    @State private var showAllSettings = false
    #if os(macOS)
    @AppStorage(SettingsSectionLayout<MacSettingsCategory>.key) private var sectionLayout = SettingsSectionLayout<MacSettingsCategory>()
    #else
    @AppStorage(SettingsSectionLayout<SettingsSearchSection>.key) private var sectionLayout = SettingsSectionLayout<SettingsSearchSection>()
    #endif
    @State private var editingProfile: UserProfile?
    @State private var pendingDelete: UserProfile?   // context-menu delete confirmation target
    // Diagnostic-log export over the LAN: the sheet flag + the started (url, qr) payload. Identical to the
    // tvOS SettingsView flow (settings parity); the phone scans the QR to download vortx-diag.log.
    @State private var showDiagExport = false
    @State private var diagExport: (url: String, qr: Image)?
    @State private var diagMacPath: String?
    #if os(macOS)
    @State private var macRestartFailure: String?
    @State private var macRestartRecheck: Task<Void, Never>?
    /// Drives the "Share streaming server on this network" toggle (macOS only). Backed by
    /// NodeServer.sharedOnLAN, which persists and restarts the streaming-server child when it flips.
    @State private var shareOnLAN = NodeServer.sharedOnLAN
    @State private var didCopyLAN = false
    // EXTERNAL ENGINE MODE, host side (macOS only). VortXEngineHost is a headless service with no SwiftUI
    // in it by design (see its own file header: "a service that reaches into the UI layer cannot become
    // [a standalone daemon]"), so it publishes nothing and these mirrors are how the screen stays live.
    // They are refreshed on a one-second poll while this screen is visible, and every write goes THROUGH
    // the service, never around it.
    @State private var engineHostOn = VortXEngineHost.shared.isEnabled
    @State private var engineHostRetainsTimeline = VortXEngineHost.shared.retainsFullTimeline
    @State private var engineHostRunning = false
    @State private var engineHostSessions = 0
    /// The live pairing code and its countdown, nil when no window is open.
    @State private var enginePairingCode: String?
    @State private var enginePairingRemaining: TimeInterval = 0
    @State private var enginePairingError: String?
    @State private var enginePairingPending = false
    @State private var enginePairedDevices: [VortXPairedDevice] = []
    @State private var didCopyEngineAddress = false
    @State private var showEngineRevokeAllConfirm = false
    #endif
    @AppStorage("stremiox.hdrToneMapMode") private var hdrToneMapMode = "auto"   // auto / on / off
    // Match Frame Rate is an Apple TV display-mode preference (HDRDisplayMode owns the behavior), but it is
    // bound here on the SAME key so the setting reads and writes identically on every app and the account
    // restores one value for all of them.
    @AppStorage(HDRDisplayMode.matchFrameRateKey) private var matchFrameRate = HDRDisplayMode.defaultMatchFrameRate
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
    // "1" = the audio language chain mirrors the subtitle chain (the audio pickers hide); "0" = independent.
    @AppStorage("stremiox.matchAudioSub") private var matchAudioSubRaw = "0"
    @AppStorage(PlaybackSettings.Key.directLinksOnly) private var directLinksOnly = false
    @AppStorage(PlaybackSettings.Key.keepPlayingInBackground) private var keepPlayingInBackground = true
    @AppStorage(PlaybackSettings.Key.customMpvOptions) private var customMpvOptions = ""
    @AppStorage(VXProbe.defaultsKey) private var probeLogging = false   // gated diagnostic logging + heartbeat
    @AppStorage(PerformanceMode.overrideKey) private var perfMode = "auto"
    @AppStorage(BrowseRendering.lightKey) private var lightweightBrowsing = false
    @AppStorage(BrowseRendering.ambientKey) private var ambientEffects = "auto"
    @AppStorage(BrowseRendering.delayKey) private var trailerDelay = "auto"
    @AppStorage(BrowseRendering.framingKey) private var trailerFraming = "fill"
    @AppStorage(BrowseRendering.focalKey) private var trailerFocal = "center"
    @AppStorage(AudioOutputMode.key) private var audioOutput = AudioOutputMode.auto.rawValue
    @AppStorage(PlaybackSettings.Key.videoUpscaling) private var videoUpscaling = PerformanceMode.isConstrainedDevice
        ? VideoUpscaling.performance.rawValue : VideoUpscaling.standard.rawValue
    // Streaming/seek cache budget, stored as a raw byte count (0 = Off, -1 = Unlimited). @AppStorage is
    // Int-typed; Int is 64-bit on every Apple device this runs on, so the byte budgets are exact.
    @AppStorage(DiskCacheSetting.key) private var diskCacheBytes = 0   // Off by default, matching DiskCacheSetting.storedBytes; the cache is opt-in
    // Per-tab bar visibility (#117): the four hideable tabs, one key each (TabBarPrefs). Home,
    // Add-ons, and Settings have no toggle so the app can never lose its anchor or this screen.
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false
    @AppStorage(TabBarPrefs.hideDiscover) private var hideDiscoverTab = false
    @AppStorage(TabBarPrefs.hideLibrary) private var hideLibraryTab = false
    @AppStorage(TabBarPrefs.hideSearch) private var hideSearchTab = false
    @AppStorage("vortx.home.showCuratedRails") private var showCuratedRails = true
    /// Whether catalog cards may open the compact, data-honest quick-view sheet. This is deliberately a
    /// flat app preference: the shell reads the same key, and it should not follow a profile switch.
    @AppStorage("vortx.quickViewEnabled") private var quickViewEnabled = true
    // Apple TV Top Shelf mirror of Continue Watching. Settings parity: the SAME flat key the tvOS
    // SettingsView binds ("vortx.topShelf.showContinueWatching", declared on tvOS by
    // TopShelfSnapshotWriter, which the phone targets do not compile). It is surfaced here BECAUSE the
    // key syncs with the account: the row is on show in the living room, and the phone in your hand is
    // the natural place to turn it off. Nothing on iOS/iPad/Mac reads it, so the toggle only takes
    // effect on the Apple TV, which is what the row's caption says.
    @AppStorage("vortx.topShelf.showContinueWatching") private var topShelfCW = true
    @AppStorage("vortx.collections.refreshCadence") private var hubCadence = "daily"
    @AppStorage("vortx.detail.showFinancials") private var showFinancials = true
    @AppStorage("vortx.spoilerBlur") private var spoilerBlur = true
    // Spoiler-safe mode (SourcePreferences.spoilerSafeKey) supersets the legacy thumbnail-only blur: the ONE
    // visible toggle below drives both keys together so the detail views' `(spoilerSafe || spoilerBlur)` gate
    // has a single source of truth (no leftover legacy default-on blur when the user turns spoiler-safe off).
    @AppStorage(SourcePreferences.spoilerSafeKey) private var spoilerSafe = SourcePreferences.defaultSpoilerSafe
    @AppStorage("vortx.mergeDiscoverSearch") private var mergeDiscoverSearch = false   // fold Search into Discover (one surface)
    @AppStorage("vortx.mergeHomeDiscover") private var mergeHomeDiscover = true
    // Compact source rows (#117): parsed quality line instead of the raw release name. SAME key as tvOS.
    @AppStorage("vortx.streams.compactLabels") private var compactStreamLabels = false
    @AppStorage("vortx.streams.showSourceExplanations") private var showSourceExplanations = false
    // Remember filters: the source list's chips carry to the next title for this profile on this device.
    // Device-local (SettingsBackup.deviceLocalKeys). SAME key tvOS and Android bind.
    @AppStorage(SourceQuickFilterMemory.enabledKey) private var rememberQuickFilters = true
    #if os(iOS) || os(macOS)
    @AppStorage(PlayerEngineRouter.overrideKey) private var playerEngine = PlayerEngineRouter.Override.auto.rawValue
    // Dolby Vision for MKV (Beta): in-app remux -> AVPlayer. Stored as an OPTIONAL Bool for the same reason
    // as the tvOS row: the key is ABSENT until the viewer touches it and the router's absent-key default is ON
    // for a DV-capable display, so a plain `= false` binding showed Off while the remux lane was running and a
    // tap on the lying row wrote a real Off that killed Dolby Vision. nil = never set: render what the router
    // resolves (see dvRemuxBinding). Mirrors SourcesTV/SettingsView.
    @AppStorage(PlayerEngineRouter.dvRemuxKey) private var dvRemuxStored: Bool?
    #endif
    @State private var autoSkipDelaySeconds = AutoSkipSettings.delaySeconds()
    @AppStorage(CommunityTrickplay.settingKey) private var communityTrickplay = true   // share/fetch scrub previews
    // Give-to-get master switch: contribute + consume the whole community data pool. Default ON. Off = out of
    // the pool entirely (no contribute, no consume of any moat feature). See MoatConsent.
    @AppStorage(MoatConsent.key) private var moatContribute = true
    // "Singularity" community source index SERVE opt-in (per device). Default ON; requires sign-in to use.
    @AppStorage(SourceIndexClient.serveKey) private var singularityServe = true
    @AppStorage(SkipTimestampService.providerKey) private var skipProvider = "both"
    @AppStorage("stremiox.autoplayTrailers") private var autoplayTrailers = true
    @AppStorage("stremiox.trailerAutoplaySound") private var trailerAutoplaySound = true
    @AppStorage("stremiox.trailerAutoplayOrder") private var trailerAutoplayOrder = "any"
    @AppStorage("stremiox.trailerAutoplayTeasersOnly") private var trailerAutoplayTeasersOnly = false
    /// Trailer language (D11): the ISO-639-1 code the trailer picker prefers when choosing the YouTube id.
    /// Empty = follow the app UI language (the default; `TMDBClient.trailerLanguageOverride` treats empty as
    /// unset). Read by TMDBClient.preferredTrailerLanguages / trailerLanguageBaseCode.
    @AppStorage("stremiox.trailerLanguage") private var trailerLanguage = ""
    /// Auto-add watched to Library (D8): when playback of a title crosses ~60s it is added to the Library.
    /// Default ON. Read at the 60s progress tick in PlayerScreen / TVPlayerView via LibraryAutoAdd.
    @AppStorage("stremiox.autoAddLibrary") private var autoAddLibrary = true
    /// "Still watching?" prompt (#200): default ON = current behavior. Off disables both the idle-timeout
    /// guard and the binge-boundary guard in PlayerScreen (and TVPlayerView, same key), so playback never
    /// pauses to ask and auto-advance always proceeds straight through.
    @AppStorage("vortx.stillWatchingPrompt") private var stillWatchingPromptEnabled = true
    @AppStorage(BadSourceAutoRetrySetting.key) private var badSourceAutoRetry = BadSourceAutoRetrySetting.defaultEnabled
    /// Time label, Show clock and Hold to speed up: kept on this device under the same keys as Apple TV, Android
    /// and the web (PlayerTimeLabel.swift).
    @AppStorage(PlayerTimeLabelCore.Keys.timeLabelMode) private var timeLabelModeRaw = PlayerTimeLabelCore.defaultMode.rawValue
    @AppStorage(PlayerTimeLabelCore.Keys.showClock) private var showPlayerClock = PlayerTimeLabelCore.defaultShowClock
    @AppStorage(PlayerTimeLabelCore.Keys.holdSpeed) private var holdSpeed = PlayerTimeLabelCore.defaultHoldSpeed
    /// Use a game controller: a controller's buttons in the player. Off by default and kept on this device under the
    /// same key as Android and the web (ControllerActionTable). The description names the buttons of the
    /// controller in use, read when it shows and whenever a controller connects or disconnects.
    @AppStorage(ControllerActionTable.settingKey) private var controllerEnabled = ControllerActionTable.settingDefault
    @State private var controllerFamily: ControllerGlyphFamily?
    @AppStorage("vortx.stillWatchingAfterEpisodes") private var stillWatchingAfterEpisodes = 4
    /// Default player volume 0-100 (D5): the level a new playback starts at. The in-player volume slider
    /// writes this same key, so the last level persists; this picker sets it explicitly. Read by PlayerScreen.
    #if os(iOS)
    @AppStorage("vortx.player.verticalSwipes") private var verticalSwipes = false
    #endif
    @AppStorage("stremiox.playerVolume") private var playerVolume = 100.0
    // Empty string == built-in libmpv player; otherwise an ExternalPlayer.Target id to auto-open in.
    @AppStorage(ExternalPlayer.defaultKey) private var defaultExternalPlayer = ""
    @AppStorage("stremiox.seekStep") private var seekStep = "10"   // skip-button step in seconds; String to match the player + the picker tags
    @AppStorage("stremiox.autoLandscapeInPlayer") private var autoLandscapeInPlayer = true
    // Stremio mirror (account-owns-everything): default OFF = VortX keeps its own copy of each category
    // and a Stremio removal never removes it from VortX; ON = VortX tracks Stremio for that category.
    @AppStorage(MirrorSettings.addonsKey) private var mirrorAddons = false
    @AppStorage(MirrorSettings.libraryKey) private var mirrorLibrary = false
    @AppStorage(MirrorSettings.continueWatchingKey) private var mirrorCW = false
    /// App-language override ("system" = follow the device). Applied via AppLanguage; needs a relaunch.
    @State private var langSelection: String = AppLanguage.current ?? "system"
    /// Shown after a language pick to offer the relaunch that actually applies it (the localized bundle is
    /// chosen once at launch, so the change is invisible until the app quits and reopens).
    @State private var pendingLangRestart = false

    // Backup & Restore: carry local settings across the StremioX -> VortX move (see SettingsBackup).
    @State private var showBackupExporter = false
    @State private var showBackupImporter = false
    @State private var badgeImportViewer: SourceBadgeViewer?
    @State private var backupDocument: BackupDocument?
    @State private var backupAlert: BackupAlert?
    // Library import/export: carry a profile's saved titles + watch progress to another device or
    // profile, account-free (see LibraryPortability + ProfileStore.export/importLibraryItems).
    @State private var showLibraryExporter = false
    @State private var showLibraryImporter = false
    @State private var libraryDocument: BackupDocument?
    // Clear Continue Watching (Advanced): a durable, tombstoned bulk clear needs an explicit confirm.
    @State private var showClearCWConfirm = false
    #if os(macOS)
    /// The Mac keeps the exact same setting bindings, but scopes the dense desktop form to a real
    /// category so it is navigable rather than a single tall, narrow scrolling column.
    @State private var macSettingsCategory: MacSettingsCategory = .profile
    @FocusState private var macSettingsSearchFocused: Bool
    #endif

    /// The phone keeps the Settings form tight and scannable. Regular iPad layouts and macOS have enough
    /// width for the Cinema Glass card rhythm, so they get larger insets and a softer, broader corner.
    private var usesWideSettingsLayout: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    private var settingsRowInsets: EdgeInsets {
        VortXInlineGlassPolicy.rowInsets(wide: usesWideSettingsLayout)
    }

    var body: some View {
        NavigationStack {
            #if os(macOS)
            macSettingsShell
            #else
            Form {
                // Keep both search and layout recovery outside the arranged sections.
                styledSettingsSection(searchSection)
                styledSettingsSection(Section {
                    SettingsSectionControls(layout: $sectionLayout, showAll: $showAllSettings, searching: isSearching)
                })
                // When a search matches nothing, say so instead of leaving a blank form.
                if isSearching && !hasAnySettingsMatch {
                    styledSettingsSection(noSettingsMatchRow)
                }
                // Build one section at a time. A single Form tuple of every branch can
                // exhaust the main thread stack as SwiftUI resolves its type on iPhone.
                ForEach(touchVisibleSettingsSections, id: \.self) { section in
                    if simpleViewOptions.simple, !showAllSettings, !isSearching, let owner = simpleViewVisit {
                        NavigationLink(value: SimpleSettingsRoute(section: section, owner: owner)) {
                            HStack {
                                Text(section.title)
                                if sectionLayout.pinned.contains(section) {
                                    Image(systemName: "pin.fill").accessibilityLabel("Pinned")
                                }
                            }
                            .frame(minHeight: simpleViewOptions.controlHeight(44))
                        }
                    } else {
                        settingsSection(section)
                    }
                }
            }
            .navigationDestination(for: SimpleSettingsRoute.self) { route in
                SimpleSettingsPage(owner: route.owner, title: route.section.title,
                                   available: touchVisibleSettingsSections.contains(route.section)) {
                    settingsSection(route.section)
                }
            }
            // Grouped form style renders proper inset section cards + headers and a centered column
            // on macOS (the default macOS form style is the ugly full-width label-left layout). On the
            // brand canvas instead of the system gray, so it reads like the rest of the app.
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .listRowInsets(settingsRowInsets)
            #if os(iOS)
            // The row's layout insets and background share one gutter owner on every platform.
            .listRowSpacing(0)
            #endif
            .background(VortXProfileGlassCanvas(tint: Theme.Palette.accent).viewerBackground().ignoresSafeArea())
            .frame(maxWidth: usesWideSettingsLayout ? 1120 : .infinity, alignment: .center)
            .padding(.horizontal, usesWideSettingsLayout ? Theme.Space.sm : 0)
            .phonePartyTitle(String(localized: "Settings"))
            #endif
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
            // The whole Form follows the app accent (#49): toggles, segmented selections, picker
            // checkmarks, stepper +/- glyphs, navigation chevrons, and any selected row tint inherit
            // this instead of the system blue/grey, matching how tvOS SettingsView colors its
            // controls. Per-control `.tint` overrides below stay (destructive red, etc.).
            .tint(Theme.Palette.accent)
            // navigationTitle bridges into the single shared window toolbar on macOS where every mounted
            // tab stamps its own title, crashing NSToolbar on duplicate inserts. So it is iOS-only.
            #if os(iOS)
            .navigationTitle("Settings")
            #endif
            .sheet(isPresented: $showDiagExport, onDismiss: {
                VXDiagExport.shared.stop()
                diagExport = nil
            }) {
                diagExportSheet
            }
            .fileExporter(isPresented: $showBackupExporter, document: backupDocument,
                          contentType: .json, defaultFilename: SettingsBackup.defaultFilename()) { result in
                switch result {
                case .success:
                    backupAlert = BackupAlert(title: String(localized: "Backup Saved"),
                        message: String(localized: "Keep this file safe. Restore it in VortX to bring your settings across."))
                case .failure(let error):
                    backupAlert = BackupAlert(title: String(localized: "Backup Failed"), message: error.localizedDescription)
                }
            }
            .fileImporter(isPresented: $showBackupImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let badgeOwner = badgeImportViewer?.prefixIfCurrent(profiles.sourceBadgeViewer)
                        let count = try SettingsBackup.restore(from: try Data(contentsOf: url), badgeOwnerPrefix: badgeOwner)
                        // The restore only wrote UserDefaults, which no live store observes (UserDefaults KVO
                        // does not fire for our dotted keys), so re-read the init-once caches here. Without it
                        // the restored theme / rails / catalog prefs / playlists stay invisible AND the stale
                        // in-memory copies get flushed back over them on the next change, undoing the restore.
                        // The imported profile roster owns catalog order. Reload it before the flat
                        // discovery projections so a stale live profile cannot overwrite the restore.
                        ProfileStore.shared.reloadFromDefaults()
                        if badgeOwner != nil, badgeOwner == badgeImportViewer?.prefixIfCurrent(profiles.sourceBadgeViewer) {
                            profiles.removeDeletedSourceBadgeChoices()
                        }
                        SettingsBackup.reloadLiveStores()
                        backupAlert = BackupAlert(title: String(localized: "Restore Complete"),
                            message: "\(count) settings restored. Relaunch the app to apply everything.")
                    } catch {
                        backupAlert = BackupAlert(title: String(localized: "Restore Failed"), message: error.localizedDescription)
                    }
                case .failure(let error):
                    backupAlert = BackupAlert(title: String(localized: "Restore Failed"), message: error.localizedDescription)
                }
            }
            .fileExporter(isPresented: $showLibraryExporter, document: libraryDocument,
                          contentType: .json,
                          defaultFilename: LibraryPortability.defaultFilename(profile: profiles.active?.name ?? "Library")) { result in
                switch result {
                case .success:
                    backupAlert = BackupAlert(title: String(localized: "Library Exported"),
                        message: String(localized: "Saved this profile's titles and watch history. Import it on another device or into another profile."))
                case .failure(let error):
                    backupAlert = BackupAlert(title: String(localized: "Export Failed"), message: error.localizedDescription)
                }
            }
            .fileImporter(isPresented: $showLibraryImporter, allowedContentTypes: [.json]) { result in
                switch result {
                case .success(let url):
                    do {
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        let items = try LibraryPortability.decode(from: try Data(contentsOf: url))
                        let target = profiles.active?.name ?? String(localized: "this profile")
                        Task { @MainActor in
                            let result = await profiles.importLibraryItems(items)
                            var message = "\(result.applied) \(result.applied == 1 ? "title" : "titles") added to \(target)."
                            if result.skipped > 0 {
                                message += " \(result.skipped) \(result.skipped == 1 ? "title was" : "titles were") skipped: only standard catalog titles can be added to the main profile's account library."
                            }
                            backupAlert = BackupAlert(title: String(localized: "Library Imported"), message: message)
                        }
                    } catch {
                        backupAlert = BackupAlert(title: String(localized: "Import Failed"), message: error.localizedDescription)
                    }
                case .failure(let error):
                    backupAlert = BackupAlert(title: String(localized: "Import Failed"), message: error.localizedDescription)
                }
            }
            .alert(item: $backupAlert) { info in
                Alert(title: Text(info.title), message: Text(info.message), dismissButton: .default(Text("OK")))
            }
            .platformFullScreenCover(item: $editingProfile) { profile in
                ProfileEditorView(original: profile)
            }
            .confirmationDialog(pendingDelete.map { "Delete \($0.name)? Its settings and sign-in are removed." } ?? "",
                                isPresented: Binding(get: { pendingDelete != nil },
                                                     set: { if !$0 { pendingDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    if let p = pendingDelete { _ = profiles.remove(p) }
                    pendingDelete = nil
                }
                Button("Cancel", role: .cancel) { pendingDelete = nil }
            }
            // Track-language and subtitle-style edits belong to the ACTIVE profile: fold every
            // flat-key change back into it (the capturePlayback pattern, same as tvOS SettingsView).
            // The equality guard inside capturePlayback stops a profile switch's own flat-key writes
            // from echoing back as roster edits. Single-param onChange: the zero-/two-param forms are
            // iOS 17+, target here is iOS 16.
            .onValueChange(of: prefAudioLang) { _ in StreamRanking.invalidateCaches(); ProfileStore.shared.capturePlayback() }
            .onValueChange(of: prefSubLang) { _ in if matchAudioSubRaw == "1", prefAudioLang != prefSubLang { prefAudioLang = prefSubLang }; ProfileStore.shared.capturePlayback() }
            .onValueChange(of: matchAudioSubRaw) { _ in if matchAudioSubRaw == "1", prefAudioLang != prefSubLang { prefAudioLang = prefSubLang } }
            .onValueChange(of: prefForced) { _ in ProfileStore.shared.capturePlayback() }
            .onValueChange(of: subFont) { _ in ProfileStore.shared.capturePlayback() }
            .onValueChange(of: subSize) { _ in ProfileStore.shared.capturePlayback() }
            .onValueChange(of: subColor) { _ in ProfileStore.shared.capturePlayback() }
            .onValueChange(of: subBrightness) { _ in ProfileStore.shared.capturePlayback() }
            .onValueChange(of: subBackground) { _ in ProfileStore.shared.capturePlayback() }
            // Source-ranking taste AND the 13 stream filters are per-profile, but they bind
            // DIRECTLY to the SourcePreferences singleton (no @AppStorage mirror), so without a
            // capture a filter edit lived ONLY in the flat keys: the roster stayed nil and the
            // first profile switch's resetUnset apply wiped it (b176 review finding). ONE aggregate
            // trigger instead of a per-field chain: rankingSignature already folds every
            // ranking/filter knob (type order, add-on order, all 13 filters) into a single string
            // by design, so any change re-fires it, and 13 chained onChange modifiers blew the tvOS
            // body's type-check budget (b176 gate; mirrored here to keep this body cheap too). The
            // equality guard inside capturePlayback keeps a switch's own reload() echo from
            // becoming a roster edit unless it genuinely materializes new values.
            .onValueChange(of: sourcePrefs.playbackSignature) { _ in ProfileStore.shared.capturePlayback() }
            // Appearance is per-profile (accent + OLED chrome + text size, all mirrored into
            // ThemeManager); fold each change back into the active profile so it survives a
            // switch/relaunch, same as tvOS RootTabView. Without the accent/oled captures, the
            // launch-time applyTheme(active) in ProfileStore.init would write the profile's stale
            // accentID back over the just-picked one, resetting the accent on every relaunch.
            .onValueChange(of: theme.accentID) { _ in ProfileStore.shared.captureTheme() }
            .onValueChange(of: theme.oled) { _ in ProfileStore.shared.captureTheme() }
            .onValueChange(of: theme.textScale) { _ in ProfileStore.shared.captureTheme() }
            // Device-scoped settings (audioOutput, forceSDRTonemap, perfMode, directLinksOnly) are
            // deliberately NOT folded back: they describe THIS device, not the viewer.
            #if os(macOS)
            .onDisappear {
                macRestartRecheck?.cancel()
                macRestartRecheck = nil
            }
            #endif
            .task { @MainActor in
                // Live server monitor that never gives up: the embedded server cold-starts well
                // after launch, so a fixed window could expire and show "Offline" until a relaunch.
                // Retries fast while offline, keeps the badge fresh once up; restarts on each visit.
                while !Task.isCancelled {
                    #if os(macOS)
                    refreshMacRestartFailure()
                    #endif
                    if effectiveDirectLinksOnly {
                        serverOnline = nil
                        try? await Task.sleep(for: .seconds(12))
                        continue
                    }
                    let online = await refreshServerStatus()
                    guard !Task.isCancelled else { return }
                    #if os(macOS)
                    refreshMacRestartFailure()
                    #endif
                    try? await Task.sleep(for: .seconds(online ? 12 : 3))
                }
            }
            .task { updates.checkIfStale() }   // automatic network checks share the once-daily gate
            .onValueChange(of: updates.manualOutcome) { outcome in
                announceManualUpdateOutcome(outcome)
                if case .updateAvailable = outcome {
                    // Keep one sheet owner in the root shell. An explicit Settings request may use it from this
                    // tab, but unattended automatic checks retain the root's Home/player presentation gates.
                    updates.presentAvailableIfNeeded(force: true)
                }
            }
            // I-settings: ONE centralized hook records every preference write on the [settings] channel (see
            // SettingsChangeLog) while this screen is on view, covering all the @AppStorage controls without a
            // scattered .onChange per control.
            .modifier(SettingsChangeRecorder())
    }

    // MARK: Settings search

    /// The same rounded Cinema Glass row treatment is used by the phone form and the wide iPad/Mac form.
    /// Keeping it in one wrapper prevents a section from accidentally falling back to SwiftUI's grey
    /// grouped-list platter when a new section is added.
    private func styledSettingsSection<Content: View>(_ content: Content) -> some View {
        content
            .listRowBackground(VortXSettingsRowBackground(wide: usesWideSettingsLayout, tint: Theme.Palette.accent))
            .listRowInsets(settingsRowInsets)
            .listRowSeparator(.hidden)
    }

    /// The trimmed, lowercased query, computed once per body pass so `sectionMatches` is a plain `contains`.
    private var trimmedSettingsQuery: String {
        settingsQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Whether the user is actively filtering. An empty (or whitespace-only) field is treated as no filter.
    private var isSearching: Bool { !trimmedSettingsQuery.isEmpty }

    /// A section shows when there is no query, or when the query is a case-insensitive substring of the
    /// section's title or any of its row keywords.
    private func sectionMatches(_ id: SettingsSearchSection) -> Bool {
        let q = trimmedSettingsQuery
        guard !q.isEmpty else { return true }
        if id.title.lowercased().contains(q) || id.searchTitle.lowercased().contains(q) { return true }
        return id.keywords.contains { $0.contains(q) }
    }

    #if os(iOS)
    private struct SimpleSettingsRoute: Hashable {
        let section: SettingsSearchSection
        let owner: SimpleViewVisit
    }

    private var touchVisibleSettingsSections: [SettingsSearchSection] {
        if isSearching { return SettingsSearchSection.allCases.filter(sectionMatches) }
        let sectionLayout = simpleViewOptions.settingsLayout(self.sectionLayout, showingAll: showAllSettings,
                                                             keep: [.language, .playback, .audioSubtitle])
        return sectionLayout.sections(showingAll: showAllSettings)
    }
    #endif

    /// True when at least one section matches the current query (drives the empty-state row).
    private var hasAnySettingsMatch: Bool {
        SettingsSearchSection.allCases.contains { sectionMatches($0) }
    }

    /// The search field pinned at the top of Settings. Typing filters the sections below; the clear button
    /// (and clearing the text) restores the local layout. Styled like every other section.
    @ViewBuilder private var searchSection: some View {
        Section {
            HStack(spacing: Theme.Space.sm) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Theme.Palette.textTertiary)
                TextField("Search settings", text: $settingsQuery)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .submitLabel(.search)
                if !settingsQuery.isEmpty {
                    Button {
                        settingsQuery = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(Theme.Palette.textTertiary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Clear search"))
                }
            }
        }
    }

    /// Shown in place of the settings tree when a query matches nothing, so the form is never blank.
    @ViewBuilder private var noSettingsMatchRow: some View {
        Section {
            Text("No settings match \"\(settingsQuery)\".")
                .font(.callout)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
    }

    #if os(macOS)
    /// A compact desktop workspace around the existing sections. This is intentionally a custom HStack,
    /// not a second Settings scene: every control below keeps the same state and presentation owner.
    private var macSettingsShell: some View {
        HStack(spacing: 0) {
            macSettingsCategoryRail
                .onValueChange(of: macVisibleCategories) { _ in
                    macSettingsCategory = selectedSettingsCategory
                }
            Rectangle()
                .fill(Theme.Palette.hairline)
                .frame(width: 1)
                .accessibilityHidden(true)
            Form {
                if isSearching && !hasAnySettingsMatch {
                    styledSettingsSection(noSettingsMatchRow)
                } else {
                    ForEach(macVisibleSettingsSections, id: \.self) { section in
                        settingsSection(section)
                    }
                }
            }
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .listRowInsets(settingsRowInsets)
            .modifier(MacSettingsTypography())
            .safeAreaInset(edge: .top, spacing: 0) { macSettingsSearchField }
            .onDisappear { macSettingsSearchFocused = false }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(VortXProfileGlassCanvas(tint: Theme.Palette.accent).viewerBackground().ignoresSafeArea())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    // Keep a single native editor outside the Form's changing rows. The prompt,
    // icon and spare space all belong to the same click target.
    private var macSettingsSearchField: some View {
        HStack(spacing: Theme.Space.sm) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(Theme.Palette.textSecondary)
                .accessibilityHidden(true)
            TextField("Search settings", text: $settingsQuery, prompt: Text("Search settings"))
                .labelsHidden()
                .textFieldStyle(.plain)
                .font(Theme.Typography.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .autocorrectionDisabled(true)
                .focused($macSettingsSearchFocused)
                .accessibilityLabel("Search settings")
            if !settingsQuery.isEmpty {
                Button {
                    settingsQuery = ""
                    macSettingsSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, Theme.Space.md)
        .frame(maxWidth: .infinity, minHeight: 52)
        .vortxGlassField(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(Rectangle())
        .simultaneousGesture(TapGesture().onEnded { macSettingsSearchFocused = true })
        .padding(.horizontal, Theme.Space.md)
        .padding(.vertical, Theme.Space.sm)
    }

    private var macVisibleCategories: [MacSettingsCategory] {
        let sectionLayout = simpleViewOptions.settingsLayout(self.sectionLayout, showingAll: showAllSettings,
                                                             keep: [.playback, .subtitles])
        return sectionLayout.sections(showingAll: showAllSettings)
    }

    private var selectedSettingsCategory: MacSettingsCategory {
        let category = sectionLayout.selection(macSettingsCategory, showingAll: showAllSettings)
        let visible = macVisibleCategories
        return visible.contains(category) ? category : visible.first ?? .profile
    }

    private var macSettingsCategoryRail: some View {
        ScrollView {
            macSettingsCategoryList
        }
        .frame(minWidth: 200, idealWidth: 224, maxWidth: 248, maxHeight: .infinity, alignment: .leading)
        .vortxGlassStrip(edge: .trailing)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Settings categories")
    }

    private var macSettingsCategoryList: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            VStack(alignment: .leading, spacing: 3) {
                Text("SETTINGS")
                    .font(.caption2.weight(.bold))
                    .tracking(1.2)
                    .foregroundStyle(Theme.Palette.textTertiary)
                Text("\(macSettingsCategory.title)")
                    .font(Theme.Typography.sectionTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
            }
            .padding(.horizontal, Theme.Space.md)
            .padding(.top, Theme.Space.md)

            SettingsSectionControls(layout: $sectionLayout, showAll: $showAllSettings, searching: isSearching)
                .padding(.horizontal, Theme.Space.sm)
            VStack(spacing: 4) {
                ForEach(macVisibleCategories) { category in
                    Button {
                        macSettingsSearchFocused = false
                        macSettingsCategory = category
                        settingsQuery = ""
                    } label: {
                        HStack(spacing: Theme.Space.sm) {
                            Image(systemName: category.symbol)
                                .frame(width: 18)
                            Text(category.title)
                                .font(.system(size: simpleViewOptions.comfortable ? 16 : 14,
                                              weight: macSettingsCategory == category ? .semibold : .medium))
                            Spacer(minLength: 0)
                            if sectionLayout.pinned.contains(category) {
                                Image(systemName: "pin.fill").accessibilityHidden(true)
                            }
                        }
                        .foregroundStyle(macSettingsCategory == category ? Theme.Palette.onAccent : Theme.Palette.textSecondary)
                        .padding(.horizontal, Theme.Space.sm)
                        .frame(minHeight: simpleViewOptions.controlHeight(36))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background {
                            RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous)
                                .fill(macSettingsCategory == category ? VortXGlass.selectedFace(Theme.Palette.accent) : .clear)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(category.title)
                    .accessibilityValue(sectionLayout.pinned.contains(category) ? String(localized: "Pinned") : "")
                    .accessibilityAddTraits(macSettingsCategory == category ? [.isSelected] : [])
                }
            }
            .padding(.horizontal, Theme.Space.sm)

            Spacer(minLength: Theme.Space.md)
            Text("Search shows matching controls across every category.")
                .font(.caption2)
                .foregroundStyle(Theme.Palette.textTertiary)
                .padding(.horizontal, Theme.Space.md)
                .padding(.bottom, Theme.Space.md)
        }
    }

    private var macVisibleSettingsSections: [SettingsSearchSection] {
        if isSearching {
            return SettingsSearchSection.allCases.filter(sectionMatches)
        }
        return selectedSettingsCategory.sections
    }

    #endif

    // Erase each individual section before joining the branches, keeping both Forms shallow.
    private func settingsSection(_ section: SettingsSearchSection) -> AnyView {
        switch section {
        case .profiles: return AnyView(styledSettingsSection(profilesSection))
        case .language: return AnyView(styledSettingsSection(languageSection))
        case .account: return AnyView(styledSettingsSection(accountSection))
        case .stremioMirror: return AnyView(styledSettingsSection(stremioMirrorSection))
        case .playback: return AnyView(styledSettingsSection(playbackSection))
        case .downloads: return AnyView(styledSettingsSection(downloadsSection))
        case .notifications: return AnyView(styledSettingsSection(notificationsSection))
        case .streams: return AnyView(styledSettingsSection(streamsSection))
        case .community: return AnyView(styledSettingsSection(communitySection))
        case .server: return AnyView(styledSettingsSection(serverSection))
        case .tabBar: return AnyView(styledSettingsSection(tabBarSection))
        case .appearance: return AnyView(styledSettingsSection(appearanceSection))
        case .audioSubtitle: return AnyView(styledSettingsSection(audioSubtitleSection))
        case .subtitle: return AnyView(styledSettingsSection(subtitleSection))
        case .advanced: return AnyView(styledSettingsSection(advancedSection))
        case .backup: return AnyView(styledSettingsSection(backupSection))
        case .about: return AnyView(styledSettingsSection(aboutSection))
        case .engine: return AnyView(styledSettingsSection(engineSection))
        }
    }

    // MARK: Profiles

    @ViewBuilder private var profilesSection: some View {
        Section {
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
                        // Discoverable delete without opening the editor: right-click (Mac) / long-press
                        // (touch). The main profile can't be deleted; deleting the active one is blocked too
                        // (switch away first). Editor "Delete Profile" still works as the in-editor path.
                        .contextMenu {
                            if !profile.isOwner {
                                Button("Edit Profile") { editingProfile = profile }
                                if profile.id != profiles.activeID {
                                    Button("Delete Profile", role: .destructive) { pendingDelete = profile }
                                }
                            }
                        }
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
                .padding(.vertical, 2)
            }
            .listRowInsets(settingsRowInsets)
        } header: {
            Text("Profiles")
        } footer: {
            Text("Choose a profile to edit its colours, languages and watch history. Locked profiles need their PIN before editing.")
        }
    }

    // MARK: Language

    @ViewBuilder private var languageSection: some View {
        Section {
            Picker("App Language", selection: $langSelection) {
                Text("System Default").tag("system")
                ForEach(AppLanguage.supported, id: \.code) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            .onValueChange(of: langSelection) { newValue in
                AppLanguage.set(newValue == "system" ? nil : newValue)
                pendingLangRestart = true
            }
        } header: {
            Text("Language")
        } footer: {
            Text("Choose the app's language. \"System Default\" follows your device language. VortX must quit and reopen to apply a new language.")
        }
        .confirmationDialog("Apply language?", isPresented: $pendingLangRestart, titleVisibility: .visible) {
            Button("Quit Now", role: .destructive) { exit(0) }
            Button("Later", role: .cancel) {}
        } message: {
            Text("VortX needs to quit and reopen to display the app in the new language. Reopen it after it closes.")
        }
    }

    // Keep the live sync state with the backup actions, including changes still pending.
    @ViewBuilder private var backupStatus: some View {
        if let warning = vortxSync.syncWarningMessage {
            Label(warning, systemImage: "exclamationmark.icloud.fill")
                .foregroundStyle(.orange)
                .font(.subheadline.weight(.semibold))
            PushLink(vortxSync.accountSignInAgainRequired ? "Sign in again" : "Review sync") { SyncSettingsView() }
        } else if vortxSync.hasCompletedFirstSync {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(MoveSeeding.backedUpLine(
                        synchronizationIsComplete: vortxSync.synchronizationIsComplete,
                        pendingSettingsMessage: vortxSync.pendingSettingsMessage
                    )).font(.subheadline.weight(.semibold))
                    Text(MoveSeeding.lastSyncLine(vortxSync.lastSyncAt))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "checkmark.icloud.fill").foregroundStyle(Theme.Palette.accent)
            }
        } else if vortxSync.isSignedIn {
            Text(MoveSeeding.backedUpLine(
                synchronizationIsComplete: false,
                pendingSettingsMessage: vortxSync.pendingSettingsMessage
            ))
                .font(.subheadline).foregroundStyle(.secondary)
            Button {
                Task { @MainActor () async -> Void in _ = await vortxSync.pushThisDeviceForSyncNow() }
            } label: {
                Label("Sync now", systemImage: "arrow.triangle.2.circlepath")
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Label(MoveSeeding.headline, systemImage: "icloud")
                    .font(.subheadline.weight(.semibold))
                Text(MoveSeeding.message)
                    .font(.footnote).foregroundStyle(.secondary)
            }
            PushLink("Sign in / Create account") { SyncSettingsView() }
                .font(.subheadline.weight(.semibold))
        }
    }

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        Section("Account") {
            // LEAD with the VortX account: it is the app's own identity, shown prominently at the top.
            // Stremio, Trakt, and SIMKL are optional and now live behind the Integrations screen.
            VStack(alignment: .leading, spacing: 4) {
                Text(vortxSync.isSignedIn ? (vortxSync.account?.email ?? String(localized: "Signed in")) : String(localized: "Not signed in"))
                    .font(.headline)
                if vortxSync.isSignedIn, let vx = vortxSync.account {
                    Text("VortX · @\(vx.username) · end-to-end encrypted sync")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Sign in to VortX to sync your profiles, settings, and library across your devices.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let warning = vortxSync.syncWarningMessage {
                Label(warning, systemImage: "exclamationmark.icloud.fill").foregroundStyle(.orange)
            }
            PushLink(vortxSync.accountSignInAgainRequired ? "Sign in again" : "VortX account & sync") { SyncSettingsView() }
            // Optional imports and services that enrich VortX (Stremio, Trakt, SIMKL, Nuvio).
            PushLink("Integrations") { IntegrationsSettingsView() }
            ServiceHealthView.SettingsLink()
            PushLink("Import from Stremio") { StremioImportView() }
            PushLink("Metadata (TMDB, MDBList, fanart)") { MetadataKeysView() }
            PushLink("Debrid services") { DebridKeysView() }
            PushLink("Usenet provider") { UsenetProviderView() }
            PushLink("NZB indexers") { NZBIndexerSettingsView() }
            PushLink("Poster artwork (ERDB, ratings)") { XRDBSettingsView() }
            PushLink("Live TV (IPTV playlists)") { IPTVSettingsView() }
            PushLink("Media servers (Plex, Jellyfin, Emby)") { MediaServersSettingsView() }
        }
    }

    // MARK: Stremio mirror

    /// Per-category control of whether VortX mirrors a connected Stremio account. Default OFF for all
    /// three = VortX owns its own add-ons / library / Continue Watching: Stremio removals never remove
    /// them from VortX. Turn one ON to make VortX track Stremio for that category (adds and removes).
    @ViewBuilder private var stremioMirrorSection: some View {
        Section {
            Toggle("Two-way sync add-ons with Stremio", isOn: $mirrorAddons).tint(Theme.Palette.accent)
            Toggle("Mirror library from Stremio", isOn: $mirrorLibrary).tint(Theme.Palette.accent)
            Toggle("Mirror Continue Watching from Stremio", isOn: $mirrorCW).tint(Theme.Palette.accent)
        } header: {
            Text("Stremio mirror")
        } footer: {
            Text("Off (recommended) is one-way: VortX pulls your Stremio add-ons, library, and Continue Watching in, but never lets Stremio take them back out. Removing an add-on in VortX hides it here only and leaves your Stremio account untouched, your library keeps titles Stremio no longer has, and a resume position never rolls back to an older or finished Stremio copy. On makes VortX track Stremio for that category, so a removal, a rewind, or a finish there applies here too. Your add-ons, library, and Continue Watching always stay even when you are signed out of Stremio.")
        }
    }

    // MARK: Playback

    /// The Dolby Vision for MKV toggle, resolved the way the ROUTER resolves it rather than from a bare stored
    /// Bool. With the key absent the getter reports `PlayerEngineRouter.dvRemuxEnabled`, which is what playback
    /// will actually do, so the toggle can no longer read Off while true Dolby Vision is running. The setter
    /// always writes an EXPLICIT value, which then wins over the remote and display defaults.
    private var dvRemuxBinding: Binding<Bool> {
        Binding(
            get: {
                dvRemuxStored
                    ?? PlayerEngineRouter.dvRemuxEnabled(dvDisplayCapable: DVDisplaySupport.isCapable)
            },
            set: { dvRemuxStored = $0 })
    }

    @ViewBuilder private var playbackSection: some View {
        let installedExternalPlayers = discoveredPlayers ?? []
        Section {
            if PlayerActionSettings.canEdit {
                PushLink("Device playback check") { PlaybackCheckView() }
            }
            if PlaybackSettings.directLinksOnlyForced {
                // This build does not bundle the torrent engine: read-only, no toggle.
                HStack {
                    Text("Direct Links Only")
                    Spacer()
                    Label("Not bundled", systemImage: "lock.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            } else {
                Toggle("Direct Links Only", isOn: directLinksOnlyBinding)
                    .tint(Theme.Palette.accent)
            }
            Picker("Audio output", selection: $audioOutput) {
                ForEach(AudioOutputMode.settingsChoices, id: \.rawValue) { Text($0.label).tag($0.settingsTag(selected: audioOutput)) }
            }
            .accessibilityHint(String(localized: "Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture) and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv."))
            Picker("Video upscaling", selection: $videoUpscaling.manualPlaybackEdit(.scaling)) {
                ForEach(VideoUpscaling.allCases, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            if VortXCacheShedPolicy.diskCacheSizeSelectionAvailable {
                Picker("Streaming cache", selection: $diskCacheBytes) {
                    ForEach(DiskCacheSetting.pickerOptions, id: \.id) { Text($0.label).tag(Int($0.id)) }
                }
            } else {
                HStack {
                    Text("Streaming cache")
                    Spacer()
                    Label(VortXCacheShedPolicy.unavailableDiskCacheState, systemImage: "lock.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(String(localized: "Streaming cache unavailable"))
                .accessibilityValue(VortXCacheShedPolicy.unavailableDiskCacheState)
                .accessibilityHint(VortXCacheShedPolicy.unavailableDiskCacheAccessibilityHint)
            }
            #if os(iOS) || os(macOS)
            Picker("Player engine", selection: $playerEngine) {
                ForEach(PlayerEngineRouter.offeredOverrides, id: \.rawValue) { Text($0.label).tag($0.rawValue) }
            }
            Text("Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture) and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv.")
                .font(.caption).foregroundStyle(.secondary)
            #if VORTX_AETHER_ENGINE
            AetherPlaybackOptions()
            #endif
            Toggle("Dolby Vision for MKV (Beta)", isOn: dvRemuxBinding)
                .tint(Theme.Palette.accent)
            Text("Plays Dolby Vision .mkv from debrid via an in-app remux. Experimental; falls back automatically if it fails.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Off forces HDR10 tone-mapping for every Dolby Vision MKV.")
                .font(.caption).foregroundStyle(.secondary)
            Text("Using a Mac for this lives under Streaming Server.")
                .font(.caption).foregroundStyle(.secondary)
            #endif
            Picker("Skip step", selection: $seekStep) {
                ForEach(["10", "15", "30"], id: \.self) { Text("\($0)s").tag($0) }
            }
            Picker("Auto-skip intro, recap & credits", selection: Binding(
                get: { autoSkipDelaySeconds },
                set: { value in
                    autoSkipDelaySeconds = value
                    AutoSkipSettings.setDelaySeconds(Double(value))
                }
            )) {
                ForEach(AutoSkipSettings.choices, id: \.self) { value in
                    Text(AutoSkipSettings.choiceLabels[value] ?? "\(value)s").tag(Double(value))
                }
            }
            Text("The countdown runs only during playback. Off keeps the manual Skip button. Intro and recap choices apply to this profile on this device.")
                .font(.caption).foregroundStyle(.secondary)
            if autoSkipDelaySeconds > 0, let choices = AutoSkipKindToggles(core: core) {
                choices.id(profiles.activeID).tint(Theme.Palette.accent)
            }
            if let timing = IntroPromptControl(core: core) {
                timing.id(profiles.activeID)
            }
            CinemaIntroSettings()
            Picker("Skip timestamps source", selection: $skipProvider) {
                Text("TheIntroDB").tag("theintrodb")
                Text("SkipDB").tag("skipdb")
                Text("Both").tag("both")
            }
            PushLink("Skip database key") { SkipKeysView() }
            if PlayerActionSettings.canEdit {
                PushLink("Customize player controls") { PlayerActionSettings() }
                PushLink("Keyboard shortcuts") { PlayerShortcutSettings() }
            }
            PushLink("Seek bar style") { SeekBarStylePicker() }
            PushLink("Seek previews") { SeekPreviewSettings() }
            PushLink("Your preview server") { HostedPreviewSettings() }
            Toggle("Community scrub previews", isOn: $communityTrickplay)
                .tint(Theme.Palette.accent)
            Text("When sharing is enabled, use saved previews for the same movie or episode and contribute missing thumbnails and timing. Different cuts may vary.")
                .font(.caption).foregroundStyle(.secondary)
            NetworkUseSettings()
            Toggle("Autoplay trailers", isOn: $autoplayTrailers)
                .tint(Theme.Palette.accent)
            if autoplayTrailers {
                Toggle("Autoplay trailer sound", isOn: $trailerAutoplaySound)
                    .tint(Theme.Palette.accent)
                Picker("Which trailer to play", selection: $trailerAutoplayOrder) {
                    Text("Any").tag("any")
                    Text("Oldest").tag("oldest")
                    Text("Latest").tag("latest")
                }
                Toggle("Teasers only", isOn: $trailerAutoplayTeasersOnly)
                    .tint(Theme.Palette.accent)
                Picker("Trailer delay", selection: $trailerDelay) {
                    Text("Auto").tag("auto")
                    Text("1 second").tag("1")
                    Text("3 seconds").tag("3")
                    Text("5 seconds").tag("5")
                    Text("10 seconds").tag("10")
                }
                Picker("Preview framing", selection: $trailerFraming) {
                    Text("Fit").tag("fit")
                    Text("Fill").tag("fill")
                    Text("Zoom").tag("zoom")
                }
                if trailerFraming != "fit" {
                    Picker("Focal point", selection: $trailerFocal) {
                        Text("Center").tag("center")
                        Text("Top").tag("top")
                        Text("Bottom").tag("bottom")
                        Text("Left").tag("left")
                        Text("Right").tag("right")
                    }
                }
                Text("Oldest and Latest use the trailer's publication date. If no trailer matches, the artwork stays visible. You can still play trailers manually.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // Trailer language (D11): the language the trailer picker prefers when choosing the YouTube id.
            // "App language" (the default) leaves the key empty so it follows the app UI language; a set
            // value becomes the highest-priority trailer language in TMDBClient.preferredTrailerLanguages.
            Picker("Trailer language", selection: $trailerLanguage) {
                Text("App language").tag("")
                ForEach(AppLanguage.supported, id: \.code) { lang in
                    Text(lang.name).tag(lang.code)
                }
            }
            PlayerSoundSettingsLink(core: core)
            // Default player volume (D5): the level a new playback starts at. The in-player volume slider
            // writes the same key, so this also reflects the last level used. Coarse 0/25/50/75/100 steps,
            // plus the exact current level as its own row when the in-player slider left it off-step (e.g.
            // 60%), so the picker never snap-misreports the real starting level.
            Picker("Default volume", selection: playerVolumeSelection) {
                ForEach(playerVolumeSteps, id: \.self) { pct in
                    Text(pct == 100 ? "Max (100%)" : "\(pct)%").tag(pct)
                }
            }
            #if os(iOS)
            Toggle("Swipe to adjust brightness and volume", isOn: $verticalSwipes)
                .tint(Theme.Palette.accent)
            Text("Swipe up or down on the left for brightness or the right for player volume. Lift to apply. Brightness returns when you leave the player.")
                .font(.caption).foregroundStyle(.secondary)
            #elseif os(macOS)
            Text("Hold H while watching to use the faster speed. Release it to return to your previous speed.")
                .font(.caption).foregroundStyle(.secondary)
            #endif
            // Auto-add a title to the Library once ~60s of it has played (D8). Default ON. The engine adds it
            // through the account library on the main profile; overlay profiles are skipped (never touch the
            // account library). A manual removal is remembered so a title is not force-re-added on replay.
            Toggle("Auto-add watched to Library", isOn: $autoAddLibrary)
                .tint(Theme.Palette.accent)
            Toggle("Automatically retry failed sources", isOn: $badSourceAutoRetry)
                .tint(Theme.Palette.accent)
            Text("Retry a failed load and try another eligible source if needed. Turn off to retry or choose a source yourself.")
                .font(.caption).foregroundStyle(.secondary)
            if let choices = EpisodeEndSettings(core: core) {
                choices.id(profiles.activeID)
            }
            WholeEpisodeSettingsLink(core: core)
            PostPlaySettings()
            Toggle("Still watching prompt", isOn: $stillWatchingPromptEnabled)
                .tint(Theme.Palette.accent)
            Text("Pauses and asks if you are still watching after a long idle stretch or many auto-played episodes. Turn off to keep playing.")
                .font(.caption).foregroundStyle(.secondary)
            if stillWatchingPromptEnabled {
                Picker("Ask after this many episodes", selection: $stillWatchingAfterEpisodes) {
                    ForEach([2, 3, 4, 5, 6, 8, 10], id: \.self) { Text("\($0)").tag($0) }
                }
            }
            Picker(PlayerTimeChrome.text("SETTING_TIME_LABEL"), selection: Binding(
                get: { PlayerTimeLabelCore.parseTimeLabelMode(timeLabelModeRaw).rawValue },
                set: { timeLabelModeRaw = $0 })) {
                ForEach(PlayerTimeLabelCore.Mode.allCases, id: \.self) { mode in
                    Text(PlayerTimeChrome.modeTitle(mode)).tag(mode.rawValue)
                }
            }
            Text(PlayerTimeChrome.text("SETTING_TIME_LABEL_DESCRIPTION"))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(PlayerTimeChrome.text("SETTING_CLOCK"), isOn: $showPlayerClock)
                .tint(Theme.Palette.accent)
            Text(PlayerTimeChrome.text("SETTING_CLOCK_DESCRIPTION"))
                .font(.caption).foregroundStyle(.secondary)
            Picker(PlayerTimeChrome.text("SETTING_HOLD_SPEED"), selection: Binding(
                get: { PlayerTimeLabelCore.parseHoldSpeed(holdSpeed) },
                set: { holdSpeed = $0 })) {
                ForEach(PlayerTimeLabelCore.holdSpeedChoices, id: \.self) { speed in
                    Text(PlayerTimeLabelCore.holdPill(speed, words: .device).text).tag(speed)
                }
            }
            Text(PlayerTimeChrome.text("SETTING_HOLD_SPEED_DESCRIPTION"))
                .font(.caption).foregroundStyle(.secondary)
            Toggle(PlayerControllerCopy.toggleLabel, isOn: $controllerEnabled)
                .tint(Theme.Palette.accent)
            Text(PlayerControllerCopy.description(family: controllerFamily, platform: .apple))
                .font(.caption).foregroundStyle(.secondary)
                .accessibilityLabel(PlayerControllerCopy.description(family: controllerFamily, platform: .apple, spoken: true))
                .onAppear { controllerFamily = PlayerControllerPad.connectedFamily() }
                .onReceive(PlayerControllerPad.changes) { _ in controllerFamily = PlayerControllerPad.connectedFamily() }
            #if os(iOS)
            Toggle("Landscape in player", isOn: $autoLandscapeInPlayer)
                .tint(Theme.Palette.accent)
            // Background playback applies to debrid and direct streams too, not only the bundled torrent
            // engine, so it is offered whether or not this build forces direct-links-only.
            Toggle("Keep playing in background", isOn: $keepPlayingInBackground)
                .tint(Theme.Palette.accent)
            #endif
            if !installedExternalPlayers.isEmpty || defaultExternalPlayer == VidHubHandoff.id {
                Picker("Play in", selection: $defaultExternalPlayer) {
                    Text("Built-in player").tag("")
                    if defaultExternalPlayer == VidHubHandoff.id, !installedExternalPlayers.contains(where: { $0.isVidHub }) {
                        Text("VidHub (unavailable)").tag(VidHubHandoff.id)
                    }
                    ForEach(installedExternalPlayers) { Label($0.name, systemImage: $0.icon).tag($0.id) }
                }
            }
        } header: {
            Text("Playback")
                .onAppear {
                    discoveredPlayers = ExternalPlayer.installed
                }
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text(PlaybackSettings.directLinksOnlyForced
                     ? String(localized: "This build does not bundle the torrent engine. Only direct and debrid links can play.")
                     : String(localized: "Hide torrent and magnet sources. Only direct and debrid links will play."))
                Text(String(localized: "Auto plays HLS and Dolby Vision through AVPlayer (AirPlay and Picture in Picture) and uses the built-in libmpv player for torrents, MKV, and anything AVPlayer cannot open. If a stream will not start, choose Always libmpv."))
                Text(AudioOutputMode(rawValue: audioOutput)?.detail ?? "")
                Text(VideoUpscaling(rawValue: videoUpscaling)?.detail ?? "")
                Text(diskCacheFooter)
                if defaultExternalPlayer == VidHubHandoff.id {
                    Text(VidHubHandoff.explanation)
                } else if !installedExternalPlayers.isEmpty {
                    Text("Direct and debrid streams open straight in your chosen player, which then handles playback and resume. Torrents, header-protected sources, and trailers always use the built-in player.")
                }
            }
        }
    }

    @ViewBuilder private var advancedSection: some View {
        Section {
            TextField("profile=gpu-hq\nscale=ewa_lanczossharp", text: $customMpvOptions, axis: .vertical)
                .lineLimit(3...10)
                .font(.system(.callout, design: .monospaced))
                .autocorrectionDisabled(true)
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Text("To mark a playback issue, choose Record a problem in Player settings. The local report works with logging off.")
                .font(.caption).foregroundStyle(.secondary)
            // Gated diagnostic logging: turning it on starts the once-a-second heartbeat immediately
            // (no relaunch); the same key can also be set with VORTX_PROBE=1 at launch.
            Toggle("Diagnostic logging", isOn: $probeLogging)
                .tint(Theme.Palette.accent)
                .onValueChange(of: probeLogging) { on in if on { VXProbeHeartbeat.start() } }
            Text("Logs detailed activity for troubleshooting.")
                .font(.caption).foregroundStyle(.secondary)
            // Export the rolling diagnostic log. On macOS the Mac has a filesystem, so save it to Downloads
            // and reveal it in Finder; on iOS a phone on the same Wi-Fi scans the QR to download it.
            Button("Export diagnostic log") {
                #if os(macOS)
                diagMacPath = VXDiagExport.shared.revealInFinder()
                #else
                diagExport = VXDiagExport.shared.start()
                #endif
                showDiagExport = true
            }
            .tint(Theme.Palette.accent)
            // Direct save/share of the same rolling log, with no QR and no second device: the native share
            // sheet offers Files, AirDrop, and Mail (macOS gets the share menu). Additive to the QR path
            // above, which stays. Offered whenever the log file has content, regardless of the toggle, so a
            // user who turned logging off after capturing can still hand it over (matching the QR path, which
            // serves whatever bytes are on disk). Only when no capture has ever happened does a guidance
            // button explain how to produce a log, so we never hand over a nonexistent or empty file.
            if hasDiagnosticLog {
                ShareLink(
                    "Save or share log",
                    item: DiagnosticLogTransfer(),
                    preview: SharePreview("VortX diagnostic log")
                )
                    .tint(Theme.Palette.accent)
            } else {
                Button("Save or share log") {
                    backupAlert = BackupAlert(title: String(localized: "No Diagnostic Log Yet"),
                        message: String(localized: "Turn on Diagnostic logging, reproduce the issue, then export the log."))
                }
                .tint(Theme.Palette.accent)
            }
            // Clear the whole Continue Watching rail, durably: tombstoned per title (LibraryTombstones)
            // exactly like the long-press per-item remove, so sync can never resurrect the rail.
            Button(role: .destructive) {
                showClearCWConfirm = true
            } label: {
                Label("Clear Continue Watching", systemImage: "minus.circle")
            }
            .confirmationDialog("Clear Continue Watching?", isPresented: $showClearCWConfirm, titleVisibility: .visible) {
                Button("Clear Continue Watching", role: .destructive) {
                    CoreBridge.shared.clearContinueWatching()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Removes every title from Continue Watching on this profile, across all your devices. Titles stay watchable from Search and Discover.")
            }
        } header: {
            Text("Advanced (mpv options)")
        } footer: {
            Text("For power users; one option=value per line. Applied on top of VortX's defaults the next time a video starts.")
        }
    }

    /// Whether the share action has anything to export. This metadata check is intentionally the only file
    /// work performed while SwiftUI evaluates the view. `DiagnosticLogTransfer` reads, sanitises, and writes
    /// the share copy lazily after the owner taps Share, avoiding a full-log rewrite on every body pass.
    ///
    /// This remains keyed on file content rather than VXProbe.enabled, so a capture can still be shared after
    /// logging is turned off. The transfer hands over a sanitised copy, never the live cache file.
    private var hasDiagnosticLog: Bool {
        let live = VXProbe.logFileURL
        guard let values = try? live.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize else { return false }
        return size > 0
    }

    /// QR export sheet for the diagnostic log: the phone scans the code, downloads vortx-diag.log over the
    /// LAN, and sends it on. Dismissing stops the local server so the log is not left served. Kept visually
    /// identical to the tvOS export overlay for settings parity.
    @ViewBuilder private var diagExportSheet: some View {
        VStack(spacing: 24) {
            Text("Export diagnostic log")
                .font(.title2.bold()).foregroundStyle(Theme.Palette.textPrimary)
            #if os(macOS)
            if let path = diagMacPath {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 48)).foregroundStyle(Theme.Palette.accent)
                Text("Saved to Downloads and revealed in Finder.")
                    .font(.headline).foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
                Text(path)
                    .font(.footnote).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center).textSelection(.enabled)
                Text("Send that vortx-diag.log file over.")
                    .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("Could not write the diagnostic log. Turn on Diagnostic logging first, then try again.")
                    .font(.headline).foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
            }
            #else
            if let export = diagExport {
                export.qr
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: 320, maxHeight: 320)
                    .background(Color.white)
                    .padding(12)
                Text(export.url)
                    .font(.headline).foregroundStyle(Theme.Palette.textPrimary)
                Text("Scan with your phone on the same Wi-Fi to download the log, then send it over.")
                    .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
            } else {
                Text("Connect this device to Wi-Fi to export the diagnostic log.")
                    .font(.headline).foregroundStyle(Theme.Palette.textPrimary)
                    .multilineTextAlignment(.center)
            }
            #endif
            Button("Done") {
                showDiagExport = false
                VXDiagExport.shared.stop()
                diagExport = nil
            }
            .tint(Theme.Palette.accent)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .vortxDialogSurface()
    }

    // Defer synchronous application lookups until Playback becomes visible.
    // Each Settings visit shares a single result between the picker and footer.
    @State private var discoveredPlayers: [ExternalPlayer.Target]?

    private var effectiveDirectLinksOnly: Bool { PlaybackSettings.directLinksOnly }

    /// Describes only the capability that is active on this MPVKit build. A stored disk-size preference is
    /// intentionally preserved but not shown as active until payload offload has been confirmed.
    private var diskCacheFooter: String {
        guard VortXCacheShedPolicy.diskCacheSizeSelectionAvailable else {
            return VortXCacheShedPolicy.unavailableDiskCacheAccessibilityHint
        }
        let base = String(localized: "A bigger streaming cache buffers more video on disk so you can seek minutes ahead without re-buffering. Unlimited is still capped to half your free space and the cache clears when a title finishes, so it never fills your device.")
        guard diskCacheBytes != 0 else { return base }
        // currentUsageBytes sums the on-disk mpv-cache dir, which stays EMPTY on this MPVKit build (the
        // buffer is RAM-resident), so it always read "0 KB". Show the real RAM-bounded budget instead.
        let budget = DiskCacheSetting.humanReadable(DiskCacheSetting.resolvedMaxBytes())
        return base + "\n" + String(localized: "Cache budget: \(budget).")
    }

    /// Direct Links Only writes the flat key; turning it OFF cold-starts the embedded server so
    /// torrents work again without a relaunch (guarded out of the Lite build that ships no server).
    /// Picker rows for default volume: the coarse 0/25/50/75/100 steps, plus the exact current level when the
    /// in-player fine slider left `stremiox.playerVolume` off-step (e.g. 60), so the picker can show the real
    /// value instead of snapping it to a wrong neighbour.
    private var playerVolumeSteps: [Int] {
        let steps = [0, 25, 50, 75, 100]
        let current = Int(playerVolume.rounded())
        return steps.contains(current) ? steps : (steps + [current]).sorted()
    }

    /// Maps the continuous `stremiox.playerVolume` (0-100 Double, shared with the in-player slider) onto the
    /// `playerVolumeSteps` picker. The getter returns the exact current level (which `playerVolumeSteps`
    /// always includes) so the shown selection matches the real starting level; the setter writes the chosen
    /// percentage so the player launches at that level.
    private var playerVolumeSelection: Binding<Int> {
        Binding(
            get: { Int(playerVolume.rounded()) },
            set: { playerVolume = Double($0) }
        )
    }

    @ViewBuilder private var notificationsSection: some View {
        Section {
            EpisodeReminderSettings()
        } header: {
            Text("Notifications")
        }
    }

    // MARK: Downloads

    @ViewBuilder private var downloadsSection: some View {
        Section {
            #if os(macOS)
            MacDownloadLocationSettings()
            #endif
            DownloadTripSettingsControls()
        } header: {
            Text("Downloads")
        }
    }

    private var directLinksOnlyBinding: Binding<Bool> {
        Binding(
            get: { directLinksOnly },
            set: { value in
                directLinksOnly = value
                #if !VORTX_NO_EMBEDDED_SERVER
                if !value, !ProcessInfo.processInfo.arguments.contains("-stremiox-no-server") {
                    NodeServer.startIfNeeded()
                }
                #endif
            }
        )
    }

    // MARK: Streams

    @ViewBuilder private var streamsSection: some View {
        Section {
            Menu {
                ForEach(SourcePreset.allCases) { preset in
                    Button { sourcePrefs.apply(preset) } label: {
                        Text(preset.label)
                        Text(preset.detail)
                    }
                }
            } label: {
                Label("Apply a quality preset", systemImage: "wand.and.stars")
            }
            .tint(Theme.Palette.accent)
            // Smart Source Selection (Lane A): the chip panel (Prefer / Only / Avoid + Avoid behavior +
            // Auto-pick + live preview) binds directly to the SourcePreferences singleton, the same
            // direct-singleton pattern the rest of this section uses.
            SourceFilterChipsView(prefs: sourcePrefs)
                .listRowInsets(settingsRowInsets)
            FocusedSourceSetting()
            Toggle("Use add-on ranking order", isOn: $sourcePrefs.useAddonOrder)
                .tint(Theme.Palette.accent)

            if !sourcePrefs.useAddonOrder {
                ForEach(Array(sourcePrefs.typeOrder.enumerated()), id: \.element) { index, sourceType in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(sourceType.label)
                            Text(sourceType.detail)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        // Reorder controls follow the accent (#49), dimmed when disabled at an end,
                        // the touch twin of tvOS's accent reorder chips.
                        Button {
                            sourcePrefs.moveType(at: index, direction: -1)
                        } label: {
                            Image(systemName: "chevron.up")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(index == 0 ? Theme.Palette.textTertiary : Theme.Palette.accent)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == 0)
                        Button {
                            sourcePrefs.moveType(at: index, direction: 1)
                        } label: {
                            Image(systemName: "chevron.down")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(index == sourcePrefs.typeOrder.count - 1 ? Theme.Palette.textTertiary : Theme.Palette.accent)
                        }
                        .buttonStyle(.borderless)
                        .disabled(index == sourcePrefs.typeOrder.count - 1)
                    }
                }
            }
            Picker("Safety filter", selection: $sourcePrefs.safetyMode) {
                Text("Off").tag("off")
                Text("Balanced").tag("balanced")
                Text("Strict").tag("strict")
            }
            // Hide / Require word fields moved to the Smart source selection chip panel above (Avoid / Only
            // words, same keys); the regex toggle stays because it governs those word fields and the panel
            // does not cover it.
            Toggle("Match words as regex", isOn: $sourcePrefs.keywordsAreRegex).tint(Theme.Palette.accent)
            Text(sourcePrefs.keywordsAreRegex
                 ? String(localized: "Only / Avoid words in Smart source selection are case-insensitive regex patterns (e.g. require 2160p.*(remux|bluray), hide \\b(cam|ts)\\b). An invalid pattern is ignored.")
                 : String(localized: "Turn on to treat the Only / Avoid words in Smart source selection as full regex patterns instead of comma-separated words."))
                .font(.footnote).foregroundStyle(.secondary)
            // Instant sources / Hide dead torrents / HDR only / Hide AV1 / Preferred audio only moved to the
            // Smart source selection chip panel above (Cached / Dead swarms / HDR-DV / AV1 / My audio chips,
            // same keys). The resolution + file-size caps below stay because the chip panel does not cover them.
            Picker("Max quality", selection: $sourcePrefs.maxResolution) {
                Text("Unlimited").tag(0)
                Text("4K").tag(4000)
                Text("1080p").tag(1080)
                Text("720p").tag(720)
            }
            // Minimum quality (#117): the floor twin of Max quality. Only drops a source whose KNOWN
            // resolution sits below the floor; sources with no stated resolution are kept.
            Picker("Minimum quality", selection: $sourcePrefs.minResolution) {
                Text("Off").tag(0)
                Text("720p").tag(720)
                Text("1080p").tag(1080)
                Text("4K").tag(2160)
            }
            // Hide unknown quality moved to the Smart source selection chip panel above (Stated quality chip,
            // same key).
            Picker("Max file size", selection: $sourcePrefs.maxFileSizeGB) {
                Text("Unlimited").tag(0.0)
                Text("2 GB").tag(2.0)
                Text("5 GB").tag(5.0)
                Text("10 GB").tag(10.0)
                Text("15 GB").tag(15.0)
                Text("20 GB").tag(20.0)
                Text("30 GB").tag(30.0)
                Text("50 GB").tag(50.0)
            }
            // Title match (#172): hide sources whose release name does not match the title being opened.
            Picker("Title match", selection: $sourcePrefs.titleMatchThreshold) {
                Text("Off").tag(0)
                Text("50%").tag(50)
                Text("70%").tag(70)
                Text("90%").tag(90)
            }
            Text("Hides sources whose file name matches the title or episode you opened less than this. Sources without a file name are kept, and a title never loses every source.")
                .font(.footnote).foregroundStyle(.secondary)
            SourceBadgeSettings()
            // Compact source rows (#117): display-only, hides the raw release-name line under each source
            // so a row reads as "2160p · Remux · DV · 12.4 GB" from the parsed badges + tags.
            Toggle("Compact source rows", isOn: $compactStreamLabels).tint(Theme.Palette.accent)
            Text("Show each source as its parsed quality line (resolution, format, size) instead of the raw release name.")
                .font(.footnote).foregroundStyle(.secondary)
            Toggle("Show source explanations", isOn: $showSourceExplanations).tint(Theme.Palette.accent)
            // Remember filters: device-local, per profile; turning it off forgets what was kept.
            Toggle("Remember filters", isOn: Binding(get: { rememberQuickFilters }, set: { (on: Bool) in
                rememberQuickFilters = on
                if !on { SourceQuickFilterMemory.forgetAll() }
            }))
            .tint(Theme.Palette.accent)
            Text("Keep your Cache, range and codec choices in the source list for the next title, for this profile on this device.")
                .font(.footnote).foregroundStyle(.secondary)
            // Pinned sources (#15): long-press a source on any title to pin it; this clears them all.
            if pinStore.pinnedCount > 0 {
                Button(role: .destructive) { pinStore.clearAll() } label: {
                    Label("Clear pinned sources (\(pinStore.pinnedCount))", systemImage: "pin.slash")
                }
                .tint(Theme.Palette.danger)
            }
        } header: {
            Text("Streams")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Turn this on to let your add-ons choose the order for automatic playback. Sources opens in Add-on order either way. Choose Best on a title to see VortX’s ranking.")
                if !sourcePrefs.useAddonOrder {
                    Text("Sources matching the top type are ranked first within each quality tier. Debrid and Usenet are always instant; Torrent streams require peer availability.")
                }
                Text("Safety filter hides CAM and fake-quality sources. Prefer / Only / Avoid words live in Smart source selection above.")
                Text("Minimum quality hides sources below the chosen resolution; sources with no stated resolution are kept unless the Stated quality chip is on.")
            }
        }
    }

    // MARK: Community & privacy

    /// The give-to-get master switch + the opt-in "Singularity" community source index. The master toggle
    /// governs whether this device both contributes anonymized metadata AND consumes every pooled feature;
    /// off = out of the whole pool. Singularity SERVE is a further per-device opt-in that also needs sign-in.
    @ViewBuilder private var communitySection: some View {
        Section {
            Toggle("Contribute anonymized data to improve results", isOn: Binding(
                get: { moatContribute },
                set: { newValue in
                    SourceIndexLifecycleScope.shared.preferencesWillApply(consent: newValue)
                    moatContribute = newValue
                }
            ))
                .tint(Theme.Palette.accent)
            Text(MoatConsent.disclosure)
                .font(.caption).foregroundStyle(.secondary)
            if moatContribute {
                Toggle("Singularity sources", isOn: Binding(
                    get: { singularityServe },
                    set: { newValue in
                        SourceIndexLifecycleScope.shared.preferencesWillApply(serve: newValue)
                        singularityServe = newValue
                    }
                ))
                    .tint(Theme.Palette.accent)
                    .disabled(!vortxSync.isSignedIn)
                if vortxSync.isSignedIn {
                    Text("Show extra community-corroborated sources alongside your own, pooled across signed-in VortX users.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Sign in to VortX to turn on Singularity sources.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Community")
        }
    }

    // MARK: Streaming server

    @ViewBuilder private var serverSection: some View {
        Section {
            HStack(spacing: Theme.Space.sm) {
                Circle().fill(serverColor).frame(width: 12, height: 12)
                Text(serverText)
                Spacer()
                Text(serverBadgeText)
                    .font(.caption2.weight(.bold))
                    .tracking(1)
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .vortxGlassControl(in: Capsule())
                    .foregroundStyle(.secondary)
            }

            #if os(macOS)
            if let message = visibleMacRestartFailure {
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            #endif

            if !effectiveDirectLinksOnly {
                Text(StremioServer.base)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                PushLink {
                    ServerConfigView { Task { await refreshServerStatus() } }
                } label: {
                    Label("Configure server", systemImage: "server.rack")
                }

                #if !os(macOS)
                // Show the current in-process server state. Its events are included in the app diagnostics.
                if !StremioServer.isCustom {
                    PushLink {
                        ServerLogView()
                    } label: {
                        Label("Server log", systemImage: "doc.text.magnifyingglass")
                    }
                    // This action restarts the whole app to reclaim process memory. The destructive role
                    // and label make the quit explicit; the native server also restarts on the next launch.
                    Button(role: .destructive) { exit(0) } label: {
                        Label("Restart server (quits VortX, then reopen it)", systemImage: "arrow.clockwise")
                    }
                }
                #endif

                #if os(macOS)
                if !StremioServer.isCustom {
                    // macOS requests an in-place restart. If the old child does not exit during
                    // TERM grace, the failure stays visible and this same button is the explicit retry.
                    Button {
                        NodeServer.restart()
                        scheduleMacRestartRecheck()
                    } label: {
                        Label("Restart streaming server", systemImage: "arrow.clockwise")
                    }
                    // macOS only: let this Mac act as the streaming server for the rest of the LAN,
                    // so the Apple TV / phone can use it as their server.
                    lanSharingControls
                }
                #endif
            }

            #if os(iOS) || os(macOS)
            // EXTERNAL ENGINE MODE, client side. Keep this beside the server rows because people
            // looking for a Mac that serves this device will look under Streaming Server first.
            PushLink("Use a Mac as the engine") { ExternalEngineSettingsView() }
            Text("Let a Mac on your network unpack and prepare the stream for this device. Off until you pair one.")
                .font(.caption).foregroundStyle(.secondary)
            #endif

            #if os(macOS)
            // EXTERNAL ENGINE MODE, host side. Sits in this section because it is the other thing this Mac
            // can be on the network, next to the LAN-sharing toggle it reads like.
            //
            // Deliberately OUTSIDE the two gates that wrap the rows above. `!effectiveDirectLinksOnly` gates
            // the TORRENT server, and an engine host never touches it: it fetches a debrid or direct URL and
            // remuxes it, which is exactly what a Direct Links Only build does all day. `!StremioServer.isCustom`
            // gates rows that configure the streaming-server child, and this Mac can host an engine while pointing
            // its own playback at somebody else's server. Nesting inside either would hide a feature that works
            // fine in that state, which is worse than an extra row.
            engineHostControls
            #endif
        } header: {
            Text("Streaming Server")
        } footer: {
            if effectiveDirectLinksOnly {
                Text(PlaybackSettings.directLinksOnlyForced
                     ? String(localized: "This build does not bundle the streaming server.")
                     : String(localized: "Direct Links Only is enabled, so torrent streaming and server configuration are inactive."))
            }
        }
    }

    #if os(macOS)
    /// The "Share on this network" toggle + LAN URL + transcoding status (macOS only). Shown when
    /// the embedded server is in use. Flipping the toggle restarts the server so the new bind takes hold.
    @ViewBuilder private var lanSharingControls: some View {
        Toggle(isOn: Binding(
            get: { shareOnLAN },
            set: { newValue in
                shareOnLAN = newValue
                NodeServer.sharedOnLAN = newValue            // persists and restarts the server
                didCopyLAN = false
                scheduleMacRestartRecheck()
            }
        )) {
            Label("Share streaming server on this network", systemImage: "wifi")
        }
        .tint(Theme.Palette.accent)

        if shareOnLAN {
            if let url = NodeServer.lanURL {
                // The address other devices paste into their own "Configure server" field.
                Button {
                    let pb = NSPasteboard.general
                    pb.clearContents(); pb.setString(url, forType: .string)
                    didCopyLAN = true
                } label: {
                    HStack {
                        Label(url, systemImage: "link")
                            .font(.system(.footnote, design: .monospaced))
                        Spacer()
                        Image(systemName: didCopyLAN ? "checkmark" : "doc.on.doc")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            } else {
                Label("Connect to Wi-Fi or Ethernet to get a shareable address",
                      systemImage: "wifi.slash")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if !NodeServer.canTranscode {
            Label("Install ffmpeg (brew install ffmpeg) to enable VideoToolbox transcoding",
                  systemImage: "exclamationmark.triangle")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: External engine mode (host side, macOS only)

    /// EXTERNAL ENGINE MODE, the HOST half: this Mac offering itself as the engine for the other VortX
    /// devices in the house.
    ///
    /// WHAT THE USER IS ACTUALLY TURNING ON. With this on, an Apple TV on the same network can ask this Mac
    /// to unpack an MKV, rewrite its Dolby Vision layer from Profile 7 to 8.1, cut it into segments and hold
    /// the whole thing on this Mac's disk, then fetch it as one clean stream. The TV still decodes and still
    /// drives the panel (that part is physically fixed by the HDMI chain), so nothing is re-encoded and the
    /// picture is identical. What moves is the container work and the disk, which is precisely the work the
    /// TV gets killed for doing.
    ///
    /// DEFAULT OFF AND NOTHING BELOW RUNS UNTIL IT IS ON. The toggle writes `VortXEngineHost.isEnabled`,
    /// whose setter starts or stops the listener, so the switch IS the service's lifecycle rather than a
    /// preference the service consults later. Off means no bound socket, no Bonjour advertisement, and no
    /// route for anything on the network to reach.
    ///
    /// EVERY LIVE NUMBER ON THIS SCREEN IS POLLED. `VortXEngineHost` imports Foundation and Network and
    /// nothing else, on purpose: it has to be able to become a launchd daemon, and a service that publishes
    /// SwiftUI state cannot. So it exposes plain properties and this view reads them once a second while it
    /// is on screen. `refreshEngineHostStatus` compares before assigning so an idle Mac is not invalidating
    /// the whole Settings form every second for no change.
    @ViewBuilder private var engineHostControls: some View {
        Toggle(isOn: Binding(
            get: { engineHostOn },
            set: { newValue in
                engineHostOn = newValue
                // The setter serializes start or stop away from the main actor. A failed bind leaves the
                // preference on and `isRunning` false, so pairing can retry and show the real failure.
                VortXEngineHost.shared.isEnabled = newValue
                // Turning the host off must also close any pairing window: a code left live over a stopped
                // listener is a code the owner believes is doing something.
                if !newValue {
                    VortXEngineHost.shared.closePairing()
                    enginePairingError = nil
                }
                refreshEngineHostStatus()
            }
        )) {
            Label("Act as the engine for this network", systemImage: "bolt.horizontal.circle")
        }
        .tint(Theme.Palette.accent)
        // One poll for the whole block, tied to this row's lifetime. Cancelled automatically when Settings
        // closes or when the search field filters this section away. One second is fast enough for a
        // countdown that ticks in whole seconds and for a session count that changes when somebody presses
        // play in another room, and cheap enough to be free (two lock acquisitions and an array copy).
        .task {
            while !Task.isCancelled {
                refreshEngineHostStatus()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }

        if engineHostOn {
            engineHostStatusRows
            engineHostPairingRows
            engineHostDeviceRows
            engineHostTimelineRows
            engineHostSecurityNote
        } else {
            Text("Off. Other VortX devices on this network will keep doing their own work, exactly as they do today.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// Name, port, address, and whether the service is actually up.
    @ViewBuilder private var engineHostStatusRows: some View {
        HStack(spacing: Theme.Space.sm) {
            Circle()
                .fill(engineHostRunning ? Theme.Palette.ok : Theme.Palette.danger)
                .frame(width: 10, height: 10)
            Text(engineHostStatusText)
                .font(.footnote)
            Spacer()
        }
        LabeledContent("Name on the network", value: VortXEngineHost.shared.displayName)
        LabeledContent("Control port", value: String(engineHostPort))

        // The address to type on a device that cannot find this Mac by itself. `NodeServer.lanIP` is this
        // Mac's own primary non-loopback IPv4, independent of whether the streaming server is being shared,
        // and `host:port` is exactly the shape `VortXEngineHostPolicy.normalizeHost` parses back on the
        // client, so what is copied here is what the other device's address field wants.
        if let ip = NodeServer.lanIP {
            Button {
                let pb = NSPasteboard.general
                pb.clearContents(); pb.setString("\(ip):\(engineHostPort)", forType: .string)
                didCopyEngineAddress = true
            } label: {
                HStack {
                    Label("\(ip):\(engineHostPort)", systemImage: "link")
                        .font(.system(.footnote, design: .monospaced))
                    Spacer()
                    Image(systemName: didCopyEngineAddress ? "checkmark" : "doc.on.doc")
                        .foregroundStyle(.secondary)
                }
            }
            .buttonStyle(.plain)
            Text("Most devices find this Mac on their own. Type this address on one that cannot, over a VPN or across VLANs.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Label("Connect to Wi-Fi or Ethernet for other devices to reach this Mac",
                  systemImage: "wifi.slash")
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    /// The pairing window: open it, show the code big, count it down, close it.
    @ViewBuilder private var engineHostPairingRows: some View {
        if let code = enginePairingCode {
            VStack(alignment: .leading, spacing: 6) {
                Text(code)
                    .font(.system(size: 44, weight: .bold, design: .monospaced))
                    .tracking(10)
                    .foregroundStyle(Theme.Palette.accent)
                    .textSelection(.enabled)
                Text("Type this on the other device. \(enginePairingCountdown) left.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)
            Button {
                VortXEngineHost.shared.closePairing()
                refreshEngineHostStatus()
            } label: {
                Label("Stop pairing", systemImage: "xmark.circle")
            }
        } else {
            if let enginePairingError {
                Label(enginePairingError, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote)
                    .foregroundStyle(Theme.Palette.danger)
            }
            Button {
                guard !enginePairingPending else { return }
                enginePairingPending = true
                // Opening REPLACES any previous code and resets the attempt count, so an owner who closes
                // and reopens this is never handed a window an attacker already spent guesses against.
                Task {
                    switch await VortXEngineHost.shared.openPairing() {
                    case .success:
                        enginePairingError = nil
                    case .failure(let failure):
                        enginePairingError = failure.errorDescription ?? "Could not open pairing. Try again."
                    }
                    enginePairingPending = false
                    refreshEngineHostStatus()
                }
            } label: {
                Label(enginePairingPending
                      ? "Starting engine host"
                      : (enginePairingError == nil ? "Pair a device" : "Try pairing again"),
                      systemImage: "person.badge.key")
            }
            .disabled(enginePairingPending)
            Text("Opens a six-digit code for five minutes. Enter it on the Apple TV, iPhone, iPad or Mac you want to let use this engine.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    /// The paired-device index, with per-device and bulk revoke.
    ///
    /// Revoking is the ONLY way to take access away from a device that is not in the room, because
    /// `VortXExternalEngine.unpair` on the client is local-only by design (a device being unpaired may well
    /// be unable to reach this Mac). The list is the owner's control surface for that, so it lives in front
    /// of them rather than behind a disclosure.
    @ViewBuilder private var engineHostDeviceRows: some View {
        if enginePairedDevices.isEmpty {
            Text("No devices paired yet.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            ForEach(enginePairedDevices, id: \.clientID) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.clientName)
                        Text(engineDeviceDetail(device))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button(role: .destructive) {
                        VortXEngineHost.shared.pairingRegistry.revoke(clientID: device.clientID)
                        refreshEngineHostStatus()
                    } label: {
                        Label("Revoke", systemImage: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                }
            }
            Button(role: .destructive) { showEngineRevokeAllConfirm = true } label: {
                Label("Revoke all devices", systemImage: "trash")
            }
            .confirmationDialog("Revoke every paired device?",
                                isPresented: $showEngineRevokeAllConfirm,
                                titleVisibility: .visible) {
                Button("Revoke All", role: .destructive) {
                    VortXEngineHost.shared.pairingRegistry.revokeAll()
                    refreshEngineHostStatus()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Every device loses access immediately and has to pair again with a new code.")
            }
        }
    }

    /// Full-timeline retention, which is what "seek anywhere" is made of.
    @ViewBuilder private var engineHostTimelineRows: some View {
        Toggle(isOn: Binding(
            get: { engineHostRetainsTimeline },
            set: { newValue in
                engineHostRetainsTimeline = newValue
                VortXEngineHost.shared.retainsFullTimeline = newValue
            }
        )) {
            Label("Let paired devices seek anywhere", systemImage: "arrow.left.and.right")
        }
        .tint(Theme.Palette.accent)
        Text("Keeps everything this Mac has produced for a playing device on disk instead of a rolling window, so that device can jump back to any point it has already reached. It costs about as much disk as the part of the file that has played, and it is freed when playback ends. Turn it off if this Mac is short on space; devices still play, they just cannot seek back past the window. Applies to playbacks started from now on.")
            .font(.caption).foregroundStyle(.secondary)
    }

    /// The transport note. `VortXEngineProtocol` requires it in these words: the token and the per-session
    /// capability "are NOT transport security and the UI must not imply otherwise". So this says what is
    /// true, which is that pairing is an access gate and not encryption.
    @ViewBuilder private var engineHostSecurityNote: some View {
        Label("Video leaves this Mac as plain, unencrypted HTTP on your own network. Pairing is what stops other devices on the same Wi-Fi from fetching it, and it is not encryption. Pair only devices you own, and revoke any you no longer use.",
              systemImage: "lock.open")
            .font(.footnote).foregroundStyle(.secondary)
    }

    /// The port to show and to copy: the one actually bound when the listener is up, the configured one
    /// otherwise. They differ only while the service is stopped or failed to bind, which is exactly when
    /// showing the configured value is the more useful of the two.
    private var engineHostPort: Int {
        let bound = VortXEngineHost.shared.boundPort
        return bound == 0 ? VortXEngineHost.shared.controlPort : Int(bound)
    }

    private var engineHostStatusText: String {
        guard engineHostRunning else {
            return String(localized: "Not running. Another program may already be using port \(String(engineHostPort)).")
        }
        switch engineHostSessions {
        case 0: return String(localized: "Ready. No device is playing through this Mac.")
        case 1: return String(localized: "Serving 1 device.")
        default: return String(localized: "Serving \(engineHostSessions) devices.")
        }
    }

    /// Remaining pairing time as m:ss. Whole seconds only, because the poll below ticks once a second and a
    /// finer readout would just jitter.
    private var enginePairingCountdown: String {
        let total = max(0, Int(enginePairingRemaining))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func engineDeviceDetail(_ device: VortXPairedDevice) -> String {
        let paired = Date(timeIntervalSince1970: device.pairedAt)
            .formatted(date: .abbreviated, time: .shortened)
        return String(localized: "Paired \(paired)")
    }

    /// Re-read the service. Every assignment is guarded by an inequality check: a bare assignment to
    /// @State invalidates the view whether or not the value changed, and this runs once a second inside a
    /// Form with a hundred other rows in it.
    private func refreshEngineHostStatus() {
        let host = VortXEngineHost.shared
        if engineHostOn != host.isEnabled { engineHostOn = host.isEnabled }
        if engineHostRetainsTimeline != host.retainsFullTimeline {
            engineHostRetainsTimeline = host.retainsFullTimeline
        }
        if engineHostRunning != host.isRunning { engineHostRunning = host.isRunning }
        if engineHostSessions != host.activeSessionCount { engineHostSessions = host.activeSessionCount }

        let window = host.pairingWindow
        if enginePairingCode != window?.code { enginePairingCode = window?.code }
        // Rounded to whole seconds so the guard above actually holds the view still between ticks.
        let remaining = (window?.remaining ?? 0).rounded()
        if enginePairingRemaining != remaining { enginePairingRemaining = remaining }

        let devices = host.pairingRegistry.pairedDevices
        if enginePairedDevices != devices { enginePairedDevices = devices }
    }
    #endif

    #if os(macOS)
    /// The cached embedded failure never labels a custom endpoint or an inactive server.
    private var visibleMacRestartFailure: String? {
        guard !effectiveDirectLinksOnly, !StremioServer.isCustom else { return nil }
        return macRestartFailure
    }

    @MainActor private func refreshMacRestartFailure() {
        let message = !effectiveDirectLinksOnly && !StremioServer.isCustom
            ? NodeServer.restartFailureDescription : nil
        if macRestartFailure != message { macRestartFailure = message }
    }

    /// Reuses the existing action-triggered health recheck, after the two-second TERM grace.
    /// The ordinary monitor still refreshes state if queued lifecycle work finishes later.
    @MainActor private func scheduleMacRestartRecheck() {
        macRestartRecheck?.cancel()
        macRestartRecheck = Task { @MainActor in
            do {
                try await Task.sleep(for: .seconds(2.25))
            } catch {
                return
            }
            guard !Task.isCancelled else { return }
            refreshMacRestartFailure()
            guard !effectiveDirectLinksOnly, !StremioServer.isCustom else { return }
            await refreshServerStatus(embeddedOnly: true)
            guard !Task.isCancelled else { return }
            refreshMacRestartFailure()
        }
    }
    #endif

    @MainActor @discardableResult private func refreshServerStatus(embeddedOnly: Bool = false) async -> Bool {
        await StremioServer.refreshStatus(serverStatusOwner, enabled: {
            !effectiveDirectLinksOnly && (!embeddedOnly || !StremioServer.isCustom)
        }) { serverOnline = $0 }
    }

    private var serverColor: Color {
        if effectiveDirectLinksOnly { return Theme.Palette.textTertiary }
        #if os(macOS)
        if visibleMacRestartFailure != nil { return Theme.Palette.danger }
        #endif
        switch serverOnline {
        case .some(true): return Color(.sRGB, red: 0.45, green: 0.72, blue: 0.42, opacity: 1)
        case .some(false): return Theme.Palette.danger
        default: return Theme.Palette.accent
        }
    }
    private var serverText: String {
        if effectiveDirectLinksOnly { return String(localized: "Disabled by Direct Links Only") }
        #if os(macOS)
        if visibleMacRestartFailure != nil { return String(localized: "Restart incomplete") }
        #endif
        switch serverOnline {
        case .some(true): return String(localized: "Online")
        case .some(false): return String(localized: "Offline")
        default: return String(localized: "Checking…")
        }
    }
    private var serverBadgeText: String {
        if effectiveDirectLinksOnly {
            return PlaybackSettings.directLinksOnlyForced ? String(localized: "NOT BUNDLED") : String(localized: "DISABLED")
        }
        return StremioServer.isCustom ? String(localized: "CUSTOM") : String(localized: "EMBEDDED")
    }

    // MARK: Appearance

    // MARK: Tab bar

    /// Which tabs show in the bottom bar (#117), generalizing the old "Show Live TV tab" toggle into a
    /// per-tab choice. Home / Add-ons / Settings have no toggle: the shell must always keep its landing
    /// anchor and the way back to this screen. The shell heals the selection to Home when the active
    /// tab is hidden.
    @ViewBuilder private var tabBarSection: some View {
        Section {
            Toggle("Combine Home & Discover", isOn: $mergeHomeDiscover)
            Toggle(mergeHomeDiscover ? "Show Discover in Home" : "Show Discover tab",
                   isOn: Binding(get: { !hideDiscoverTab }, set: { hideDiscoverTab = !$0 }))
            Toggle("Show Live TV tab", isOn: Binding(get: { !hideLiveTab }, set: { hideLiveTab = !$0 }))
            Toggle("Show Library tab", isOn: Binding(get: { !hideLibraryTab }, set: { hideLibraryTab = !$0 }))
            Toggle("Show Search tab", isOn: Binding(get: { !hideSearchTab }, set: { hideSearchTab = !$0 }))
        } header: {
            Text("Tab bar")
        } footer: {
            Text("Combined Home has Featured and Discover modes. Turn the combination off to restore a separate Discover tab. Home, Add-ons, and Settings always stay. Hiding Discover returns Home to Featured; hiding another active tab lands on Home.")
        }
    }

    @ViewBuilder private var appearanceSection: some View {
        Section {
            SimpleViewLink()
            ContinueWatchingSettingsView()
            WatchPartySettingsToggle()
            BrowseAmbientSettings()
            Toggle("Quick view", isOn: $quickViewEnabled)
            Text("Open compact details before entering a full title page. Applies to catalog cards across Home and Discover.")
                .font(.caption)
                .foregroundStyle(.secondary)
            // The built-in editorial Home rails (Critically Acclaimed, Hidden Gems, etc.) are Cinemeta-
            // backed and show even with no add-ons installed; this hides them (the "extra catalogs I
            // cannot remove from Home" report).
            Toggle("Show editorial Home rows", isOn: $showCuratedRails)
            // Collections hub (Discover cards + Streaming-service tiles + Genre tiles) on Home / Discover; needs a TMDB key.
            // Apple TV Top Shelf row (same key as tvOS Settings; takes effect on the Apple TV).
            Toggle("Continue Watching on the TV Home screen", isOn: $topShelfCW)
            Text("Puts what you are part-way through on the Apple TV Home screen, above the apps. Applies to VortX on Apple TV.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Collections on Home", isOn: $catalogPrefs.showCollectionsHome)
            Toggle("Collections on Discover", isOn: $catalogPrefs.showCollectionsDiscover)
            Picker("Refresh collections", selection: $hubCadence) {
                Text("Daily").tag("daily")
                Text("Twice daily").tag("twiceDaily")
                Text("4x daily").tag("fourTimesDaily")
            }
            PushLink("Streaming services") { iOSReorderServicesView() }
            PushLink("Discover & region") { iOSDiscoverSettingsView() }
            PushLink("Hidden recommendations") { HiddenRecommendationsSettings() }
            // The full "Upcoming" calendar (next air / release dates of library + watchlisted titles).
            NavigationLink("Upcoming") { iOSUpcomingScreen() }
            // Fold Search into Discover (one combined surface with a search field above the browse) so the
            // tab bar is less cluttered on mobile. Default OFF, fully reversible; Search returns as its own tab.
            Toggle("Combine Discover & Search", isOn: $mergeDiscoverSearch)
            Toggle("Budget & box office", isOn: $showFinancials)
            // Spoiler-safe mode: veils an unwatched episode's art AND synopsis (supersets the old thumbnail-only
            // blur). One toggle drives both the new key and the legacy `vortx.spoilerBlur` so turning it off
            // fully clears the veil (no leftover legacy default-on blur). Retires the separate blur row.
            Toggle("Spoiler-safe mode", isOn: Binding(get: { spoilerSafe },
                                                      set: { spoilerSafe = $0; spoilerBlur = $0 }))
            // Poster appearance (width / corner radius / landscape art / labels) lives on its own screen
            // with a live preview. The old inline "Cinematic landscape cards" toggle moved there.
            PushLink("Poster style") { iOSPosterStyleView() }
            // Surface the hide-labels toggle here too so it is discoverable without opening Poster style.
            // It applies across every poster rail (Discover, Home, Continue Watching, More Like This) since
            // they all render through the shared PosterCardiOS which reads this same preference.
            Toggle("Hide poster labels", isOn: $catalogPrefs.hidePosterLabels)

            // ThemeAccentPicker / ThemeBackgroundPicker are tvOS-only (declared in SourcesTV); on
            // iOS we bind native Pickers to the SAME ThemeManager state (accentID, oled).
            PushLink {
                LocalThemeSettings()
            } label: {
                LabeledContent("Theme file", value: theme.imported == nil ? String(localized: "Choose…") : String(localized: "In use"))
            }
            Picker("Accent", selection: $theme.accentID) {
                ForEach(ThemeManager.accents) { accent in
                    Text(accent.label).tag(accent.id)
                }
            }
            .disabled(theme.imported != nil)
            // Chips instead of the system segmented control, whose grey selection ignores the accent.
            LabeledContent("Background") {
                VortXSegmented(options: [.init(value: false, title: "Warm"), .init(value: true, title: "OLED Black")],
                               selection: $theme.oled)
            }
            .disabled(theme.imported != nil)

            Picker("Dolby Vision / HDR", selection: $hdrToneMapMode) {
                Text("Auto").tag("auto")
                Text("Tone-map to SDR").tag("on")
                Text("Always HDR").tag("off")
            }

            Toggle("Match Frame Rate", isOn: $matchFrameRate)

            Stepper(value: theme.imported == nil ? $theme.textScale : .constant(theme.effectiveTextScale),
                    in: ThemeManager.textScaleRange,
                    step: ThemeManager.textScaleStep) {
                Text("App text size  ·  \(Int((theme.effectiveTextScale * 100).rounded()))%")
            }
            .disabled(theme.imported != nil)

            Toggle("Lightweight browsing", isOn: $lightweightBrowsing)
                .tint(Theme.Palette.accent)
            Text("Uses smaller artwork, waits for cards to settle and turns off ambient effects on this device.")
                .font(.caption).foregroundStyle(.secondary)
            if !lightweightBrowsing {
                Picker("Ambient effects", selection: $ambientEffects) {
                    Text("Auto").tag("auto")
                    Text("Always").tag("always")
                    Text("Off").tag("off")
                }
                Text("Auto turns off artwork motion, tint and blur on battery or in Low Power Mode. Trailer and player settings stay the same.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LabeledContent("Performance") {
                VortXSegmented(options: [.init(value: "auto", title: "Auto"), .init(value: "full", title: "Full"),
                                         .init(value: "reduced", title: "Reduced")],
                               selection: $perfMode)
            }
        } header: {
            Text("Appearance")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Accent recolors selection and progress across the app. OLED Black uses true black, best on AMOLED panels.")
                Text("Auto tone-maps HDR and Dolby Vision to SDR only on a screen that can't show HDR. Choose Tone-map to SDR if 4K Dolby Vision remuxes look washed out, green or purple; Always HDR to force pass-through.")
                Text("Match Frame Rate sends a film at its own frame rate, so 24p titles play smoothly instead of juddering in slow pans. It applies on Apple TV, where VortX can set the display mode, and needs Settings > Video and Audio > Match Content > Match Frame Rate turned on there. Takes effect on the next title you play.")
                Text("Performance Auto keeps the full experience on capable devices and switches to a lighter one on weaker hardware. Reduced trims animations and shrinks playback buffers. Restart the app after changing this.")
            }
        }
    }

    // MARK: Audio & subtitle preferences

    @ViewBuilder private var audioSubtitleSection: some View {
        Section {
            // Each menu Picker carries its OWN .tint plus an .id keyed to the accent. UIKit only
            // re-realizes the FIRST menu Picker per Section when the inherited Form tint changes, so
            // without this the 2nd+ pickers' trailing value labels kept the previous accent color
            // (the "not all settings change colour" report, #21 follow-up). The .id forces a rebuild.
            Toggle("Match audio to subtitle languages", isOn: Binding(
                get: { matchAudioSubRaw == "1" },
                set: { matchAudioSubRaw = $0 ? "1" : "0" }))
                .tint(Theme.Palette.accent)
            if matchAudioSubRaw != "1" {
                Picker("Audio language", selection: primaryAudioLang) {
                    ForEach(languageOptions, id: \.id) { Text($0.label).tag($0.id) }
                }
                .tint(Theme.Palette.accent).id("audioLang-\(theme.accentID)")
                Picker("Fallback audio language", selection: fallbackAudioLang) {
                    ForEach(fallbackLanguageOptions, id: \.id) { Text($0.label).tag($0.id) }
                }
                .tint(Theme.Palette.accent).id("audioLangFallback-\(theme.accentID)")
            }
            Picker("Subtitle language", selection: primarySubLang) {
                ForEach(languageOptions, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subLang-\(theme.accentID)")
            // Second menu Picker in the Section: needs its OWN .tint + accent-keyed .id (see the note above).
            Picker("Fallback subtitle language", selection: fallbackSubLang) {
                ForEach(fallbackLanguageOptions, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subLangFallback-\(theme.accentID)")
            Picker("Subtitles", selection: $prefForced) {
                ForEach(TrackPreferences.ForcedPolicy.allCases, id: \.rawValue) {
                    Text($0.label).tag($0.rawValue)
                }
            }
            .tint(Theme.Palette.accent).id("subForced-\(theme.accentID)")
            Toggle("Only show subtitles in my languages", isOn: $subOnlyPreferred)
                .tint(Theme.Palette.accent)
            Toggle("Prefer add-on subtitles", isOn: $preferAddonSubtitles)
                .tint(Theme.Palette.accent)
            Text("Use a matching add-on subtitle when available. Keep the built-in track if loading fails.")
                #if os(macOS)
                .font(.footnote).foregroundStyle(Theme.Palette.textSecondary)
                #else
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                #endif
            if let preference = ProfileTrackSettings(core: core) {
                preference.id(profiles.activeID).tint(Theme.Palette.accent)
            }
            // Subtitle timing design S1 and 5.10: the contract's name and description, nothing else.
            Toggle(SubtitleTimingContract.S_NAME.text, isOn: $autoSubtitleTiming)
                .tint(Theme.Palette.accent)
            Text(SubtitleTimingContract.S_DESCRIPTION.text)
                #if os(macOS)
                .font(.footnote).foregroundStyle(Theme.Palette.textSecondary)
                #else
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                #endif
            Toggle("Recognize image subtitles", isOn: $recogniseImageSubtitles.manualPlaybackEdit(.recognition))
                .tint(Theme.Palette.accent)
        } header: {
            Text("Audio & Subtitles")
        } footer: {
            Text("The player auto-picks these when a title starts. Each language falls back to your second choice when a title has none in the first. Turn on Match audio to subtitle languages to drive both from one list. Forced shows only foreign-dialogue captions; Always shows full subtitles in your language. Foreign-language titles always get full subtitles so you can follow. Only show subtitles in my languages hides add-on and community subtitles in other languages from the in-player list (untagged-language subtitles always stay). Recognize image subtitles uses on-device text recognition to make PGS subtitles selectable during Dolby Vision playback. Turn it off if recognition affects performance. This setting stays on this device.")
        }
    }

    /// The curated list, plus the device languages so a stored value that isn't in the curated set
    /// still resolves to a Picker tag (an unmatched selection renders blank otherwise).
    private var languageOptions: [(id: String, label: String)] {
        var seen = Set(TrackPreferences.commonLanguages.map(\.id))
        var out = TrackPreferences.commonLanguages
        for code in TrackPreferences.deviceLanguages where seen.insert(code).inserted {
            out.append((id: code, label: code.uppercased()))
        }
        return out
    }

    /// Fallback picker options: None (clears the chain's second entry) plus the usual language list.
    private var fallbackLanguageOptions: [(id: String, label: String)] {
        [(id: "", label: String(localized: "None"))] + languageOptions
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

    @ViewBuilder private var subtitleSection: some View {
        Section {
            SubtitleAppearanceSettings(base: .init(font: subFont, size: subSize, scale: SubtitleStyle.safeScale(subSizeScale),
                                                     color: subColor, brightness: subBrightness, background: subBackground))
            // Per-Picker .tint + .id(accentID) so every value label repaints on accent change, not
            // just the first one in the section (see Audio & Subtitles note, #21 follow-up).
            Picker("Font", selection: $subFont) {
                ForEach(SubtitleStyle.fonts, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subFont-\(theme.accentID)")
            Picker("Size", selection: $subSize) {
                ForEach(SubtitleStyle.sizes, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subSize-\(theme.accentID)")
            Stepper(value: subSizeScaleBinding,
                    in: SubtitleStyle.sizeScaleRange,
                    step: SubtitleStyle.sizeScaleStep) {
                Text("Fine size  ·  \(Int((SubtitleStyle.safeScale(subSizeScale) * 100).rounded()))%")
            }
            Picker("Color", selection: $subColor) {
                ForEach(SubtitleStyle.colors, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subColor-\(theme.accentID)")
            Picker("Brightness", selection: $subBrightness) {
                ForEach(SubtitleStyle.brightnessLevels, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subBrightness-\(theme.accentID)")
            Picker("Background", selection: $subBackground) {
                ForEach(SubtitleStyle.backgrounds, id: \.id) { Text($0.label).tag($0.id) }
            }
            .tint(Theme.Palette.accent).id("subBackground-\(theme.accentID)")
        } header: {
            Text("Subtitle Style")
        } footer: {
            Text(SubtitleAppearanceActions.limits)
        }
    }

    /// Mirrors tvOS adjustSubScale: clamp to range, round to 0.01, then fold into the active
    /// profile. (The flat-key write alone wouldn't capture, since subSizeScale has no .onChange.)
    private var subSizeScaleBinding: Binding<Double> {
        Binding(
            get: { SubtitleStyle.safeScale(subSizeScale) },
            set: { next in
                let clamped = min(max(next, SubtitleStyle.sizeScaleRange.lowerBound),
                                  SubtitleStyle.sizeScaleRange.upperBound)
                subSizeScale = (clamped * 100).rounded() / 100
                ProfileStore.shared.capturePlayback()
            }
        )
    }

    // MARK: About

    private var backupSection: some View {
        Section {
            backupStatus
            Button {
                do {
                    backupDocument = try BackupDocument.settings()
                    showBackupExporter = true
                } catch {
                    backupAlert = BackupAlert(title: String(localized: "Backup Failed"), message: error.localizedDescription)
                }
            } label: {
                Label("Create Backup", systemImage: "arrow.up.doc")
            }
            Button {
                badgeImportViewer = profiles.sourceBadgeViewer
                showBackupImporter = true
            } label: {
                Label("Restore from Backup", systemImage: "arrow.down.doc")
            }
            Button {
                exportActiveLibrary()
            } label: {
                Label("Export Library", systemImage: "square.and.arrow.up.on.square")
            }
            Button {
                showLibraryImporter = true
            } label: {
                Label("Import Library", systemImage: "square.and.arrow.down.on.square")
            }
            if profiles.active != nil && !ProfileStore.activeIsKids() {
                PushLink {
                    WatchHistoryTransferView()
                } label: {
                    Label("Watch History", systemImage: "clock.arrow.circlepath")
                }
            }
        } header: {
            Text("Backup & Restore")
        } footer: {
            Text("Save your profiles, theme, and playback preferences to a file you can keep, so a future major update can never lose them. Export Library carries the active profile's saved titles and watch progress to another device or profile, no account needed.")
        }
    }

    /// Serialize the active profile's library + watch history and present the file exporter. Reads the
    /// right source per the per-profile invariant (engine library for the owner, the private overlay
    /// otherwise); an empty library is surfaced instead of writing a useless empty file.
    private func exportActiveLibrary() {
        let items = profiles.exportActiveLibraryItems()
        guard !items.isEmpty else {
            backupAlert = BackupAlert(title: String(localized: "Nothing to Export"),
                message: String(localized: "This profile has no saved titles or watch history yet."))
            return
        }
        do {
            let data = try LibraryPortability.encode(items: items, profile: profiles.active?.name ?? "Profile")
            libraryDocument = BackupDocument(data: data)
            showLibraryExporter = true
        } catch {
            backupAlert = BackupAlert(title: String(localized: "Export Failed"), message: error.localizedDescription)
        }
    }

    @ViewBuilder private var aboutSection: some View {
        Section("About") {
            if let update = updates.available {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Update available: \(update.name)", systemImage: "arrow.down.circle.fill")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.Palette.accent)
                    Text("Install the new build from the release page; your sign-in and settings carry over.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            UpdateNoticeSettings(updates: updates)
            Button { updates.checkNow() } label: {
                Label(updates.isManualCheckInProgress ? "Checking for Updates…" : "Check for Updates",
                      systemImage: updates.isManualCheckInProgress ? "arrow.triangle.2.circlepath" : "arrow.clockwise")
            }
            .disabled(updates.isManualCheckInProgress)
            .accessibilityLabel("Check for Updates")
            .accessibilityValue(updates.manualOutcome.accessibilityText)
            .accessibilityHint("Checks for published updates now and shows the result.")
            manualUpdateResult
            LabeledContent("Version", value: appVersion)
            LabeledContent("Player", value: String(localized: "libmpv · MPVKit"))
            PushLink {
                WhatsNewView()
            } label: {
                Label("What's New", systemImage: "sparkles")
            }
            WatchStatsLink()
        }
    }

    private func announceManualUpdateOutcome(_ outcome: UpdateChecker.ManualCheckOutcome) {
        guard !outcome.accessibilityText.isEmpty else { return }
        #if os(iOS)
        UIAccessibility.post(notification: .announcement, argument: outcome.accessibilityText)
        #endif
    }

    @ViewBuilder private var manualUpdateResult: some View {
        switch updates.manualOutcome {
        case .idle, .updateAvailable:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking for updates…")
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel("Checking for updates")
        case .upToDate:
            Label("You’re up to date", systemImage: "checkmark.circle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel("You’re up to date")
        case .failure:
            Label("Unable to check. Try again.", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.secondary)
                .accessibilityLabel("Unable to check for updates. Try again.")
        }
    }

    private var appVersion: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""
        return b.isEmpty ? v : "\(v) (\(b))"
    }

    // MARK: Engine diagnostics (the FFI smoke check kept off the Home page)

    /// The bundled VortX core build, from the provenance the release generator stamps into Info.plist.
    private var nativeEngineLabel: String {
        let revision = Bundle.main.object(forInfoDictionaryKey: "VortXEngineSourceRevision") as? String ?? ""
        return revision.isEmpty ? "VortX core" : "VortX core (\(revision.prefix(8)))"
    }

    @ViewBuilder private var engineSection: some View {
        Section("Engine") {
            LabeledContent("Data engine", value: nativeEngineLabel)
            LabeledContent("Home rows", value: "\(core.boardRows.count)")
        }
    }
}

/// The searchable Settings sections on iPhone / iPad / Mac. Each case carries the section's on-screen
/// title plus the row keywords it should match, so the search field can filter the tree by a
/// case-insensitive substring of any title or row label. Keywords are stored lowercased so matching
/// is a plain `contains` with no per-keystroke re-casing. Kept in sync with the sections `iOSSettingsView`
/// actually renders (the tvOS `SettingsView` keeps its own equivalent list).
private enum SettingsSearchSection: String, SettingsSectionItem {
    case profiles, language, account, stremioMirror, playback, downloads, notifications, streams,
         community, server, tabBar, appearance, audioSubtitle, subtitle, advanced, backup, about, engine

    var mayHide: Bool {
        switch self {
        case .profiles, .account, .backup: return false
        default: return true
        }
    }

    var title: String { NSLocalizedString(searchTitle, comment: "Settings section") }

    var searchTitle: String {
        switch self {
        case .profiles: return "Profiles"
        case .language: return "Language"
        case .account: return "Account"
        case .stremioMirror: return "Stremio mirror"
        case .playback: return "Playback"
        case .downloads: return "Downloads"
        case .notifications: return "Notifications"
        case .streams: return "Streams"
        case .community: return "Community"
        case .server: return "Streaming Server"
        case .tabBar: return "Tab bar"
        case .appearance: return "Appearance"
        case .audioSubtitle: return "Audio & Subtitles"
        case .subtitle: return "Subtitle Style"
        case .advanced: return "Advanced (mpv options)"
        case .backup: return "Backup & Restore"
        case .about: return "About"
        case .engine: return "Engine"
        }
    }

    var keywords: [String] {
        switch self {
        case .profiles: return ["profile", "avatar", "pin", "switch profile", "add profile", "profiles & tools", "backup", "verify", "finish"]
        case .language: return ["app language", "system default", "localization", "translation"]
        case .account: return ["vortx account", "sync", "sign in", "integrations", "stremio", "trakt", "simkl",
                               "service health", "connection", "tracker", "quota", "add-on status",
                               "import", "metadata", "tmdb", "mdblist", "fanart", "debrid", "real-debrid",
                               "poster artwork", "erdb", "ratings", "iptv", "live tv", "playlist",
                               "media server", "plex", "jellyfin", "emby", "api key",
                               "xperience", "nuvio", "collections.json", "import collections"]
        case .stremioMirror: return ["mirror", "two-way sync", "add-ons", "library", "continue watching"]
        case .playback: return ["direct links only", "audio output", "video upscaling", "streaming cache",
                                "up next", "autoplay next episode", "show episode title", "show episode description",
                                "show episode artwork", "show countdown", "compact up next",
                                "filler", "recap", "filler and recap episodes",
                                "hide filler on series pages", "skip filler during autoplay",
                                "hide recaps on series pages", "skip recaps during autoplay",
                                "device playback check", "recommendations", "format test", "undo", "hardware decoder",
                                "customize player controls", "customise player controls", "player controls", "toolbar",
                                "keyboard shortcuts", "short press", "long press", "key bindings",
                                "more controls", "reorder controls", "player engine", "dolby vision", "mkv", "skip step", "auto-skip", "intro",
                                "skip intro button timing", "intro timing", "intro prompt", "intro offset", "intro delay",
                                "credits", "skip timestamps", "skip database", "seek bar", "community scrub previews", "your preview server",
                                "trickplay", "save data", "network usage", "metered", "mobile", "autoplay trailers", "trailer sound", "which trailer", "teasers only",
                                "trailer language", "trailer delay", "preview framing", "focal point", "default volume",
                                "auto-add watched", "automatically retry failed sources", "landscape", "background playback", "keep playing", "play in",
                                "external player", "still watching", "idle", "time label", "time left", "ends at",
                                "clock", "hold to speed up", "hold speed"] + PlayerControllerCopy.searchTerms
        case .downloads:
            let terms = ["downloads", "auto-delete", "delete watched", "offline", "storage", "reclaim space"]
            #if os(macOS)
            return terms + ["download folder", "download location", "external drive", "finder"]
            #else
            return terms
            #endif
        case .notifications: return ["new episode alerts", "episode", "notification", "reminder", "quiet hours", "daily limit"]
        case .streams: return ["look up sources on focus", "quick view", "quality preset", "smart source selection", "add-on ranking", "source type",
                               "safety filter", "regex", "max quality", "minimum quality", "max file size",
                               "badge style", "plain", "tinted", "badge colours",
                               "compact source rows", "show source explanations", "remember filters", "pinned sources", "resolution"]
        case .community: return ["contribute", "anonymized data", "singularity", "privacy"]
        case .server: return ["server", "configure server", "server log", "restart", "embedded", "node", "lan", "share",
                              "engine", "external engine", "act as the engine", "engine host", "pair a device",
                              "paired devices", "revoke", "seek anywhere", "use a mac", "mac as engine",
                              "pair a mac"]
        case .tabBar: return ["tab", "discover tab", "live tv tab", "library tab", "search tab"]
        case .appearance: return ["simple view and layout", "simple mode", "typeface", "interface font",
                                  "comfortable sizing", "background gradient", "top navigation in compact windows",
                                  "watch party", "party chat", "invitations", "editorial home rows", "collections on home", "collections on discover",
                                  "refresh collections", "streaming services", "discover & region",
                                  "combine discover", "budget & box office", "spoiler", "blur", "poster style",
                                  "theme file", "import theme",
                                  "hide poster labels", "accent", "background", "oled", "dolby vision", "hdr",
                                  "match frame rate", "frame rate", "judder", "24p", "refresh rate",
                                  "text size", "performance", "lightweight browsing", "ambient effects",
                                  "top shelf", "tv home screen", "home screen", "continue watching",
                                  "quick view", "quick-view", "title preview"]
        case .audioSubtitle: return ["audio language", "fallback audio", "subtitle language", "fallback subtitle",
                                     "subtitles", "forced", "match audio to subtitle", "SDH", "CC", "captions"]
        case .subtitle: return ["font", "size", "fine size", "color", "background", "subtitle style"]
        case .advanced: return ["mpv", "custom options", "diagnostic logging", "diagnostic log", "export log"]
        case .backup: return ["backup", "restore", "export library", "import library", "watch history", "csv", "json"]
        case .about: return ["version", "player", "what's new", "update notices", "stable only", "include betas",
                             "review update", "release notes", "libmpv", "mpvkit", "watch stats", "history calendar", "watch history", "viewing history"]
        case .engine: return ["data engine", "vortx core", "engine", "home rows", "diagnostics"]
        }
    }
}

#if os(macOS)
/// Desktop-only grouping for the existing Settings sections. The grouping changes the route a user takes
/// through the UI, never the section identities or the flat keys they bind.
private enum MacSettingsCategory: String, Identifiable, SettingsSectionItem {
    case profile, account, playback, sources, appearance, subtitles, maintenance

    var id: String { rawValue }

    var mayHide: Bool {
        switch self {
        case .profile, .account, .maintenance: return false
        default: return true
        }
    }

    var title: String {
        switch self {
        case .profile: return String(localized: "Profile")
        case .account: return String(localized: "Account & Sync")
        case .playback: return String(localized: "Playback")
        case .sources: return String(localized: "Sources & Server")
        case .appearance: return String(localized: "Appearance")
        case .subtitles: return String(localized: "Audio & Subtitles")
        case .maintenance: return String(localized: "Advanced")
        }
    }

    var symbol: String {
        switch self {
        case .profile: return "person.crop.circle"
        case .account: return "person.badge.key"
        case .playback: return "play.circle"
        case .sources: return "dot.radiowaves.left.and.right"
        case .appearance: return "paintpalette"
        case .subtitles: return "captions.bubble"
        case .maintenance: return "wrench.and.screwdriver"
        }
    }

    var sections: [SettingsSearchSection] {
        switch self {
        case .profile: return [.profiles, .language]
        case .account: return [.account, .stremioMirror]
        case .playback: return [.playback, .downloads, .notifications]
        case .sources: return [.streams, .community, .server]
        case .appearance: return [.tabBar, .appearance]
        case .subtitles: return [.audioSubtitle, .subtitle]
        case .maintenance: return [.advanced, .backup, .about, .engine]
        }
    }
}
#endif

/// Wraps the backup JSON for SwiftUI's `.fileExporter` / `.fileImporter`. Works on iOS and
/// macOS; tvOS has no document UI, so file backup lives on the other platforms.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    var data: Data
    private var badgeOwner: CredentialScopeRegistry.OwnerMark?
    init(data: Data) { self.data = data }

    @MainActor static func settings() throws -> BackupDocument {
        let owner = CredentialScopeRegistry.shared.ownerMark()
        let viewer = ProfileStore.shared.sourceBadgeViewer
        var document = BackupDocument(data: try SettingsBackup.makeBackup(badgeOwnerPrefix: viewer?.prefix))
        if viewer != nil { document.badgeOwner = owner }
        return document
    }
    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        if let badgeOwner, !CredentialScopeRegistry.shared.isSameOwner(badgeOwner) {
            return FileWrapper(regularFileWithContents: try SettingsBackup.withoutSourceBadges(data))
        }
        return FileWrapper(regularFileWithContents: data)
    }
}

#if os(macOS)
@MainActor
private struct MacDownloadLocationSettings: View {
    @ObservedObject private var locations = MacDownloadLocations.shared
    @State private var chooseError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Location for new downloads")
                .font(.headline)
            if let name = locations.selectedFolderName {
                if let folder = locations.selectedFolderURL {
                    locationPath(folder)
                } else {
                    Text("Reconnect the drive containing \(name).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } else {
                locationPath(DownloadStore.downloadsDirectory)
            }
            if locations.selectedFolderName != nil {
                Text("Keep VortX open while downloading to the selected drive. Resuming an interrupted download starts it again.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: Theme.Space.sm) {
                Button("Choose Folder…", action: chooseFolder)
                Button("Use Default") { locations.useDefault() }
                    .disabled(locations.selectedFolderName == nil)
                MacDownloadFolderButton()
            }
            .buttonStyle(ChipButtonStyle(profileTinted: true))
        }
        .alert("Couldn’t choose download folder", isPresented: Binding(
            get: { chooseError != nil }, set: { if !$0 { chooseError = nil } }
        )) {
            Button("OK", role: .cancel) { chooseError = nil }
        } message: {
            Text(chooseError ?? "")
        }
    }

    private func locationPath(_ folder: URL) -> some View {
        Text(folder.path)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Choose Download Folder")
        panel.prompt = String(localized: "Choose")
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = locations.selectedFolderURL ?? DownloadStore.downloadsDirectory
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        do {
            try locations.choose(folder)
        } catch {
            chooseError = (error as? MacDownloadLocations.LocationError)?.errorDescription
                ?? String(localized: "Choose a folder on a connected drive that VortX can write to.")
        }
    }
}

@MainActor
struct MacDownloadFolderButton: View {
    @ObservedObject private var locations = MacDownloadLocations.shared
    @State private var showsOpenError = false

    var body: some View {
        Button(action: showFolder) {
            Label("Show in Finder", systemImage: "folder")
        }
        .help("Show the folder for new downloads")
        .alert("Download folder unavailable", isPresented: $showsOpenError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("If the folder is on an external drive, reconnect the drive and try again.")
        }
    }

    private func showFolder() {
        locations.refresh()
        let folder: URL?
        if locations.selectedFolderName == nil {
            do {
                try DownloadStore.ensureDownloadsDirectoryExists()
            } catch {
                showsOpenError = true
                return
            }
            folder = DownloadStore.downloadsDirectory
        } else {
            folder = locations.selectedFolderURL
        }
        guard let folder, NSWorkspace.shared.open(folder) else {
            showsOpenError = true
            return
        }
    }
}
#endif

/// Identifiable wrapper so a backup / restore result can drive a one-off `.alert(item:)`.
struct BackupAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
}

#if !os(macOS)
/// Read-only view of the embedded streaming server's status + recent log. The server tees its console
/// output, uncaught exceptions, and a per-second heartbeat to a log file; surfacing it lets a user whose
/// server dies on a real device (which the simulator does not reproduce) read and share the exact cause.
private struct ServerLogView: View {
    @State private var lines: [String] = []
    @State private var status = ""
    @State private var copied = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text(status)
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if lines.isEmpty {
                    Text("No log yet. If the server stopped, play a torrent title to start it, then return here.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(lines.joined(separator: "\n"))
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(Theme.Space.md)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .navigationTitle("Server log")
        .inlineNavigationTitle()
        .toolbar {
            HStack {
                Button { reload() } label: { Image(systemName: "arrow.clockwise") }
                Button {
                    UIPasteboard.general.string = status + "\n\n" + lines.joined(separator: "\n")
                    copied = true
                } label: {
                    Label(copied ? String(localized: "Copied") : String(localized: "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc")
                }
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        status = NodeServer.statusDescription
        lines = NodeServer.logTail(80)
        copied = false
    }
}
#endif

private struct iOSUpcomingScreen: View {
    @StateObject private var releaseCalendar = ReleaseCalendarModel()

    var body: some View {
        UpcomingView(model: releaseCalendar)
    }
}
