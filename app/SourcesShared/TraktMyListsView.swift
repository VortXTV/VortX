import SwiftUI

/// "My Trakt lists": pick which of your own Trakt lists (and the ones you liked) show up as Home rows.
///
/// READ-ONLY by construction, and that is the whole design:
///   - Adding a row calls `TraktMyListsClient.importList` -> `ImportedCatalogs.register`, which writes only
///     this app's own preferences. It never writes an engine `libraryItem` or an account document.
///   - Removing a row calls `ImportedCatalogs.remove`, which removes the ROW, not the list. The list on
///     Trakt is untouched. The copy below says so plainly, because a "Remove" button that might delete the
///     user's actual Trakt list would be a genuinely frightening thing to click.
///   - There is no add-title, reorder, or rename-on-Trakt affordance here. List editing lives on Trakt;
///     library editing lives in VortX. Neither one learns about the other, so neither can overwrite it.
///
/// Cross-platform (iPhone / iPad / Mac / Apple TV): hosted in SourcesShared and reached from the
/// Integrations screen that BOTH the iOS and tvOS settings screens push, so both surfaces get this by
/// construction rather than by two copies kept in step by hand (settings parity).
struct TraktMyListsView: View {
    @State private var sessionID: TraktSessionID?
    @State private var boundaryKey = "trakt-lists-\(UUID().uuidString)"

    var body: some View {
        TraktMyListsContent(sessionID: sessionID)
            .id(sessionID)
            .onAppear {
                TraktAuthBoundary.observe(key: boundaryKey) { _ in
                    Task { @MainActor in
                        // Discard private rows immediately. A delayed callback must not
                        // clear a newer session that has already settled.
                        if sessionID != TraktAuth.storedSessionID { sessionID = nil }
                    }
                }
                sessionID = TraktAuth.storedSessionID
            }
            .onReceive(NotificationCenter.default.publisher(for: TraktAuth.sessionDidSettle)) { _ in
                sessionID = TraktAuth.storedSessionID
            }
            .onDisappear { TraktAuthBoundary.removeObserver(key: boundaryKey) }
    }
}

/// Rows, in-flight actions and messages all belong to one immutable picker identity.
private struct TraktMyListsContent: View {
    let sessionID: TraktSessionID?
    @ObservedObject private var imported = ImportedCatalogs.shared

