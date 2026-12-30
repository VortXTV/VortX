import SwiftUI

#if os(iOS)
import UIKit
#endif

// MARK: - Cross-platform shims (file-local)
//
// ProfilesView now lives in SourcesShared, so it compiles into the iOS, macOS and tvOS targets.
// A few modifiers it uses are not available everywhere:
//   • `.focusSection()`:         tvOS / macOS 13+ / iOS 17+. The iOS target deploys to 16, so it
//                                 must be gated. On tvOS it shapes directional-focus traversal;
//                                 on iOS/macOS there is no remote focus engine, so it is a no-op.
//   • `.fullScreenCover(...)`:   iOS / tvOS only. macOS has no full-screen cover, so it falls back
//                                 to a sheet there.
// These helpers keep the tvOS behaviour byte-for-byte identical while letting the file build on
// iOS and macOS. `PlatformModifiers.swift` has equivalents but lives in SourcesiOS (not compiled
// into tvOS), so ProfilesView carries its own file-local copies.
private extension View {
    @ViewBuilder func profileFocusSection() -> some View {
        #if os(tvOS)
        self.focusSection()
        #else
        self
        #endif
    }

    @ViewBuilder func profileCover<Item: Identifiable, C: View>(
        item: Binding<Item?>, @ViewBuilder content: @escaping (Item) -> C) -> some View {
        #if os(macOS)
        self.sheet(item: item) { content($0).vortxDialogSurface() }
        #else
        self.fullScreenCover(item: item) { content($0).vortxDialogSurface() }
        #endif
    }

    @ViewBuilder func profileCover<C: View>(
        isPresented: Binding<Bool>, @ViewBuilder content: @escaping () -> C) -> some View {
        #if os(macOS)
        self.sheet(isPresented: isPresented) { content().vortxDialogSurface() }
        #else
        self.fullScreenCover(isPresented: isPresented) { content().vortxDialogSurface() }
        #endif
    }

    /// `.keyboardType(_:)` is UIKit-backed (iOS / tvOS only); macOS has no software keyboard, so
    /// this is a no-op there. Used for the 4-digit PIN fields.
    @ViewBuilder func numberPadKeyboard() -> some View {
        #if os(macOS)
        self
        #else
        self.keyboardType(.numberPad)
        #endif
    }
}

/// Offers recovery once per admitted account when the ordinary launch picker is not already owed.
struct ProfilePickerRecoveryOffer: ViewModifier {
    @ObservedObject var profiles: ProfileStore
    @ObservedObject private var sync = VortXSyncManager.shared
    @State private var offeredFor: CredentialScopeRegistry.Capture?
    let canPresent: Bool

    init(profiles: ProfileStore, canPresent: Bool) {
        self.profiles = profiles
        self.canPresent = canPresent
    }

    private var candidate: CredentialScopeRegistry.Capture? {
        guard canPresent, sync.isSignedIn,
              sync.accountReconnectRequired || sync.accountRestoreState == .failed else { return nil }
        return CredentialScopeRegistry.shared.capture()
    }

    func body(content: Content) -> some View {
        let original = candidate
        content.task(id: original) { @MainActor in
            guard let original, candidate == original, !Task.isCancelled,
                  CredentialScopeRegistry.shared.isCurrent(original), offeredFor != original else { return }
            // Preserve the existing manual picker admission, including the sole profile's PIN.
            if !profiles.needsPicker { profiles.requestPicker() }
            if profiles.needsPicker { offeredFor = original }
        }
    }
}

