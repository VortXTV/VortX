import SwiftUI

extension SettingsLayoutViewer {
    @MainActor static func current(_ profiles: ProfileStore, _ account: StremioAccount) -> Self? {
        Self(profileID: profiles.active?.id,
             unlocked: !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil,
             kids: profiles.active?.isKids != false || ProfileStore.activeIsKids(),
             account: account.credentialBoundaryGeneration,
             sync: CredentialScopeRegistry.shared.capture().generation)
    }
}

/// Outside the reorderable list so even a fully customised layout has a way back.
struct SettingsSectionControls<Item: SettingsSectionItem>: View {
    @Binding var layout: SettingsSectionLayout<Item>
    @Binding var showAll: Bool
    let searching: Bool
    @Environment(\.simpleViewOptions) private var options
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount

    var body: some View {
        Group {
            SimpleViewRecovery(showAll: $showAll)
            if let viewer = SettingsLayoutViewer.current(profiles, account) {
                NavigationLink {
                    SettingsSectionEditor(layout: $layout, showAll: $showAll, owner: viewer)
                        #if os(macOS)
                        .macBackAffordance(reservingSpace: true)
                        #endif
                } label: {
                    Label("Customize Settings", systemImage: "slider.horizontal.3")
                        .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                        .padding(.horizontal, Theme.Space.sm)
                        .contentShape(Rectangle())
                }
                .vortxCardButton()
            }
            if !searching, !layout.hidden.isEmpty, !options.simple {
                Button {
                    showAll.toggle()
                } label: {
                    Label(showAll ? String(localized: "Use custom layout") : String(localized: "Show all sections"),
                          systemImage: showAll ? "eye.slash" : "eye")
                        .frame(maxWidth: .infinity, minHeight: options.controlHeight(44), alignment: .leading)
                        .padding(.horizontal, Theme.Space.sm)
                        .contentShape(Rectangle())
                }
                .vortxCardButton()
            }
        }
        .font(.body.weight(.medium))
        .foregroundStyle(Theme.Palette.textPrimary)
    }
}

private struct SettingsSectionEditor<Item: SettingsSectionItem>: View {
    typealias Layout = SettingsSectionLayout<Item>

    private struct Focus: Hashable {
        let item: Item
        let edit: Layout.Edit
    }

    @Binding var layout: Layout
    @Binding var showAll: Bool
    @State private var owner: SettingsLayoutViewer
    @EnvironmentObject private var profiles: ProfileStore
    @EnvironmentObject private var account: StremioAccount
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Focus?
    @State private var pendingFocus: Focus?
    #if !os(tvOS)
    @AccessibilityFocusState private var assistive: Focus?
    #endif

    init(layout: Binding<Layout>, showAll: Binding<Bool>, owner: SettingsLayoutViewer) {
        _layout = layout
        _showAll = showAll
        _owner = State(initialValue: owner)
    }

    private var currentViewer: SettingsLayoutViewer? {
        SettingsLayoutViewer.current(profiles, account)
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if currentViewer == owner {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text("Customize Settings").font(Theme.Typography.sectionTitle)
                            .accessibilityAddTraits(.isHeader)
                        Text("Changes apply on this device. Pinned sections stay at the top. Search includes hidden sections.")
                            .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        SimpleViewLink()
                        ForEach(layout.sections(showingAll: true), id: \.self) { item in
                            row(item).id(item)
                        }
                        Button {
                            guard currentViewer == owner else { return }
                            layout.reset()
                            showAll = false
                        } label: {
                            Label("Reset Settings layout", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .padding(Theme.Space.sm)
                                .vortxSettingsCard()
                        }
                        .vortxCardButton()
                    }
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.vertical, Theme.Space.xl)
                    .frame(maxWidth: 1200, alignment: .leading)
                } else {
                    Text("This setting is no longer available.").onAppear { dismiss() }
                }
            }
            .onValueChange(of: layout) { _ in
                // Wait for the new order before scrolling to a section that changed groups.
                guard let target = pendingFocus else { return }
                pendingFocus = nil
                proxy.scrollTo(target.item, anchor: .center)
                focused = target
                #if !os(tvOS)
                assistive = target
                #endif
            }
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in
            if currentViewer != owner { dismiss() }
        }
    }

    private func row(_ item: Item) -> some View {
        let hidden = layout.hidden.contains(item)
        let pinned = layout.pinned.contains(item)
        let title = VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(item.title).font(.body.weight(.medium))
            if hidden {
                Label("Hidden", systemImage: "eye.slash")
                    .font(.caption).foregroundStyle(Theme.Palette.textSecondary)
            } else if pinned {
                Label("Pinned", systemImage: "pin.fill")
                    .font(.caption).foregroundStyle(Theme.Palette.textSecondary)
            } else if !item.mayHide {
                Text("Always visible").font(.caption).foregroundStyle(Theme.Palette.textSecondary)
            }
        }
        .accessibilityElement(children: .combine)
        let controls = HStack(spacing: Theme.Space.xs) {
            if !hidden {
                control(item, .up, String(localized: "Move up"), icon: "arrow.up")
                control(item, .down, String(localized: "Move down"), icon: "arrow.down")
                control(item, .pin, pinned ? String(localized: "Unpin") : String(localized: "Pin"))
            }
            if item.mayHide {
                control(item, .visibility, hidden ? String(localized: "Show") : String(localized: "Hide"))
            }
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.sm) {
                title.fixedSize()
                Spacer()
                controls.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                title
                controls
            }
        }
        .padding(Theme.Space.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func control(_ item: Item, _ edit: Layout.Edit, _ label: String, icon: String? = nil) -> some View {
        let enabled = layout.canEdit(item, edit)
        return Button {
            guard currentViewer == owner, layout.canEdit(item, edit) else { return }
            var updated = layout
            updated.edit(item, edit)
            pendingFocus = Focus(item: item, edit: updated.canEdit(item, edit) ? edit : .pin)
            showAll = false
            layout = updated
        } label: {
            Group {
                if let icon { Image(systemName: icon) }
                else { Text(label).font(.subheadline.weight(.semibold)) }
            }
            .padding(.horizontal, Theme.Space.xs)
            .frame(minWidth: 44, minHeight: 44)
            .vortxGlassControl(in: RoundedRectangle(cornerRadius: Theme.Radius.control, style: .continuous))
            .contentShape(Rectangle())
        }
        .vortxCardButton()
        .focused($focused, equals: Focus(item: item, edit: edit))
        #if !os(tvOS)
        .accessibilityFocused($assistive, equals: Focus(item: item, edit: edit))
        #endif
        .accessibilityLabel(item.title + ", " + label)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }
}
