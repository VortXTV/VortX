import Combine
import SwiftUI

extension SimpleViewVisit {
    @MainActor static func current(_ profiles: ProfileStore, _ account: StremioAccount) -> Self? {
        guard SettingsLayoutViewer.current(profiles, account) != nil,
              let selection = LegacyWatchOwnership.captureApplicationEpoch(),
              let viewer = profiles.sourceBadgeViewer,
              LegacyWatchOwnership.applicationEpochIsCurrent(selection) else { return nil }
        return Self(key: viewer.key, owner: viewer.epoch, selection: selection,
                    account: account.credentialBoundaryGeneration,
                    binding: CredentialScopeRegistry.shared.capture().generation)
    }

    static let changed = Notification.Name("SimpleViewOptionsChanged")

    @MainActor func apply(_ options: SimpleViewOptions, replacing original: SimpleViewOptions,
                          profiles: ProfileStore, account: StremioAccount) -> Bool {
        let saved = save(options, replacing: original, current: Self.current(profiles, account))
        NotificationCenter.default.post(name: Self.changed, object: nil)
        return saved
    }
}

extension EnvironmentValues {
    @Entry var simpleViewVisit: SimpleViewVisit?
    @Entry var simpleViewOptions = SimpleViewOptions()
    @Entry var viewerGradient = SimpleViewOptions.Gradient.off
}

/// A single reader per window. Never remount a navigation stack or the player to apply a preference.
struct SimpleViewHost: ViewModifier {
    let effects: Bool
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var sync: VortXSyncManager
    @EnvironmentObject private var theme: ThemeManager
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage(VisualEffects.glassKey) private var glass = VisualEffects.auto
    @State private var revision = 0

    func body(content: Content) -> some View {
        let _ = (revision, sync.accountRestoreState)
        let visit = SimpleViewVisit.current(profiles, account)
        let options = visit?.load() ?? SimpleViewOptions()
        let gradient = options.visibleGradient(
            highContrast: contrast == .increased, reduceTransparency: reduceTransparency,
            effects: effects && VisualEffects.glass(stored: glass, reduced: VisualEffects.reducedForAuto),
            importedTheme: theme.imported != nil, oled: theme.oled)
        content
            .environment(\.simpleViewVisit, visit)
            .environment(\.simpleViewOptions, options)
            .environment(\.viewerGradient, gradient)
            .onReceive(NotificationCenter.default.publisher(for: SimpleViewVisit.changed)
                .merge(with: NotificationCenter.default.publisher(for: LegacyWatchOwnership.sessionDidChange),
                       NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote))
                .receive(on: RunLoop.main)) { _ in revision &+= 1 }
    }
}

private extension SimpleViewOptions.Typeface {
    var design: Font.Design? {
        switch self {
        case .standard: nil
        case .rounded: .rounded
        case .serif: .serif
        }
    }
}

struct ViewerTypography: ViewModifier {
    @Environment(\.simpleViewOptions) private var options
    @Environment(\.dynamicTypeSize) private var size
    @Environment(\.defaultMinListRowHeight) private var rowHeight
    @Environment(\.controlSize) private var controlSize

    func body(content: Content) -> some View {
        let enlarge = options.comfortable && [.mini, .small, .regular].contains(controlSize)
        let sized = content
            .controlSize(enlarge ? .large : controlSize)
            .dynamicTypeSize(options.readableSize(size))
            .environment(\.defaultMinListRowHeight, options.comfortable ? max(56, rowHeight) : rowHeight)
        if #available(iOS 16.1, *) {
            sized.fontDesign(options.typeface.design)
        } else {
            sized.font(options.typeface.design.map { .system(.body, design: $0) })
        }
    }
}

extension SimpleViewOptions.Gradient {
    // Keep small labels readable with every built-in accent, including Crimson.
    var tint: Color? {
        switch self {
        case .off: nil
        case .dusk: Color(red: 0.14, green: 0.055, blue: 0.145)
        case .ocean: Color(red: 0.015, green: 0.095, blue: 0.135)
        }
    }
}

private struct ViewerBackground: ViewModifier {
    @Environment(\.viewerGradient) private var gradient

    func body(content: Content) -> some View {
        content.overlay {
            if let dark = gradient.tint {
                LinearGradient(colors: [dark, dark.opacity(0.55), .clear],
                               startPoint: .bottomLeading, endPoint: .topTrailing)
                    .allowsHitTesting(false).accessibilityHidden(true)
            }
        }
    }
}

extension View {
    /// Apply only to an existing background, never over text, controls or video.
    func viewerBackground() -> some View { modifier(ViewerBackground()) }
}

struct SimpleViewLink: View {
    @Environment(\.simpleViewOptions) private var options
    @Environment(\.simpleViewVisit) private var visit

    var body: some View {
        if let visit {
            NavigationLink {
                SimpleViewEditor(owner: visit)
                    #if os(macOS)
                    .macBackAffordance(reservingSpace: true)
                    #endif
            } label: {
                Label("Simple view and layout", systemImage: "textformat.size")
                    .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                    .contentShape(Rectangle())
            }
            .vortxCardButton()
        }
    }
}

/// These actions live above the customizable list, including while its search field has text.
struct SimpleViewRecovery: View {
    @Binding var showAll: Bool
    @Environment(\.simpleViewVisit) private var visit
    @Environment(\.simpleViewOptions) private var options
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @State private var failed = false