/// Full-screen "Who's watching?" profile picker, shown at cold launch when more than one profile
/// exists and from Settings as the switcher. Picking a profile applies its theme instantly; when
/// it binds a different Stremio account the engine session switches in place (never Logout, that
/// would kill the old profile's key server-side).
struct ProfilePickerView: View {
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    /// Actions capture the current admission when tapped. Picker artwork/layout has no
    /// engine-state dependency and must not subscribe to every engine publication.
    private let core: CoreBridge
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.scenePhase) private var scenePhase
    @ReducedMotion private var reduceMotion

    @State private var pinTarget: UserProfile?
    @State private var pinIsForEditing = false
    @State private var editorProfile: UserProfile?
    @State private var isEditing = false
    @State private var signInNeeded = false
    @State private var accountHelpNeeded = false
    @State private var accountHelpAllowsDiagnostics = false
    @State private var accountHelpDiagnosticCredential: CredentialScopeRegistry.Capture?
    @State private var accountHelpDiagnosticGrant: ProfilePickerToolsDiagnosticGrant?
    @State private var toolsRoute: ProfilePickerToolsRoute?
    /// Bound when the root constructs this picker, before delayed presentation or first appearance.
    @State private var pickerPresentation: ProfileStore.PickerPresentation
    /// Display state only; every effect separately requires the original request's Tools admission.
    @State private var manualPINPending: Bool
    @State private var manualPINInteraction = ProfilePickerPINInteractionAdmission()
    @StateObject private var profileAction = ProfileMutationPresentation()
    @StateObject private var accountAuthentication: AccountAuthenticationPresentation
    @StateObject private var artwork = ProfilePickerArtwork()
    @Environment(\.browseRendering) private var rendering
    @Environment(\.browseDecorations) private var decorations
    @Environment(\.displayScale) private var displayScale
    @AppStorage(VisualEffects.backdropKey) private var backdropChoice = VisualEffects.auto
    @AppStorage(VisualEffects.artworkKey) private var artworkChoice = VisualEffects.auto
    @ObservedObject private var nativeSync = VortXSyncManager.shared
    @State private var deferredSelection = NativeProfileActionPreparation.DeferredSelection<CredentialScopeRegistry.Capture>()
    @State private var pinCredential: CredentialScopeRegistry.Capture?
    @State private var signInCredential: CredentialScopeRegistry.Capture?
    @State private var signInProfileID: UUID?
    #if os(tvOS)
    @FocusState private var diagnosticFocused: Bool
    #endif

    private var profilesArePreparing: Bool {
        !nativeSync.accountReconnectRequired && (nativeSync.nativeCheckpointStatus == "restoring" || nativeSync.accountRestoreState == .restoring)
    }

    /// A failed or incomplete restore cannot prove that the full roster has no PIN-protected profile.
    private var exportAllowedBeforeProfile: Bool {
        nativeSync.isSignedIn && nativeSync.accountRestoreState == .ready &&
            !nativeSync.accountReconnectRequired && profileAction.errorMessage == nil &&
            !store.profiles.isEmpty && !store.profiles.contains { $0.pin != nil }
    }

    init(core: CoreBridge = .shared, authentication: AccountAuthenticationPresentation? = nil,
         pickerPresentation: ProfileStore.PickerPresentation) {
        self.core = core
        _pickerPresentation = State(initialValue: pickerPresentation)
        _manualPINPending = State(initialValue: pickerPresentation.pinChallenge != nil)
        _accountAuthentication = StateObject(wrappedValue: authentication ?? AccountAuthenticationPresentation())
    }

    private var visibleProfileError: String? {
        if nativeSync.accountReconnectRequired {
            return "This device needs to reconnect to your VortX account. Open Account settings and sign in again. Your saved profiles have not been removed."
        }
        if profilesArePreparing { return nil }
        if let error = profileAction.errorMessage { return error }
        if nativeSync.isSignedIn, nativeSync.accountRestoreState == .failed {
            return "Couldn't load your profiles. Open Account settings to retry. Your saved data has been kept."
        }
        return nil
    }

    private var profileActionStatus: String {
        if profilesArePreparing { return "Preparing your profiles—please wait…" }
        return "Opening profile…"
    }

    var body: some View {
        ZStack {
            GeometryReader { geometry in
                let layout = ProfilePickerLayout(width: geometry.size.width,
                                                 largeText: dynamicTypeSize.isAccessibilitySize || theme.textScale > 1.20,
                                                 isPhone: profilePickerIsPhone,
                                                 isTV: profilePickerIsTV)
                ZStack {
                    backgroundArtwork(size: geometry.size)
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(spacing: 24) {
                            if layout.isPhone {
                                // Preserve the established phone composition. Only the larger picker
                                // surfaces move to true vertical centering below.
                                Spacer(minLength: max(40, geometry.size.height * 0.34))
                            }
                            if backdropStyle != .off {
                                ProfilePickerTitle(movie: artwork.frame?.movie, layout: layout,
                                                   visible: artworkIsVisible && !rendering.lightweight)
                                    .padding(.bottom, 12)
                                    .accessibilityHidden(true)
                            }
                            Text(isEditing ? String(localized: "Edit profiles") : String(localized: "Who's watching?"))
                                .modifier(ProfilePickerText(size: layout.headingTextSize, style: .title2, design: .rounded))
                                .foregroundStyle(.white)
                                .multilineTextAlignment(.center)
                                .accessibilityAddTraits(.isHeader)
                            if !nativeSync.isSignedIn {
                                Text("Sign in to your VortX account to load your profiles.")
                                    .font(.callout).foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                            }
                            if profileAction.isRunning {
                                ProgressView(profileActionStatus).tint(Theme.Palette.accent).foregroundStyle(.white)
                            }
                            if !profileAction.isRunning, nativeSync.isSignedIn {
                                if profilesArePreparing {
                                    ProgressView("Preparing your profiles—please wait…").tint(Theme.Palette.accent).foregroundStyle(.white)
                                    Text(deferredSelection.profileID != nil
                                         ? "Your saved data is safe. Your selected profile will open when preparation finishes."
                                         : "Your saved data is safe. You can choose a profile while preparation finishes.")
                                        .font(.callout).foregroundStyle(.white)
                                        .multilineTextAlignment(.center)
                                }
                            }
                            if let error = visibleProfileError {
                                Text(error).font(.callout).foregroundStyle(.white)
                                    .multilineTextAlignment(.center)
                                    .padding(12)
                                    .background(.red.opacity(0.22), in: RoundedRectangle(cornerRadius: 16))
                                    .accessibilityIdentifier("profile-picker-error")
                                Button("Account settings") { openAccountHelp() }
                                    .buttonStyle(ChipButtonStyle(profileTinted: true))
                                    .tint(.white)
                            }
                            profileGrid(layout: layout)
                                .disabled(!nativeSync.isSignedIn || nativeSync.accountReconnectRequired)
                        }
                        .padding(.horizontal, layout.horizontalInset)
                        .padding(.bottom, layout.isPhone ? 32 : 0)
                        .frame(maxWidth: layout.contentMaxWidth)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: geometry.size.height,
                               alignment: layout.isPhone ? .bottom : .center)
                    }
                    .disabled(manualPINPending || pinTarget != nil || profileAction.isRunning)
                    .accessibilityHidden(manualPINPending || pinTarget != nil)
                    // Outside the disabled picker: a stuck profile/restore must not block its own log.
                    .safeAreaInset(edge: .bottom) {
                        VStack(spacing: Theme.Space.md) {
                            ProfilePickerAccountControls(
                                onSignIn: {
                                    openAccountHelp()
                                },
                                beforeConfirmedSignOut: {
                                    deferredSelection.cancel()
                                    profileAction.cancel(preservingFailure: true)
                                    pinTarget = nil; pinCredential = nil; pinIsForEditing = false
                                    signInCredential = nil; signInProfileID = nil
                                    signInNeeded = false; accountHelpNeeded = false
                                },
                                admission: { pickerAdmissionPermits })
                            if manualPickerDismissal != nil {
                                Button("Back") { closeManualPicker() }
                                    .buttonStyle(ChipButtonStyle())
                                    .disabled(profileAction.isRunning || accountAuthentication.blocksDismissal)
                                    .accessibilityIdentifier("manual-profile-picker-back")
                            }
                            toolsButton
                        }
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                        // Outside the disabled grid, including when profile opening fails.
                        .frame(maxWidth: .infinity)
                        .profileFocusSection()
                        .disabled(manualPINPending || pinTarget != nil)
                        .accessibilityHidden(manualPINPending || pinTarget != nil)
                    }
                }
            }

            if manualPINPending, let target = pickerPresentation.pinChallenge {
                PinGateOverlay(profile: target,
                               onUnlock: { finishManualPIN(target) },
                               onCancel: { closeManualPicker() })
            } else if let target = pinTarget {
                PinGateOverlay(profile: target,
                               onUnlock: {
                                   finishPIN(target)
                               },
                               onCancel: {
                                   pinTarget = nil; pinIsForEditing = false
                                   pinCredential = nil
                               })
            }
        }
        .profileCover(item: $editorProfile) { ProfileEditorView(original: $0) }
        .profileCover(isPresented: $signInNeeded) {
            #if os(tvOS)
            LoginView(account: account)
            #else
            iOSSignInView()
            #endif
        }
        .profileCover(isPresented: $accountHelpNeeded) {
            ProfileAccountRecoveryView(allowsDiagnosticExport: accountHelpAllowsDiagnostics,
                                       diagnosticCredential: accountHelpDiagnosticCredential,
                                       diagnosticGrant: accountHelpDiagnosticGrant,
                                       authentication: accountAuthentication)
                .environmentObject(VortXSyncManager.shared)
        }
        .disabled(!pickerPresentation.permitsPresentation())
        .profileCover(item: $toolsRoute) { route in
            ProfilePickerToolsView(route: route,
                services: .live(restore: .live, accountGrant: route.accountFiles)) { closeTools(route.id) }
        }
        .onAppear { manualPINInteraction.appear(isActive: scenePhase == .active) }
        .interactiveDismissDisabled(profileAction.isRunning || accountAuthentication.blocksDismissal)
        .onDisappear {
            manualPINInteraction.disappear()
            // A full-screen Tools child must retain only the failed-profile diagnostic exception.
            profileAction.cancel(preservingFailure: toolsRoute != nil || accountHelpNeeded)
            deferredSelection.cancel()
            // A full-screen child can hide its presenter without removing its identity.
            if !signInNeeded { signInCredential = nil; signInProfileID = nil }
        }
        .onValueChange(of: nativeSync.accountRestoreState) { state in
            if state == .failed { deferredSelection.cancel(); focusDiagnosticRecovery() }
            if state == .ready, !profileAction.isRunning { profileAction.cancel(preservingFailure: toolsRoute != nil || accountHelpNeeded) }
            resumeDeferredSelection()
        }
        .onValueChange(of: nativeSync.nativeCheckpointStatus) { _ in resumeDeferredSelection() }
        .onValueChange(of: nativeSync.accountReconnectRequired) { required in
            if required {
                deferredSelection.cancel(); profileAction.cancel()
                pinTarget = nil; pinCredential = nil; pinIsForEditing = false
                focusDiagnosticRecovery()
            }
        }
        .onValueChange(of: profileAction.errorMessage) { error in
            if error != nil { focusDiagnosticRecovery() }
            resumeDeferredSelection()
        }
        .onValueChange(of: accountHelpNeeded) { presented in
            if !presented {
                accountHelpAllowsDiagnostics = false
                accountHelpDiagnosticCredential = nil
                accountHelpDiagnosticGrant = nil
                if toolsRoute == nil { profileAction.cancel() }
            }
        }
        .onValueChange(of: signInNeeded) { presented in if !presented { finishPendingSignIn() } }
        .onValueChange(of: scenePhase) { phase in
            manualPINInteraction.sceneDidChange(isActive: phase == .active)
            if phase == .active { resumeDeferredSelection() }
        }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in
            profileAction.cancel()
            deferredSelection.cancel()
            accountHelpAllowsDiagnostics = false
            accountHelpDiagnosticCredential = nil
            accountHelpDiagnosticGrant = nil
            if let route = toolsRoute { closeTools(route.id) }
            ProfilePickerToolsController.shared.credentialDidChange()
            accountAuthentication.credentialDidChange()
            pinTarget = nil; pinCredential = nil; pinIsForEditing = false
            signInCredential = nil; signInProfileID = nil
        }
    }

    private var pickerAdmissionPermits: Bool { pickerPresentation.permitsTools() }
    private var manualPickerDismissal: (@MainActor @Sendable () -> Void)? { pickerPresentation.dismiss }

    private func finishManualPIN(_ target: UserProfile) {
        guard manualPINPending, manualPINInteraction.permitsVerification, pinTarget == nil,
              !profileAction.isRunning, !accountAuthentication.blocksDismissal,
              let challenge = pickerPresentation.pinChallenge, target.id == challenge.id,
              target.hasPin, target.pin == challenge.pin, pickerPresentation.permitsPresentation(),
              pickerPresentation.unlockPIN?() == true else { return }
        // Only updates the displayed phase. This flag never authorizes Tools or account effects.
        manualPINPending = false
    }

    private func closeManualPicker() {
        guard pinTarget == nil, !profileAction.isRunning, !accountAuthentication.blocksDismissal else { return }
        manualPickerDismissal?()
    }

    @ViewBuilder private var toolsButton: some View {
        Button { openTools() } label: { Label("Tools", systemImage: "wrench.and.screwdriver") }
            .buttonStyle(ChipButtonStyle())
            .disabled(!pickerAdmissionPermits)
            .accessibilityIdentifier("profile-picker-tools")
            .accessibilityHint("Download, repair or restore a backup, or export diagnostic logs.")
            #if os(tvOS)
            .focused($diagnosticFocused)
            .onAppear { focusDiagnosticRecovery() }
            #endif
    }

    private func diagnosticGrant() -> ProfilePickerToolsDiagnosticGrant {
        let manualAdmission = pickerPresentation.permitsTools
        let permitted = pinTarget == nil && manualAdmission()
        let recoveryOnly = !exportAllowedBeforeProfile
        let credential = CredentialScopeRegistry.shared.capture()
        return .init(allowed: permitted, credential: credential, recoveryOnly: recoveryOnly, admission: { [self] in
            manualAdmission() && self.pinTarget == nil && (recoveryOnly || self.exportAllowedBeforeProfile)
        })
    }

    private func openTools() {
        let manualAdmission = pickerPresentation.permitsTools
        guard pinTarget == nil, manualAdmission() else { return }
        if let previous = toolsRoute { closeTools(previous.id) }
        let routeID = UUID()
        // A copy of this picker captured before presentation can still see a nil route
        // during SwiftUI updates. The presented cover owns this one-way admission instead.
        let routeAdmission = ProfilePickerToolsRouteAdmission(isForeground: scenePhase == .active)
        let grant = diagnosticGrant().limiting { routeAdmission.isPresented }
        let credential = CredentialScopeRegistry.shared.capture()
        let originalOwner: ProfilePickerToolsController.Owner?
        if nativeSync.isSignedIn, let account = nativeSync.account,
           let canonical = CredentialScope(canonicalRemoteAccountID: account.id), credential.scope == canonical {
            originalOwner = .init(credential: credential, accountID: account.id)
        } else { originalOwner = nil }
        let fileGrant = ProfilePickerToolsAccountGrant(owner: originalOwner, admission: { [self] in
            // No diagnostic failure exception grants account files. PIN and foreground remain live.
            manualAdmission() && self.pinTarget == nil && routeAdmission.permits
        })
        deferredSelection.cancel()
        profileAction.cancel(preservingFailure: true)
        toolsRoute = .init(id: routeID, diagnostics: grant,
            focusDiagnostics: nativeSync.accountReconnectRequired || profileAction.errorMessage != nil || nativeSync.accountRestoreState == .failed,
            accountFiles: fileGrant, admission: routeAdmission)
    }

    private func closeTools(_ id: UUID) {
        guard toolsRoute?.id == id else { return }
        toolsRoute?.admission?.retire()
        ProfilePickerToolsController.shared.dismiss(id)
        toolsRoute = nil
        profileAction.cancel()
    }

    private func openAccountHelp() {
        guard pickerAdmissionPermits, pinTarget == nil else { return }
        deferredSelection.cancel()
        // Opening the account form must not grant device-wide log access that the
        // picker refused. Freeze this route's grant before auth changes its roster.
        accountHelpAllowsDiagnostics = pinTarget == nil
        accountHelpDiagnosticCredential = CredentialScopeRegistry.shared.capture()
        accountHelpDiagnosticGrant = diagnosticGrant().limiting { [self] in self.accountHelpNeeded }
        accountHelpNeeded = true
    }

    private func focusDiagnosticRecovery() {
        #if os(tvOS)
        guard pickerAdmissionPermits, pinTarget == nil,
              nativeSync.accountReconnectRequired || profileAction.errorMessage != nil || nativeSync.accountRestoreState == .failed else { return }
        diagnosticFocused = true
        #endif
    }

    private var artworkIsVisible: Bool {
        scenePhase == .active && !manualPINPending && pinTarget == nil && editorProfile == nil &&
        !signInNeeded && !accountHelpNeeded && toolsRoute == nil && !profileAction.isRunning
    }

    private var backdropStyle: VisualEffects.Backdrop {
        VisualEffects.backdrop(stored: backdropChoice, reduced: VisualEffects.reducedForAuto)
    }

    private var profilePickerIsPhone: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    private var profilePickerIsTV: Bool {
        #if os(tvOS)
        return true
        #else
        return false
        #endif
    }

    private func backgroundArtwork(size: CGSize) -> some View {
        let enabled = backdropStyle != .off
        let visible = enabled && artworkIsVisible
        let still = reduceMotion || backdropStyle != .animated || rendering.lightweight || !decorations
        #if os(tvOS)
        // The safe-area layout can be narrower than the actual 4K output.
        let bounds = UIScreen.main.nativeBounds
        let pixels = Int(max(bounds.width, bounds.height))
        #else
        let pixels = Int((max(size.width, size.height) * displayScale).rounded())
        #endif
        let hdOnly = VisualEffects.hdArtworkOnly(stored: artworkChoice, reduced: VisualEffects.reducedForAuto)
        let maxPixel = rendering.heroPixels(ProfilePickerArtwork.pixelBudget(display: pixels, hdOnly: hdOnly))
        return ZStack {
            Theme.Palette.surface1
            if enabled, let frame = artwork.frame {
                ProfilePickerBackdrop(frame: frame)
                    .id(frame.movie.id)
                    .transition(.opacity)
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.2), location: 0),
                                   .init(color: .black.opacity(0.48), location: 0.32),
                                   .init(color: .black.opacity(0.62), location: 0.6),
                                   .init(color: .black.opacity(0.88), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .animation(still ? nil : .easeInOut(duration: 0.8), value: artwork.frame?.movie.id)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        // Neither request gates the profile controls. A warm seed can paint while both pages refresh.
        .task(id: visible) {
            if visible { await artwork.refresh() }
        }
        .task(id: "\(visible)-\(still)-\(maxPixel)-\(artwork.generation)") {
            if visible { await artwork.display(maxPixel: maxPixel, still: still) }
        }
    }

    private func profileGrid(layout: ProfilePickerLayout) -> some View {
        Group {
            if layout.isPhone {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: layout.spacing), count: layout.columns),
                          alignment: .center, spacing: 24) {
                    ForEach(0..<(store.profiles.count + 2), id: \.self) { index in
                        profileTile(at: index, side: layout.avatarSide, nameTextSize: layout.nameTextSize)
                    }
                }
            } else {
                VStack(spacing: 24) {
                    ForEach(layout.rows(itemCount: store.profiles.count + 2), id: \.lowerBound) { row in
                        HStack(alignment: .top, spacing: layout.spacing) {
                            ForEach(Array(row), id: \.self) { index in
                                profileTile(at: index, side: layout.avatarSide, nameTextSize: layout.nameTextSize)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .center)
                    }
                }
            }
        }
        .padding(8)
        .profileFocusSection()
    }

    @ViewBuilder private func profileTile(at index: Int, side: CGFloat, nameTextSize: CGFloat) -> some View {
        if index < store.profiles.count {
            let profile = store.profiles[index]
            ProfileAvatarTile(profile: profile, isCurrent: profile.id == store.activeID,
                              isEditing: isEditing, side: side, nameTextSize: nameTextSize) { pick(profile) }
        } else if index == store.profiles.count {
            ProfilePickerActionTile(title: "Add", symbol: "plus", side: side, nameTextSize: nameTextSize) {
                guard pickerAdmissionPermits else { return }
                deferredSelection.cancel()
                editorProfile = ProfilePreferenceCopy.newDraft()
            }
        } else {
            ProfilePickerActionTile(title: isEditing ? "Done" : "Edit",
                                    symbol: isEditing ? "checkmark" : "pencil", side: side, nameTextSize: nameTextSize) {
                guard pickerAdmissionPermits else { return }
                deferredSelection.cancel()
                isEditing.toggle()
            }
        }
    }

    private func pick(_ profile: UserProfile) {
        guard pickerAdmissionPermits else { return }
        guard !nativeSync.accountReconnectRequired else {
            deferredSelection.cancel(); profileAction.cancel(); return
        }
        let capture = CredentialScopeRegistry.shared.capture()
        if !isEditing, profilesArePreparing || !core.hasCertifiedNativeSession(capture: capture, profileID: store.activeID) {
            profileAction.cancel()
            deferredSelection.request(profile.id, owner: capture, preparing: true,
                                      accountRestorePreparing: nativeSync.accountRestoreState == .restoring)
            if !profilesArePreparing {
                // Only preparation runs here. A failed selection/checkpoint write is never
                // enqueued for an automatic mutation retry.
                profileAction.start(operation: { await nativeSync.prepareNativeProfileSelection(credentialCapture: capture) },
                    failureMessage: { core.nativeProfileRecoveryMessage }, onSuccess: { resumeDeferredSelection() })
            }
            return
        }
        deferredSelection.cancel()
        // The editor already gates an inactive profile's switch. Do not ask for its PIN twice.
        if isEditing, profile.id != store.activeID { editorProfile = profile; return }
        pinIsForEditing = isEditing
        if profile.hasPin {
            pinCredential = CredentialScopeRegistry.shared.capture()
            pinTarget = profile
        }
        else if isEditing { editorProfile = profile }
        else { commit(profile) }
    }

    private func resumeDeferredSelection() {
        guard !nativeSync.accountReconnectRequired else { deferredSelection.cancel(); return }
        deferredSelection.observePreparation(profilesArePreparing,
                                             accountRestorePreparing: nativeSync.accountRestoreState == .restoring)
        // Observer delivery order is not an authority. A failed restore must cancel its
        // waiting intent even if a checkpoint, scene or error callback arrives first.
        if deferredSelection.waitedForAccountRestore, nativeSync.accountRestoreState == .failed {
            deferredSelection.cancel()
            return
        }
        guard scenePhase == .active, !profileAction.isRunning, !isEditing, pinTarget == nil,
              editorProfile == nil, !signInNeeded, !accountHelpNeeded else { return }
        let capture = CredentialScopeRegistry.shared.capture()
        guard let id = deferredSelection.take(owner: capture, preparing: profilesArePreparing,
            ready: core.hasCertifiedNativeSession(capture: capture, profileID: store.activeID),
            profileExists: { id in store.profiles.contains { $0.id == id } }),
              let profile = store.profiles.first(where: { $0.id == id }) else { return }
        // Resolve the freshly authenticated roster and its current PIN, not the cached tile.
        pick(profile)
    }

    private func finishPendingSignIn() {
        defer { signInCredential = nil; signInProfileID = nil }
        guard let capture = signInCredential, let profileID = signInProfileID,
              CredentialScopeRegistry.shared.isCurrent(capture), store.activeID == profileID,
              core.hasCertifiedNativeSession(capture: capture, profileID: profileID),
              core.nativeAccountMode(profileID: profileID) == "own",
              account.isSignedIn, account.signInError == nil else { return }
        store.pickedThisLaunch = true
    }

    private func finishPIN(_ target: UserProfile) {
        guard !nativeSync.accountReconnectRequired else {
            pinTarget = nil; pinCredential = nil; pinIsForEditing = false
            deferredSelection.cancel(); return
        }
        guard let capture = pinCredential, CredentialScopeRegistry.shared.isCurrent(capture),
              let current = store.profiles.first(where: { $0.id == target.id }) else {
            pinTarget = nil; pinCredential = nil; pinIsForEditing = false
            return
        }
        pinTarget = nil; pinCredential = nil
        guard !profilesArePreparing, core.hasCertifiedNativeSession(capture: capture, profileID: store.activeID) else {
            pick(current) // Re-prepare, then require a PIN against the newly loaded roster.
            return
        }
        guard current.pin == target.pin else { pick(current); return }
        if pinIsForEditing { editorProfile = current }
        else { commit(current) }
    }

    private func commit(_ profile: UserProfile) {
        pinTarget = nil
        guard !nativeSync.accountReconnectRequired else {
            deferredSelection.cancel(); profileAction.cancel(); return
        }
        let admission = core.captureNativeProfileActionAdmission()
        // Keep the parent picker alive until the selected profile is usable. In particular,
        // pending-own setup is a child presentation and must not lose its presenting view.
        profileAction.start(operation: {
            // A PIN has already been checked here. Confirming this exact, settled viewer
            // must not retire the session, clear Home and checkpoint a no-op switch.
            if !profilesArePreparing, !nativeSync.accountReconnectRequired,
               nativeSync.nativePreferenceIntentStatus == "idle",
               store.canConfirmActiveProfile(profile, target: admission.target),
               core.hasCertifiedNativeSession(capture: admission.credential, profileID: profile.id) {
                switch core.nativeAccountMode(profileID: profile.id) {
                case "own", "shared", "local_only": return true
                default: break
                }
            }
            return await store.selectNative(profile, admission: admission, finishPicker: false)
        },
                            failureMessage: { store.nativeProfileError ?? "Couldn't open this profile. Tap it to try again." },
                            onSuccess: {
                                guard CredentialScopeRegistry.shared.isCurrent(admission.credential),
                                      store.activeID == profile.id,
                                      core.hasCertifiedNativeSession(capture: admission.credential, profileID: profile.id) else { return }
                                deferredSelection.cancel()
                                account.reloadForActiveProfile()
                                if core.nativeAccountMode(profileID: profile.id) == "pending_own" {
                                    signInCredential = admission.credential; signInProfileID = profile.id
                                    signInNeeded = true
                                } else { store.pickedThisLaunch = true }
                            })
    }
}

