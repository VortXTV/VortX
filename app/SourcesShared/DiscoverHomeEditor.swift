import SwiftUI

/// Removal here keeps the named preset available in Discover. Only its explicit
/// Delete action removes both the rule and its Home placement.
struct DiscoverHomeEditor: View {
    let owner: HomeCatalogueStore.Owner
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @State private var viewer: RecommendationFeedback.Viewer?
    @State private var saved: [DiscoverDraws.Saved] = []
    @State private var failed = false
    @FocusState private var focused: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let viewer, feedback.viewer == viewer, store.owner == owner, owner.target == viewer.target {
                Text("Discover shelves").font(Theme.Typography.cardTitle).accessibilityAddTraits(.isHeader)
                if saved.isEmpty {
                    hint("Save a set of filters in Discover to add a shelf here.")
                } else {
                    hint("Move shelves above or below each other. Removing a shelf keeps its filters in Discover.")
                    if rails.isHidden(.addonCatalogs) {
                        hint("Show add-on catalogues on Home to see your shelves.")
                    } else {
                        hint("Shelves appear above public catalogue rows when loaded titles match.")
                    }
                    let pinned = saved.filter(\.onHome)
                    ForEach(pinned + saved.filter { !$0.onHome }) { item in
                        entry(item, first: pinned.first?.id == item.id, last: pinned.last?.id == item.id,
                              viewer: viewer, previous: saved)
                    }
                }
                if failed { hint("Couldn’t change this shelf. Check the current order and try again.") }
            }
        }
        .onAppear(perform: reload)
        .onValueChange(of: feedback.viewer) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: DiscoverDraws.changed)) { _ in reload() }
    }

    private func reload() {
        viewer = store.owner == owner ? feedback.viewer : nil
        saved = viewer.map { DiscoverDraws.local.read(for: $0) } ?? []
        failed = false
    }

    private func hint(_ label: LocalizedStringKey) -> some View {
        Text(label).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func entry(_ item: DiscoverDraws.Saved, first: Bool, last: Bool,
                       viewer: RecommendationFeedback.Viewer, previous: [DiscoverDraws.Saved]) -> some View {
        func change(_ step: Int?) {
            guard store.owner == owner, feedback.viewer == viewer, owner.target == viewer.target else { return }
            let success: Bool
            if let step {
                success = DiscoverDraws.local.moveHome(item, by: step, for: viewer, replacing: previous)
            } else {
                success = DiscoverDraws.local.setHome(item, enabled: !item.onHome, for: viewer, replacing: previous)
            }
            reload()
            failed = !success
            if success { focused = item.id }
        }

        return VStack(alignment: .leading, spacing: Theme.Space.xs) {
            Text(verbatim: item.name).font(Theme.Typography.cardTitle).lineLimit(2)
            HStack(spacing: Theme.Space.xs) {
                Button { change(nil) } label: {
                    Label(item.onHome ? "Remove from Home" : "Add to Home",
                          systemImage: item.onHome ? "minus.circle" : "plus.circle")
                }
                .focused($focused, equals: item.id)
                .accessibilityValue(Text(verbatim: item.name))
                if item.onHome {
                    Button { change(-1) } label: { Image(systemName: "arrow.up").frame(minWidth: 24, minHeight: 24) }
                        .accessibilityLabel("Move up").accessibilityValue(Text(verbatim: item.name)).disabled(first)
                    Button { change(1) } label: { Image(systemName: "arrow.down").frame(minWidth: 24, minHeight: 24) }
                        .accessibilityLabel("Move down").accessibilityValue(Text(verbatim: item.name)).disabled(last)
                }
            }
            .buttonStyle(ChipButtonStyle())
        }
        .padding(.vertical, Theme.Space.xs)
        #if os(tvOS)
        .focusSection()
        #endif
    }
}
