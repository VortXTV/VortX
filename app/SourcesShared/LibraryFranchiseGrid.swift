import SwiftUI

/// The same control stays in place while the poster layout changes. A stale
/// Collections screen cannot change the next viewer's Library.
@MainActor private struct LibraryFranchiseButton: View {
    let viewer: LibraryFranchises.Viewer
    var ticket: CurationReadTicket?
    @ObservedObject private var library = LibraryFranchises.shared

    var body: some View {
        let grouped = library.groupedFor == viewer
        Button {
            guard ticket?.isCurrent != false else { return }
            library.toggle(for: viewer)
        } label: {
            Label(grouped ? "Show flat Library" : "Group films by series",
                  systemImage: grouped ? "square.grid.3x3" : "square.stack")
        }
        .buttonStyle(ChipButtonStyle(selected: grouped))
        .padding(.horizontal, Theme.Space.screenInset)
        .accessibilityHint("Applies to films identified in Details for this viewer.")
    }
}

/// The existing Collections destination controls the same display choice.
/// No automatic entry is added to the viewer's editable collections.
@MainActor struct LibraryFranchiseSetting: View {
    let ticket: CurationReadTicket
    @VisibleCore private var core
    @EnvironmentObject private var profiles: ProfileStore
    @ObservedObject private var library = LibraryFranchises.shared

    var body: some View {
        if ticket.isCurrent, let viewer = LibraryFranchises.Viewer.current(),
           ticket.lifetime.profileID == viewer.profile {
            let items = core.usesNativeProfileState || profiles.activeUsesEngineHistory
                ? core.library?.catalog ?? [] : profiles.libraryItems
            if !library.sections(items, viewer: viewer, key: { ($0.id, $0.type) }).isEmpty {
                LibraryFranchiseButton(viewer: viewer, ticket: ticket)
            }
        }
    }
}

/// Reuse the platform's original poster grid, focus callbacks, menus and
/// navigation. The caller has already applied its sort and every active filter.
@MainActor struct LibraryFranchiseGrid<Item, Grid: View>: View {
    let items: [Item]
    let key: (Item) -> (id: String, type: String)
    let grid: ([Item]) -> Grid
    @ObservedObject private var library = LibraryFranchises.shared

    var body: some View {
        let viewer = LibraryFranchises.Viewer.current()
        let sections = viewer.map { library.sections(items, viewer: $0, key: key) } ?? []
        if let viewer, !sections.isEmpty {
            LibraryFranchiseButton(viewer: viewer)
        }
        if let viewer, library.groupedFor == viewer, !sections.isEmpty {
            ForEach(sections) { section in
                Text(verbatim: section.name)
                    .font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.top, Theme.Space.md)
                grid(section.items)
            }
        } else {
            grid(items)
        }
    }
}