/// A bounded public Cinemeta title. Both image addresses are derived from a validated public ID.
/// No add-on URL, account, viewing history or profile is needed before unlock.
private struct ProfilePickerMovie: Identifiable, Hashable, Codable, Sendable {
    let id: String
    let name: String

    var background: String { "https://images.metahub.space/background/big/\(id)/img" }
    var logo: String { "https://images.metahub.space/logo/medium/\(id)/img" }
}

private func pickerImage(_ image: VXPosterImage) -> Image {
    #if canImport(UIKit)
    Image(uiImage: image)
    #else
    Image(nsImage: image)
    #endif
}

/// Reserve the same space for text and logo so a late response cannot move a focused avatar.
private struct ProfilePickerTitle: View {
    let movie: ProfilePickerMovie?
    let layout: ProfilePickerLayout
    let visible: Bool
    @State private var logo: (id: String, image: VXPosterImage)?

    var body: some View {
        Color.clear
            .frame(height: layout.isTV ? 92 : (layout.isPhone ? 52 : 72))
            .overlay {
                if let movie {
                    if let logo, logo.id == movie.id {
                        pickerImage(logo.image).resizable().scaledToFit()
                            .frame(maxWidth: layout.isTV ? 440 : 300)
                    } else {
                        Text(movie.name)
                            .modifier(ProfilePickerText(size: layout.movieTextSize, style: .title, design: .serif))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.7)
                            .foregroundStyle(.white)
                    }
                }
            }
            .shadow(color: .black.opacity(0.85), radius: 8, y: 3)
            .task(id: visible ? movie?.id : nil) {
                guard visible, let movie,
                      let image = await PosterImageLoader.load(movie.logo, maxPixel: 960),
                      !Task.isCancelled, image.size.width >= 64, image.size.height >= 16,
                      image.size.width > image.size.height else { return }
                logo = (movie.id, image)
            }
    }
}

