import Foundation

/// The original diagnostics scope survives presenting Tools. Credential replacement revokes it,
/// including an account ABA round trip. A recovery-only grant never yields the device-wide log.
struct ProfilePickerToolsDiagnosticGrant: Sendable {
    let allowed: Bool
    let credential: CredentialScopeRegistry.Capture
    let recoveryOnly: Bool
    private let admission: @MainActor @Sendable () -> Bool
    init(allowed: Bool, credential: CredentialScopeRegistry.Capture, recoveryOnly: Bool = false,
         admission: @escaping @MainActor @Sendable () -> Bool) {
        self.allowed = allowed; self.credential = credential; self.recoveryOnly = recoveryOnly
        self.admission = admission
    }
    @MainActor var permitsExport: Bool {
        allowed && CredentialScopeRegistry.shared.isCurrent(credential) && admission()
    }
    func limiting(to stillPresented: @escaping @MainActor @Sendable () -> Bool) -> Self {
        .init(allowed: allowed, credential: credential, recoveryOnly: recoveryOnly,
              admission: { stillPresented() && permitsExport })
    }
    enum Refusal: Error { case permissionChanged }
    func requireForExport() async throws {
        try Task.checkCancellation()
        guard await permitsExport else { throw Refusal.permissionChanged }
    }
}

/// A pending manual PIN must be both mounted and active. Captured SwiftUI View values may
/// retain an old scenePhase, so queued verification callbacks consult this live actor reference.
@MainActor
final class ProfilePickerPINInteractionAdmission {
    private var mounted = false
    private var active = false
    var permitsVerification: Bool { mounted && active }
    func appear(isActive: Bool) { mounted = true; active = isActive }
    func sceneDidChange(isActive: Bool) { active = isActive }
    func disappear() { mounted = false; active = false }
}

/// Live reference, not a SwiftUI Environment snapshot. Retirement is one-way for the route.
@MainActor
final class ProfilePickerToolsRouteAdmission {
    private var foreground: Bool
    private var retired = false
    init(isForeground: Bool) { foreground = isForeground }
    // An active share sheet can temporarily take foreground away from the picker.
    var isPresented: Bool { !retired }
    var permits: Bool { foreground && isPresented }
    func setForeground(_ value: Bool) { foreground = value }
    func retire() { retired = true; foreground = false }
}

struct ProfilePickerToolsAccountOwner: Equatable, Sendable {
    let credential: CredentialScopeRegistry.Capture
    let accountID: String
}

/// Account-file authority is separate from device-wide diagnostic exception policy.
/// Captured before presenting Tools; admission is a fresh, synchronous route/PIN/foreground read.
struct ProfilePickerToolsAccountGrant: Sendable {
    let owner: ProfilePickerToolsAccountOwner?
    private let admission: @MainActor @Sendable () -> Bool
    init(owner: ProfilePickerToolsAccountOwner?, admission: @escaping @MainActor @Sendable () -> Bool) {
        self.owner = owner; self.admission = admission
    }
    @MainActor func permits(_ supplied: ProfilePickerToolsAccountOwner) -> Bool {
        owner == supplied && CredentialScopeRegistry.shared.isCurrent(supplied.credential) && admission()
    }
}

struct ProfilePickerToolsRoute: Identifiable {
    let id: UUID
    let diagnostics: ProfilePickerToolsDiagnosticGrant
    let focusDiagnostics: Bool
    let accountFiles: ProfilePickerToolsAccountGrant
    let admission: ProfilePickerToolsRouteAdmission?
    @MainActor var permitsPlaybackSummary: Bool {
        admission?.permits == true && !diagnostics.recoveryOnly && diagnostics.permitsExport
    }
    init(id: UUID = UUID(), diagnostics: ProfilePickerToolsDiagnosticGrant, focusDiagnostics: Bool,
         accountFiles: ProfilePickerToolsAccountGrant = .init(owner: nil, admission: { false }),
         admission: ProfilePickerToolsRouteAdmission? = nil) {
        self.id = id; self.diagnostics = diagnostics; self.focusDiagnostics = focusDiagnostics
        self.accountFiles = accountFiles; self.admission = admission
    }
}
