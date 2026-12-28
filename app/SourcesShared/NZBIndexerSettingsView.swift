import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Shared iOS/tvOS/macOS editor.  Endpoint metadata and the API key both remain Keychain-only;
/// this screen intentionally has no AppStorage fields and never renders a saved key.
struct NZBIndexerSettingsView: View {
    @ObservedObject private var activity = NZBIndexerActivity.session
    // A retained settings screen must drop totals even when no new search completes.
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @State private var scope = NZBIndexerStore.captureScope()
    @State private var document = NZBIndexerStore.load()
    @State private var storeError: String?
    @State private var editing: NZBIndexerConfig?
    var body: some View {
        let activityByID = activity.snapshot(scope: scope, revision: document.revision)
        List {
            Section {
                Text("Search enabled Newznab indexers directly when opening a movie or episode. Their NZB results join the normal source list and next-episode search; playback uses your configured Usenet route.")
                    .font(.footnote).foregroundStyle(.secondary)
                if let storeError { Text(storeError).font(.footnote).foregroundStyle(.red) }
            }
            Section("Indexers") {
                ForEach(document.indexers) { indexer in
                    Button { editing = indexer } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(indexer.name)
                                Text(NZBIndexerEndpointPolicy.hostOnly(indexer.endpoint) ?? "Invalid endpoint")
                                    .font(.caption).foregroundStyle(.secondary)
                                if let counts = activityByID[indexer.id] {
                                    Text("This session · Completed \(counts.completed) · Results \(counts.results) · Failed \(counts.failures)")
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let quota = counts.quota { NZBQuotaLine(quota: quota) }
                                }
                            }
                            Spacer()
                            Text(indexer.enabled ? "On" : "Off").foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    guard NZBIndexerStore.isCurrent(scope) else { return }
                    var revision = document.revision
                    for offset in offsets {
                        guard let next = NZBIndexerStore.remove(indexerID: document.indexers[offset].id, scope: scope,
                                                               expectedRevision: revision) else { break }
                        revision = next.revision
                    }
                    reload(); CoreBridge.shared.nzbIndexerConfigurationDidChange()
                }
                Button { editing = NZBIndexerConfig(name: "NZBGeek", endpoint: "https://api.nzbgeek.info/api") } label: { Label("Add Newznab indexer", systemImage: "plus") }
            }
            Section {
                Text("Limits appear when an indexer reports them during a search or a connection test. Other apps may use the same allowance.")
                Text("To save requests, choose a supported single search mode. If you reach a limit, wait for the reset before trying again.")
            }
            .font(.footnote).foregroundStyle(.secondary)
        }
        .navigationTitle("NZB indexers")
        // Item-driven, so the sheet always receives the indexer it was opened for. A flag plus a separately
        // set optional could present before the value landed: an empty sheet with no way to cancel.
        .sheet(item: $editing, onDismiss: reload) { config in
            NZBIndexerEditor(config: config, scope: scope, revision: document.revision) { reload(); editing = nil }
        }
        .onAppear { scope = NZBIndexerStore.captureScope(); reload() }
    }
    private func reload() { document = NZBIndexerStore.load(scope: scope); storeError = NZBIndexerStore.readError(scope: scope) }
}

