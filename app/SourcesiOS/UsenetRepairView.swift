#if (os(iOS) && VORTX_ENGINE_SERVER) || (os(macOS) && !VORTX_NO_EMBEDDED_SERVER)
import SwiftUI
import UniformTypeIdentifiers
import os

/// Session permission only. A probe never sends a source or reads a document.
@MainActor final class UsenetRepairAccess: ObservableObject {
    struct Grant: Sendable {
        let id = UUID()
        let credential: CredentialScopeRegistry.Capture
        let profile: UUID
        let current: ProtectedNzbControl.Current
    }

    static let shared = UsenetRepairAccess()
    @Published private(set) var grant: Grant?
    private var permission = OSAllocatedUnfairLock(initialState: false)

    private init() {
        UsenetLocalResolver.invalidateRecovery = { [weak self] in self?.disable() }
    }

    func mayOffer(_ capture: CredentialScopeRegistry.Capture) -> Bool {
        guard case .account = capture.scope else { return false }
        return !PlaybackSettings.torrentsDisabled && !UsenetLocalResolver.usesProtectedControl
            && !ProcessInfo.processInfo.arguments.contains("-stremiox-no-server")
            && CredentialScopeRegistry.shared.isCurrent(capture) && RemoteConfig.verifiedArchiveRepairGate != nil
            && !ProfileStore.shared.needsPicker && ProfileStore.shared.active?.isKids == false
            && ProfileStore.shared.activeID != nil
    }

    func accepts(_ original: Grant) -> Bool {
        grant?.id == original.id && mayOffer(original.credential)
            && ProfileStore.shared.activeID == original.profile && original.current()
    }

    func disable() {
        permission.withLock { $0 = false }
        grant = nil
    }

    func begin(_ capture: CredentialScopeRegistry.Capture) -> Grant? {
        guard mayOffer(capture), let profile = ProfileStore.shared.activeID, let viewer = UsenetViewerFence.capture(),
              let gate = RemoteConfig.verifiedArchiveRepairGate, let epoch = LegacyWatchOwnership.captureApplicationEpoch(),
              let witness = CoreBridge.shared.captureNativePlaybackReadCapability(.capture(core: CoreBridge.shared))
        else { return nil }
        disable()
        let fresh = OSAllocatedUnfairLock(initialState: true)
        permission = fresh
        return Grant(credential: capture, profile: profile) {
            viewer() && fresh.withLock { $0 } && RemoteConfig.verifiedArchiveRepairGate == gate && !PlaybackSettings.torrentsDisabled
                && CredentialScopeRegistry.shared.isCurrent(capture)
                && LegacyWatchOwnership.applicationEpochIsCurrent(epoch) && witness.isCurrent()
        }
    }

    func enable(_ candidate: Grant, service: UsenetDownloadRepair = .shared) async {
        guard !Task.isCancelled, candidate.current(), await service.available(current: candidate.current),
              !Task.isCancelled, candidate.current(), mayOffer(candidate.credential),
              ProfileStore.shared.activeID == candidate.profile else { return }
        grant = candidate
    }
}

struct UsenetRepairToggle: View {
    let capture: CredentialScopeRegistry.Capture
    @ObservedObject private var access = UsenetRepairAccess.shared
    @State private var check: Task<Void, Never>?
    @State private var unavailable = false

    var body: some View {
        if access.mayOffer(capture), ProtectedNzbControl.linkedRecovery() != nil {
            Toggle("Allow local download repair for this session", isOn: Binding(
                get: { access.grant.map(access.accepts) == true },
                set: { enabled in
                    unavailable = false
                    guard enabled else { access.disable(); return }
                    guard let candidate = access.begin(capture) else { return }
                    check = Task {
                        await access.enable(candidate)
                        guard !Task.isCancelled else { return }
                        unavailable = access.grant == nil
                        check = nil
                    }
                }))
                .disabled(check != nil)
                .onDisappear { check?.cancel(); check = nil }
            Text(unavailable ? "Local repair is unavailable. Check your server settings and try again."
                : "Choose Repair from a Usenet source menu. Each local file can be up to 8 MiB. You need the original checksum and a matching PAR2 file.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

struct UsenetRepairedCopy: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }
    let verified: UsenetDownloadRepair.Verified
    let current: ProtectedNzbControl.Current

    init(_ verified: UsenetDownloadRepair.Verified, current: @escaping ProtectedNzbControl.Current) {
        self.verified = verified
        self.current = current
    }

    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        try verifiedWrapper()
    }

    func verifiedWrapper() throws -> FileWrapper {
        guard current() else { throw CancellationError() }
        return FileWrapper(regularFileWithContents: verified.data)
    }
}

struct UsenetRepairView: View {
    let grant: UsenetRepairAccess.Grant
    let link: String
    let selection: UsenetNodeClient.Selection
    let sourceCurrent: ProtectedNzbControl.Current
    let selected: Bool
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var access = UsenetRepairAccess.shared
    @State private var original: URL?
    @State private var parity: URL?
    @State private var digest = ""
    @State private var picking = false
    @State private var choosingParity = false
    @State private var exporting = false
    @State private var verified: UsenetRepairedCopy?
    @State private var work: Task<Void, Never>?
    @State private var status: String?
    @State private var retired = OSAllocatedUnfairLock(initialState: false)

