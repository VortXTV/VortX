import Combine
import SwiftUI
import UniformTypeIdentifiers

private extension LocalThemeVisit {
    @MainActor static var current: Self? {
        guard !ProfileStore.shared.needsPicker, let selection = LegacyWatchOwnership.captureApplicationEpoch(),
              let viewer = ProfileStore.shared.sourceBadgeViewer,
              LegacyWatchOwnership.applicationEpochIsCurrent(selection) else { return nil }
        return Self(key: viewer.key, owner: viewer.epoch, selection: selection)
    }

    @MainActor static func refresh() {
        guard let visit = current, let choice = visit.load() else {
            ThemeManager.shared.localAppearance = nil
            return
        }
        ThemeManager.shared.localAppearance = LocalThemeFile.appearance(choice) {
            LegacyWatchOwnership.applicationEpochIsCurrent(visit.selection)
                && CredentialScopeRegistry.shared.ownerMark().epoch == visit.owner
        }
    }
}

/// Observe account replacement independently of the active profile. The owner
/// profile has the same UUID in every account.
struct LocalThemeHost: ViewModifier {
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared
    @ObservedObject private var theme = ThemeManager.shared

    func body(content: Content) -> some View {
        content
            .tint(theme.accent)
            .onAppear { LocalThemeVisit.refresh() }
            .onValueChange(of: LocalThemeVisit.current) { _ in LocalThemeVisit.refresh() }
            .onReceive(NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange)
                .merge(with: NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote))
                .receive(on: RunLoop.main)) { _ in
                LocalThemeVisit.refresh()
            }
    }
}

struct LocalThemeSettings: View {
    @ObservedObject private var theme = ThemeManager.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var account = VortXSyncManager.shared

    var body: some View {
        Group {
            if let visit = LocalThemeVisit.current {
                LocalThemeEditor(visit: visit).id(visit)
            } else {
                Text("Open a profile to import a theme.")
            }
        }
        #if os(iOS)
        .navigationTitle("Theme file")
        #else
        .padding(.top, 36)
        #endif
    }
}

private struct LocalThemeEditor: View {
    let visit: LocalThemeVisit
    @ObservedObject private var theme = ThemeManager.shared
    @State private var choosing = false
    @State private var request: URL?
    @State private var draft: ThemeFileResult?

    var body: some View {
        Form {
            Section {
                Button {
                    guard visit == LocalThemeVisit.current else { return }
                    draft = nil
                    choosing = true
                } label: {
                    Label("Choose theme file", systemImage: "doc.badge.plus")
                }
                .disabled(request != nil)
                if request != nil { ProgressView("Reading theme…") }
                if theme.imported != nil {
                    Button("Reset to profile appearance") { save(nil) }
                        .disabled(request != nil)
                }
            } header: {
                Text(theme.imported == nil ? String(localized: "Profile appearance") : String(localized: "Imported theme in use"))
            } footer: {
                Text("Choose a local JSON theme up to 64 KB. Colours and text size apply only to this profile on this device. Corners, shadows and web styles stay unchanged.")
            }
            if case .refused(let refusal)? = draft {
                Text(verbatim: ThemeFileCopy.message(refusal))
            } else if case .accepted(let input, let notes)? = draft {
                let choice = LocalThemeFile.native(input)
                Section("Preview") {
                    Text(verbatim: input.name).font(.headline)
                    LocalThemeExample(choice: choice)
                    ForEach(notes, id: \.self) { note in
                        Text(verbatim: ThemeFileCopy.message(note)).font(.callout)
                    }
                    if choice.colors.accentBright != input.colors.accentBright {
                        Text("The glow uses the accent colour to keep button labels readable.").font(.callout)
                    }
                    Button("Apply theme") { save(choice) }
                    Button("Cancel", role: .cancel) { draft = nil }
                }
            }
        }
        .formStyle(.grouped)
        .tint(.primary)
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.json]) { result in
            guard visit == LocalThemeVisit.current else { return }
            switch result {
            case .success(let url): request = url
            case .failure(let error):
                if (error as? CocoaError)?.code != .userCancelled { draft = .refused(.unreadable) }
            }
        }
        .task(id: request) {
            guard let url = request, visit == LocalThemeVisit.current else { return }
            let parsed = await Task.detached(priority: .userInitiated) { LocalThemeFile.read(url) }.value
            guard !Task.isCancelled, request == url, visit == LocalThemeVisit.current else { return }
            request = nil
            draft = parsed
        }
        .onDisappear {
            request = nil
            draft = nil
        }
    }

    private func save(_ choice: ThemeFileTheme?) {
        guard visit.save(choice, current: LocalThemeVisit.current) else { return }
        LocalThemeVisit.refresh()
        draft = nil
    }
}

private struct LocalThemeExample: View {
    let choice: ThemeFileTheme

    var body: some View {
        let sample = LocalThemeFile.appearance(choice) { true }
        VStack(alignment: .leading, spacing: 12) {
            Text("Continue watching")
                .font(.system(size: 18 * CGFloat(sample.textScale), weight: .semibold))
                .foregroundStyle(Theme.Palette.textPrimary)
            VStack(alignment: .leading, spacing: 12) {
                Text("App text size  ·  \(Int((sample.textScale * 100).rounded()))%")
                    .font(.system(size: 15 * CGFloat(sample.textScale)))
                    .foregroundStyle(Theme.Palette.textSecondary)
                ProgressView(value: 0.6).tint(sample.playerAccent)
                    .padding(8)
                    .background(Color(.sRGB, red: 20 / 255, green: 17 / 255, blue: 16 / 255), in: Capsule())
                Label("Play", systemImage: "play.fill")
                    .font(.system(size: 15 * CGFloat(sample.textScale), weight: .bold))
                    .foregroundStyle(sample.onAccent)
                    .padding(.horizontal, 20).padding(.vertical, 8)
                    .background(sample.accent, in: Capsule())
                    .padding(4)
                    .overlay(Capsule().stroke(sample.focusRing, lineWidth: 2))
            }
            .padding(12)
            .background(sample.surface1, in: RoundedRectangle(cornerRadius: 12))
        }
        .padding(16)
        .background(sample.canvas, in: RoundedRectangle(cornerRadius: 16))
    }
}