/// Internal rather than private so app/Tests/NZBIndexerSettingsViewChecks.swift can read its real view tree.
struct NZBIndexerEditor: View {
    @State private var scope: NZBIndexerStore.Scope
    @State private var revision: Int
    let config: NZBIndexerConfig; let saved: () -> Void
    @State private var name = ""; @State private var endpoint = ""; @State private var apiKey = ""; @State private var enabled = true; @State private var error: String?
    @State private var testing = false
    @State private var mode: NZBSearchMode
    @State private var testReport: NZBIndexerConnectionTest.Report?
    @State private var draftRevision = 0
    @State private var testTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    init(config: NZBIndexerConfig, scope: NZBIndexerStore.Scope, revision: Int, saved: @escaping () -> Void) {
        self.config = config; self.saved = saved
        _scope = State(initialValue: scope); _revision = State(initialValue: revision)
        _name = State(initialValue: config.name); _endpoint = State(initialValue: config.endpoint)
        _enabled = State(initialValue: config.enabled); _mode = State(initialValue: config.searchPlan?.mode ?? .auto)
    }
    private func tracked(_ field: Binding<String>) -> Binding<String> {
        Binding(get: { field.wrappedValue }, set: { value in
            guard field.wrappedValue != value else { return }
            testTask?.cancel()
            draftRevision += 1
            testReport = nil
            field.wrappedValue = value
        })
    }
    private var support: NZBSearchSupport {
        if let testReport {
            guard testReport.outcome.isSuccess else { return .init() }
            return testReport.outcome.capabilities?.support ?? .init()
        }
        guard draftRevision == 0, !testing else { return .init() }
        return config.searchPlan?.support ?? .init()
    }
    var body: some View {
        NavigationStack { Form {
            TextField("Name", text: $name); endpointField; apiKeyField
            Text("Leave the API key blank to keep the existing saved key.").font(.footnote).foregroundStyle(.secondary)
            Toggle("Enabled", isOn: $enabled)
            if let error { Text(error).foregroundStyle(.red) }
            testSection
            Section {
                Picker("Search mode", selection: $mode) {
                    Text("Auto").tag(NZBSearchMode.auto)
                    Text("IMDb ID only").tag(NZBSearchMode.id).disabled(!support.permits(.id))
                    Text("Title only").tag(NZBSearchMode.title).disabled(!support.permits(.title))
                    Text("Both").tag(NZBSearchMode.both).disabled(!support.permits(.both))
                }
            } footer: {
                if !support.permits(mode) || support == NZBSearchSupport() {
                    Text("Auto uses the default search. Test the connection to unlock supported modes.")
                } else {
                    switch mode {
                    case .auto: Text("Try a movie or episode search first, then a title search if needed.")
                    case .title: Text("Search by title once. Episodes include the season and episode number.")
                    case .id: Text("Skip titles without a supported IMDb ID.")
                    case .both: Text("Search by IMDb ID when supported and by title. Uses up to two searches.")
                    }
                    if mode == .id || mode == .both {
                        if !support.movieID { Text("IMDb search is available for episodes only.") }
                        if !support.episodeID { Text("IMDb search is available for movies only.") }
                    }
                }
            }
            NZBFormatPreviewSection()
            if NZBIndexerStore.load(scope: scope).indexers.contains(where: { $0.id == config.id }) {
                Button("Remove indexer", role: .destructive) { guard NZBIndexerStore.remove(indexerID: config.id, scope: scope, expectedRevision: revision) != nil else { error = "Could not remove this indexer."; return }; apiKey = ""; CoreBridge.shared.nzbIndexerConfigurationDidChange(); saved(); dismiss() }
            }
        }.navigationTitle("Indexer").toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("Cancel") { apiKey = ""; dismiss() } }
            ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(!support.permits(mode)) }
        }}
        // Closing the editor (Cancel, Save, Remove or a swipe) stops a test that is still waiting on the indexer.
        .onDisappear { testTask?.cancel() }
        #if os(macOS)
        // A macOS sheet sizes to its content, and a Form in a NavigationStack has none: give it a real size.
        .formStyle(.grouped)
        .frame(minWidth: 460, idealWidth: 520, minHeight: 360)
        #endif
        .vortxDialogSurface()
    }
    private func save() {
        guard NZBIndexerStore.isCurrent(scope) else { apiKey = ""; dismiss(); return }
        guard NZBIndexerStore.isCurrent(scope, revision: revision) else {
            error = String(localized: "Indexer settings changed. Close and reopen the editor.")
            return
        }
        guard case .success = NZBIndexerEndpointPolicy.validate(endpoint) else { error = "Enter a valid HTTPS endpoint without credentials or a fragment."; return }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { error = "Enter a name."; return }
        guard support.permits(mode) else { return }
        var next = NZBIndexerConfig(id: config.id, name: name.trimmingCharacters(in: .whitespacesAndNewlines), endpoint: endpoint, enabled: enabled)
        if mode != .auto { next.searchPlan = NZBSearchPlan(mode: mode, support: support) }
        guard NZBIndexerStore.save(next, apiKey: apiKey.isEmpty ? nil : apiKey, scope: scope, expectedRevision: revision) != nil else { error = "Could not securely save this indexer."; return }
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
            if let testReport {
                NZBIndexerTestResultRow(report: testReport)
                if let quota = testReport.quota, NZBIndexerActivity.permits(scope) {
                    NZBQuotaLine(quota: quota)
                        #if os(tvOS)
                        .focusable()
                        #endif
                }
            }
        } footer: {
            Text(NZBIndexerConnectionTest.requestNote)
        }
    }
    private func startTest() {
        guard !testing else { return }
        let address = endpoint
        let draft = draftRevision
        // The shared rule picks the key (as on Android). A saved key is read for the request only, never shown or
        // kept, and only for the saved indexer's own site and the account and profile this page was opened under.
        let start = NZBIndexerConnectionTest.start(
            profileCurrent: NZBIndexerStore.isCurrent(scope, revision: revision), endpoint: address, typedKey: apiKey,
            savedEndpoint: NZBIndexerStore.load(scope: scope).indexers.first { $0.id == config.id }?.endpoint,
            savedKey: { NZBIndexerStore.apiKey(for: config.id, scope: scope, expectedRevision: revision) })
        error = nil
        switch start {
        case .settle(let outcome):
            show(NZBIndexerConnectionTest.Report(outcome: outcome, elapsedMilliseconds: nil, requests: []), for: draft)
        case .send(let key):
            testing = true; testReport = nil
            testTask = Task { @MainActor in
                defer { testing = false }
                guard let report = try? await NZBIndexerConnectionTest.run(endpoint: address, apiKey: key, isCurrent: {
                    NZBIndexerStore.isCurrent(scope, revision: revision) && draft == draftRevision
                }), NZBIndexerStore.isCurrent(scope, revision: revision) else { return }
                show(report, for: draft)
            }
        }
    }
    private func show(_ report: NZBIndexerConnectionTest.Report, for draft: Int) {
        guard draft == draftRevision, NZBIndexerStore.isCurrent(scope) else { return }
        testReport = report
        // A test using typed credentials belongs only to this draft. A test of the
        // unchanged saved credentials can also update this indexer's last report.
        if draft == 0, apiKey.isEmpty, let quota = report.quota,
           NZBIndexerStore.load(scope: scope).indexers.contains(where: { $0 == config }) {
            NZBIndexerActivity.session.observe(quota, scope: scope, revision: revision, id: config.id,
                                               isCurrent: { NZBIndexerStore.isCurrent(scope, revision: revision) })
        }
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
        TextField("HTTPS API endpoint", text: tracked($endpoint)).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        TextField("HTTPS API endpoint", text: tracked($endpoint))
        #endif
    }
    @ViewBuilder private var apiKeyField: some View {
        #if os(iOS) || os(tvOS)
        SecureField("API key", text: tracked($apiKey)).textInputAutocapitalization(.never).autocorrectionDisabled()
        #else
        SecureField("API key", text: tracked($apiKey))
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

private struct NZBQuotaLine: View {
    let quota: NZBQuota

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if quota.limited { Text("Indexer request limit reached") }
            if let remaining = quota.remaining, let limit = quota.limit {
                Text("Requests remaining · \(remaining) of \(limit)")
            } else if let remaining = quota.remaining {
                Text("Requests remaining · \(remaining)")
            } else if let limit = quota.limit {
                Text("Request limit · \(limit)")
            }
            if let reset = quota.reset {
                Text("Reported reset · \(reset.formatted(date: .abbreviated, time: .shortened))")
            }
            if let retry = quota.retryAfter {
                Text("Try again after \(retry.formatted(date: .abbreviated, time: .shortened))")
            }
            Text("Last report · \(quota.observed.formatted(date: .abbreviated, time: .shortened))")
                .foregroundStyle(.secondary)
        }
        .font(.caption)
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }
}

private struct NZBFormatPreviewSection: View {
    @State private var preview = NZBFormatPreview()

    var body: some View {
        Section {
            Toggle("Provider", isOn: $preview.provider)
            Toggle("Title", isOn: $preview.title)
            Toggle("Description", isOn: $preview.description)
            VStack(alignment: .leading, spacing: 4) {
                let lines = preview.lines
                if lines.isEmpty { Text("Choose a field to preview.") }
                ForEach(lines, id: \.self) { line in Text(verbatim: line) }
            }
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)
            #if os(tvOS)
            .focusable()
            #endif
        } header: {
            Text("Source preview")
        } footer: {
            Text("Sample text only. Preview choices stay here and use no requests.")
        }
    }
}
