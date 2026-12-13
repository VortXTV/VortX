import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Shared iOS/tvOS/macOS editor.  Endpoint metadata and the API key both remain Keychain-only;
/// this screen intentionally has no AppStorage fields and never renders a saved key.
struct NZBIndexerSettingsView: View {
    @State private var scope = NZBIndexerStore.captureScope()
    @State private var document = NZBIndexerStore.load()
    @State private var storeError: String?
    @State private var editing: NZBIndexerConfig?
    var body: some View {
        List {
            Section {
                Text("Search enabled Newznab indexers directly when opening a movie or episode. Their NZB results join the normal source list and next-episode search; playback uses your configured Usenet route.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let storeError { Text(storeError).font(.footnote).foregroundStyle(.red) }
            }
            Section("Indexers") {
                ForEach(document.indexers) { indexer in
                    Button { editing = indexer } label: {
                        HStack { VStack(alignment: .leading) { Text(indexer.name); Text(NZBIndexerEndpointPolicy.hostOnly(indexer.endpoint) ?? "Invalid endpoint").font(.caption).foregroundStyle(.secondary) }; Spacer(); Text(indexer.enabled ? "On" : "Off").foregroundStyle(.secondary) }
                    }
                }
                .onDelete { offsets in
                    guard NZBIndexerStore.isCurrent(scope) else { return }
                    for offset in offsets { _ = NZBIndexerStore.remove(indexerID: document.indexers[offset].id, scope: scope) }
                    reload(); CoreBridge.shared.nzbIndexerConfigurationDidChange()
                }
                Button { editing = NZBIndexerConfig(name: "NZBGeek", endpoint: "https://api.nzbgeek.info/api") } label: { Label("Add Newznab indexer", systemImage: "plus") }
            }
        }
        .navigationTitle("NZB indexers")
        // Item-driven, so the sheet always receives the indexer it was opened for. A flag plus a separately
        // set optional could present before the value landed: an empty sheet with no way to cancel.
        .sheet(item: $editing) { config in
            NZBIndexerEditor(config: config, scope: scope) { reload(); editing = nil }
        }
        .onAppear { scope = NZBIndexerStore.captureScope(); reload() }
    }
    private func reload() { document = NZBIndexerStore.load(scope: scope); storeError = NZBIndexerStore.readError(scope: scope) }
}

/// Internal rather than private so app/Tests/NZBIndexerSettingsViewChecks.swift can read its real view tree.
struct NZBIndexerEditor: View {
    let scope: NZBIndexerStore.Scope
    let config: NZBIndexerConfig; let saved: () -> Void
    @State private var name = ""; @State private var endpoint = ""; @State private var apiKey = ""; @State private var enabled = true; @State private var error: String?
    @State private var testing = false
    @State private var testReport: NZBIndexerConnectionTest.Report?
    @State private var testedDraft: TestedDraft?
    @State private var testTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    /// What a shown result was measured against. Editing the address or key hides a result that no longer applies;
    /// the key is kept only as its in-memory hash.
    private struct TestedDraft: Equatable { let endpoint: String; let typedKey: Int }
    init(config: NZBIndexerConfig, scope: NZBIndexerStore.Scope, saved: @escaping () -> Void) { self.config = config; self.scope = scope; self.saved = saved; _name = State(initialValue: config.name); _endpoint = State(initialValue: config.endpoint); _enabled = State(initialValue: config.enabled) }
    var body: some View {
        NavigationStack { Form {
            TextField("Name", text: $name); endpointField; apiKeyField
            Text("Leave the API key blank to keep the existing saved key.").font(.footnote).foregroundStyle(.secondary)
            Toggle("Enabled", isOn: $enabled)
            if let error { Text(error).foregroundStyle(.red) }
            testSection
            if NZBIndexerStore.load(scope: scope).indexers.contains(where: { $0.id == config.id }) {
                Button("Remove indexer", role: .destructive) { guard NZBIndexerStore.isCurrent(scope), NZBIndexerStore.remove(indexerID: config.id, scope: scope) != nil else { error = "Could not remove this indexer."; return }; apiKey = ""; CoreBridge.shared.nzbIndexerConfigurationDidChange(); saved(); dismiss() }
            }
        }.navigationTitle("Indexer").toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { apiKey = ""; dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() } }
        }}
        // Closing the editor (Cancel, Save, Remove or a swipe) stops a test that is still waiting on the indexer.
        .onDisappear { testTask?.cancel() }
        #if os(macOS)
        // A macOS sheet sizes to its content, and a Form in a NavigationStack has none: give it a real size.
        .formStyle(.grouped)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360)
        #endif
    }
    private func save() {
        guard NZBIndexerStore.isCurrent(scope) else { apiKey = ""; dismiss(); return }
        guard case .success = NZBIndexerEndpointPolicy.validate(endpoint) else { error = "Enter a valid HTTPS endpoint without credentials or a fragment."; return }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { error = "Enter a name."; return }
        let next = NZBIndexerConfig(id: config.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), endpoint: endpoint, enabled: enabled)
        guard NZBIndexerStore.save(next, apiKey: apiKey.isEmpty ? nil : apiKey, scope: scope) != nil else { error = "Could not securely save this indexer."; return }
        apiKey = ""; CoreBridge.shared.nzbIndexerConfigurationDidChange(); saved(); dismiss()
    }
    /// Test connection: never disabled while running, so Apple TV focus stays on it; a second press is ignored.
    @ViewBuilder private var testSection: some View {
        Section {
            Button { startTest() } label: {
                HStack(spacing: 12) {
                    Label(testing ? NZBIndexerConnectionTest.runningTitle : NZBIndexerConnectionTest.buttonTitle,
                          systemImage: "checkmark.seal")
                    if testing { Spacer(); ProgressView() }
                }
            }
            .accessibilityHint(NZBIndexerConnectionTest.buttonHint)
            if let testReport, testedDraft == currentDraft { NZBIndexerTestResultRow(report: testReport) }
        } footer: {
            Text(NZBIndexerConnectionTest.requestNote)
        }
    }
    private var currentDraft: TestedDraft { TestedDraft(endpoint: endpoint, typedKey: apiKey.hashValue) }
    private func startTest() {
        guard !testing else { return }
        let address = endpoint
        let draft = currentDraft
        // The shared rule picks the key (as on Android). A saved key is read for the request only, never shown or
        // kept, and only for the saved indexer's own site and the account and profile this page was opened under.
        let start = NZBIndexerConnectionTest.start(
            profileCurrent: NZBIndexerStore.isCurrent(scope), endpoint: address, typedKey: apiKey,
            savedEndpoint: NZBIndexerStore.load(scope: scope).indexers.first { $0.id == config.id }?.endpoint,
            savedKey: { NZBIndexerStore.apiKey(for: config.id, scope: scope) })
        error = nil
        switch start {
        case .settle(let outcome):
            show(NZBIndexerConnectionTest.Report(outcome: outcome, elapsedMilliseconds: nil, requests: []), for: draft)
        case .send(let key):
            testing = true; testReport = nil
            testTask = Task { @MainActor in
                defer { testing = false }
                guard let report = try? await NZBIndexerConnectionTest.run(endpoint: address, apiKey: key) else { return }
                show(report, for: draft)
            }
        }
    }
    private func show(_ report: NZBIndexerConnectionTest.Report, for draft: TestedDraft) {
        testReport = report; testedDraft = draft
        Self.announce(NZBIndexerConnectionTest.spokenSummary(report))
    }
    /// VoiceOver reads the result as soon as it arrives, wherever focus is.
    private static func announce(_ text: String) {
        #if os(macOS)
        AccessibilityNotification.Announcement(text).post()
        #else
        if #available(iOS 17.0, tvOS 17.0, *) { AccessibilityNotification.Announcement(text).post() }
        else { UIAccessibility.post(notification: .announcement, argument: text) }
        #endif
    }
    @ViewBuilder private var endpointField: some View {
        #if os(iOS) || os(tvOS)
        TextField("HTTPS API endpoint", text: $endpoint).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        TextField("HTTPS API endpoint", text: $endpoint)
        #endif
    }
    @ViewBuilder private var apiKeyField: some View {
        #if os(iOS) || os(tvOS)
        SecureField("API key", text: $apiKey).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        SecureField("API key", text: $apiKey)
        #endif
    }
}

/// The test's answer: what happened in plain words, what the indexer can search, and how long it took.
private struct NZBIndexerTestResultRow: View {
    let report: NZBIndexerConnectionTest.Report
    var body: some View {
        let success = report.outcome.isSuccess
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: success ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(success ? Color.green : Color.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(NZBIndexerConnectionTest.headline(report.outcome))
                if let capabilities = report.outcome.capabilities {
                    Text(NZBIndexerConnectionTest.capabilitiesLine(capabilities)).font(.footnote).foregroundStyle(.secondary)
                }
                if let elapsed = report.elapsedMilliseconds {
                    Text(NZBIndexerConnectionTest.timeTaken(milliseconds: elapsed)).font(.footnote).foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(NZBIndexerConnectionTest.spokenSummary(report))
        #if os(tvOS)
        // Lets the Apple TV remote (and VoiceOver) move onto the result to read it again.
        .focusable()
        #endif
    }
}
