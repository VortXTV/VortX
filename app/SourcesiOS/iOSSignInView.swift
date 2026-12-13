import SwiftUI

/// Touch sign-in on the VortX design system (see Theme.swift). VortX-account sign-in is the PRIMARY path
/// (QR pairing, or a typed email/password form) so you sign into the account that OWNS your add-ons, library,
/// and cross-device sync. Connecting a Stremio account (its QR/link flow, or a password) stays available as a
/// secondary "bring your Stremio library" step. Mirrors tvOS LoginView, adapted for touch. Either Stremio
/// path seeds the engine the moment the account reports signed-in; the VortX paths hydrate via adopt() and
/// only need the sheet to close on success.
struct iOSSignInView: View {
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var core: CoreBridge
    // The typed route shares protection synchronously; only its confirmed completion
    // may dismiss after one-time-code acknowledgement. QR owns its separate callback.
    @StateObject private var vortxAuthentication = AccountAuthenticationPresentation()
    @Environment(\.dismiss) private var dismiss

    @State private var mode: Mode = .vortx
    @State private var email = ""
    @State private var password = ""
    @State private var busy = false
    // Pushes the typed VortX account form (the shared SyncSettingsView). A flag, not a Mode case, so the form
    // is a real pushed screen (its own ScrollView, a back button) instead of nesting inside this ScrollView.
    @State private var showVortXEmail = false
    // The sign-in handoff below MUST run exactly once. Observe only a real false-to-true transition:
    // subscribing to the `@Published` publisher directly replays a persisted true value when this sheet
    // appears and dismisses the VortX sign-in path before the user can use it. The latch also prevents a
    // second sign-in transition during the same presentation from repeating the handoff.
    @State private var didHandleSignIn = false

    // .vortx leads (QR joiner + a typed-form push); the Stremio link/password paths are the fallback.
    private enum Mode { case vortx, stremioLink, stremioPassword }