    private var active: Bool { selected && sourceCurrent() && access.accepts(grant) && !retired.withLock { $0 } }
    private var checksum: String { digest.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
    private var ready: Bool {
        active && work == nil && original != nil && parity != nil && original != parity
            && UsenetDownloadRepair.validDigest(checksum)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Repair a local download").font(.headline)
            Text("Repair checks the selected source with your saved unmetered servers. Choose two local files up to 8 MiB each. They stay on this device during repair.")
            Group {
                Button(original == nil ? "Choose damaged video…" : "Change damaged video…") {
                    choosingParity = false
                    picking = true
                }
                Button(parity == nil ? "Choose PAR2 file…" : "Change PAR2 file…") {
                    choosingParity = true
                    picking = true
                }
                TextField("Expected SHA-256 of the undamaged video", text: $digest)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .onValueChange(of: digest) { _, text in digest = String(text.prefix(128)) }
            }
            .disabled(work != nil || !active)
            if let status { Text(status).font(.caption) }
            HStack {
                Button("Cancel", role: .cancel) { close() }
                Spacer()
                if work != nil { ProgressView() }
                Button("Repair and save a copy…", action: repair).disabled(!ready)
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 380, idealWidth: 440)
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data]) { result in
            guard active else { close(); return }
            guard let url = try? result.get(), url.isFileURL else { return }
            status = nil
            if choosingParity { parity = url } else { original = url }
        }
        .fileExporter(isPresented: $exporting, document: verified, contentType: .data,
                      defaultFilename: "Repaired copy." + (verified?.verified.container ?? "data")) { result in
            verified = nil
            if case .success = result { close() }
            else { status = "Could not save the copy." }
        }
        .onValueChange(of: selected) { _, value in if !value { close() } }
        .onValueChange(of: phase) { _, value in if value == .background { close() } }
        .onValueChange(of: access.grant?.id) { _, id in if id != grant.id { close() } }
        .onDisappear { retire() }
    }

    private func close() { retire(); dismiss() }

    private func retire() {
        retired.withLock { $0 = true }
        work?.cancel()
        verified = nil
    }

    private func repair() {
        guard ready, let original, let parity, let saved = UsenetProviderStore.loadEnabledServers(ownerCapture: grant.credential),
              !saved.isEmpty, saved.allSatisfy({ $0.canConnect && $0.usage == .unmetered }) else {
            status = "Check your saved Usenet servers."
            return
        }
        let token = retired, allowed = grant.current, source = sourceCurrent
        let current: ProtectedNzbControl.Current = { !token.withLock { $0 } && source() && allowed() }
        status = nil
        work = Task {
            defer { work = nil }
            let result = await UsenetDownloadRepair.shared.repair(
                link: link, servers: saved.map(\.nntpServerURL), selection: selection, digest: checksum,
                read: { useParity, accepts in
                    guard current() else { return nil }
                    return UsenetDownloadRepair.readLocal(useParity ? parity : original, accepts: accepts)
                }, disk: { UsenetDiskAllowance.protectedRequest() }, current: current)
            guard !Task.isCancelled, current(), active else { close(); return }
            guard let result else {
                status = "No verified repair. Check the source, local files, checksum and available space."
                return
            }
            verified = UsenetRepairedCopy(result, current: current)
            exporting = true
        }
    }
}
#endif
