import SwiftUI
#if os(iOS) || os(macOS)
import UniformTypeIdentifiers
#endif
#if os(iOS)
import UIKit
#endif

/// One main-picker destination. Authentication stays on the main picker, outside this view.
@MainActor
struct ProfilePickerToolsView: View {
    let route: ProfilePickerToolsRoute
    let onClose: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    let services: ProfilePickerToolsController.Services
    @ObservedObject private var controller = ProfilePickerToolsController.shared
    @StateObject private var lifetime: ProfilePickerToolsLease
    #if os(tvOS)
    private enum Focus: Hashable { case download, repair, restore, approveRepair, confirmRestore, retryOutput, retryInput, verify, finish, cancel, diagnostics, back }
    @FocusState private var focused: Focus?
    #endif

    init(route: ProfilePickerToolsRoute, services: ProfilePickerToolsController.Services,
         onClose: @escaping () -> Void) {
        self.route = route; self.services = services; self.onClose = onClose
        _lifetime = StateObject(wrappedValue: ProfilePickerToolsLease(
            routeID: route.id, controller: ProfilePickerToolsController.shared, admission: route.admission))
    }

    var body: some View {
        GeometryReader { geometry in
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.lg) {
                        Text("Tools")
                            .font(Theme.Typography.screenTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .accessibilityAddTraits(.isHeader)
                        Text("Backups and troubleshooting, without opening a profile.")
                            .font(Theme.Typography.body)
                            .foregroundStyle(Theme.Palette.textSecondary)
                        RecentPlaybackSection(route: route)
                            .id(route.id)
                    #if !os(tvOS)
                        diagnosticsSection
                    #endif
                        accountFileActions
                    }
                    .padding(Theme.Space.xl)
                    .frame(maxWidth: 760, alignment: .leading)
                    .frame(maxWidth: .infinity)
                #if !os(macOS)
                    .frame(minHeight: geometry.size.height, alignment: .top)
                #endif
                }
            #if !os(tvOS)
                .onValueChange(of: controller.status, perform: { previous, status in
                    guard status.stage != .checkingRestore,
                          previous.stage != .checkingRestore || controller.restoreNeedsVerification else { return }
                    if status.message != nil || status.stage != .idle {
                        scroll.scrollTo("profile-tools-feedback", anchor: .center)
                    }
                })
            #endif
            }
            #if os(tvOS)
            // Keep diagnostics beside Back and above the troubleshooting and backup actions. A remote
            // should never have to cross a long stretch of nonfocusable instructions to get out.
            .safeAreaInset(edge: .top, spacing: 0) {
                HStack(spacing: Theme.Space.md) {
                    backButton
                    diagnosticsButton
                }
                .padding(.horizontal, Theme.Space.xl)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.vertical, Theme.Space.sm)
                .focusSection()
            }
            #else
            .safeAreaInset(edge: .bottom, spacing: 0) {
                backButton
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Theme.Space.xl)
                    .padding(.vertical, Theme.Space.sm)
            }
            #endif
        }
        #if os(macOS)
        // A sheet sizes itself from this view. The flexible reader and scroll view
        // need a viewport that fits inside the smallest supported app window.
        .frame(width: 640, height: 520)
        #endif
        // Explicit Back always remains available, including while a provider ignores cancellation.
        .interactiveDismissDisabled(true)
        #if os(iOS) || os(macOS)
        .background {
            if let request = controller.picker, request.routeID == route.id {
                ProfilePickerToolsFilePicker(request: request) { original, result in
                    controller.picked(original, result: result)
                }
                .id(request.id)
            }
        }
        #endif
        .onAppear {
            route.admission?.setForeground(scenePhase == .active)
            controller.present(route.id, services: services)
            #if os(tvOS)
            if !focusNextAction() { focused = preferredFocus }
            #endif
        }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)) { _ in
            controller.credentialDidChange()
        }
        .onValueChange(of: scenePhase) { phase in
            route.admission?.setForeground(phase == .active)
            controller.admissionDidChange(route: route.id, revoked: phase != .active)
        }
        #if os(tvOS)
        .onValueChange(of: controller.isBusy) { busy in
            if !busy, focused == nil || focused == .cancel {
                if !focusNextAction() { focused = preferredFocus }
            }
        }
        .onValueChange(of: controller.status.stage) { _ in focusNextAction() }
        .onValueChange(of: controller.canRetryTVInput) { ready in if ready { focusNextAction() } }
        .onValueChange(of: controller.canRetryTVOutput) { ready in if ready { focusNextAction() } }
        .onValueChange(of: controller.canVerifyRestore) { ready in if ready { focusNextAction() } }
        .onValueChange(of: controller.canFinishRestore) { ready in if ready { focusNextAction() } }
        .onExitCommand { close() }
        #endif
    }

    #if os(tvOS)
    @discardableResult
    private func focusNextAction() -> Bool {
        switch controller.status.stage {
        case .reviewRepair: focused = .approveRepair
        case .confirmRestore: focused = .confirmRestore
        default:
            if controller.canRetryTVInput { focused = .retryInput }
            else if controller.canRetryTVOutput { focused = .retryOutput }
            else if controller.canVerifyRestore, !controller.isBusy { focused = .verify }
            else if controller.canFinishRestore, !controller.isBusy { focused = .finish }
            else if controller.canCancelFileAction { focused = .cancel }
            else { return false }
        }
        return true
    }

    private var preferredFocus: Focus {
        if route.focusDiagnostics && route.diagnostics.permitsExport { return .diagnostics }
        return controller.accountActionsAvailable && !controller.isBusy ? .download : .back
    }
    #endif

    private var diagnosticsButton: some View {
        DiagnosticLogExportButton(grant: route.diagnostics)
            .disabled(!route.diagnostics.permitsExport)
            #if os(tvOS)
            .focused($focused, equals: .diagnostics)
            #endif
    }

    #if !os(tvOS)
    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Export diagnostic logs").font(Theme.Typography.eyebrow)
            diagnosticsButton
            Text(route.diagnostics.permitsExport
                ? (route.diagnostics.recoveryOnly
                    ? "Share the app version and account recovery status. Full logs are available in an unlocked profile."
                    : "Save a troubleshooting log to share with support. Review the file before sharing.")
                : "Return to the profile picker to reopen diagnostics for this account.")
                .font(Theme.Typography.label)
                .foregroundStyle(Theme.Palette.textSecondary)
        }
    }
    #endif

    private var backButton: some View {
        Button("Back") { close() }
            .buttonStyle(ChipButtonStyle())
            .accessibilityIdentifier("profile-tools-back")
            .accessibilityHint("Return to the profile picker. Any pending file action is cancelled.")
            #if os(macOS)
            .keyboardShortcut(.cancelAction)
            #elseif os(tvOS)
            .focused($focused, equals: .back)
            #endif
    }

    private var accountFileActions: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if !controller.accountActionsAvailable {
                Text(route.accountFiles.owner == nil
                    ? "Sign in from the profile picker to download, repair or restore an account backup."
                    : "Account backups are unavailable in this Tools session. Return to the profile picker and reopen Tools.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            Button { controller.begin(.download, route: route.id) } label: {
                Label("Download backup", systemImage: "arrow.down.doc")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(!controller.accountActionsAvailable || controller.isBusy)
            .accessibilityIdentifier("profile-tools-download-backup")
                    #if os(tvOS)
                    .focused($focused, equals: .download)
                    #endif
            #if os(tvOS)
            Text("Download the encrypted backup to a phone on the same trusted Wi-Fi. Keep this TV screen open.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            Text("Choose a destination folder. A new encrypted account-backup file is created and checked after saving.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #endif
            Button { controller.begin(.repair, route: route.id) } label: {
                Label("Repair backup", systemImage: "wrench.and.screwdriver")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(!controller.accountActionsAvailable || controller.isBusy)
            .accessibilityIdentifier("profile-tools-repair-backup")
                    #if os(tvOS)
                    .focused($focused, equals: .repair)
                    #endif
            #if os(tvOS)
            Text("Upload a backup of 10 MiB or less from your phone. Review the repair on this TV, then download a separate repaired copy.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #else
            Text("Choose a backup of 10 MiB or less. A supported repair is saved separately; selecting or repairing a file does not restore it.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #endif
            Button { controller.begin(.restore, route: route.id) } label: {
                Label("Restore backup", systemImage: "arrow.uturn.backward")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(ChipButtonStyle())
            .disabled(!controller.canRestore)
            .accessibilityIdentifier("profile-tools-restore-backup")
                    #if os(tvOS)
                    .focused($focused, equals: .restore)
                    #endif
            Text(controller.restoreNeedsVerification
                ? "The previous restore needs verification or local recovery. Do not upload it again."
                : "Choose a backup, review it, then confirm replacing the backup stored for the signed-in account.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            #if os(tvOS)
            phoneTransfer
            #endif
            backupFeedback
            if controller.canCancelFileAction {
                Button("Cancel file action", role: .cancel) { controller.cancel() }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityIdentifier("profile-tools-cancel-file-action")
                    #if os(tvOS)
                    .focused($focused, equals: .cancel)
                    #endif
            }
        }
        .toolsFocusSection()
    }
    private var backupFeedback: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            if let name = controller.status.selectedFilename {
                Text(name).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textPrimary)
                    #if os(iOS) || os(macOS)
                    .textSelection(.enabled)
                    #endif
            }
            if let bytes = controller.status.fileBytes {
                Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if let profiles = controller.status.profiles {
                Text("\(profiles) profiles in the prepared copy.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            if let message = controller.status.message {
                Text(message).font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityIdentifier("profile-tools-result")
            }
            switch controller.status.stage {
            case .reading, .downloading, .preparing, .saving, .restoring, .checkingRestore, .finishingRestore, .waitingForNetworkDrain, .draining:
                ProgressView(progressLabel).tint(Theme.Palette.accent)
            case .reviewRepair:
                Button(repairApprovalLabel) { controller.saveRepair(route: route.id) }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityIdentifier("profile-tools-save-repaired-copy")
                    #if os(tvOS)
                    .focused($focused, equals: .approveRepair)
                    #endif
            case .confirmRestore:
                Button("Replace account backup", role: .destructive) {
                    controller.confirmRestore(route: route.id)
                }
                .buttonStyle(ChipButtonStyle())
                .accessibilityIdentifier("profile-tools-confirm-restore")
                    #if os(tvOS)
                    .focused($focused, equals: .confirmRestore)
                    #endif
                .accessibilityHint("Uploads this selected file to replace the account backup. Local profiles are not applied by this tool.")
            default: EmptyView()
            }
            if controller.canVerifyRestore, !controller.isBusy {
                Button("Verify restore") { controller.verifyRestore(route: route.id) }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityIdentifier("profile-tools-verify-restore")
                    #if os(tvOS)
                    .focused($focused, equals: .verify)
                    #endif
                    .accessibilityHint("Checks the stored backup without uploading the selected file again.")
            }
            if controller.canFinishRestore, !controller.isBusy {
                Button("Finish loading backup") { controller.finishRestore(route: route.id) }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityIdentifier("profile-tools-finish-loading-backup")
                    #if os(tvOS)
                    .focused($focused, equals: .finish)
                    #endif
                    .accessibilityHint("Receives the stored backup through normal account recovery without uploading the file again.")
            }
        }
        .id("profile-tools-feedback")
    }

    private var progressLabel: String {
        switch controller.status.stage {
        case .reading: "Reading selected file…"
        case .downloading: "Downloading account backup…"
        case .preparing: "Preparing backup copy…"
        case .saving: "Saving and checking the new copy…"
        case .restoring: "Submitting or verifying the confirmed restore…"
        case .waitingForNetworkDrain: "Closing the phone connection before TV confirmation…"
        case .checkingRestore: "Checking retained restore status…"
        case .finishingRestore: "Loading the restored backup…"
        default: "Waiting for the previous operation to finish…"
        }
    }
    private var repairApprovalLabel: String {
        #if os(tvOS)
        "Make repaired copy available"
        #else
        "Save repaired copy"
        #endif
    }

    #if os(tvOS)
    private var phoneTransfer: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Use the same trusted Wi-Fi. This local HTTP transfer is not private from other people on that network. Account name, export time and any other outer file metadata may be visible. The backup contents remain encrypted.")
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            if let publication = controller.tvPublication {
                Image(decorative: publication.image, scale: 1)
                    .interpolation(.none).resizable().scaledToFit().frame(width: 260, height: 260)
                    .background(Color.white).accessibilityLabel("Phone backup transfer QR code")
                Text("Scan with your phone camera: " + publication.address)
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            } else if controller.status.stage == .waitingForPhone {
                ProgressView("Starting phone transfer…").tint(Theme.Palette.accent)
            }
            if controller.canRetryTVOutput {
                Button("Retry same file") { controller.retryTVOutput(route: route.id) }
                    .buttonStyle(ChipButtonStyle()).focused($focused, equals: .retryOutput)
                    .accessibilityIdentifier("profile-tools-retry-same-file")
                    .accessibilityHint("Displays a fresh QR for the exact same encrypted copy. Check and save it on your phone.")
            }
            if controller.canRetryTVInput {
                Button("Retry phone upload") { controller.retryTVInput(route: route.id) }
                    .buttonStyle(ChipButtonStyle()).focused($focused, equals: .retryInput)
                    .accessibilityIdentifier("profile-tools-retry-phone-upload")
            }
        }
    }
    #endif

    private func close() {
        route.admission?.retire()
        controller.dismiss(route.id)
        onClose()
    }
}

/// The device summary has no file picker or network dependency. Only an explicit reveal reads it.
@MainActor
private struct RecentPlaybackSection: View {
    let route: ProfilePickerToolsRoute
    // The route's original admission reads both objects. Reevaluate it even after a report is visible.
    @ObservedObject private var roster = ProfileStore.shared
    @ObservedObject private var sync = VortXSyncManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var expanded = false

    var body: some View {
        if scenePhase == .active && route.permitsPlaybackSummary {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Button {
                    guard route.permitsPlaybackSummary else { return }
                    expanded.toggle()
                } label: {
                    Label(expanded ? "Hide recent playback" : "Show recent playback", systemImage: "waveform.path.ecg")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(ChipButtonStyle())
                .accessibilityIdentifier("profile-tools-recent-playback")
                if expanded { Report(route: route) }
            }
            .toolsFocusSection()
            .onDisappear { expanded = false }
        }
    }

    private struct Report: View {
        enum Content {
            case waiting, empty, cleared, unavailable
            case loaded(RecentPlayback.Snapshot)
        }
        let route: ProfilePickerToolsRoute
        @State private var content = Content.waiting
        @State private var clearing = false

        var body: some View {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                switch content {
                case .waiting: ProgressView("Checking this device…")
                case .empty: Text("No playback summary from the last 24 hours.")
                case .cleared: Text("Playback summary cleared.")
                case .unavailable: Text("Couldn’t clear this summary. Close the player and reopen the summary.")
                case .loaded(let snapshot):
                    Text(snapshot.value.description).font(Theme.Typography.body)
                    Text("This device shows the latest summary for up to 24 hours. It contains no titles or account details.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                    Button("Clear summary", role: .destructive) { clearing = true }
                        .buttonStyle(ChipButtonStyle())
                        .disabled(clearing)
                        .accessibilityIdentifier("profile-tools-clear-playback")
                }
            }
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textPrimary)
            .task(id: clearing) {
                guard !Task.isCancelled, route.permitsPlaybackSummary else { return }
                if clearing, case let .loaded(snapshot) = content {
                    let removed = await RecentPlayback.shared.clear(snapshot)
                    guard !Task.isCancelled, route.permitsPlaybackSummary else { return }
                    content = removed ? .cleared : .unavailable
                } else {
                    let latest = await RecentPlayback.shared.read()
                    guard !Task.isCancelled, route.permitsPlaybackSummary else { return }
                    guard let latest, latest.expires > Date() else { content = .empty; return }
                    content = .loaded(latest)
                    do { try await Task.sleep(for: .seconds(max(0, latest.expires.timeIntervalSinceNow))) }
                    catch { return }
                    guard !Task.isCancelled else { return }
                    content = .empty
                    RecentPlayback.shared.removeExpired()
                }
            }
        }
    }
}

#if os(iOS) || os(macOS)
/// A distinct view identity owns each system picker callback. It never looks up a newer request
/// when a provider returns late. Directory selection creates no bytes until the worker's fenced save.
private struct ProfilePickerToolsFilePicker: View {
    let request: ProfilePickerToolsController.Picker
    let completion: (ProfilePickerToolsController.Picker, Result<[URL], Error>) -> Void
    @State private var isPresented = true

    @ViewBuilder var body: some View {
        let types: [UTType] = request.purpose == .destination ? [.folder] : [.json, .data]
        if #available(iOS 17, macOS 14, *) {
            Color.clear.frame(width: 0, height: 0)
                .fileImporter(isPresented: $isPresented, allowedContentTypes: types,
                    allowsMultipleSelection: false,
                    onCompletion: { result in completion(request, result) },
                    onCancellation: { completion(request, .success([])) })
        } else {
            #if os(iOS)
            Color.clear.frame(width: 0, height: 0)
                .sheet(isPresented: $isPresented, onDismiss: { completion(request, .success([])) }) {
                    LegacyProfilePickerDocumentDialog(types: types) { urls in
                        completion(request, .success(urls))
                        isPresented = false
                    }
                }
            #endif
        }
    }
}

#if os(iOS)
/// iOS 16's SwiftUI importer has no cancellation callback.
private struct LegacyProfilePickerDocumentDialog: UIViewControllerRepresentable {
    let types: [UTType]
    let completion: @MainActor ([URL]) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(completion: completion) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIDocumentPickerViewController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let completion: @MainActor ([URL]) -> Void
        init(completion: @escaping @MainActor ([URL]) -> Void) { self.completion = completion }
        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            completion(urls)
        }
        func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) { completion([]) }
    }
}
#endif
#endif

private extension View {
    @ViewBuilder func toolsFocusSection() -> some View {
        #if os(tvOS)
        self.focusSection()
        #else
        self
        #endif
    }
}
