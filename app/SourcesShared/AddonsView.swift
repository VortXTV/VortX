import SwiftUI
import CoreImage   // CIQRCodeGenerator for the Apple TV "Configure" QR
import CryptoKit

/// Reachability of one installed add-on, from a lightweight manifest probe.
enum AddonHealth: Equatable {
    case unknown          // not checked yet
    case checking         // probe in flight
    case ok(ms: Int)      // reachable, fast
    case slow(ms: Int)    // reachable, sluggish
    case down             // unreachable, errored, or non-2xx/3xx

    var label: String {
        switch self {
        case .unknown:      return "Not checked"
        case .checking:     return "Checking…"
        case .ok(let ms):   return "Online \(ms) ms"
        case .slow(let ms): return "Slow \(ms) ms"
        case .down:         return "Unreachable"
        }
    }
    var color: Color {
        switch self {
        case .unknown, .checking: return Theme.Palette.textTertiary
        case .ok:                 return Theme.Palette.ok
        case .slow:               return Theme.Palette.warn
        case .down:               return Theme.Palette.danger
        }
    }
}

/// Probes installed add-ons' manifest URLs so the Add-ons screen can show which sources are actually
/// up. Plain HTTP with a short timeout, run on demand (the screen appears, or the Re-check button):
/// the engine never exposes this. An add-on that returns its manifest quickly is Online, a slow one is
/// Slow, a failed / timed-out / non-2xx-3xx one is Unreachable. Keyed by transport URL.
@MainActor
final class AddonHealthStore: ObservableObject {
    static let shared = AddonHealthStore()
    @Published private(set) var status: [String: AddonHealth] = [:]
    private var lastProbe: Date?
    private init() {}

    nonisolated private static let okThresholdMs = 1500
    nonisolated private static let timeout: TimeInterval = 6
    nonisolated private static let rateLimit: TimeInterval = 20

    /// Probe every add-on concurrently. Debounced to once per `rateLimit` seconds unless `force`.
    func probe(_ transportUrls: [String], force: Bool = false) {
        guard !transportUrls.isEmpty else { return }
        if !force, let last = lastProbe, Date().timeIntervalSince(last) < Self.rateLimit { return }
        lastProbe = Date()
        for url in transportUrls where status[url] == nil || status[url] == .unknown {
            status[url] = .checking
        }
        // Only installed add-ons belong in device status. Store previews use probeOne.
        let observation = ServiceHealthHistory.shared.begin(.addons)
        Task { [weak self] in
            await withTaskGroup(of: (String, Check).self) { group in
                for url in transportUrls { group.addTask { (url, await Self.check(url)) } }
                var batch = ServiceHealthHistory.Manifests()
                for await (url, check) in group {
                    self?.status[url] = check.status
                    if let outcome = check.outcome { batch.include(outcome) }
                }
                if batch.total == transportUrls.count {
                    ServiceHealthHistory.shared.finish(observation, batch.result, manifests: batch)
                }
            }
        }
    }

    /// Probe a SINGLE add-on on demand, skipping the global rate-limit debounce but keeping the per-URL
    /// dedup. The Discover store calls this per row as rows appear, so a long catalog probes lazily as the
    /// viewer scrolls (bounded by visible rows) instead of firing a 200-wide burst from `probe`.
    func probeOne(_ transportUrl: String) {
        guard status[transportUrl] == nil || status[transportUrl] == .unknown else { return }
        status[transportUrl] = .checking
        Task { let health = await Self.check(transportUrl); status[transportUrl] = health.status }
    }

    private typealias Check = (status: AddonHealth, outcome: ServiceHealthHistory.Outcome?)

    nonisolated private static func check(_ transportUrl: String) async -> Check {
        guard let url = URL(string: transportUrl) else { return (.down, .requestFailed) }
        // Installed private add-ons must not be marked down merely because they use LAN/Tailscale.
        // Reuse bounded manifest transport and its per-hop origin checks, not automatic URLSession redirects.
        let start = Date()
        do {
            _ = try await AddonURLGuard.fetch(url, context: .manifest, access: .addon(origin: url), timeout: timeout)
            let ms = Int(Date().timeIntervalSince(start) * 1000)
            return (ms <= okThresholdMs ? .ok(ms: ms) : .slow(ms: ms), .responded)
        } catch AddonURLGuard.Rejection.privateAddress {
            return (.down, .blocked)
        } catch {
            return (.down, .transport(error))
        }
    }

}

/// Add-ons use the compact settings-card treatment on a phone and the wider Cinema Glass card preset on
/// iPad/Mac. Keeping this switch in one modifier changes only presentation; all action rows remain live.
private struct AddonSurfaceModifier: ViewModifier {
    let wide: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(tvOS)
        // Keep the existing opaque, remote-focus surface on Apple TV.
        content.vortxSettingsCard()
        #else
        let radius = wide ? Theme.Radius.card + 4 : Theme.Radius.card
        content.vortxGlassTintedSurface(
            in: RoundedRectangle(cornerRadius: radius, style: .continuous),
            fillAlpha: VortXGlass.sourceTint,
            tint: Theme.Palette.accent,
            tintAlpha: VortXInlineGlassPolicy.tintAlpha(
                reduceTransparency: reduceTransparency, highContrast: contrast == .increased),
            shadow: .card,
            contained: true,
            forceOpaque: reduceTransparency || contrast == .increased)
        #endif
    }
}

private extension View {
    func addonSurface(wide: Bool) -> some View {
        modifier(AddonSurfaceModifier(wide: wide))
    }
}

/// Gives a vertical panel an explicit viewport width and centers a capped content column within it.
/// Keeping both frame owners together makes this behavior testable without constructing AddonsView's
/// account, engine, and profile stores.
private struct AddonPanelScrollContainer<Content: View>: View {
    let maxContentWidth: CGFloat
    let content: Content

    init(maxContentWidth: CGFloat, @ViewBuilder content: () -> Content) {
        self.maxContentWidth = maxContentWidth
        self.content = content()
    }

