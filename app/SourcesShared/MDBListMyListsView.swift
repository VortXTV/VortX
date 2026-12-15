import SwiftUI

/// "My MDBList lists": pick which of your own MDBList lists show as rows on Home.
///
/// Reads with the MDBList API key the viewer already saved for ratings (Settings, Metadata). No sign in.
/// Read only by construction: choosing a list keeps its id on this device and paints a live row; hiding it
/// drops the row. Nothing here can add to, edit or delete a list on MDBList.
///
/// Cross-platform (iPhone / iPad / Mac / Apple TV): hosted in SourcesShared and reached from the Integrations
/// screen both settings screens push, so every surface gets the same picker by construction.
struct MDBListMyListsView: View {
    @ObservedObject private var model = MDBListMyListsModel.shared

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("My MDBList lists").screenTitleStyle()
                Text("Show your own MDBList lists as rows on Home. VortX reads them with the API key you saved for ratings and never changes them.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                if let quota = model.quota {
                    Label(MDBListUserLists.quotaText(quota), systemImage: "speedometer")
                        .font(Theme.Typography.label)
                        .foregroundStyle(quota.remaining == 0 ? Theme.Palette.warn : Theme.Palette.textSecondary)
                }

                content

                Text("Rows stay on this device. They refresh when you come back to VortX, at most every half hour, and whenever you tap Refresh lists. Up to \(MDBListUserLists.maxShownLists) lists show at once, with the first \(MDBListUserLists.itemCap) titles of each.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .onAppear {
            MDBListMyListsModel.shared.start()
            MDBListMyListsModel.shared.loadForPicker()
        }
        // While the picker is on screen a new key reads the lists again; once it closes, only chosen lists do.
        .onDisappear { MDBListMyListsModel.shared.pickerClosed() }
    }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .kids:
            notice(MDBListUserLists.kidsMessage)
        case .failed(let failure) where model.lists.isEmpty:
            notice(failure.message, isWarning: failure != .missingKey)
            if failure != .missingKey { refreshButton }
        case .loading where model.lists.isEmpty, .idle:
            HStack(spacing: Theme.Space.sm) {
                ProgressView()
                Text("Loading your lists")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)
            }
            .accessibilityElement(children: .combine)
        default:
            if case .failed(let failure) = model.phase {
                notice(failure.message, isWarning: true)
            }
            if let failure = model.rowFailure {
                notice(failure.message, isWarning: true)
            }
            if model.lists.isEmpty {
                notice(MDBListUserLists.noListsMessage)
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    ForEach(model.lists) { list in
                        row(for: list)
                    }
                }
            }
            refreshButton
        }
    }

    /// One list: name, title count, privacy, and a single show or hide toggle.
    @ViewBuilder private func row(for list: MDBListUserList) -> some View {
        let shown = model.isShown(list.id)
        let busy = model.loadingRows.contains(list.id)
        let full = !shown && model.remainingSlots == 0
        Button {
            model.setShown(list.id, !shown)
        } label: {
            HStack(alignment: .center, spacing: Theme.Space.md) {
                Image(systemName: shown ? "checkmark.circle.fill" : "circle")
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(shown ? Theme.Palette.accent : Theme.Palette.textTertiary)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: Theme.Space.xs) {
                    Text(list.name)
                        .font(Theme.Typography.cardTitle)
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(2)
                    HStack(spacing: Theme.Space.xs) {
                        chip(MDBListUserLists.itemCountText(list.itemCount))
                        if list.isPrivate { chip("Private") }
                    }
                    Text(statusText(shown: shown, busy: busy, full: full))
                        .font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                Spacer(minLength: 0)
                if busy { ProgressView().accessibilityHidden(true) }
            }
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
        }
        #if os(tvOS)
        .vortxCardButton()
        #else
        .buttonStyle(.plain)
        #endif
        .disabled(full)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(list.name), \(MDBListUserLists.itemCountText(list.itemCount))\(list.isPrivate ? ", private" : "")")
        .accessibilityValue(shown ? "Shown on Home" : "Not shown")
        .accessibilityHint(full ? "You already show the most lists. Hide one first." : (shown ? "Hides this row from Home." : "Shows this list as a row on Home."))
        .accessibilityAddTraits(shown ? [.isButton, .isSelected] : .isButton)
    }

    private func statusText(shown: Bool, busy: Bool, full: Bool) -> String {
        if busy { return "Loading titles" }
        if shown { return "Shown on Home. Hiding it only removes the row; your list on MDBList stays as it is." }
        if full { return "You already show \(MDBListUserLists.maxShownLists) lists. Hide one to show this one." }
        return "Not shown"
    }

    private var refreshButton: some View {
        Button {
            model.refreshNow()
        } label: {
            Label("Refresh lists", systemImage: "arrow.clockwise")
        }
        .buttonStyle(PrimaryActionStyle())
        .disabled(model.phase == .loading)
        .accessibilityHint("Reads your lists and their titles from MDBList again.")
    }

    @ViewBuilder private func chip(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, 4)
            .background(Theme.Palette.surface2, in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
    }

    @ViewBuilder private func notice(_ text: String, isWarning: Bool = false) -> some View {
        Text(text)
            .font(Theme.Typography.body)
            .foregroundStyle(isWarning ? Theme.Palette.warn : Theme.Palette.textSecondary)
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }
}