private struct ProfilePickerBackdrop: View {
    let frame: ProfilePickerArtwork.Frame

    var body: some View {
        Color.clear
            .overlay { pickerImage(frame.image).resizable().scaledToFill() }
            .clipped()
    }
}

/// Each presentation starts at the next public title. The sole persistent state is a purgeable,
/// bounded list of Family catalogue IDs and names, with its original fetch date.
@MainActor
private final class ProfilePickerArtwork: ObservableObject {
    struct Frame {
        let movie: ProfilePickerMovie
        let image: VXPosterImage
        let maxPixel: Int
    }

    private struct PublicSeed: Codable {
        let version: Int
        let savedAt: Date
        let movies: [ProfilePickerMovie]
        var provisional: Bool?
    }

    private static let candidateLimit = 12
    private static let publicSeedByteLimit = 32_768
    private static let publicSeedLifetime: TimeInterval = 30 * 24 * 60 * 60
    private static let seedWriter = DispatchQueue(label: "vortx.picker.public-seed", qos: .utility)
    private static var publicSeedURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("vortx-profile-picker-public-v1.json")
    }

    @Published private(set) var frame: Frame?
    @Published private(set) var generation = UUID()
    private var seed: PublicSeed?
    private var candidates: [ProfilePickerMovie] { seed?.movies ?? [] }

    init() {
        seed = Self.readPublicSeed()
    }

    static func pixelBudget(display: Int, hdOnly: Bool) -> Int {
        #if os(tvOS)
        let requested = HeroArtworkQualityPolicy.maxPixel(for: .tvOS, displayLongEdge: display)
        #elseif os(macOS)
        let requested = HeroArtworkQualityPolicy.maxPixel(for: .macOS, displayLongEdge: display)
        #else
        // Aspect-fill on a portrait phone crops a narrow strip out of the landscape original.
        let requested = display > HeroArtworkQualityPolicy.mobileLongEdge
            ? HeroArtworkQualityPolicy.fullHDLongEdge : HeroArtworkQualityPolicy.mobileLongEdge
        #endif
        return hdOnly ? min(requested, HeroArtworkQualityPolicy.fullHDLongEdge) : requested
    }

    /// Start the next load immediately after the fade. Only one replacement is held, and a miss
    /// leaves the current image and title together until another full-width frame is ready.
    func display(maxPixel: Int, still: Bool) async {
        guard !Task.isCancelled, !candidates.isEmpty else { return }
        let token = generation
        var pool = candidates
        if let frame, frame.maxPixel == maxPixel, still || pool.contains(frame.movie) {
            pool = Self.following(frame.movie.id, in: pool)
        } else {
            guard let first = await nextFrame(in: &pool, maxPixel: maxPixel),
                  !Task.isCancelled, token == generation else { return }
            frame = first
            writePublicSeed()
        }
        guard !still else { return }
        let openingID = frame?.movie.id
        defer {
            // Save the final position on dismissal without writing to disk every five seconds.
            if token == generation, frame?.movie.id != openingID { writePublicSeed() }
        }
        while !Task.isCancelled, pool.count > 1 {
            let tick = ContinuousClock.now.advanced(by: .seconds(5))
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
            guard let next = await nextFrame(in: &pool, maxPixel: maxPixel),
                  next.movie.id != frame?.movie.id else { return }
            do { try await Task.sleep(until: tick, clock: .continuous) } catch { return }
            guard !Task.isCancelled, token == generation else { return }
            frame = next
        }
    }

    private func nextFrame(in pool: inout [ProfilePickerMovie], maxPixel: Int) async -> Frame? {
        while !pool.isEmpty, !Task.isCancelled {
            let movie = pool.removeFirst()
            // Do not favour titles in the shared cache over the public rotation order.
            guard let image = await PosterImageLoader.load(movie.background, maxPixel: CGFloat(maxPixel)),
                  !Task.isCancelled, image.size.width >= 1280, image.size.height > 0,
                  (1.6...1.9).contains(image.size.width / image.size.height) else { continue }
            pool.append(movie)
            return Frame(movie: movie, image: image, maxPixel: maxPixel)
        }
        return nil
    }

    private static func following(_ id: String, in pool: [ProfilePickerMovie]) -> [ProfilePickerMovie] {
        guard let index = pool.firstIndex(where: { $0.id == id }) else { return pool }
        return Array(pool.suffix(from: index + 1)) + pool.prefix(through: index)
    }

    private static func publicMovieID(_ id: String) -> Bool {
        guard id.hasPrefix("tt") else { return false }
        let digits = id.dropFirst(2)
        return (5...12).contains(digits.count) && digits.utf8.allSatisfy { (48...57).contains($0) }
    }

    private static func readPublicSeed() -> PublicSeed? {
        guard let url = publicSeedURL,
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= publicSeedByteLimit,
              let data = try? Data(contentsOf: url), data.count <= publicSeedByteLimit,
              let seed = try? JSONDecoder().decode(PublicSeed.self, from: data),
              seed.version == 1 || seed.version == 2,
              seed.movies.count <= candidateLimit else { return nil }
        let age = Date().timeIntervalSince(seed.savedAt)
        guard age >= -60, age <= publicSeedLifetime else { return nil }
        var seen = Set<String>()
        var movies = seed.movies.compactMap { entry -> ProfilePickerMovie? in
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard publicMovieID(entry.id), !name.isEmpty, name.utf8.count <= 800,
                  seen.insert(entry.id).inserted else { return nil }
            return ProfilePickerMovie(id: entry.id, name: name)
        }
        guard let first = movies.first else { return nil }
        // Version 1 pinned the last displayed movie to the front and stored a poster. Discard both
        // the pin and the URL, and refresh these legacy entries even if the file was written today.
        if seed.version == 1 { movies = following(first.id, in: movies) }
        return PublicSeed(version: 2, savedAt: seed.savedAt, movies: movies,
                          provisional: seed.version == 1 ? true : seed.provisional)
    }

    private func writePublicSeed() {
        guard let url = Self.publicSeedURL, let seed, !seed.movies.isEmpty else { return }
        let order = frame.map { Self.following($0.movie.id, in: seed.movies) } ?? seed.movies
        let next = PublicSeed(version: seed.version, savedAt: seed.savedAt,
                              movies: Array(order.prefix(Self.candidateLimit)), provisional: seed.provisional)
        guard let data = try? JSONEncoder().encode(next), data.count <= Self.publicSeedByteLimit else { return }
        Self.seedWriter.async {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }

    /// MetaPreview omits release dates and genres. Read those fields from the same public response
    /// without requesting a detail page for every title or consulting any profile's metadata cache.
    private struct FamilyPage: Decodable, Sendable {
        let metas: [Entry]
        struct Entry: Decodable, Sendable {
            let preview: MetaPreview?
            let genres: [String]?
            let year: Int?

            private enum CodingKeys: CodingKey { case genres, releaseInfo, year, released }

            init(from decoder: Decoder) throws {
                preview = try? MetaPreview(from: decoder)
                let fields = try decoder.container(keyedBy: CodingKeys.self)
                if fields.contains(.genres) {
                    genres = (try? fields.decode([String].self, forKey: .genres)) ?? []
                } else {
                    genres = nil
                }
                let text = (try? fields.decode(String.self, forKey: .releaseInfo))
                    ?? (try? fields.decode(String.self, forKey: .year))
                    ?? (try? fields.decode(String.self, forKey: .released))
                year = (try? fields.decode(Int.self, forKey: .year)) ?? text.flatMap { Int($0.prefix(4)) }
            }
        }
    }

    private nonisolated static let catalogSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 4
        configuration.timeoutIntervalForResource = 6
        return URLSession(configuration: configuration)
    }()

    private nonisolated static func familyPage(type: String) async -> FamilyPage? {
        guard let url = URL(string: "\(AddonClient.cinemeta)/catalog/\(type)/top/genre=Family.json") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Mozilla/5.0 (Apple TV; CPU OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/604.1",
                         forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await catalogSession.data(for: request),
              !Task.isCancelled, (response as? HTTPURLResponse)?.statusCode == 200,
              data.count <= 2 * 1024 * 1024 else { return nil }
        return try? JSONDecoder().decode(FamilyPage.self, from: data)
    }

    private static func ranked(_ page: FamilyPage, type: String, year: Int, day: Int) -> [ProfilePickerMovie] {
        var seen = Set<String>()
        var recent = [ProfilePickerMovie]()
        var trending = [ProfilePickerMovie]()
        for entry in page.metas {
            guard let title = entry.preview, title.type.lowercased() == type,
                  title.adult?.isAdult != true, publicMovieID(title.id),
                  entry.genres?.contains(where: { $0.lowercased() == "family" }) != false,
                  (entry.year ?? year) <= year else { continue }
            let name = title.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, name.utf8.count <= 800, seen.insert(title.id).inserted else { continue }
            let movie = ProfilePickerMovie(id: title.id, name: name)
            if let released = entry.year, released >= year - 2 { recent.append(movie) }
            else { trending.append(movie) }
        }
        // Rotate inside the recent ranks first. Fall back to the public Family chart when the
        // catalogue omits release years or has too few recent titles to fill this side of the mix.
        func rotated(_ titles: [ProfilePickerMovie]) -> [ProfilePickerMovie] {
            let pool = titles.prefix(candidateLimit * 2)
            guard !pool.isEmpty else { return [] }
            let offset = day % pool.count
            return Array(pool.dropFirst(offset)) + pool.prefix(offset)
        }
        let fallback = recent.count < candidateLimit / 2 ? rotated(trending) : []
        return Array((rotated(recent) + fallback).prefix(candidateLimit))
    }

    /// A slow or missing series page must not hold the first usable movie (or vice versa).
    func refresh(now: Date = Date()) async {
        let calendar = Calendar(identifier: .gregorian)
        if let seed, seed.provisional != true, calendar.isDate(seed.savedAt, inSameDayAs: now) { return }
        let year = calendar.component(.year, from: now)
        let day = calendar.ordinality(of: .day, in: .era, for: now) ?? 0
        var movies = [ProfilePickerMovie]()
        var shows = [ProfilePickerMovie]()
        await withTaskGroup(of: (String, FamilyPage?).self) { group in
            for type in ["movie", "series"] {
                group.addTask { (type, await Self.familyPage(type: type)) }
            }
            for await (type, page) in group {
                guard let page, !Task.isCancelled else { continue }
                let ranked = Self.ranked(page, type: type, year: year, day: day)
                if type == "movie" { movies = ranked } else { shows = ranked }
                if candidates.isEmpty, !ranked.isEmpty {
                    // If the picker closes before the second page arrives, retry the mix next time.
                    seed = PublicSeed(version: 2, savedAt: now, movies: ranked, provisional: true)
                    generation = UUID()
                }
            }
        }
        guard !Task.isCancelled else { return }
        var seen = Set<String>()
        var mixed = [ProfilePickerMovie]()
        let sources = day.isMultiple(of: 2) ? [movies, shows] : [shows, movies]
        for index in 0..<Self.candidateLimit {
            for source in sources where index < source.count && mixed.count < Self.candidateLimit {
                if seen.insert(source[index].id).inserted { mixed.append(source[index]) }
            }
        }
        guard !mixed.isEmpty else { return }
        let changed = mixed != candidates
        seed = PublicSeed(version: 2, savedAt: now, movies: mixed)
        writePublicSeed()
        if changed { generation = UUID() }
    }
}

