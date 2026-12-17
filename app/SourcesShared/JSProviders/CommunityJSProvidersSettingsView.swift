import SwiftUI

/// Cross-platform management for user-installed community JavaScript add-ons. The view is deliberately
/// separate from the source runtime: installing a manifest never enables execution, and the remote gate stays
/// authoritative even when the user has explicitly enabled this device.
struct CommunityJSProvidersSettingsView: View {
    @ObservedObject private var store = JSProviderStore.shared
    @State private var editingOwner: JSProviderStore.Owner?
    @State private var manifestText = ""
    @State private var statusMessage: String?
    @State private var statusIsError = false
    @State private var confirmRemoval = false
    @State private var removalTarget: JSProviderStore.SettingsTarget?
    @State private var updateTask: Task<Void, Never>?

    var body: some View {
        let target = store.settingsTarget
        let input = trimmedManifest
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("Community JavaScript add-ons").screenTitleStyle()
                Text("Only install providers from a publisher you trust. SHA-256 checks the downloaded files. It cannot verify who published them.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                card {
                    Toggle("Allow providers for this profile", isOn: Binding(
                        get: { store.userEnabled },
                        set: { allowed in store.editIfCurrent(target) { store.userEnabled = allowed } }
                    ))
                        .tint(Theme.Palette.accent)
                        .disabled(!store.userEnabled && (store.providers.isEmpty || store.isInstalling))
                    Text(store.managementStatus)
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary)
                }

                card {
                    Text("Paste a manifest URL").font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                    Text("Use a public HTTPS manifest with a SHA-256 digest for each provider. Scripts must come from the same site.")
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                    TextField("https://example.com/manifest.json", text: $manifestText, axis: .vertical)
                        .lineLimit(1...3)
                        .font(.system(size: 15, design: .monospaced))
                        .disableAutocorrection(true)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .padding(Theme.Space.sm)
                        .vortxGlassField(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
                        .disabled(store.isInstalling)
                    if store.isInstalling {
                        Button("Cancel download") { cancelUpdate() }
                            .buttonStyle(ChipButtonStyle())
                            .disabled(updateTask == nil)
                    } else {
                        if replacingManifest {
                            Text("Replacing the manifest turns off providers for this profile.")
                                .font(Theme.Typography.label)
                                .foregroundStyle(Theme.Palette.textSecondary)
                        }
                        Button { update(from: input, target: target) } label: {
                            Label(installLabel, systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(PrimaryActionStyle())
                        .disabled(trimmedManifest.isEmpty)
                    }
                    statusRow
                }

                if store.hasSavedManifest {
                    card {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(store.repoName ?? "Installed manifest")
                                    .font(Theme.Typography.cardTitle)
                                    .foregroundStyle(Theme.Palette.textPrimary)
                                Text("\(store.providers.count) installed provider\(store.providers.count == 1 ? "" : "s")")
                                    .font(Theme.Typography.label)
                                    .foregroundStyle(Theme.Palette.textTertiary)
                            }
                            Spacer()
                        }

                        ForEach(store.providers) { provider in
                            HStack(spacing: Theme.Space.sm) {
                                Image(systemName: provider.supports(mediaType: "movie") && provider.supports(mediaType: "tv")
                                      ? "film.stack" : "film")
                                    .foregroundStyle(Theme.Palette.accent)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(provider.name).font(Theme.Typography.body)
                                        .foregroundStyle(Theme.Palette.textPrimary)
                                    Text(provider.supportedTypes.joined(separator: " · "))
                                        .font(Theme.Typography.label)
                                        .foregroundStyle(Theme.Palette.textTertiary)
                                }
                                Spacer()
                            }
                            .padding(.vertical, Theme.Space.xs)
                        }

                        Button(role: .destructive) {
                            store.editIfCurrent(target) {
                                removalTarget = target
                                confirmRemoval = true
                            }
                        } label: {
                            Label("Remove manifest and providers", systemImage: "trash")
                        }
                        .buttonStyle(ChipButtonStyle())
                    }
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .disabled(store.admissionOwner == nil || editingOwner != store.admissionOwner)
        .opacity(editingOwner == store.admissionOwner ? 1 : 0)
        .onDisappear { cancelUpdate() }
        .task(id: store.admissionOwner) {
            guard !Task.isCancelled else { return }
            cancelUpdate()
            editingOwner = store.admissionOwner
            manifestText = store.manifestURLString
            statusMessage = nil
            confirmRemoval = false
            removalTarget = nil
        }
        .confirmationDialog("Remove community JavaScript add-ons?", isPresented: $confirmRemoval,
                            titleVisibility: .visible, presenting: removalTarget) { shown in
            Button("Remove", role: .destructive) {
                store.editIfCurrent(shown) {
                    cancelUpdate()
                    store.removeAll()
                    manifestText = ""
                    statusMessage = "Removed the manifest and turned off providers for this profile."
                    statusIsError = false
                }
            }
        } message: { _ in
            Text("This turns off providers and removes their downloaded files and settings for this profile.")
        }
    }

    @ViewBuilder private var statusRow: some View {
        if let statusMessage {
            Text(statusMessage)
                .font(Theme.Typography.label)
                .foregroundStyle(statusIsError ? Theme.Palette.warn : Theme.Palette.textSecondary)
        }
    }

    private var trimmedManifest: String {
        manifestText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @ViewBuilder private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) { content() }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }

    private var replacingManifest: Bool {
        !trimmedManifest.isEmpty && store.replacesSavedManifest(trimmedManifest)
    }

    private var installLabel: String {
        if !store.hasSavedManifest { return "Add manifest" }
        return replacingManifest ? "Replace manifest" : "Refresh"
    }

    private func cancelUpdate() {
        updateTask?.cancel()
        updateTask = nil
    }

    private func update(from raw: String, target: JSProviderStore.SettingsTarget?) {
        guard !raw.isEmpty, trimmedManifest == raw, let target, target == store.settingsTarget else { return }
        cancelUpdate()
        statusMessage = nil
        updateTask = Task { @MainActor in
            guard !Task.isCancelled, target == store.settingsTarget else { return }
            let result = await store.install(from: raw)
            guard !Task.isCancelled, target.owner == store.admissionOwner else { return }
            updateTask = nil
            statusMessage = result.message
            statusIsError = result.failed
            if !result.failed { manifestText = store.manifestURLString }
        }
    }
}