    var body: some View {
        ScrollView {
            content
                .frame(maxWidth: maxContentWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A menu belongs to the exact installed list and viewer that presented it. Keep disabled
/// installations in the order. Never turn a change of viewer or a remote reorder into an edit.
@MainActor private struct AddonCardOrder {
    struct Row: Identifiable {
        struct ID: Hashable {
            let digest: SHA256.Digest
            let occurrence: Int
        }
        let id: ID
        let index: Int
        let addon: CoreDescriptor
        var focusID: String { Data(id.digest).base64EncodedString() }
    }

    let rows: [Row]
    let canMove: Bool
    private let profileID: UUID?
    private let sharesMain: Bool
    private let registryGeneration: UUID?
    private let revision: Int
    private let viewer: CoreBridge.NativeNavigationTarget?
    private let target: PlaybackMutationTarget

    init(core: CoreBridge, profiles: ProfileStore, revision: Int) {
        self.revision = revision
        profileID = profiles.activeID
        sharesMain = profiles.activeSharesMainAddons
        viewer = core.captureNativeNavigationTarget()
        target = core.captureNativePlaybackTarget()
        registryGeneration = profiles.active.flatMap { core.nativeAddonOrderGeneration(for: $0) }
        let ordered = VortXSyncManager.orderedByApplied(core.addonsForManagement, url: { $0.transportUrl })
        var seen: [SHA256.Digest: Int] = [:]
        rows = ordered.enumerated().map { index, addon in
            let digest = SHA256.hash(data: Data(addon.transportUrl.utf8))
            let occurrence = seen[digest, default: 0]
            seen[digest] = occurrence + 1
            return Row(id: .init(digest: digest, occurrence: occurrence), index: index, addon: addon)
        }
        // The existing order schema cannot distinguish two identical installation keys.
        canMove = (!LiveStationPrivacy.settingsLocked || !ordered.contains(where: LiveStationPrivacy.isLive))
            && ordered.count > 1 && viewer != nil && registryGeneration != nil && core.nativePlaybackTargetIsCurrent(target)
            && !profiles.needsPicker && profiles.active?.isKids == false
            && ProfileAddonPreferencesPolicy.unique(ordered.map(\.transportUrl)).count == ordered.count
    }

    private func isCurrent(at index: Int, core: CoreBridge, profiles: ProfileStore,
                           revision: Int, signedIn: Bool) -> Bool {
        guard signedIn, rows.indices.contains(index),
              self.revision == revision, let profileID, profiles.activeID == profileID,
              profiles.activeSharesMainAddons == sharesMain, !profiles.needsPicker, profiles.active?.isKids == false,
              let viewer, core.nativeNavigationTargetIsCurrent(viewer), core.nativePlaybackTargetIsCurrent(target),
              let registryGeneration, let profile = profiles.active,
              core.nativeAddonOrderGeneration(for: profile) == registryGeneration else { return false }
        let live = VortXSyncManager.orderedByApplied(core.addonsForManagement, url: { $0.transportUrl })
        return live.map(\.transportUrl) == rows.map(\.addon.transportUrl)
    }

    func editTarget(at index: Int, core: CoreBridge, profiles: ProfileStore, revision: Int, signedIn: Bool) -> CoreBridge.NativeAddonEditTarget? {
        guard !sharesMain, isCurrent(at: index, core: core, profiles: profiles, revision: revision, signedIn: signedIn),
              !LiveStationPrivacy.settingsLocked || !LiveStationPrivacy.isLive(rows[index].addon),
              !rows[index].addon.isProtected, let viewer, let registryGeneration else { return nil }
        return .init(viewer: viewer, generation: registryGeneration)
    }

    func remove(at index: Int, core: CoreBridge, profiles: ProfileStore, revision: Int, signedIn: Bool) {
        guard let edit = editTarget(at: index, core: core, profiles: profiles, revision: revision, signedIn: signedIn) else { return }
        core.uninstallAddon(rows[index].addon, presented: edit)
    }

    // Compare the viewer separately from the installation order so a local move keeps TV focus.
    struct EditorViewer: Equatable {
        let profileID: UUID?
        let sharesMain: Bool
        let target: PlaybackMutationTarget
    }

    var editorViewer: EditorViewer {
        EditorViewer(profileID: profileID, sharesMain: sharesMain, target: target)
    }

    struct FocusOrder: Equatable {
        let viewer: EditorViewer
        let generation: UUID?
        let revision: Int
        let rows: [Row.ID]
    }

    var focusOrder: FocusOrder {
        FocusOrder(viewer: editorViewer, generation: registryGeneration, revision: revision, rows: rows.map(\.id))
    }

    /// A press queues an edit. The new control may still be disabled until SwiftUI displays the new order.
    struct PendingFocus {
        let displayed: FocusOrder
        let expected: [Row.ID]
        let control: AddonReorderMove.Control

        static func take(_ pending: inout Self?, after publication: FocusOrder?) -> AddonReorderMove.Control? {
            guard let request = pending, publication != request.displayed else { return nil }
            pending = nil
            guard let publication, publication.viewer == request.displayed.viewer,
                  publication.rows == request.expected else { return nil }
            return request.control
        }
    }

    func move(from source: IndexSet, to destination: Int, core: CoreBridge, profiles: ProfileStore,
              revision: Int, signedIn: Bool) {
        guard canMove, !LiveStationPrivacy.settingsLocked || !rows.contains(where: { LiveStationPrivacy.isLive($0.addon) }),
              let profileID, let registryGeneration, let first = source.first, let last = source.last,
              rows.indices.contains(last), (0...rows.count).contains(destination),
              isCurrent(at: first, core: core, profiles: profiles, revision: revision, signedIn: signedIn) else { return }
        let urls = rows.map(\.addon.transportUrl)
        var moved = urls
        moved.move(fromOffsets: source, toOffset: destination)
        guard moved != urls else { return }
        profiles.setAddonOrder(moved, for: profileID, expectedGeneration: registryGeneration)
    }

    @discardableResult
    func move(at index: Int, by delta: Int, core: CoreBridge, profiles: ProfileStore,
              revision: Int, signedIn: Bool) -> PendingFocus? {
        guard canMove, !LiveStationPrivacy.settingsLocked || !rows.contains(where: { LiveStationPrivacy.isLive($0.addon) }),
              delta == -1 || delta == 1, let profileID, let registryGeneration,
              isCurrent(at: index, core: core, profiles: profiles, revision: revision, signedIn: signedIn) else { return nil }
        let urls = rows.map(\.addon.transportUrl)
        guard let moved = AddonReorderMove.move(urls, key: urls[index], by: delta) else { return nil }
        let displayed = focusOrder
        var expected = displayed.rows
        expected.swapAt(index, index + delta)
        let control: AddonReorderMove.Control
        switch moved.focus {
        case .up: control = .up(rows[index].focusID)
        case .down: control = .down(rows[index].focusID)
        }
        profiles.setAddonOrder(moved.order, for: profileID, expectedGeneration: registryGeneration)
        return PendingFocus(displayed: displayed, expected: expected, control: control)
    }
}

/// Add-ons installed on your account, read live from the engine. Install one by its manifest URL,
/// or remove a non-default add-on here. Changes sync to your account and to the official apps when mirroring
/// is enabled; a Change URL is an atomic engine replacement that retains its priority slot.
struct AddonsView: View {
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks add-on management even with no Stremio account connected
    @VisibleCore private var core   // observed only while this tab is on screen (EngineObservation.swift)
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var profiles: ProfileStore
    #if !os(tvOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @ObservedObject private var health = AddonHealthStore.shared
    @ObservedObject private var liveSettings = LiveTVPreferences.shared
    @State private var newAddonURL = ""
    @State private var installOwner: CoreBridge.NativeAddonEditTarget?
    @State private var installWork: Task<Void, Never>?
    private var installing: Bool { installWork != nil }
    @State private var showSignIn = false
    @State private var installMessage: String?
    @State private var installFailed = false
    @State private var addonSheet: AddonSheet?   // the per-add-on Configure / Change-URL sheet
    @State private var updateReview: CoreBridge.AddonUpdateReview?
    #if os(tvOS)
    @FocusState private var manifestFocused: Bool
    @State private var directEntryRequested = false
    #endif
    @State private var showPairing = false         // the Install-by-QR "pair once, add many" sheet
    @State private var visibilityUpdate: String?
    @State private var visibilityOperation = UUID()
    @State private var visibilityMessages: [String: String] = [:]
    @Environment(\.engineObservationActive) private var observing
    @State private var websiteRevision = UUID()
    @State private var websiteNotice: (read: WebsiteRead, owner: CoreBridge.NativeAcceptedNavigationTarget,
                                       status: VortxNativeWebsiteAddonEdits.Status)?
    private struct WebsiteRead: Equatable {
        let profileID: UUID
        let revision: UUID
    }
    // Observed + READ in body (see `let _ = orderObserver.revision`) so the list re-sorts LIVE after a
    // reorder. appliedAddonOrder is a plain UserDefaults static, not @Published, so this is SwiftUI's only
    // signal to re-run orderedByApplied; without it the new order showed only on the next cold launch.
    @ObservedObject private var orderObserver = AddonOrderObserver.shared

    private var usesWideAddonLayout: Bool {
        #if os(tvOS)
        return false
        #elseif os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    private var usesCompactAddonLayout: Bool {
        #if os(tvOS)
        return false
        #else
        return !usesWideAddonLayout
        #endif
    }

    var body: some View {
        NavigationStack {
            AddonPanelScrollContainer(maxContentWidth: usesWideAddonLayout ? 1120 : .infinity) {
                VStack(alignment: .leading, spacing: usesCompactAddonLayout ? Theme.Space.md : Theme.Space.lg) {
                    // Read the shared order revision so a reorder (in-app drag or remote pull) re-runs body and
                    // re-sorts the ForEach below via orderedByApplied. Must be READ in body to be tracked.
                    let _ = orderObserver.revision
                    addonHeading
                    if !(account.isSignedIn || vortxSync.isSignedIn) {
                        hint("Sign in to manage your add-ons. They sync across your devices and the official apps.")
                        Button { showSignIn = true } label: {
                            Label("Sign In", systemImage: "person.crop.circle")
                        }
                        .buttonStyle(PrimaryActionStyle())
                    } else {
                        if profiles.activeSharesMainAddons {
                            ProfileAddonInheritanceControls()
                            hint("Add-ons are installed on Main. Visibility and ranking can be customized for \(profiles.active?.name ?? "this profile").")
                        } else {
                            installSection
                            discoverLink
                        }
                        if core.addonsForManagement.isEmpty {
                            hint("No add-ons yet. Paste an add-on's manifest URL above to install one.")
                        } else {
                            NavigationLink {
                                CatalogManagerView()
                                #if os(macOS)
                                .macBackAffordance()
                                #endif
                            } label: {
                                HStack(spacing: Theme.Space.md) {
                                    Label("Customize catalogs", systemImage: "slider.horizontal.3")
                                        .font(Theme.Typography.cardTitle)
                                        .foregroundStyle(Theme.Palette.textPrimary)
                                    Spacer()
                                    Image(systemName: "chevron.forward").foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
                                }
                                .padding(usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.md)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                // glass-Browse: this nav row is bespoke chrome, not routed through a shared
                                // row style, so it flips straight to the settings-card glass preset in place
                                // of the flat surface1 fill (same throughout this file: install/discover/
                                // reorder rows, the add-on card).
                                .addonSurface(wide: usesWideAddonLayout)
                            }
                            // tvOS: `.plain` left the system focus platter on over this settings-card row. See ChipButtonStyle.
                            .vortxCardButton()
                            // Both drag and remote-button reorder go through the same profile boundary:
                            // Main edits account order; a shared profile writes only its personal ranking.
                            if core.addonsForManagement.count > 1,
                               !LiveStationPrivacy.settingsLocked || !core.addonsForManagement.contains(where: LiveStationPrivacy.isLive) {
                                NavigationLink {
                                    #if os(tvOS)
                                    AddonReorderTVView()
                                    #else
                                    AddonReorderView()
                                    #endif
                                } label: {
                                    HStack(spacing: Theme.Space.md) {
                                        Label("Reorder add-ons", systemImage: "arrow.up.arrow.down")
                                            .font(Theme.Typography.cardTitle)
                                            .foregroundStyle(Theme.Palette.textPrimary)
                                        Spacer()
                                        Image(systemName: "chevron.forward").foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
                                    }
                                    .padding(usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.md)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .addonSurface(wide: usesWideAddonLayout)
                                }
                                // tvOS: `.plain` leaves the system focus platter on over a settings-card row
                                // (see ChipButtonStyle); use the shared card-button treatment like the Discover
                                // / Customize rows. iOS / Mac keep `.plain`.
                                #if os(tvOS)
                                .vortxCardButton()
                                #else
                                .buttonStyle(.plain)
                                #endif
                            }
                            hint(profiles.activeSharesMainAddons
                                 ? "Tap the eye to customize visibility for this profile. Main's installed add-ons stay unchanged."
                                 : "Tap the eye to choose visibility. Profiles following Main inherit these choices.")
                            HStack {
                                // tvOS: keep the button LEFT-aligned so it sits directly above the first
                                // add-on row (also left-aligned) and a Down press lands on that row. Right-
                                // aligned behind a Spacer, it sat off the rows' downward focus beam, so focus
                                // stalled at "Re-check status" and never entered the list (owner-reported).
                                // NOT wrapping rows in per-row .focusSection() on purpose: stacked sibling
                                // focus sections make tvOS skip rows (the Collections-hub region-jump lesson);
                                // plain VStack rows step geometrically once entry is on-axis.
                                #if !os(tvOS)
                                Spacer()
                                #endif
                                Button { health.probe(core.addonsForManagement.map(\.transportUrl), force: true) } label: {
                                    Label("Re-check status", systemImage: "arrow.clockwise")
                                }
                                .buttonStyle(ChipButtonStyle(selected: false))
                                .fixedSize()
                                #if os(tvOS)
                                Spacer()
                                #endif
                            }
                            let cards = AddonCardOrder(core: core, profiles: profiles, revision: orderObserver.revision)
                            ForEach(cards.rows) { row in
                                if LiveStationPrivacy.settingsLocked && LiveStationPrivacy.isLive(row.addon) {
                                    Label("Live source changes are locked. Open Live TV settings in Main.", systemImage: "lock")
                                        .font(Theme.Typography.label)
                                } else {
                                    addonRow(row, cards: cards)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.screenInset)
                .padding(.vertical, usesCompactAddonLayout ? Theme.Space.md : Theme.Space.xl)
            }
            .background(Theme.Palette.canvas.ignoresSafeArea())
            #if os(tvOS)
            .background(TVTabStackAnchor(tab: 3))
            #elseif os(iOS)
            .phonePartyTitle(String(localized: "Add-ons"))
            #endif
            .task(id: core.addonsForManagement.count) { health.probe(core.addonsForManagement.map(\.transportUrl)) }
            .onValueChange(of: profiles.activeID) { _ in retireAddonViewer() }
            .onValueChange(of: liveSettings.layoutRevision) { _ in
                if LiveStationPrivacy.settingsLocked { retireAddonViewer() }
            }
            .onReceive(profiles.$pickedThisLaunch.dropFirst()) { picked in if !picked { retireAddonViewer() } }
            .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)) { _ in retireAddonViewer() }
            .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in retireAddonViewer() }
            .onDisappear { clearInstall() }
            .sheet(item: $addonSheet) { sheet in
                switch sheet {
                case .configure(let a): ConfigureAddonView(addon: a)
                case .editURL(let addon, let target): EditAddonURLView(addon: addon, target: target)
                case .services(let name, let selection): InstalledServiceEditor(name: name, selection: selection)
                }
            }
            #if os(tvOS)
            .sheet(isPresented: $showPairing, onDismiss: {
                guard directEntryRequested else { return }
                directEntryRequested = false
                manifestFocused = core.captureAddonPairingViewer() != nil
            }) {
                AddonPairingView(onDirectEntry: { directEntryRequested = true })
            }
            #else
            .sheet(isPresented: $showPairing) { AddonPairingView() }
            #endif
            #if os(tvOS)
            .fullScreenCover(isPresented: $showSignIn) { LoginView(account: account).vortxDialogSurface() }
            #else
            .sheet(isPresented: $showSignIn) { iOSSignInView().vortxDialogSurface() }
            #endif
            .confirmationDialog("Add-on already installed", isPresented: Binding(
                get: { self.updateReview != nil }, set: { if !$0 { self.updateReview = nil } }
            ), titleVisibility: .visible, presenting: updateReview) { review in
                Button("Update") { self.runInstall(review: review) }
                    .disabled(installing)
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("This add-on is already installed. Update it to its latest manifest?")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var installSection: some View {
        let editor = core.captureNativeAddonEditTarget(requirePublishedOrder: false)
        let field = installField(editor)
        let shown = field.wrappedValue
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Add an add-on").accessibilityAddTraits(.isHeader)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
            HStack(spacing: Theme.Space.md) {
                TextField("https://…/manifest.json", text: field)
                    .accessibilityLabel("Add-on manifest URL").privacySensitive()
                    #if os(tvOS)
                    .focused($manifestFocused)
                    #endif
                    .font(.system(size: 16, design: .monospaced))
                    .disableAutocorrection(true)
                    .frame(maxWidth: 560)
                    .disabled(installing || editor == nil)
                Button(installing ? "Installing…" : "Install") { install(editor, text: shown) }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(installing || shown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let installMessage, let installOwner, core.nativeAddonEditorIsCurrent(installOwner) {
                Text(installMessage)
                    .font(Theme.Typography.label)
                    .foregroundStyle(installFailed ? Theme.Palette.danger : Theme.Palette.textSecondary)
            }
            // Install by QR: pair a phone once, then paste as many add-on URLs there as you like and
            // install each here. Handy on Apple TV (no keyboard) but offered on every platform.
            Button { showPairing = true } label: {
                Label("Install by QR", systemImage: "qrcode")
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .fixedSize()
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .addonSurface(wide: usesWideAddonLayout)
    }

    private var discoverLink: some View {
        NavigationLink {
            AddonStoreView()
            #if os(macOS)
            .macBackAffordance()
            #endif
        } label: {
            HStack(spacing: Theme.Space.md) {
                Label("Discover add-ons", systemImage: "sparkles.rectangle.stack")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Spacer()
                Image(systemName: "chevron.forward").foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .addonSurface(wide: usesWideAddonLayout)
        }
        // tvOS: `.plain` left the system focus platter on over this settings-card row. See ChipButtonStyle.
        .vortxCardButton()
    }

    private func installField(_ editor: CoreBridge.NativeAddonEditTarget?) -> Binding<String> {
        Binding(get: {
            guard let editor, self.core.nativeAddonEditorIsCurrent(editor),
                  let owner = self.installOwner, self.core.nativeAddonEditorIsCurrent(owner) else { return "" }
            return self.newAddonURL
        }, set: { text in
            guard !self.installing, let editor, self.core.nativeAddonEditorIsCurrent(editor) else { return }
            self.installOwner = editor
            self.newAddonURL = text
            self.installMessage = nil
        })
    }

    private func retireAddonViewer() {
        addonSheet = nil
        showPairing = false
        #if os(tvOS)
        directEntryRequested = false
        manifestFocused = false
        #endif
        clearInstall()
        visibilityOperation = UUID()
        visibilityUpdate = nil
        visibilityMessages = [:]
    }

    private func clearInstall() {
        installWork?.cancel()
        installWork = nil
        installOwner = nil
        newAddonURL = ""
        installMessage = nil
        installFailed = false
        updateReview = nil
    }

    private func install(_ editor: CoreBridge.NativeAddonEditTarget?, text: String) {
        guard !installing, let editor, core.nativeAddonEditorIsCurrent(editor),
              let owner = installOwner, core.nativeAddonEditorIsCurrent(owner), text == newAddonURL else { return }
        // A pasted /configure PAGE is not an installable manifest: the add-on mints a per-user manifest only
        // after you sign in on that page and enter your debrid key. Installing the bare /configure link used to
        // silently add a DEAD add-on that returned no sources on every title (owner-reported Lumio / AllDebrid
        // case). Guide the user to finish configuration and paste the personalized link instead of installing a
        // dead copy. CoreBridge repeats this guard as a backstop; here it also avoids the wasted fetch.
        if isAddonConfigurationPageURL(newAddonURL) {
            installFailed = true
            installMessage = CoreBridge.addonNeedsConfigurationMessage
            return
        }
        // Already installed? Offer to UPDATE (re-fetch the manifest) instead of erroring (owner request).
        if let normalized = core.normalizedAddonURL(newAddonURL),
           core.addonsForManagement.contains(where: { $0.transportUrl == normalized }) {
            guard let review = core.captureAddonUpdateReview(normalized) else {
                installFailed = true
                installMessage = "This add-on cannot be updated. Reopen Add-ons and try again."
                return
            }
            updateReview = review
            return
        }
        runInstall()
    }

    private func runInstall(review: CoreBridge.AddonUpdateReview? = nil) {
        guard !installing, let owner = installOwner else { return }
        installMessage = nil
        let url = newAddonURL
        installWork = Task { @MainActor in
            guard !Task.isCancelled else { return }
            let error = await core.installAddon(urlString: url, updateReview: review, presented: owner)
            guard !Task.isCancelled else { return }
            guard core.nativeAddonEditorIsCurrent(owner) else { clearInstall(); return }
            installWork = nil
            installFailed = error != nil
            if let error {
                installMessage = error
            } else {
                installMessage = review != nil ? String(localized: "Updated.") : String(localized: "Installed.")
                newAddonURL = ""
            }
        }
    }

    /// The add-on's icon: its `manifest.logo` (so an AIOManager-set custom logo renders), falling back to
    /// the capability SF Symbol when there is no logo or it fails to load.
    @ViewBuilder private func addonIcon(_ addon: CoreDescriptor, isOff: Bool) -> some View {
        let symbol = addon.providesStreams ? "play.rectangle.on.rectangle.fill" : "puzzlepiece.extension.fill"
        let tint = isOff ? Theme.Palette.textTertiary
                         : (addon.providesStreams ? Theme.Palette.accent : Theme.Palette.textTertiary)
        AddonLogoIcon(logo: addon.manifest.logo, symbol: symbol, tint: tint, isOff: isOff,
                      size: usesCompactAddonLayout ? 44 : 56)
    }

    /// Add-on logo, DOWNSAMPLED via PosterImageLoader (maxPixel 168 = the 56pt @3x on-screen size) instead of
    /// AsyncImage, which decoded each logo at FULL resolution. With a whole account's worth of add-ons rendered
    /// at once (a synced account can carry 25+), that burst of full-res bitmaps ballooned resident memory into
    /// the hundreds of MB / ~1 GB and made the Add-ons screen lag badly (owner-reported "unusable" on Mac).
    /// Falls back to the capability SF Symbol when there is no logo or it fails to load. Mirrors PosterCardiOS's
    /// warm-cache + `.task(id:)` pattern so a revisit never flashes blank.
    private struct AddonLogoIcon: View {
        let logo: String?
        let symbol: String
        let tint: Color
        let isOff: Bool
        let size: CGFloat
        @State private var image: VXPosterImage?

        private var warmCache: VXPosterImage? {
            guard let logo, let u = URL(string: logo) else { return nil }
            return PosterImageLoader.cached(u, maxPixel: 168)
        }

        var body: some View {
            Group {
                if let img = image ?? warmCache {
                    imageView(img).resizable().scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card / 2, style: .continuous))
                        .opacity(isOff ? 0.5 : 1)
                } else {
                    Image(systemName: symbol).font(.system(size: size * 0.6)).foregroundStyle(tint)
                }
            }
            .frame(width: size, height: size)
            .task(id: logo) {
                guard image == nil, let logo, !logo.isEmpty else { return }
                // 168px = 56pt @3x: only the on-screen size ever sits in memory, never a 1000px+ full-res logo.
                if let img = await PosterImageLoader.load(logo, maxPixel: 168) { image = img }
            }
        }

        private func imageView(_ img: VXPosterImage) -> Image {
            #if canImport(UIKit)
            Image(uiImage: img)
            #else
            Image(nsImage: img)
            #endif
        }
    }

    @ViewBuilder private func moveActions(_ cards: AddonCardOrder, index: Int) -> some View {
        if cards.canMove {
            if AddonReorderMove.upEnabled(index: index, count: cards.rows.count) {
                Button { moveCard(cards, index: index, by: -1) } label: { Label("Move Up", systemImage: "arrow.up") }
            }
            if AddonReorderMove.downEnabled(index: index, count: cards.rows.count) {
                Button { moveCard(cards, index: index, by: 1) } label: { Label("Move Down", systemImage: "arrow.down") }
            }
        }
    }

    private func moveCard(_ cards: AddonCardOrder, index: Int, by delta: Int) {
        cards.move(at: index, by: delta, core: core, profiles: profiles, revision: orderObserver.revision,
                   signedIn: account.isSignedIn || vortxSync.isSignedIn)
    }

    private func addonRow(_ row: AddonCardOrder.Row, cards: AddonCardOrder) -> some View {
        let addon = row.addon
        let isOff = profiles.isAddonDisabledForActive(base: addon.transportUrl)
        // Layout regression fix: previously icon + text + up-to-4 action chips all shared ONE HStack, so on a
        // narrow phone the fixed-width chips squeezed the text column toward zero width, forcing the name /
        // detail to wrap one glyph per line and clipping at the edges. Split into a top INFO row (icon + text
        // that always claims the full width) and a separate action row below that flows horizontally.
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            HStack(alignment: .top, spacing: usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.md) {
                #if !os(tvOS)
                Text("\(row.index + 1)")
                    .font(Theme.Typography.eyebrow)
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .frame(width: usesCompactAddonLayout ? 20 : 28, alignment: .leading)
                    .accessibilityLabel("Add-on position \(row.index + 1)")
                #endif
                addonIcon(addon, isOff: isOff).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: usesCompactAddonLayout ? 3 : Theme.Space.xs) {
                    Text(verbatim: addon.manifest.name.addonDisplayText).font(Theme.Typography.cardTitle)
                        .foregroundStyle(isOff ? Theme.Palette.textTertiary : Theme.Palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)   // wrap by word, never by glyph
                        .accessibilityActions { moveActions(cards, index: row.index) }
                    Text(isOff ? String(localized: "Off for this profile") : addon.capabilities)
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: URL(string: addon.transportUrl)?.host ?? "").font(.system(size: 16, design: .monospaced)).foregroundStyle(Theme.Palette.textTertiary)
                        .lineLimit(1).truncationMode(.middle)
                    let h = health.status[addon.transportUrl] ?? .unknown
                    HStack(spacing: 6) {
                        Circle().fill(h.color).frame(width: 8, height: 8)
                        Text(h.label).font(Theme.Typography.label).foregroundStyle(h.color)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)   // the text column owns the row width
            }
            if !isOff && !profiles.needsPicker && profiles.active?.isKids == false {
                searchControls(row)
            }
            addonActions(row, cards: cards, isOff: isOff)
            if let message = visibilityMessages[addon.transportUrl] {
                Text(message).font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .addonSurface(wide: usesWideAddonLayout)
        #if !os(tvOS)
        .contextMenu { moveActions(cards, index: row.index) }
        #endif
    }

    /// These are search permissions only. Other capabilities and order stay intact.
    @ViewBuilder private func searchControls(_ row: AddonCardOrder.Row) -> some View {
        let addon = row.addon
        let kinds = addon.manifest.searchControlTypes
        if !kinds.isEmpty, let choice = core.installedSearchChoice(for: addon.transportUrl),
           !choice.explicitOnly || HomeCatalogueLayout.isBingeCat(addon.transportUrl) {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Search only · This profile on this device")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                if choice.explicitOnly {
                    Text("BingeCat receives a search only when you choose it in Home layout.")
                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                FlowLayout(spacing: Theme.Space.sm, constrainOversizedItems: true) {
                    ForEach(kinds, id: \.self) { type in
                        let enabled = choice.allows(type)
                        let title: LocalizedStringKey = type == "movie" ? "Movies" : "Series"
                        Button {
                            guard account.isSignedIn || vortxSync.isSignedIn else { return }
                            let saved = core.setInstalledSearch(!enabled, type: type,
                                for: addon.transportUrl, replacing: choice)
                            visibilityMessages[addon.transportUrl] = saved ? nil :
                                String(localized: "Couldn’t save search settings. Reopen Add-ons and try again.")
                        } label: {
                            Label(title, systemImage: enabled ? "checkmark.circle.fill" : "circle")
                        }
                        .buttonStyle(ChipButtonStyle(selected: enabled))
                        .disabled(visibilityUpdate != nil)
                        .accessibilityLabel(type == "movie" ? Text("Search movies with add-on \(row.index + 1)") :
                                                            Text("Search series with add-on \(row.index + 1)"))
                        .accessibilityValue(enabled ? Text("On") : Text("Off"))
                    }
                }
            }
        }
    }

    /// The add-on's action chips, in their own row beneath the info so they never steal width from the name /
    /// detail column. On iPhone the four chips of a configurable add-on (Configure + link + eye + Remove)
    /// overflowed a single horizontal-scroll row and CLIPPED Remove off the right edge (owner-reported "the
    /// add-on page is cut off from the side" - the clipped chip was the one you most need). So on iOS / Mac
    /// they now WRAP (FlowLayout): a narrow phone drops Remove to a second line instead of hiding it, while
    /// iPad / Mac keep them on one line. tvOS is wide and focus-driven, so it keeps the scroll row unchanged.
    @ViewBuilder private func addonActions(_ row: AddonCardOrder.Row, cards: AddonCardOrder, isOff: Bool) -> some View {
        #if os(tvOS)
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                addonActionChips(row, cards: cards, isOff: isOff)
                if cards.canMove {
                    Menu { moveActions(cards, index: row.index) } label: {
                        Label("Move", systemImage: "arrow.up.arrow.down")
                    }
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .accessibilityLabel("Move \(row.addon.manifest.name.addonDisplayText), position \(row.index + 1)")
                }
            }
        }
        #else
        FlowLayout(spacing: Theme.Space.sm) { addonActionChips(row, cards: cards, isOff: isOff) }
        #endif
    }

    @ViewBuilder private func addonActionChips(_ row: AddonCardOrder.Row, cards: AddonCardOrder, isOff: Bool) -> some View {
        let addon = row.addon
        // Configurable add-ons (Torrentio, debrid configs, …) expose a web settings page. Available
        // regardless of protected state; protected defaults are not configurable anyway.
        if !isOff, profiles.active?.isKids == false, addon.providesStreams || addon.providesMeta {
            Button {
                guard !profiles.needsPicker, profiles.active?.isKids == false,
                      let selection = core.installedDebridChoice(for: addon.transportUrl) else {
                    visibilityMessages[addon.transportUrl] = "This add-on changed. Reopen Add-ons and try again."
                    return
                }
                visibilityMessages[addon.transportUrl] = nil
                addonSheet = .services(addon.manifest.name, selection)
            } label: { Label("Playback services", systemImage: "checklist") }
            .buttonStyle(ChipButtonStyle(selected: false))
            .fixedSize()
        }
        if addon.isConfigurable && !profiles.activeSharesMainAddons {
            Button { addonSheet = .configure(addon) } label: { Label("Configure", systemImage: "slider.horizontal.3") }
                .buttonStyle(ChipButtonStyle(selected: false))
                .fixedSize()
        }
        if !addon.isProtected {
            // Change the add-on's manifest URL in place (e.g. after reconfiguring it): installs the new
            // URL first, then removes the old, so a bad URL never leaves you with neither.
            if !profiles.activeSharesMainAddons {
                Button {
                    if let target = cards.editTarget(at: row.index, core: core, profiles: profiles,
                                                     revision: orderObserver.revision, signedIn: account.isSignedIn || vortxSync.isSignedIn) {
                        addonSheet = .editURL(addon, target)
                    }
                } label: { Image(systemName: "link") }
                    .accessibilityLabel("Update manifest URL for \(addon.manifest.name.addonDisplayText)")
                    .buttonStyle(ChipButtonStyle(selected: false))
                    .fixedSize()
            }
            visibilityToggle(addon, isOff: isOff)
            if !profiles.activeSharesMainAddons {
                Button {
                    cards.remove(at: row.index, core: core, profiles: profiles, revision: orderObserver.revision,
                                 signedIn: account.isSignedIn || vortxSync.isSignedIn)
                } label: { Label("Remove", systemImage: "trash") }
                    .buttonStyle(ChipButtonStyle(selected: true, accent: Theme.Palette.danger, accentText: Theme.Palette.danger))
                    .fixedSize()
            }
        } else if isOff {
            // A built-in add-on switched off elsewhere (another device, the web dashboard, an older version)
            // always keeps a way back on, even though built-ins cannot be switched off here.
            visibilityToggle(addon, isOff: isOff)
        }
    }

    /// Per-profile on/off (local overlay). Distinct from Remove, which uninstalls account-wide.
    private func visibilityToggle(_ addon: CoreDescriptor, isOff: Bool) -> some View {
        let working = visibilityUpdate == addon.transportUrl
        return Button { updateVisibility(addon, disabled: !isOff) } label: {
            Image(systemName: working ? "hourglass" : (isOff ? "eye.slash" : "eye"))
        }
        .buttonStyle(ChipButtonStyle(selected: !isOff))
        .fixedSize()
        .disabled(visibilityUpdate != nil)
        .accessibilityLabel(working ? "Saving add-on visibility" : (isOff ? "Show \(addon.manifest.name.addonDisplayText) for this profile" : "Hide \(addon.manifest.name.addonDisplayText) for this profile"))
    }

    private func updateVisibility(_ addon: CoreDescriptor, disabled: Bool) {
        guard visibilityUpdate == nil, !LiveStationPrivacy.settingsLocked || !LiveStationPrivacy.isLive(addon) else { return }
        let admission = core.captureNativeProfileActionAdmission()
        let operation = UUID()
        visibilityOperation = operation
        visibilityUpdate = addon.transportUrl
        visibilityMessages[addon.transportUrl] = nil
        Task { @MainActor in
            guard !LiveStationPrivacy.settingsLocked || !LiveStationPrivacy.isLive(addon) else { return }
            let accepted = await profiles.setAddonDisabledForActive(base: addon.transportUrl,
                disabled: disabled, admission: admission)
            guard visibilityOperation == operation, profiles.activeID == admission.profileID else { return }
            visibilityUpdate = nil
            if !accepted {
                visibilityMessages[addon.transportUrl] = profiles.nativeProfileError
                    ?? "Couldn't change this add-on's visibility. Try again."
            }
        }
    }

    private var websiteRead: WebsiteRead? {
        guard observing, vortxSync.isSignedIn, !profiles.needsPicker, !profiles.activeSharesMainAddons,
              let profile = profiles.active, profiles.activeID == profile.id, !profile.isKids else { return nil }
        return WebsiteRead(profileID: profile.id, revision: websiteRevision)
    }

    private var addonHeading: some View {
        let read = websiteRead
        return VStack(alignment: .leading, spacing: 0) {
            Text("Add-ons").screenTitleStyle()
            if let read, let notice = websiteNotice, notice.read == read,
               core.nativeAcceptedNavigationTargetIsCurrent(notice.owner) {
                switch notice.status.outcome {
                case .applied: hint(String(localized: "Website add-on change · Applied"))
                case .keptDevice: hint(String(localized: "Website add-on change · Kept the newer device change"))
                case .waiting: hint(String(localized: "Website add-on change · Waiting to sync"))
                case nil: EmptyView()
                }
                if notice.status.hasRejected {
                    hint(notice.status.outcome == nil
                        ? String(localized: "A website add-on change couldn’t be applied.")
                        : String(localized: "A different website add-on change couldn’t be applied."))
                }
            }
        }
        // Both publishers signal fresh reads. Neither a conflict count nor a catalog change
        // reveals the outcome of the current viewer's last website edit.
        .onReceive(vortxSync.$nativeAddonEditConflicts.dropFirst()) { _ in if observing { websiteRevision = UUID() } }
        .onReceive(core.$addons.dropFirst()) { _ in if observing { websiteRevision = UUID() } }
        .task(id: read) {
            guard !Task.isCancelled, read == websiteRead else { return }
            websiteNotice = nil
            guard let read, let owner = core.captureNativeAcceptedNavigationTarget(),
                  let status = await core.websiteAddonStatus(for: read.profileID, target: owner),
                  !Task.isCancelled, read == websiteRead, core.nativeAcceptedNavigationTargetIsCurrent(owner) else { return }
            websiteNotice = (read, owner, status)
        }
    }

    private func hint(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textSecondary)
            .frame(maxWidth: 820, alignment: .leading)
            .padding(.top, Theme.Space.sm)
    }
}

/// The same explicit inheritance controls are available with touch, pointer and the TV remote.
private struct ProfileAddonInheritanceControls: View {
    @EnvironmentObject private var profiles: ProfileStore
    #if !os(tvOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    var showsVisibility = true

    private var usesWideAddonLayout: Bool {
        #if os(tvOS)
        return false
        #elseif os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    private var usesCompactAddonLayout: Bool {
        #if os(tvOS)
        return false
        #else
        return !usesWideAddonLayout
        #endif
    }

    var body: some View {
        if profiles.activeSharesMainAddons {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                if showsVisibility {
                    preferenceRow("Visibility", inherited: profiles.activeInheritsAddonVisibility,
                                  customize: profiles.customizeAddonVisibility,
                                  reset: profiles.resetAddonVisibilityToMain)
                }
                preferenceRow("Ranking and order", inherited: profiles.activeInheritsAddonRanking,
                              customize: profiles.customizeAddonRanking,
                              reset: profiles.resetAddonRankingToMain)
            }
            .padding(usesCompactAddonLayout ? Theme.Space.sm : Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .addonSurface(wide: usesWideAddonLayout)
        }
    }

    private func preferenceRow(_ title: String, inherited: Bool,
                               customize: @escaping () -> Void, reset: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(title).font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            Text(inherited ? "Following Main" : "Custom for this profile")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Button(inherited ? "Customize \(title.lowercased())" : "Reset \(title.lowercased()) to Main",
                   action: inherited ? customize : reset)
                .buttonStyle(ChipButtonStyle(selected: !inherited))
        }
    }
}

#if !os(tvOS)
/// iOS/iPad/Mac drag editor. Shared profiles create a personal ranking; Main keeps account order.
struct AddonReorderView: View {
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager
    @ObservedObject private var orderObserver = AddonOrderObserver.shared

    private var usesWideAddonLayout: Bool {
        #if os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    var body: some View {
        let cards = AddonCardOrder(core: core, profiles: profiles, revision: orderObserver.revision)
        List {
            ProfileAddonInheritanceControls(showsVisibility: false)
            ForEach(cards.rows) { row in
                let addon = row.addon
                HStack(spacing: Theme.Space.md) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: addon.manifest.name.addonDisplayText)
                            .font(Theme.Typography.cardTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .lineLimit(1)
                        Text(verbatim: URL(string: addon.transportUrl)?.host ?? "")
                            .font(.system(size: 14, design: .monospaced))
                            .foregroundStyle(Theme.Palette.textTertiary)
                            .lineLimit(1).truncationMode(.middle)
                    }
                    Spacer()
                    Image(systemName: "line.3.horizontal").foregroundStyle(Theme.Palette.textTertiary).accessibilityHidden(true)
                }
                .padding(.vertical, usesWideAddonLayout ? Theme.Space.sm : 4)
                .listRowBackground(Color.clear.vortxGlassListRow(
                    in: RoundedRectangle(cornerRadius: usesWideAddonLayout ? Theme.Radius.card + 4 : Theme.Radius.control,
                                         style: .continuous)))
                .listRowSeparator(.hidden)
                .moveDisabled(!cards.canMove || !(account.isSignedIn || vortxSync.isSignedIn))
            }
            .onMove { source, destination in
                cards.move(from: source, to: destination, core: core, profiles: profiles,
                           revision: orderObserver.revision, signedIn: account.isSignedIn || vortxSync.isSignedIn)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .listRowInsets(EdgeInsets(top: usesWideAddonLayout ? Theme.Space.sm : Theme.Space.xs,
                                  leading: usesWideAddonLayout ? Theme.Space.md : Theme.Space.sm,
                                  bottom: usesWideAddonLayout ? Theme.Space.sm : Theme.Space.xs,
                                  trailing: usesWideAddonLayout ? Theme.Space.md : Theme.Space.sm))
        #if os(iOS)
        .navigationTitle("Reorder Add-ons")
        .navigationBarTitleDisplayMode(.inline)
        .environment(\.editMode, .constant(.active))
        #endif
        .macBackAffordance()
    }
}
#endif

#if os(tvOS)
/// TV remote editor uses the same profile-owned mutation as the drag editor. The pure
/// AddonReorderMove helper keeps focus on the moved add-on's still-enabled control.
struct AddonReorderTVView: View {
    @EnvironmentObject private var core: CoreBridge
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var theme: ThemeManager   // observe textScale so Theme.Typography repaints live
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager
    @ObservedObject private var orderObserver = AddonOrderObserver.shared
    @FocusState private var focused: AddonReorderMove.Control?
    @State private var pendingFocus: AddonCardOrder.PendingFocus?

    var body: some View {
        let cards = AddonCardOrder(core: core, profiles: profiles, revision: orderObserver.revision)
        let editable = cards.canMove && (account.isSignedIn || vortxSync.isSignedIn)
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Reorder add-ons").screenTitleStyle()
                ProfileAddonInheritanceControls(showsVisibility: false)
                Text(profiles.activeSharesMainAddons
                     ? "Move an add-on up or down to customize this profile's ranking. Main's order stays unchanged."
                     : "Move an add-on up or down to set its priority. Profiles following Main inherit this order.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .frame(maxWidth: 820, alignment: .leading)
                    .padding(.bottom, Theme.Space.sm)
                ForEach(cards.rows) { row in
                    reorderRow(row, cards: cards).disabled(!editable)
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onValueChange(of: editable ? cards.focusOrder : nil) { previous, current in
            if previous?.viewer != current?.viewer { focused = nil }
            if let next = AddonCardOrder.PendingFocus.take(&pendingFocus, after: current) {
                focused = next
            }
        }
        .onValueChange(of: focused) { _ in
            // Moving the remote away before publication cancels the follow-up.
            if pendingFocus?.displayed == cards.focusOrder { pendingFocus = nil }
        }
        .onDisappear { pendingFocus = nil }
    }

    private func reorderRow(_ row: AddonCardOrder.Row, cards: AddonCardOrder) -> some View {
        let addon = row.addon, index = row.index
        return HStack(spacing: Theme.Space.md) {
            Text("\(index + 1)")
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textTertiary)
                .frame(width: 44, alignment: .leading)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: addon.manifest.name.addonDisplayText)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(1)
                Text(verbatim: URL(string: addon.transportUrl)?.host ?? "")
                    .font(.system(size: 16, design: .monospaced))
                    .foregroundStyle(Theme.Palette.textTertiary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: Theme.Space.sm)
            Button { move(cards, index: index, by: -1) } label: { Image(systemName: "arrow.up") }
                .buttonStyle(ChipButtonStyle(selected: false))
                .fixedSize()
                .disabled(!AddonReorderMove.upEnabled(index: index, count: cards.rows.count))
                .focused($focused, equals: .up(row.focusID))
                .accessibilityLabel("Move \(addon.manifest.name.addonDisplayText) up")
            Button { move(cards, index: index, by: 1) } label: { Image(systemName: "arrow.down") }
                .buttonStyle(ChipButtonStyle(selected: false))
                .fixedSize()
                .disabled(!AddonReorderMove.downEnabled(index: index, count: cards.rows.count))
                .focused($focused, equals: .down(row.focusID))
                .accessibilityLabel("Move \(addon.manifest.name.addonDisplayText) down")
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private func move(_ cards: AddonCardOrder, index: Int, by delta: Int) {
        pendingFocus = cards.move(at: index, by: delta, core: core, profiles: profiles,
                                  revision: orderObserver.revision, signedIn: account.isSignedIn || vortxSync.isSignedIn)
    }
}
#endif

/// Configure a configurable add-on. On iPhone, iPad, and Mac it opens the add-on's web configuration
/// page in the browser; on Apple TV (which has no browser) it shows that page as a QR to finish on a
/// phone, or points to the web dashboard. After configuring, the add-on hands back a NEW manifest URL,
/// which the user pastes into Add an add-on to install their configured copy (the Stremio configure flow).
private struct ConfigureAddonView: View {
    let addon: CoreDescriptor
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            VStack(spacing: Theme.Space.xs) {
                Text("Configure").font(.title2).accessibilityAddTraits(.isHeader).fontWeight(.bold)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(verbatim: addon.manifest.name.addonDisplayText).font(.subheadline)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            if let url = addon.configureURL {
                #if os(tvOS)
                if let qr = Self.qrImage(url.absoluteString) {
                    Image(decorative: qr, scale: 1)
                        .interpolation(.none).resizable()
                        .frame(width: 300, height: 300)
                        .padding(Theme.Space.md)
                        .background(.white)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.card, style: .continuous))
                }
                Text("Scan with your phone to open this add-on's settings, then paste the configured add-on link back into Add an add-on. You can also configure it on the web dashboard at vortx.tv.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 640)
                #else
                Button { openURL(url) } label: {
                    Label("Open configuration page", systemImage: "safari")
                        .frame(maxWidth: .infinity).padding(.vertical, 4)
                }
                .buttonStyle(PrimaryActionStyle())
                Text("Configure the add-on in your browser, then copy the configured add-on link it gives you and paste it into Add an add-on to install your version.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center).frame(maxWidth: 460)
                #endif
            }
            Button("Done") { dismiss() }
                .buttonStyle(ChipButtonStyle(profileTinted: true))
                .tint(Theme.Palette.textPrimary)
                .foregroundStyle(Theme.Palette.textPrimary)
        }
        .padding(Theme.Space.xl)
        #if os(macOS)
        .frame(width: 460)
        .vortxDialogSurface()
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .vortxDialogSurface()
        #endif
    }

    #if os(tvOS)
    private static func qrImage(_ string: String) -> CGImage? {
        guard let data = string.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
        return CIContext().createCGImage(scaled, from: scaled.extent)
    }
    #endif
}

private struct InstalledServiceEditor: View {
    let name: String
    let selection: InstalledDebridAccess.Selection
    @State private var services: Set<DebridService>
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    init(name: String, selection: InstalledDebridAccess.Selection) {
        self.name = name
        self.selection = selection
        _services = State(initialValue: selection.services)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Playback services").font(.title2).accessibilityAddTraits(.isHeader).bold()
                Text(verbatim: name.addonDisplayText).font(.headline)
                Text("Choose which accounts VortX may use for this add-on on this device and profile. TorBox also applies to NZBs. Your saved Usenet servers and direct links stay available.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                ForEach(DebridService.allCases) { service in
                    Toggle(service.displayName, isOn: Binding(
                        get: { services.contains(service) },
                        set: { enabled in
                            if enabled { services.insert(service) } else { services.remove(service) }
                        }
                    ))
                }
                if failed {
                    Text("The settings changed or could not be saved. Close and reopen this add-on.")
                        .foregroundStyle(Theme.Palette.danger)
                }
                HStack {
                    Button("Cancel") { dismiss() }.buttonStyle(ChipButtonStyle(selected: false))
                    Button("Save") {
                        guard ProfileStore.shared.active?.isKids == false,
                              InstalledDebridAccess.shared.save(services, replacing: selection) else {
                            failed = true
                            return
                        }
                        dismiss()
                    }
                    .buttonStyle(ChipButtonStyle(selected: true))
                    .disabled(failed)
                }
            }
            .frame(maxWidth: 600, alignment: .leading)
            .padding(Theme.Space.lg)
        }
        #if os(macOS)
        .frame(width: 540, height: 460)
        #endif
    }
}

// Manifest links can contain a Live TV capability or a personal add-on key.
private extension CoreDescriptor {
    var addonPresentationID: String { Data(SHA256.hash(data: Data(transportUrl.utf8))).base64EncodedString() }
}

/// Which per-add-on sheet is open. One sheet binding avoids SwiftUI's
/// multiple-`.sheet` conflict.
private enum AddonSheet: Identifiable {
    case configure(CoreDescriptor)
    case editURL(CoreDescriptor, CoreBridge.NativeAddonEditTarget)
    case services(String, InstalledDebridAccess.Selection)
    var id: String {
        switch self {
        case .configure(let a): return "cfg-" + a.addonPresentationID
        case .editURL(let a, _): return "url-" + a.addonPresentationID
        case .services(_, let selection): return selection.id.uuidString
        }
    }
}

/// Change an installed add-on's manifest URL in place, e.g. after reconfiguring it (a configurable add-on
/// hands back a NEW URL with your options baked in). Installs the new URL FIRST, then removes the old, so
/// a failed install never leaves you with neither add-on.
private struct EditAddonURLView: View {
    let addon: CoreDescriptor
    let target: CoreBridge.NativeAddonEditTarget
    @Environment(\.dismiss) private var dismiss
    @State private var url: String
    @State private var working = false
    @State private var message: String?

    init(addon: CoreDescriptor, target: CoreBridge.NativeAddonEditTarget) {
        self.addon = addon
        self.target = target
        _url = State(initialValue: addon.transportUrl)
    }

    var body: some View {
        VStack(spacing: Theme.Space.lg) {
            VStack(spacing: Theme.Space.xs) {
                Text("Update add-on").font(.title2).accessibilityAddTraits(.isHeader).fontWeight(.bold)
                    .foregroundStyle(Theme.Palette.textPrimary)
                Text(verbatim: addon.manifest.name.addonDisplayText).font(.subheadline)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            Text("Keep the current URL to refresh this add-on's latest manifest, or paste a new URL after reconfiguring it. Your existing add-on stays until the update confirms.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                .multilineTextAlignment(.center).frame(maxWidth: 520)
            TextField("https://…/manifest.json", text: $url)
                .accessibilityLabel("Add-on manifest URL").privacySensitive()
                .font(.system(size: 16, design: .monospaced))
                .disableAutocorrection(true)
                .frame(maxWidth: 560)
            if let message {
                Text(message).font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                    .multilineTextAlignment(.center)
            }
            HStack(spacing: Theme.Space.md) {
                Button("Cancel") { dismiss() }
                    .buttonStyle(ChipButtonStyle(profileTinted: true))
                    .tint(Theme.Palette.textPrimary)
                    .foregroundStyle(Theme.Palette.textPrimary)
                let refreshing = canonicalAddonIdentity(url).map { $0 == canonicalAddonIdentity(addon.transportUrl) } ?? false
                Button(working ? "Updating…" : (refreshing ? "Refresh manifest" : "Update URL")) { update() }
                    .buttonStyle(PrimaryActionStyle())
                    .disabled(working || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(Theme.Space.xl)
        #if os(macOS)
        .frame(width: 520)
        .vortxDialogSurface()
        #else
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .vortxDialogSurface()
        #endif
    }

    private func update() {
        guard !working else { return }
        working = true
        message = nil
        let newURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { @MainActor in
            guard CoreBridge.shared.nativeAddonEditTargetIsCurrent(target) else {
                message = "Your add-ons changed. Reopen this add-on and try again."
                working = false
                return
            }
            if let error = await CoreBridge.shared.installAddon(urlString: newURL,
                                                                 replacingDescriptor: addon, presented: target) {
                message = error; working = false; return
            }
            working = false
            dismiss()
        }
    }
}