private struct ProfileAvatarTile: View {
    let profile: UserProfile
    let isCurrent: Bool
    let isEditing: Bool
    let side: CGFloat
    let nameTextSize: CGFloat
    let action: () -> Void

    private var accent: Color {
        ThemeManager.accents.first { $0.id == profile.accentID }?.base ?? Theme.Palette.accent
    }

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                ProfileAvatarFace(profile: profile, isCurrent: isCurrent, isEditing: isEditing, side: side, accent: accent)
                Text(profile.name).modifier(ProfilePickerText(size: nameTextSize, style: .headline))
                    .multilineTextAlignment(.center).lineLimit(2)
            }
            .foregroundStyle(.white)
            .frame(width: side, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(ProfilePickerButtonStyle(outline: false))
        .accessibilityLabel(isEditing ? String(localized: "Edit \(profile.name)") : profile.name)
        .accessibilityValue(profile.hasPin ? String(localized: "PIN required") : (isCurrent ? String(localized: "Current profile") : ""))
        .accessibilityIdentifier("profile-tile-\(profile.id.uuidString)")
    }
}

/// This reader is inside the Button label, where the remote's focus environment is available.
private struct ProfileAvatarFace: View {
    let profile: UserProfile
    let isCurrent: Bool
    let isEditing: Bool
    let side: CGFloat
    let accent: Color
    @Environment(\.isFocused) private var focused
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: side * 0.23, style: .continuous)
                .fill(LinearGradient(colors: [accent, accent.opacity(0.45)], startPoint: .topLeading, endPoint: .bottomTrailing))
            Text(profile.avatar).font(.system(size: side * 0.53))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if profile.hasPin || isEditing || isCurrent {
                Image(systemName: isEditing ? "pencil" : (profile.hasPin ? "lock.fill" : "checkmark"))
                    .font(.system(size: side * 0.16, weight: .bold))
                    .padding(7).vortxGlassDisc(in: Circle()).padding(6)
            }
        }
        .frame(width: side, height: side)
        .overlay(RoundedRectangle(cornerRadius: side * 0.23, style: .continuous)
            .strokeBorder(.white.opacity(focused ? 1 : 0.15), lineWidth: focused ? 4 : 1))
    }
}

private struct ProfilePickerText: ViewModifier {
    @EnvironmentObject private var theme: ThemeManager
    @ScaledMetric private var size: CGFloat
    let design: Font.Design
    init(size: CGFloat, style: Font.TextStyle, design: Font.Design = .rounded) {
        _size = ScaledMetric(wrappedValue: size, relativeTo: style)
        self.design = design
    }
    func body(content: Content) -> some View {
        content.font(.system(size: size * theme.textScale, weight: .semibold, design: design))
    }
}

private struct ProfilePickerActionTile: View {
    let title: String
    let symbol: String
    let side: CGFloat
    let nameTextSize: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 10) {
                Image(systemName: symbol).font(.system(size: side * 0.40, weight: .light))
                    .frame(width: side, height: side)
                    .vortxGlassControl(in: RoundedRectangle(cornerRadius: side * 0.23, style: .continuous))
                Text(LocalizedStringKey(title)).modifier(ProfilePickerText(size: nameTextSize, style: .headline))
            }
            .foregroundStyle(.white)
            .frame(width: side, alignment: .top)
            .contentShape(Rectangle())
        }
        .buttonStyle(ProfilePickerButtonStyle())
        .accessibilityLabel(LocalizedStringKey(title == "Add" ? "Add Profile" : title))
    }
}

private struct ProfilePickerButtonStyle: ButtonStyle {
    var outline = true
    func makeBody(configuration: Configuration) -> some View {
        ProfilePickerButtonContent(configuration: configuration, outline: outline)
    }
}

private struct ProfilePickerButtonContent: View {
    let configuration: ButtonStyleConfiguration
    let outline: Bool
    @Environment(\.isFocused) private var focused
    @ReducedMotion private var reduceMotion

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.97 : (focused && !reduceMotion ? 1.04 : 1))
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: focused)
            .overlay(RoundedRectangle(cornerRadius: 24).strokeBorder(.white.opacity(focused && outline ? 0.8 : 0), lineWidth: 2))
    }
}

/// A full-screen account form needs its own way back to the picker, including before sign-in.
struct ProfileAccountRecoveryView: View {
    @Environment(\.dismiss) private var dismiss
    var allowsDiagnosticExport = true
    var diagnosticCredential: CredentialScopeRegistry.Capture?
    var diagnosticGrant: ProfilePickerToolsDiagnosticGrant?
    @StateObject private var authentication: AccountAuthenticationPresentation

    init(allowsDiagnosticExport: Bool = true,
         diagnosticCredential: CredentialScopeRegistry.Capture? = nil,
         diagnosticGrant: ProfilePickerToolsDiagnosticGrant? = nil,
         authentication: AccountAuthenticationPresentation? = nil) {
        self.allowsDiagnosticExport = allowsDiagnosticExport
        self.diagnosticCredential = diagnosticCredential
        self.diagnosticGrant = diagnosticGrant
        _authentication = StateObject(wrappedValue: authentication ?? AccountAuthenticationPresentation())
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("VortX account").font(.title2.bold())
                Spacer()
                Button("Done") { dismissIfAllowed() }
                    .buttonStyle(ChipButtonStyle(profileTinted: true))
                    .disabled(authentication.blocksDismissal)
            }
            .padding()
            SyncSettingsView(allowsDiagnosticExport: allowsDiagnosticExport,
                             diagnosticCredential: diagnosticCredential,
                             diagnosticGrant: diagnosticGrant,
                             recoveryDiagnosticsOnly: diagnosticGrant == nil,
                             onSignedIn: { dismissIfAllowed() }, authentication: authentication)
        }
        .background(VortXPageCanvas())
        .interactiveDismissDisabled(authentication.blocksDismissal)
        #if os(tvOS)
        .onExitCommand { dismissIfAllowed() }
        #endif
    }

    private func dismissIfAllowed() {
        guard !authentication.blocksDismissal else { return }
        dismiss()
    }
}

