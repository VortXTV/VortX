import SwiftUI

/// The optional account import lives in Integrations. Pasted manifests use the same confirmed
/// installer as an individual add-on and do not require a Stremio account.
struct StremioImportView: View {
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Import from Stremio").screenTitleStyle()

                card {
                    Text("Already use Stremio?").font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text("Sign in to VortX, then open Settings → Integrations → Stremio to import your add-ons, library and history. You can also paste add-on links below without connecting Stremio.")
                        .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                }

                card {
                    Text("Add several add-ons at once").font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    AddonManifestBatchForm()
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }

    @ViewBuilder private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) { content() }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }
}

/// The draft and any retry belong to the viewer who entered the first link. A successful
/// install moves the registry generation, so recheck the editor, not the previous list order.
@MainActor struct AddonManifestBatch {
    let owner: CoreBridge.NativeAddonEditTarget
    let text: String
    var summary: String?
    var hasFailures = false

    func install(using core: CoreBridge) async -> AddonManifestBatch? {
        var seen = Set<String>()
        var added = 0, existing = 0
        var failed: [String] = []
        var reasons: [String] = []
        for line in text.split(whereSeparator: \.isNewline) {
            let link = line.trimmingCharacters(in: .whitespaces)
            guard !link.isEmpty, seen.insert(canonicalAddonIdentity(link) ?? link).inserted else { continue }
            guard !Task.isCancelled, core.nativeAddonEditorIsCurrent(owner) else { return nil }
            let receipt = await core.installAddonConfirmed(urlString: link)
            guard !Task.isCancelled, core.nativeAddonEditorIsCurrent(owner) else { return nil }
            switch receipt {
            case .installed: added += 1
            case .alreadyInstalled: existing += 1
            case .failed(_, let message):
                failed.append(link)
                if !reasons.contains(message) { reasons.append(message) }
            }
        }
        var lines: [String] = []
        if added > 0 { lines.append("Added \(added) add-on\(added == 1 ? "" : "s").") }
        if existing > 0 { lines.append("\(existing) already installed.") }
        if !failed.isEmpty {
            lines.append("\(failed.count) could not be added. Only failed links remain in the field.")
            lines += reasons
        }
        return .init(owner: owner, text: failed.joined(separator: "\n"),
                     summary: lines.joined(separator: " "), hasFailures: !failed.isEmpty)
    }
}

@MainActor struct AddonManifestBatchForm: View {
    @EnvironmentObject private var core: CoreBridge
    @ObservedObject private var profiles = ProfileStore.shared
    @State private var draft: AddonManifestBatch?
    @State private var work: Task<Void, Never>?

    var body: some View {
        // Keep cancellation on one stable container. A retry removes the summary while the form stays visible.
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if !profiles.needsPicker, let editor = core.captureNativeAddonEditTarget(requirePublishedOrder: false) {
                let shown = draft.flatMap { core.nativeAddonEditorIsCurrent($0.owner) ? $0 : nil }
                Text("Paste one add-on manifest link per line. JavaScript provider lists are not supported.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
                TextField("https://…/manifest.json", text: Binding(
                    get: { shown?.text ?? "" },
                    set: { text in
                        guard work == nil, core.nativeAddonEditorIsCurrent(editor) else { return }
                        draft = AddonManifestBatch(owner: editor, text: text)
                    }
                ), axis: .vertical)
                    .lineLimit(3...10)
                    .font(.system(size: 15, design: .monospaced))
                    .disableAutocorrection(true)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .keyboardType(.URL)
                    #endif
                    .padding(Theme.Space.sm)
                    .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                    .disabled(work != nil)
                Button {
                    guard work == nil, let shown, draft?.text == shown.text,
                          core.nativeAddonEditorIsCurrent(shown.owner) else { return }
                    work = Task { @MainActor in
                        let receipt = await shown.install(using: core)
                        guard !Task.isCancelled else { return }
                        work = nil
                        draft = receipt
                    }
                } label: {
                    Label(work != nil ? "Installing…" : "Install add-ons",
                          systemImage: "square.and.arrow.down.on.square")
                }
                .buttonStyle(PrimaryActionStyle())
                .disabled(work != nil || (shown?.text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if let shown, let summary = shown.summary, work == nil {
                    Text(summary).font(Theme.Typography.label)
                        .foregroundStyle(shown.hasFailures ? Theme.Palette.warn : Theme.Palette.textSecondary)
                }
            } else {
                Text("Switch to the profile that manages these add-ons to import links.")
                    .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .onReceive(profiles.$pickedThisLaunch.dropFirst()) { picked in if !picked { clear() } }
        .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)) { _ in clear() }
        .onDisappear { clear() }
    }

    private func clear() {
        work?.cancel()
        work = nil
        draft = nil
    }
}
