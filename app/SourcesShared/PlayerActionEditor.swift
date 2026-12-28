import SwiftUI

struct PlayerActionSettings: View {
    @AppStorage(PlayerActionLayout.key) private var layout = PlayerActionLayout()

    static var canEdit: Bool {
        let profiles = ProfileStore.shared
        return profiles.active?.isKids == false && !ProfileStore.activeIsKids() &&
            !profiles.needsPicker && profiles.pickerPresentation().pinChallenge == nil
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Customize player controls").font(Theme.Typography.sectionTitle)
                PlayerActionEditor(layout: $layout)
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 1100, alignment: .leading)
        }
        .foregroundStyle(Theme.Palette.textPrimary)
        .background(Theme.Palette.canvas.ignoresSafeArea())
    }
}

/// Settings and the touch / desktop in-player panel share the same editor and immediate changes.
struct PlayerActionEditor: View {
    @Binding var layout: PlayerActionLayout
    @ObservedObject private var profiles = ProfileStore.shared
    @FocusState private var focused: PlayerBarAction?

    var body: some View {
        if PlayerActionSettings.canEdit {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                Text("Changes apply on this device. Only controls available for the current video appear.")
                    .font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                group(layout.toolbar, toolbar: true)
                group(layout.more, toolbar: false)
                Button {
                    guard PlayerActionSettings.canEdit else { return }
                    layout.reset()
                } label: {
                    Label("Reset player controls", systemImage: "arrow.counterclockwise")
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .padding(Theme.Space.xs)
                        .vortxSettingsCard()
                }
                .vortxCardButton()
            }
        }
    }

    private func group(_ actions: [PlayerBarAction], toolbar: Bool) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(toolbar ? String(localized: "On toolbar") : String(localized: "More controls"))
                .font(.headline).accessibilityAddTraits(.isHeader)
            if toolbar {
                Text(preview).font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                Text(moreHint).font(.subheadline).foregroundStyle(Theme.Palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(actions, id: \.self) { action in
                row(action, toolbar: toolbar)
            }
        }
    }

    private var preview: String {
        if layout.toolbar.isEmpty { return String(localized: "Only essential controls") }
        return layout.toolbar.map(\.title).joined(separator: "  ›  ")
    }

    private var moreHint: String {
        switch layout.platform {
        case .television: String(localized: "Find these controls under the gear in the player.")
        case .touch: String(localized: "Find these controls under More player options at the top of the screen.")
        case .desktop: String(localized: "Find these controls under More on the player toolbar.")
        }
    }

    private func row(_ action: PlayerBarAction, toolbar: Bool) -> some View {
        let name = Label(action.title, systemImage: action.icon).font(.body.weight(.medium))
        let buttons = HStack(spacing: Theme.Space.xs) {
            move(action, earlier: true)
            move(action, earlier: false)
            toggle(action, toolbar: toolbar)
        }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: Theme.Space.sm) {
                name.fixedSize()
                Spacer()
                buttons.fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                name
                buttons
            }
        }
        .padding(.horizontal, Theme.Space.sm).padding(.vertical, Theme.Space.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private func move(_ action: PlayerBarAction, earlier: Bool) -> some View {
        let change: PlayerActionLayout.Edit = earlier ? .earlier : .later
        let title = earlier ? String(localized: "Move up") : String(localized: "Move down")
        let enabled = layout.canEdit(action, change)
        return Button {
            guard PlayerActionSettings.canEdit else { return }
            layout.edit(action, change)
            if !layout.canEdit(action, change) { focused = action }
        } label: {
            Image(systemName: earlier ? "arrow.up" : "arrow.down")
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .vortxCardButton()
        .accessibilityLabel(action.title + ", " + title)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
    }

    private func toggle(_ action: PlayerBarAction, toolbar: Bool) -> some View {
        let title = toolbar ? String(localized: "Move to More") : String(localized: "Show on toolbar")
        return Button {
            guard PlayerActionSettings.canEdit else { return }
            layout.edit(action, .toggle)
            focused = action
        } label: {
            Text(title).font(.subheadline.weight(.semibold)).multilineTextAlignment(.center)
                .padding(.horizontal, Theme.Space.xs)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .vortxCardButton()
        .focused($focused, equals: action)
        .accessibilityLabel(action.title + ", " + title)
    }
}