/// Centered 4-digit gate over dimmed content. Owns its own input state; the caller decides
/// what unlocking means (switch profiles in the picker, unlock the editor). The content
/// underneath must be `.disabled` while this shows, so the focus engine enters the overlay.
struct PinGateOverlay: View {
    let profile: UserProfile
    let onUnlock: () -> Void
    let onCancel: () -> Void
    @State private var input = ""
    @State private var wrong = false
    @AccessibilityFocusState private var pinAccessibilityFocused: Bool

    var body: some View {
        ZStack {
            Theme.Palette.canvas.ignoresSafeArea()
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: Theme.Space.lg) {
                        Text("Enter PIN for \(profile.name)")
                            .font(Theme.Typography.sectionTitle)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(Theme.Palette.textPrimary)
                        VortXDialogField(title: "PIN", text: $input, secure: true)
                            .font(Theme.Typography.body)
                            .numberPadKeyboard()
                            .profileEditorField()
                            .frame(maxWidth: 360)
                            .accessibilityLabel("Enter your four-digit PIN")
                            .accessibilityFocused($pinAccessibilityFocused)
                            .onValueChange(of: input) { _ in
                                input = String(input.filter(\.isNumber).prefix(4))
                                wrong = false
                            }
                        if wrong {
                            Text("Wrong PIN").font(Theme.Typography.label).foregroundStyle(Theme.Palette.danger)
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Space.md) { pinActions }
                            VStack(spacing: Theme.Space.md) { pinActions }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geometry.size.height)
                }
            }
        }
        .environment(\.onDialogSurface, true)
        .accessibilityElement(children: .contain)
        .onAppear { pinAccessibilityFocused = true }
    }

    @ViewBuilder private var pinActions: some View {
        Button("Unlock") {
            if profile.pinMatches(input) { onUnlock() } else { wrong = true }
        }
        .buttonStyle(PrimaryActionStyle())
        .disabled(input.count != 4)
        Button("Cancel", action: onCancel)
            .buttonStyle(ChipButtonStyle(selected: false))
    }
}

/// Create or edit a profile: name, avatar, theme, an optional own Stremio account, and an optional
/// 4-digit PIN. Works on a draft; nothing persists until Save.
struct ProfileEditorView: View {
    let original: UserProfile
    @EnvironmentObject private var store: ProfileStore
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var account: StremioAccount   // for the locked-panel "Switch profile" reload
    @EnvironmentObject private var core: CoreBridge          // (mirrors ProfilePickerView's switch path)
    @Environment(\.dismiss) private var dismiss
    #if !os(tvOS)
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    #endif
    @ObservedObject private var nativeSync = VortXSyncManager.shared

    @State private var draft: UserProfile
    @State private var pinText: String
    @State private var customAvatar = ""
    @State private var confirmDelete = false
    @State private var switchPinPrompt = false   // PIN gate when switching INTO a locked profile
    @State private var accountHelpNeeded = false
    @State private var signInNeeded = false      // an own-account profile with no stored token
    @StateObject private var profileAction = ProfileMutationPresentation()

    @State private var isNew: Bool
    @State private var draftSelection = ContinueWatchingPreferences.selectionEpoch
    @State private var chosenAccent: String?
    @State private var copyPreview: CopyPreview?
    @State private var copyGroups = Set<ProfilePreferenceCopy.Group>()

    private var usesWideEditorLayout: Bool {
        #if os(tvOS)
        return true
        #elseif os(macOS)
        return true
        #else
        return horizontalSizeClass == .regular
        #endif
    }

    /// The guardrail: a profile can ONLY be edited while it is the one in use. You cannot change
    /// another profile from yours, with or without a PIN (the PIN bypass was the hole in the
    /// 0.2.46 version). To edit profile B, switch to B first. New-profile creation is exempt.
    private var isLocked: Bool {
        !isNew && original.id != store.activeID
    }
    private static let avatars = ["🍿", "🎬", "👑", "🦊", "🐼", "🚀", "🌊", "🔥",
                                  "🎮", "🐉", "👻", "🤖", "🎧", "🌸", "🦁", "⚡️"]

    init(original: UserProfile) {
        self.original = original
        _draft = State(initialValue: original)
        // Retiring an edited profile must never turn this sheet into an Add form. Conversely,
        // a concurrent insertion cannot turn a retry into an edit of the new occupant.
        _isNew = State(initialValue: original.name.isEmpty && !ProfileStore.shared.profiles.contains { $0.id == original.id })
        _pinText = State(initialValue: "")   // stored PINs are hashes; the field only ever takes a NEW pin
    }

    private var formSpacing: CGFloat {
        #if os(tvOS)
        Theme.Space.xl
        #else
        Theme.Space.md
        #endif
    }

