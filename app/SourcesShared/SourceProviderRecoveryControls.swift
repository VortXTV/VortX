import SwiftUI

extension SourceRetryQueue.Provider {
    /// A manifest name is untrusted and a saved name can be an endpoint pasted by mistake.
    /// A numbered installation remains actionable even when it has no safe public label.
    func safeName(_ name: String) -> String {
        if name.utf8.count <= 256, name.isPublicProviderCaption, name.passesDisplayCheck({ value in
            !value.contains("/") && !value.contains("%") && !value.contains(":") &&
                value.range(of: #"[\p{L}\p{N}-][.。．｡][\p{L}\p{N}-]"#, options: .regularExpression) == nil
        }), let text = AddonSourceDisplay.lines(name: name, description: nil, filename: nil).first {
            return AddonDisplayText.isolate(String(text.withoutDisplayIsolates.prefix(48)))
        }
        switch self {
        case .addon(let slot): return String(localized: "Add-on \(slot + 1)")
        case .indexer(let slot, _): return String(localized: "Indexer \(slot + 1)")
        }
    }
}

/// Present only explicit actions for terminal failures. Closing a list retires
/// its own attempts, without cancelling a later visit to the same episode.
struct SourceProviderRetryControls: View {
    let title: String
    let episode: String?
    let onManual: @MainActor () -> Bool
    @VisibleCore private var core
    @ObservedObject private var retries = CoreBridge.shared.sourceRetries
    @ObservedObject private var connection = ConnectivityMonitor.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @Environment(\.scenePhase) private var scenePhase
    @State private var visit = UUID()

    var body: some View {
        let offers = core.failedSources(title: title, episode: episode)
        if !offers.isEmpty {
            let names = Dictionary(grouping: offers, by: \.name)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(offers) { item in
                        let ambiguous = (names[item.name]?.count ?? 0) > 1
                        let label = ambiguous ? item.name + " · " + item.id.provider.safeName("") : item.name
                        retry(item.id, label: label)
                    }
                }
                .padding(.vertical, Theme.Space.xs)
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Failed providers")
            .onDisappear { retries.cancel(visit: visit) }
            .onValueChange(of: scenePhase) { phase in if phase != .active { retries.cancel(visit: visit) } }
            .onValueChange(of: connection.isOffline) { offline in if offline { retries.cancel(visit: visit) } }
            .onValueChange(of: profiles.activeID) { _ in retries.cancel(visit: visit) }
            .onValueChange(of: profiles.needsPicker) { shown in if shown { retries.cancel(visit: visit) } }
            .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
                .receive(on: DispatchQueue.main)) { _ in retries.cancel(visit: visit) }
        }
    }

    private func retry(_ key: SourceRetryQueue.Key, label: String) -> some View {
        let busy = retries.isRunning(key)
        return Button {
            guard scenePhase == .active, connection.permitsSourceRetry, retries.canStart(key),
                  core.failedSources(title: title, episode: episode).contains(where: { $0.id == key }),
                  onManual() else { return }
            core.retrySource(key, title: title, episode: episode, visit: visit)
        } label: {
            Group {
                if connection.isOffline { Label("Offline · \(label)", systemImage: "wifi.slash") }
                else if busy { Label("Retrying \(label)…", systemImage: "hourglass") }
                else if retries.failed(key) { Label("Failed · Retry \(label)", systemImage: "arrow.clockwise") }
                else { Label("Retry \(label)", systemImage: "arrow.clockwise") }
            }
            .fixedSize()
        }
        .buttonStyle(ChipButtonStyle())
        .disabled(connection.isOffline || (!busy && !retries.canStart(key)))
        .accessibilityHint("Searches this provider again and keeps the other results.")
    }
}

extension NZBDisplayOrder {
    var label: String {
        switch self {
        case .original: String(localized: "Original")
        case .largest: String(localized: "Largest first")
        case .smallest: String(localized: "Smallest first")
        case .availability: String(localized: "Availability")
        case .status: String(localized: "Status")
        }
    }
}

struct NZBOrderControl: View {
    @ObservedObject var model: SourceListModel
    let filter: String?
    let onManual: @MainActor () -> Void
    @State private var choosing = false

    var body: some View {
        if model.quickFilterGroups.contains(where: {
            $0.id.hasPrefix("nzbindexer:") && (filter == nil || filter == $0.id) &&
            $0.addonRows.count > 1 && $0.addonRows.first?.stream.indexerEvidence != nil
        }) {
            Button { choosing = true } label: {
                Label("Usenet · \(model.nzbOrder.label)", systemImage: "arrow.up.arrow.down")
            }
            .buttonStyle(ChipButtonStyle(selected: model.nzbOrder != .original))
            .confirmationDialog("Sort within each indexer", isPresented: $choosing, titleVisibility: .visible) {
                ForEach(NZBDisplayOrder.allCases, id: \.self) { order in
                    Button(order.label) {
                        onManual()
                        model.nzbOrder = order
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Availability puts confirmed cache hits first. Status favours playback, then opened releases. Both put known failures last. Sorting leaves Play unchanged.")
            }
        }
    }
}

struct NZBReleaseSize: View {
    let bytes: Int64

    var body: some View {
        Text("Indexer size · \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))")
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}