    var body: some View {
        NavigationStack {
            ZStack {
                Theme.Palette.canvas.ignoresSafeArea()
                ScrollView {
                    // LazyVStack: greedy on width so the QR card / password field can't push the
                    // column past the viewport and clip (systemic fix S1).
                    LazyVStack(spacing: Theme.Space.lg) {
                        // macOS has no toolbar cancellation item (the shared-window NSToolbar bridge is the
                        // Beta 7 crash, so the toolbar below is iOS-only). Carry an in-content Cancel so the
                        // sign-in sheet stays dismissable on Mac.
                        #if os(macOS)
                        HStack {
                            Button("Cancel") { dismissIfAllowed() }
                                .disabled(vortxAuthentication.blocksDismissal)
                                .buttonStyle(.plain)
                                .foregroundStyle(Theme.Palette.textSecondary)
                            Spacer()
                        }
                        #endif
                        wordmark
                        intro
                        surface
                        secondaryActions
                        footnote
                        DiagnosticLogExportButton(recoveryOnly: true)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(Theme.Space.lg)
                }
            }
            // navigationTitle + the cancellation ToolbarItem both bridge into the single shared window
            // NSToolbar on macOS and crash in _insertNewItemWithItemIdentifier (the Beta 7 Mac crash).
            // iOS-only here; macOS gets the in-content Cancel above.
            #if os(iOS)
            .navigationTitle("")          // the wordmark IS the title
            .inlineNavigationTitle()
            .toolbar { ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismissIfAllowed() }
                    .disabled(vortxAuthentication.blocksDismissal)
            } }
            #endif
            // Typed VortX account path: the shared SyncSettingsView (sign in / create / recover), reused
            // AS-IS and pushed as its own screen so its ScrollView never nests inside this one. On success it
            // confirms authentication and code acknowledgement before closing the sheet. SyncSettingsView
            // reads VortXSyncManager from the environment, which this sheet already inherits (same as the
            // account / core objects it already uses).
            .navigationDestination(isPresented: $showVortXEmail) {
                SyncSettingsView(onSignedIn: { dismissIfAllowed() }, authentication: vortxAuthentication)
            }
        }
        // Stremio success handler. One place seeds the engine with the freshly written authKey, then
        // dismisses. CoreBridge booted signed-out at launch, so without signedInWithLegacyAuthKey() the
        // Home rails (boardRows / continueWatching) stay empty until the next cold launch. Mirrors the
        // proven tvOS LoginView handoff exactly.
        //
        // Runs ONCE per presentation (didHandleSignIn latch) and only after a real value transition.
        // Both sign-in entry points
        // (signIn / signInWithAuthKey) already load add-ons + set the email, so reloadForActiveProfile()
        // is redundant here, and it was the second `isSignedIn = true` write that armed the loop.
        .onValueChange(of: account.isSignedIn) { signedIn in
            handleStremioSignIn(signedIn: signedIn)
        }
        .onValueChange(of: account.credentialBoundaryGeneration) { _ in
            handleStremioSignIn(signedIn: account.isSignedIn)
        }
        // Manager publication alone is not permission to lose a newly-created recovery code.
        // The typed child invokes its callback only after the user acknowledges that code.
        .interactiveDismissDisabled(vortxAuthentication.blocksDismissal)
    }

    @MainActor
    private func handleStremioSignIn(signedIn: Bool) {
        guard !showVortXEmail, !vortxAuthentication.blocksDismissal,
              signedIn, account.signInError == nil, !didHandleSignIn else { return }
        didHandleSignIn = true
        core.signedInWithLegacyAuthKey()
        // Await actual add-on hydration, not a fixed delay, before the never-zero import snapshot.
        Task { @MainActor in
            await core.awaitAddonsHydrated()
            await VortXSyncManager.shared.snapshotOwnedFromEngine()
        }
        dismiss()
    }

    private func dismissIfAllowed() {
        guard !vortxAuthentication.blocksDismissal else { return }
        dismiss()
    }

    // MARK: Brand

    private var wordmark: some View {
        VortXWordmark(fontSize: 40)
            .padding(.top, Theme.Space.sm)
    }

    private var intro: some View {
        Text(introText)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textSecondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var introText: String {
        switch mode {
        case .vortx:
            return String(localized: "Sign in to your VortX account to sync your add-ons, library, and settings across devices.")
        case .stremioLink:
            return String(localized: "Scan the QR code, or enter the code at link.stremio.com on another device to sign in.")
        case .stremioPassword:
            return String(localized: "Sign in to your Stremio account to pull in your add-ons and library.")
        }
    }

    // MARK: Sign-in surface (VortX primary, Stremio fallback)

    /// The active credential surface. VortX (QR pairing) leads, mirroring tvOS LoginView; the typed VortX
    /// form is reached via `secondaryActions` (pushed SyncSettingsView). Stremio link/password are secondary.
    @ViewBuilder private var surface: some View {
        switch mode {
        case .vortx:
            // The joiner runs VortXSyncManager.qrStart/qrPoll and dismisses this sheet itself on success
            // (its own checkmark-then-dismiss), exactly as on tvOS.
            VortXAccountJoinerView(onSignedIn: {
                guard !showVortXEmail else { return }
                dismissIfAllowed()
            })
                .frame(maxWidth: 460)
        case .stremioLink:
            LinkLoginView(account: account)
        case .stremioPassword:
            passwordCard
        }
    }

    /// Path switches under the active surface, mirroring tvOS LoginView.secondaryActions. Clearing
    /// account.signInError on each switch keeps a stale Stremio error from bleeding across paths.
    @ViewBuilder private var secondaryActions: some View {
        switch mode {
        case .vortx:
            VStack(spacing: Theme.Space.sm) {
                Button { showVortXEmail = true } label: { Text("Use email and password") }
                    .buttonStyle(ChipButtonStyle())
                Button { account.signInError = nil; mode = .stremioLink } label: {
                    Text("Connect a Stremio account instead")
                }
                .buttonStyle(ChipButtonStyle())
            }
        case .stremioLink:
            VStack(spacing: Theme.Space.sm) {
                Button { account.signInError = nil; mode = .stremioPassword } label: { Text("Use password instead") }
                    .buttonStyle(ChipButtonStyle())
                Button { account.signInError = nil; mode = .vortx } label: { Text("Sign in to VortX instead") }
                    .buttonStyle(ChipButtonStyle())
            }
        case .stremioPassword:
            VStack(spacing: Theme.Space.sm) {
                Button { account.signInError = nil; mode = .stremioLink } label: { Text("Use QR code instead") }
                    .buttonStyle(ChipButtonStyle())
                Button { account.signInError = nil; mode = .vortx } label: { Text("Sign in to VortX instead") }
                    .buttonStyle(ChipButtonStyle())
            }
        }
    }

    // MARK: Password fallback

    private var passwordCard: some View {
        VStack(spacing: Theme.Space.md) {
            field {
                TextField("Email or username", text: $email)
                    .textContentType(.username)
                    .emailFieldStyle()
                    .autocorrectionDisabled()
            }
            field {
                SecureField("Password", text: $password).textContentType(.password)
                    .submitLabel(.go)
                    .onSubmit { if !busy && !email.isEmpty && !password.isEmpty { Task { await signIn() } } }
            }

            if let err = account.signInError {
                Text(err)
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.danger)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            Button {
                Task { await signIn() }
            } label: {
                HStack(spacing: Theme.Space.xs) {
                    if busy { ProgressView().tint(Theme.Palette.onAccent) }
                    Text(busy ? String(localized: "Signing in…") : String(localized: "Sign In"))
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionStyle())
            .disabled(busy || email.isEmpty || password.isEmpty)
        }
        .frame(maxWidth: 460)
    }

    /// A glass field wrapping a single text/secure field, matching the tvOS login fields and the other
    /// text-entry surfaces (ServerConfigView, StremioImportView): `vortxGlassField`'s higher fill alpha
    /// keeps typed text legible over the blur.
    private func field<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.md)
            .padding(.vertical, Theme.Space.sm)
            .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
    }

    // MARK: Footnote

    private var footnote: some View {
        Text("Signing in pulls your add-ons and library into the app. Your account stays on this device.")
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Theme.Space.xs)
    }

    private func signIn() async {
        busy = true
        await account.signIn(email: email, password: password)
        busy = false
        // Success (isSignedIn flips true) is handled centrally in .onChange above, which runs the
        // signedInWithLegacyAuthKey() -> dismiss() sequence exactly once. On failure
        // account.signInError carries the message and the form stays put.
    }
}