    var body: some View {
        ZStack {
            Theme.Palette.canvas.ignoresSafeArea()
            editorSurface
        }
        .confirmationDialog("Delete \(original.name)? Its settings and sign-in are removed.",
                            isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                let admission = core.captureNativeProfileActionAdmission()
                profileAction.start(operation: { await store.removeNative(original, admission: admission) },
                                    failureMessage: { store.nativeProfileError ?? "Profile could not be removed. Please retry." },
                                    onSuccess: { dismiss() })
            }
        }
        .profileCover(isPresented: $accountHelpNeeded) {
            ProfileAccountRecoveryView().environmentObject(VortXSyncManager.shared)
        }
        .profileCover(isPresented: $signInNeeded) {
            // An own-account profile with no stored token: sign in here rather than dismissing into a
            // signed-out profile. LoginView is the tvOS panel; the touch UI ships iOSSignInView.
            #if os(tvOS)
            LoginView(account: account)
            #else
            iOSSignInView()
            #endif
        }
        .interactiveDismissDisabled(profileAction.isRunning)
        .onDisappear { profileAction.cancel() }
    }

    // Do not mount another profile's fields underneath a translucent presentation.
    @ViewBuilder private var editorSurface: some View {
        if isLocked {
            lockedPanel
        } else {
            ScrollView {
                // LazyVStack, not VStack: a plain VStack inside a vertical ScrollView sizes to its
                // widest child, so the fixed-width fields + chip rows below pushed the whole editor
                // wider than the phone and it clipped on BOTH edges ("ile", "ED Black"). LazyVStack is
                // greedy on width and pins the column to the viewport. (Systemic fix S1.)
                LazyVStack(alignment: .leading, spacing: formSpacing) {
                    Text(isNew ? String(localized: "New Profile") : String(localized: "Edit \(original.name)"))
                        .font(Theme.Typography.screenTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)

                    row("Name", layout: .field) {
                        VortXDialogField(title: "Name", text: $draft.name)
                            .font(Theme.Typography.body)
                            .profileEditorField()
                    }

                    row("Avatar", layout: .avatars) {
                        ForEach(Self.avatars, id: \.self) { emoji in
                            Button(emoji) { draft.avatar = emoji; customAvatar = "" }
                                .buttonStyle(ChipButtonStyle(selected: draft.avatar == emoji))
                                .accessibilityAddTraits(draft.avatar == emoji ? .isSelected : [])
                        }
                    }
                    HStack(spacing: Theme.Space.md) {
                        VortXDialogField(title: "Emoji or letter", text: $customAvatar)
                            .accessibilityLabel("Custom avatar, emoji or letter")
                            .font(Theme.Typography.body)
                            .profileEditorField()
                            .onValueChange(of: customAvatar) { _ in
                                // One grapheme (emoji-safe); single letters display uppercased.
                                guard let first = customAvatar.first else { return }
                                let avatar = String(first)
                                draft.avatar = avatar.count == avatar.uppercased().count
                                    ? avatar.uppercased() : avatar
                            }
                        ZStack {
                            Circle().fill(Theme.Palette.surface2)
                            Text(draft.avatar).font(.system(size: 34, weight: .bold))
                                .foregroundStyle(Theme.Palette.textPrimary)
                        }
                        .frame(width: 64, height: 64)
                    }
                    .profileFocusSection()

                    if isNew { copyChoices }
                    if !copyGroups.contains(.appearance) {
                        // ThemeAccentPicker / ThemeBackgroundPicker live in SourcesTV/SettingsView.swift
                        // (not compiled into iOS/macOS). On tvOS use them verbatim; on iOS/macOS use the
                        // file-local equivalents below, built from the same shared ChipButtonStyle.
                        #if os(tvOS)
                        if isNew { ThemeAccentPicker(selection: draftAccent).profileFocusSection() }
                        else { ThemeAccentPicker(selection: $draft.accentID).profileFocusSection() }
                        ThemeBackgroundPicker(oled: $draft.oled).profileFocusSection()
                        #else
                        if isNew { ProfileAccentPicker(selection: draftAccent).profileFocusSection() }
                        else { ProfileAccentPicker(selection: $draft.accentID).profileFocusSection() }
                        ProfileBackgroundPicker(oled: $draft.oled).profileFocusSection()
                        #endif
                    }

                    if draft.isOwner {
                        // The owner IS the main account; offering "its own account" here once
                        // pointed sign-in at an empty token slot and signed out every device.
                        Text("Your main profile. Other profiles keep their own watch history.")
                            .font(Theme.Typography.label)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    } else {
                        row("Account") {
                            Button("Shared account") { draft.usesOwnAccount = false }
                                .buttonStyle(ChipButtonStyle(selected: !draft.usesOwnAccount))
                            Button("Its own account") { draft.usesOwnAccount = true }
                                .buttonStyle(ChipButtonStyle(selected: draft.usesOwnAccount))
                        }
                        if draft.usesOwnAccount {
                            if !isNew && draft.usesOwnAccount == original.usesOwnAccount {
                                let pending = core.nativeAccountMode(profileID: draft.id) == "pending_own"
                                if nativeSync.nativeOwnAccountOverlayPending.contains(draft.id) {
                                    Text(nativeSync.nativeOwnAccountOverlayUnattributed.contains(draft.id)
                                         ? "These older updates have no verified account link and remain pending. Connecting another account will not import them. Current library and history remain available."
                                         : "Older updates for this profile are still pending verification. Reconnect the original account; current library and history have not been replaced.")
                                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                                }
                                if pending || nativeSync.nativeOwnAccountResyncUnavailable.contains(draft.id)
                                    || (store.activeID == draft.id && !account.isSignedIn) {
                                    Text(pending ? "Connect an account to start this independent profile."
                                         : "Saved library and history are available. Reconnect to refresh from the external account.")
                                        .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                                }
                                Button(pending ? "Connect account" : "Connect or change account") {
                                    let admission = core.captureNativeProfileActionAdmission()
                                    profileAction.start(operation: {
                                        if store.activeID == draft.id, core.nativePlaybackTargetIsCurrent(admission.target) { return true }
                                        return await store.selectNative(original, admission: admission)
                                    }, failureMessage: { store.nativeProfileError ?? "Profile could not be opened." }, onSuccess: {
                                        account.reloadForActiveProfile(); signInNeeded = true
                                    })
                                }.buttonStyle(ChipButtonStyle(selected: false))
                            } else {
                                Text("Save this account choice, then open the profile to connect. Existing account libraries remain separate.")
                                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
                            }
                        } else {
                            Text("Uses the same add-ons, but keeps its own watch history.")
                                .font(Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }

                    row("PIN", layout: .field) {
                        let hint: LocalizedStringKey = draft.hasPin ? "PIN set. Enter a new one to change it" : "4 digits, empty for none"
                        VortXDialogField(title: hint, text: $pinText, secure: true)
                            .font(Theme.Typography.body)
                            .numberPadKeyboard()
                            .profileEditorField()
                            .onValueChange(of: pinText) { _ in
                                pinText = String(pinText.filter(\.isNumber).prefix(4))
                            }
                        if draft.hasPin {
                            Button("Remove PIN") { draft.pin = nil; pinText = "" }
                                .buttonStyle(ChipButtonStyle(selected: false))
                        }
                    }

                    if !draft.isOwner {
                        row("Kids") {
                            Button("Off") { draft.isKids = false }
                                .buttonStyle(ChipButtonStyle(selected: !draft.isKids))
                            Button("Kids profile") { draft.isKids = true }
                                .buttonStyle(ChipButtonStyle(selected: draft.isKids))
                        }
                        if draft.isKids {
                            Text("Hides adult and CAM/fake sources from this profile. For a full lock, set a PIN on your own profile so it can't be opened from here, and hide adult add-ons under Add-ons.")
                                .font(Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                    }

                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: Theme.Space.md) { editorActions }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: Theme.Space.xs) { editorActions }
                    }
                    .padding(.top, Theme.Space.md)
                    .profileFocusSection()
                    if let error = profileAction.errorMessage {
                        Text(error).font(Theme.Typography.label).foregroundStyle(.red)
                        Button("Try again") {
                            core.refreshNativeProfileEditBinding(draft.id)
                            save()
                        }.buttonStyle(ChipButtonStyle(selected: false))
                            .disabled(!canSave)
                        Button("Account settings") { accountHelpNeeded = true }
                            .buttonStyle(ChipButtonStyle(selected: false))
                    }
                }
                .frame(maxWidth: usesWideEditorLayout ? 900 : .infinity, alignment: .leading)
                #if os(macOS)
                .padding(Theme.Space.md)
                #else
                .padding(usesWideEditorLayout ? Theme.Space.screenInset : Theme.Space.sm)
                #endif
            }
            .disabled(isLocked || profileAction.isRunning)
            .accessibilityHidden(isLocked)
        }
    }

    @ViewBuilder private var editorActions: some View {
        Button(profileAction.isRunning ? "Saving…" : "Save") { save() }
            .buttonStyle(PrimaryActionStyle())
            .disabled(!canSave)
        Button("Cancel") { dismiss() }
            .buttonStyle(ChipButtonStyle(selected: false))
        if canDeleteProfile {
            Button("Delete Profile", role: .destructive) { confirmDelete = true }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
    }

    /// The store is the authorization source, not the editable draft or the caller's original copy. Hide the
    /// destructive control for both owner identities and when the target has already disappeared.
    private var canDeleteProfile: Bool {
        guard !isNew, store.profiles.count > 1,
              let target = store.profiles.first(where: { $0.id == original.id }) else { return false }
        return !target.isOwner && target.id != UserProfile.ownerID
    }

    /// Shown instead of the form for a non-active profile: editing is only allowed from within that
    /// profile. The door to editing stays closed (no PIN bypass), but the user can SWITCH to it here.
    private var lockedPanel: some View {
        ZStack {
            Theme.Palette.canvas.ignoresSafeArea()
            GeometryReader { geometry in
                ScrollView {
                    VStack(spacing: Theme.Space.lg) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 48)).foregroundStyle(Theme.Palette.accent)
                        Text("Switch to \(original.name) to edit this profile.")
                            .font(Theme.Typography.sectionTitle).foregroundStyle(Theme.Palette.textPrimary)
                            .multilineTextAlignment(.center)
                        if profileAction.isRunning { ProgressView("Opening profile…") }
                        if let error = profileAction.errorMessage {
                            Text(error).font(Theme.Typography.label).foregroundStyle(.red)
                        }
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: Theme.Space.md) { lockedActions }
                            VStack(spacing: Theme.Space.md) { lockedActions }
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: 560)
                    .padding(.horizontal, 16)
                    .frame(maxWidth: .infinity)
                    .frame(minHeight: geometry.size.height)
                }
            }
            // Unfocusable while the PIN gate is up, so the remote lands in the gate (tvOS).
            .disabled(switchPinPrompt || profileAction.isRunning)
            .accessibilityHidden(switchPinPrompt)

            if switchPinPrompt {
                PinGateOverlay(profile: original,
                               onUnlock: { switchPinPrompt = false; commitSwitch() },
                               onCancel: { switchPinPrompt = false })
            }
        }
    }

    @ViewBuilder private var lockedActions: some View {
        Button("Switch profile") {
            if original.hasPin { switchPinPrompt = true } else { commitSwitch() }
        }
        .buttonStyle(PrimaryActionStyle())
        Button("Cancel") { dismiss() }.buttonStyle(ChipButtonStyle(selected: false))
    }

    /// Switch the active profile to this (locked) one, mirroring ProfilePickerView.commit: select it,
    /// then reload the account/engine and unlock its editor. A PIN-protected profile prompts
    /// for its PIN first (switchPinPrompt). On .needsSignIn the editor presents sign-in (Option B)
    /// instead of dismissing into a signed-out profile.
    private func commitSwitch() {
        let admission = core.captureNativeProfileActionAdmission()
        profileAction.start(operation: { await store.selectNative(original, admission: admission, finishPicker: false) },
                            failureMessage: { store.nativeProfileError ?? "Profile could not be opened. Please retry." },
                            onSuccess: {
                                account.reloadForActiveProfile()
                                if core.nativeAccountMode(profileID: original.id) == "pending_own" { signInNeeded = true }
                            })
    }

    // Resolve the same checked colour for the picker and the submitted draft. Setting a PIN
    // or selecting Kids immediately drops an inherited colour without erasing a manual pick.
    private var draftAccent: Binding<String> {
        Binding(get: {
            let current = draftSelection == ContinueWatchingPreferences.selectionEpoch ? copyBinding?.profileID : nil
            return ProfilePreferenceCopy.draftAccent(for: draft, chosen: chosenAccent, source: store.active,
                authorisedID: current, accents: Set(ThemeManager.accents.map(\.id)))
        }, set: { chosenAccent = $0 })
    }

    private struct CopyPreview: Equatable {
        let binding: PlaybackMutationOwnershipPolicy.NativeBinding
        let selection: UInt64
        let values: ProfilePreferenceCopy
    }

    private var copyBinding: PlaybackMutationOwnershipPolicy.NativeBinding? {
        guard isNew, !draft.isKids, !draft.hasPin, pinText.isEmpty,
              !store.profiles.contains(where: { $0.id == draft.id }),
              nativeSync.isSignedIn, nativeSync.accountRestoreState == .ready,
              !nativeSync.accountSignInAgainRequired, let accountID = nativeSync.account?.id,
              let source = store.active,
              let owner = HomeCatalogueStore.shared.owner, case .native(let binding?) = owner.target,
              binding.profileID == source.id, binding.credential.scope == CredentialScope(canonicalRemoteAccountID: accountID),
              core.isUnrestrictedActiveAdult(owner.target) else { return nil }
        return binding
    }

    private func preferencePreview() -> CopyPreview? {
        guard let binding = copyBinding, let source = store.active else { return nil }
        var categories: Set<String> = [HubCategoryKey.discoverSection, HubCategoryKey.streamingSection,
                                       HubCategoryKey.genresSection, HubCategoryKey.decadesSection]
        categories.formUnion(DiscoverList.allCases.map(HubCategoryKey.discover))
        categories.formUnion(CollectionsHubModel.genreList.map(HubCategoryKey.genre))
        categories.formUnion(CollectionsHubModel.decadeList.map(HubCategoryKey.decade))
        guard let values = ProfilePreferenceCopy(source: source, selectedID: store.activeID,
            authenticated: nativeSync.isSignedIn, accents: Set(ThemeManager.accents.map(\.id)),
            categories: categories, installedKeys: core.allCatalogs.map(\.key),
            home: HomeCatalogueStore.shared.layout) else { return nil }
        return .init(binding: binding, selection: ContinueWatchingPreferences.selectionEpoch, values: values)
    }

    private var previewIsCurrent: Bool {
        guard let copyPreview else { return false }
        return copyBinding == copyPreview.binding && copyPreview.selection == ContinueWatchingPreferences.selectionEpoch
    }

    @ViewBuilder private var copyChoices: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let preview = copyPreview {
                if previewIsCurrent, let source = store.active {
                    Text("Copy from \(source.name)").font(Theme.Typography.cardTitle)
                    Text("Choose what to copy. Accounts, history, PINs and parental settings stay separate.")
                    if let appearance = preview.values.appearance,
                       let accent = ThemeManager.accents.first(where: { $0.id == appearance.accent }) {
                        copyButton(.appearance, title: "Appearance")
                        let background = appearance.oled ? String(localized: "OLED Black") : String(localized: "Warm")
                        let scale = appearance.scale.formatted(.percent.precision(.fractionLength(0)))
                        Text("\(accent.label) · \(background) · Text size \(scale)")
                    }
                    copyButton(.layout, title: "Tabs and collections")
                    let layout = preview.values.layout
                    let hidden = [layout.hideLiveTab, layout.hideDiscoverTab, layout.hideLibraryTab, layout.hideSearchTab]
                        .filter { $0 == true }.count
                    let collections = [layout.showCollectionsHome, layout.showCollectionsDiscover].filter { $0 == true }.count
                    Text("Tabs hidden \(hidden)/4 · Categories hidden \(layout.hiddenHubCategories?.count ?? 0) · Collection hubs shown \(collections)/2")
                    if let rows = preview.values.catalogues, !draft.usesOwnAccount {
                        copyButton(.catalogues, title: "Home catalogue order and visibility")
                        Text("Home rows \(preview.values.rowCount) · Hidden \(rows.visibility.count). Folders become individual rows on this device.")
                    } else if copyGroups.contains(.catalogues) {
                        Text("Catalogue order needs a shared account. Clear the selection to continue.")
                    }
                } else if !profileAction.isRunning {
                    Text("This selection is no longer available. Clear it to continue. Both profiles must be free of PINs and Kids restrictions.")
                }
                Button("Clear selection") { copyGroups.removeAll(); copyPreview = nil }
                    .buttonStyle(ChipButtonStyle(selected: false))
            } else if copyBinding != nil {
                Button {
                    copyPreview = preferencePreview()
                } label: {
                    Label("Choose preferences to copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(ChipButtonStyle(selected: false))
            } else {
                Text("To copy preferences, sign in, open an adult profile and choose Add Profile in Settings. Neither profile can have a PIN or Kids restrictions.")
            }
        }
        .font(Theme.Typography.label)
        .foregroundStyle(Theme.Palette.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
        .profileFocusSection()
    }

    private func copyButton(_ group: ProfilePreferenceCopy.Group, title: LocalizedStringKey) -> some View {
        let selected = copyGroups.contains(group)
        return Button {
            if selected { copyGroups.remove(group) } else { copyGroups.insert(group) }
        } label: {
            Label(title, systemImage: selected ? "checkmark.circle.fill" : "circle")
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .buttonStyle(ChipButtonStyle(selected: selected))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func createWithPreferences(_ profile: UserProfile, preview: CopyPreview?,
                                       groups: Set<ProfilePreferenceCopy.Group>,
                                       admission: CoreBridge.NativeProfileActionAdmission) async -> Bool {
        guard !Task.isCancelled, let binding = copyBinding, admission.target == .native(binding),
              admission.credential == binding.credential, admission.profileID == binding.profileID,
              let source = store.active else { return false }
        func submit(_ submitted: UserProfile) async throws {
            try await core.saveNativeProfile(submitted, creating: true, target: admission.target,
                preferenceAdmission: { state, host in
                    ProfilePreferenceCopy.admits(source: source, destination: submitted.id, state: state, host: host)
                })
            // Adding a profile changes the account generation. Check the original installation
            // and the new acknowledged projection, never retry as an edit of a new occupant.
            guard case .native(let after?) = PlaybackMutationTarget.capture(core: core),
                  after.credential == binding.credential, after.sessionGeneration == binding.sessionGeneration,
                  after.profileID == binding.profileID,
                  let saved = store.profiles.first(where: { $0.id == submitted.id }),
                  !saved.isKids, !saved.hasPin, saved.name == submitted.name, saved.avatar == submitted.avatar,
                  saved.accentID == submitted.accentID, saved.oled == submitted.oled,
                  saved.textScale == submitted.textScale, saved.discovery == submitted.discovery else {
                throw VortxNativeError.superseded
            }
        }
        if groups.isEmpty {
            // An inherited default is also a read from the outgoing viewer. A restriction
            // arriving while Save waits must invalidate it, even without explicit groups.
            guard draftSelection == ContinueWatchingPreferences.selectionEpoch,
                  chosenAccent == nil, profile.accentID == source.accentID else { return false }
            do { try await submit(profile); return true } catch { return false }
        }
        guard let preview, preview.binding == binding, preferencePreview() == preview else { return false }
        return await preview.values.create(profile, groups: groups, account: binding.credential.namespace,
            current: { previewIsCurrent && copyPreview == preview && copyGroups == groups }, commit: submit)
    }

    private var canSave: Bool {
        !draft.name.trimmingCharacters(in: .whitespaces).isEmpty
            && (pinText.isEmpty || pinText.count == 4)
            && (!isNew || !store.profiles.contains { $0.id == draft.id })
            && (copyGroups.isEmpty || (previewIsCurrent && (!copyGroups.contains(.catalogues) || !draft.usesOwnAccount)))
    }

    private func save() {
        guard canSave else { return }
        draft.name = draft.name.trimmingCharacters(in: .whitespaces)
        if !pinText.isEmpty {
            draft.pin = UserProfile.pinHash(pinText, profileID: draft.id)
        }
        // empty field keeps the existing PIN; Remove PIN cleared it explicitly
        let admission = core.captureNativeProfileActionAdmission()
        if isNew { draft.accentID = draftAccent.wrappedValue }
        let profile = draft, creating = isNew, preferenceBaseline = original
        let inheritedAccent = creating && chosenAccent == nil && profile.accentID != original.accentID
        if !copyGroups.isEmpty || inheritedAccent {
            guard creating else { return }
            let groups = copyGroups, preview = copyPreview
            profileAction.start(operation: {
                await createWithPreferences(profile, preview: preview, groups: groups, admission: admission)
            }, failureMessage: {
                String(localized: "Couldn’t confirm the profile and its preferences. Check your profiles and review the selection before trying again.")
            }, onSuccess: { dismiss() })
            return
        }
        profileAction.start(operation: { await store.saveNative(profile, creating: creating, admission: admission, preferenceBaseline: preferenceBaseline) },
                            failureMessage: { store.nativeProfileError ?? "Profile could not be saved. Please retry." },
                            onSuccess: { dismiss() })
    }

    private enum RowLayout { case field, avatars, actions }

    @ViewBuilder private func row<Content: View>(_ label: String, layout: RowLayout = .actions,
                                                  @ViewBuilder _ content: () -> Content) -> some View {
        let rowBody = VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(label.uppercased())
                .font(Theme.Typography.eyebrow)
                .foregroundStyle(Theme.Palette.textPrimary)
            #if os(tvOS)
            if layout == .field {
                // A horizontal scroller proposes an unbounded width to a text field.
                VStack(alignment: .leading, spacing: Theme.Space.xs) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.sm) { content() }
                        .padding(.vertical, Theme.Space.xs / 2)
                }
            }
            #else
            switch layout {
            case .field:
                VStack(alignment: .leading, spacing: Theme.Space.xs) { content() }
                    .frame(maxWidth: .infinity, alignment: .leading)
            case .avatars:
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 84), spacing: Theme.Space.xs)],
                          spacing: Theme.Space.sm) { content() }
            case .actions:
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: Theme.Space.sm) { content() }.fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: Theme.Space.xs) { content() }
                }
            }
            #endif
        }
        #if os(tvOS)
        // Treat each row as a focus section so Down always drops to the next row, even when
        // the focused chip sits far to the right of the item below it. Without this, tvOS does
        // a strict geometric down-search and refuses to move unless you first level horizontally.
        rowBody
            .padding(Theme.Space.md)
            .vortxCinemaCard()
            .profileFocusSection()
        #else
        rowBody
        #endif
    }
}