    @State private var lists: [TraktMyListsClient.MyList] = []
    @State private var loaded = false
    @State private var adding = Set<String>()
    @State private var message: String?
    @State private var messageIsError = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Space.lg) {
                Text("My Trakt lists").screenTitleStyle()
                Text("Show your own Trakt lists, and the ones you liked, as rows on Home. VortX reads them only. Your lists stay on Trakt and your VortX library stays yours; adding a row here changes neither.")
                    .font(Theme.Typography.body)
                    .foregroundStyle(Theme.Palette.textSecondary)

                if !TraktAuth.isConfigured {
                    notice("Trakt is not available in this build.")
                } else if let sessionID, TraktAuth.storedSessionID == sessionID {
                    if let message {
                        Text(message)
                            .font(Theme.Typography.label)
                            .foregroundStyle(messageIsError ? Theme.Palette.warn : Theme.Palette.textSecondary)
                    }
                    content
                } else {
                    notice("Connect Trakt from Integrations to see your lists here.")
                }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
            .frame(maxWidth: 720, alignment: .leading)
        }
        .background(Theme.Palette.canvas.ignoresSafeArea())
        .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if !loaded {
            notice("Loading your lists…")
        } else if lists.isEmpty {
            notice("No lists found on your Trakt account yet. Lists you make or like on Trakt show up here.")
        } else {
            ForEach(TraktMyListsClient.Kind.allCasesInOrder, id: \.self) { kind in
                let group = lists.filter { $0.kind == kind }
                if !group.isEmpty {
                    VStack(alignment: .leading, spacing: Theme.Space.sm) {
                        Text(kind == .personal ? "Your lists" : "Lists you liked")
                            .font(Theme.Typography.cardTitle)
                            .foregroundStyle(Theme.Palette.textPrimary)
                        ForEach(group) { list in
                            row(for: list)
                        }
                    }
                }
            }
        }
    }

    /// One list: name, provenance chips, and a single add/remove toggle. Whether it is already a row is read
    /// live from `ImportedCatalogs`, so a row removed on the manager screen reflects here immediately.
    @ViewBuilder private func row(for list: TraktMyListsClient.MyList) -> some View {
        let isAdded = imported.catalog(withID: list.id) != nil
        let isBusy = adding.contains(list.id)

        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(list.name)
                .font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary)
                .lineLimit(2)

            HStack(spacing: Theme.Space.xs) {
                chip(list.privacyLabel)
                chip("\(list.itemCount) title\(list.itemCount == 1 ? "" : "s")")
                if list.kind == .liked { chip("by \(list.owner)") }
            }

            Button {
                if isAdded { removeRow(list) } else { adding.insert(list.id) }
            } label: {
                Label(buttonTitle(isAdded: isAdded, isBusy: isBusy),
                      systemImage: isAdded ? "minus.circle" : "plus.circle")
            }
            .buttonStyle(PrimaryActionStyle())
            .disabled(isBusy)
            .task(id: isBusy) {
                if isBusy { await addRow(list) }
            }

            if isAdded {
                Text("Showing on Home. Removing takes the row out of VortX; your list on Trakt is not changed.")
                    .font(Theme.Typography.label)
                    .foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .padding(Theme.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .vortxSettingsCard()
    }

    private func buttonTitle(isAdded: Bool, isBusy: Bool) -> String {
        if isBusy { return isAdded ? "Removing…" : "Adding…" }
        return isAdded ? "Remove row" : "Show as a row"
    }

    @ViewBuilder private func chip(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.label)
            .foregroundStyle(Theme.Palette.textTertiary)
            .padding(.horizontal, Theme.Space.xs)
            .padding(.vertical, 4)
            .vortxGlassControl(in: RoundedRectangle(cornerRadius: Theme.Radius.chip, style: .continuous))
    }

    @ViewBuilder private func notice(_ text: String) -> some View {
        Text(text)
            .font(Theme.Typography.body)
            .foregroundStyle(Theme.Palette.textSecondary)
            .padding(Theme.Space.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vortxSettingsCard()
    }

    // MARK: - Actions

    @MainActor
    private func load() async {
        guard TraktAuth.isConfigured, let sessionID, TraktAuth.storedSessionID == sessionID else { return }
        let fetched = await TraktMyListsClient.allLists(expectedSession: sessionID)
        guard !Task.isCancelled, TraktAuth.storedSessionID == sessionID else { return }
        lists = fetched
        loaded = true
    }

    /// The row's task is cancelled when the picker changes identity or disappears.
    @MainActor
    private func addRow(_ list: TraktMyListsClient.MyList) async {
        defer { adding.remove(list.id) }
        guard !Task.isCancelled, let sessionID, TraktAuth.storedSessionID == sessionID else { return }
        message = nil
        let result = await TraktMyListsClient.importList(list, expectedSession: sessionID)
        guard !Task.isCancelled, TraktAuth.storedSessionID == sessionID else { return }
        switch result {
        case .success(let catalog):
            guard ImportedCatalogs.shared.register(catalog) else { return }
            messageIsError = false
            message = "Added \"\(catalog.title)\" as a Home row with \(catalog.items.count) title\(catalog.items.count == 1 ? "" : "s")."
        case .failure(let error):
            messageIsError = true
            message = error.localizedDescription
        }
    }

    /// Remove the ROW only. `ImportedCatalogs.remove` touches this app's preferences and nothing else, so the
    /// list on Trakt is untouched by construction, not just by intent.
    private func removeRow(_ list: TraktMyListsClient.MyList) {
        guard let sessionID, TraktAuth.storedSessionID == sessionID else { return }
        ImportedCatalogs.shared.remove(id: list.id)
        messageIsError = false
        message = "Removed \"\(list.name)\" from Home. Your list on Trakt is unchanged."
    }
}

extension TraktMyListsClient.Kind {
    /// Display order for the grouped picker: your own lists before lists you liked.
    static var allCasesInOrder: [TraktMyListsClient.Kind] { [.personal, .liked] }
}