    var body: some View {
        if let visit, options.simple {
            Button {
                guard visit == SimpleViewVisit.current(profiles, account) else { return }
                showAll.toggle()
            } label: {
                Label(showAll ? String(localized: "Back to Simple view") : String(localized: "All settings"),
                      systemImage: showAll ? "arrow.backward" : "list.bullet")
                    .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                    .padding(.horizontal, Theme.Space.sm)
                    .contentShape(Rectangle())
            }
            .vortxCardButton()
            Button {
                var restored = options
                restored.simple = false
                failed = !visit.apply(restored, replacing: options, profiles: profiles, account: account)
                if !failed { showAll = false }
            } label: {
                Label("Turn off Simple view", systemImage: "arrow.counterclockwise")
                    .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                    .padding(.horizontal, Theme.Space.sm)
                    .contentShape(Rectangle())
            }
            .vortxCardButton()
            if failed { Text("Settings changed. Please try again.") }
        }
    }
}

private struct SimpleViewEditor: View {
    @State private var owner: SimpleViewVisit
    @Environment(\.simpleViewVisit) private var visit
    @Environment(\.simpleViewOptions) private var options
    @Environment(\.viewerGradient) private var gradient
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @State private var failed = false

    init(owner: SimpleViewVisit) { _owner = State(initialValue: owner) }

    var body: some View {
        ScrollView {
            if visit == owner {
                VStack(alignment: .leading, spacing: Theme.Space.md) {
                    Text("Simple view and layout")
                        .font(Theme.Typography.sectionTitle).accessibilityAddTraits(.isHeader)
                    Text("These choices apply to this profile on this device.")
                        .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                    preview
                    appearance
                    PortableSetupButton(owner: owner)
                    if failed { Text("Settings changed. Please try again.") }
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, Theme.Space.screenInset)
                .padding(.vertical, Theme.Space.xl)
                .frame(maxWidth: 1100, alignment: .leading)
            } else {
                Text("This setting is no longer available.").onAppear { dismiss() }
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
    }

    private var preview: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Simple view").font(.headline).accessibilityAddTraits(.isHeader)
            Text("See essential and pinned sections first. All settings and search still include every available section.")
            Text("Animated previews, network use and background work stay the same. Your poster, badge and playback choices stay in place.")
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            Button {
                if save(\.simple, !options.simple) { dismiss() }
            } label: {
                Label(options.simple ? String(localized: "Turn off Simple view") : String(localized: "Apply Simple view"),
                      systemImage: options.simple ? "arrow.counterclockwise" : "checkmark")
                    .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                    .contentShape(Rectangle())
            }
            .vortxCardButton()
            .accessibilityHint("Animated previews, network use and background work stay the same.")
        }
        .padding(Theme.Space.md)
        .vortxSettingsCard()
    }

    private var appearance: some View {
        VStack(alignment: .leading, spacing: Theme.Space.md) {
            Text("Reading and layout").font(.headline).accessibilityAddTraits(.isHeader)
            Picker("Typeface", selection: binding(\.typeface)) {
                Text("Default").tag(SimpleViewOptions.Typeface.standard)
                Text("Rounded").tag(SimpleViewOptions.Typeface.rounded)
                Text("Serif").tag(SimpleViewOptions.Typeface.serif)
            }
            Toggle("Comfortable sizing", isOn: binding(\.comfortable))
            Picker("Background gradient", selection: binding(\.gradient)) {
                Text("Off").tag(SimpleViewOptions.Gradient.off)
                Text("Dusk").tag(SimpleViewOptions.Gradient.dusk)
                Text("Ocean").tag(SimpleViewOptions.Gradient.ocean)
            }
            if options.gradient != .off, gradient == .off {
                Text("Gradients pause for OLED Black, imported themes, reduced effects and accessibility settings.")
                    .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            }
            #if os(iOS)
            Toggle("Top navigation in compact windows", isOn: binding(\.compactTop))
            Text("Move the tab bar above the content on phones and narrow iPad windows. Wide iPad windows already use top navigation.")
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            #elseif os(tvOS)
            Toggle("Extra TV edge space", isOn: binding(\.safeMargins))
            Text("Move menus and controls farther from the corners of the screen.")
                .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
            #endif
        }
        .padding(Theme.Space.md)
        .vortxSettingsCard()
    }

    private func binding<Value>(_ key: WritableKeyPath<SimpleViewOptions, Value>) -> Binding<Value> {
        Binding(get: { options[keyPath: key] }, set: { _ = save(key, $0) })
    }

    private func save<Value>(_ key: WritableKeyPath<SimpleViewOptions, Value>, _ value: Value) -> Bool {
        var new = options
        new[keyPath: key] = value
        failed = !owner.apply(new, replacing: options, profiles: profiles, account: account)
        return !failed
    }
}

#if os(iOS)
/// The compact list pushes the same settings sections as the full form, with their original owners.
struct SimpleSettingsPage<Rows: View>: View {
    let owner: SimpleViewVisit
    let title: String
    let available: Bool
    @ViewBuilder let rows: () -> Rows
    @Environment(\.simpleViewVisit) private var visit
    @Environment(\.simpleViewOptions) private var options
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount

    var body: some View {
        Form {
            if available, options.simple, visit == owner, owner == SimpleViewVisit.current(profiles, account) {
                rows()
            } else {
                Text("This setting is no longer available.").onAppear { dismiss() }
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .listRowSpacing(0)
        .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}
#endif