private extension View {
    @ViewBuilder func profileEditorField() -> some View {
        #if os(tvOS)
        self.frame(maxWidth: 600)
            .vortxGlassField(in: Capsule(style: .continuous))
        #else
        self.padding(.horizontal, Theme.Space.sm)
            .frame(maxWidth: .infinity, minHeight: 44)
            .vortxGlassField(in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        #endif
    }
}

#if !os(tvOS)
// MARK: - Touch / Mac accent + background pickers
//
// The tvOS picker types (ThemeAccentPicker / ThemeBackgroundPicker) live in SourcesTV and are not
// compiled into the iOS / macOS targets. These file-local equivalents mirror their behaviour for
// the profile editor on touch and Mac, built from the same shared ChipButtonStyle / CardFocusStyle.
private struct ProfileAccentPicker: View {
    @Binding var selection: String

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Accent").font(Theme.Typography.cardTitle).foregroundStyle(Theme.Palette.textPrimary)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 52), spacing: Theme.Space.xs)],
                      spacing: Theme.Space.sm) {
                ForEach(ThemeManager.accents) { opt in
                    Button { selection = opt.id } label: {
                        Circle()
                            .fill(opt.base)
                            .frame(width: 44, height: 44)
                            .overlay(Circle().strokeBorder(
                                selection == opt.id ? Theme.Palette.textPrimary : .clear,
                                lineWidth: 3))
                    }
                    // Selection is carried by the direct circle stroke; the touch/Mac picker should
                    // not add a second rectangular focus platter around the color control.
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(opt.label))
                    .accessibilityAddTraits(selection == opt.id ? .isSelected : [])
                }
            }
        }
    }
}

private struct ProfileBackgroundPicker: View {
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
#endif
