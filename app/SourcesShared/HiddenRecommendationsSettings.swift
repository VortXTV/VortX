import SwiftUI

/// Only generated rails receive an action. Its captured viewer survives SwiftUI menu delays,
/// and the undo belongs to the containing page even when the last card in a rail disappears.
struct RecommendationNotice: Identifiable {
    let id = UUID()
    let undo: RecommendationFeedback.Undo?
}

@MainActor struct RecommendationActions {
    let viewer: RecommendationFeedback.Viewer
    let notice: Binding<RecommendationNotice?>

    init?(_ viewer: RecommendationFeedback.Viewer?, notice: Binding<RecommendationNotice?>) {
        guard let viewer else { return nil }
        self.viewer = viewer
        self.notice = notice
    }

    func hide(_ item: MetaPreview) {
        let feedback = RecommendationFeedback.shared
        guard viewer == feedback.viewer else { return }
        notice.wrappedValue = .init(undo: feedback.hide(item, for: viewer))
    }
}

private enum RecommendationActionsKey: EnvironmentKey {
    static let defaultValue: RecommendationActions? = nil
}

extension EnvironmentValues {
    var recommendationActions: RecommendationActions? {
        get { self[RecommendationActionsKey.self] }
        set { self[RecommendationActionsKey.self] = newValue }
    }
}

extension View {
    @MainActor @ViewBuilder
    func recommendationMenu(_ action: (() -> Void)?) -> some View {
        if let action {
            contextMenu {
                Button(action: action) { Label("Not interested", systemImage: "hand.thumbsdown") }
            }
            .accessibilityAction(named: Text("Not interested"), action)
        } else { self }
    }

    @MainActor func recommendationNotice(_ notice: Binding<RecommendationNotice?>) -> some View {
        alert(item: notice) { event in
            guard let undo = event.undo else {
                return Alert(title: Text("Couldn’t update recommendations"),
                             message: Text("Check your profile and try again."))
            }
            return Alert(title: Text("Hidden from recommendations"),
                         message: Text("You can restore hidden titles in Settings on this device."),
                         primaryButton: .default(Text("Undo")) {
                             if !RecommendationFeedback.shared.undo(undo) { notice.wrappedValue = .init(undo: nil) }
                         }, secondaryButton: .cancel(Text("Done")))
        }
    }
}

struct HiddenRecommendationsSettings: View {
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @State private var viewer: RecommendationFeedback.Viewer?
    @State private var failed = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var rowLayout: AnyLayout {
        dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Space.sm))
            : AnyLayout(HStackLayout(spacing: Theme.Space.sm))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Space.md) {
                Text("Hidden recommendations").screenTitleStyle()
                if let viewer, viewer == feedback.viewer {
                    Text("Keep up to 100 titles out of this profile’s recommendations on this device. Search, Library and your lists are unchanged.")
                        .foregroundStyle(Theme.Palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    let revision = feedback.revision
                    let entries = feedback.entries(for: viewer)
                    if entries.isEmpty {
                        Text("No hidden recommendations").font(.headline)
                            #if os(tvOS)
                            .focusable()
                            #endif
                    }
                    ForEach(entries) { entry in
                        Button {
                            failed = !feedback.restore(entry, for: viewer, expectedRevision: revision)
                        } label: {
                            rowLayout {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: entry.name).font(.headline)
                                        .fixedSize(horizontal: false, vertical: true)
                                    Text(entry.type == "movie" ? "Movie" : "Series").font(.subheadline)
                                }
                                if !dynamicTypeSize.isAccessibilitySize { Spacer(minLength: 4) }
                                Label("Restore", systemImage: "arrow.uturn.backward")
                                    .font(.body.weight(.medium))
                                    .fixedSize(horizontal: !dynamicTypeSize.isAccessibilitySize, vertical: true)
                            }
                            .multilineTextAlignment(.leading)
                            .frame(maxWidth: .infinity, minHeight: 44)
                            .padding(Theme.Space.sm)
                            .vortxSettingsCard()
                        }
                        .vortxCardButton()
                        .privacySensitive()
                        .accessibilityHint("Show this title in recommendations again")
                    }
                } else {
                    Text("Choose an adult profile to manage hidden recommendations.")
                        #if os(tvOS)
                        .focusable()
                        #endif
                }
            }
            .frame(maxWidth: 940, alignment: .leading)
            .foregroundStyle(Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.screenInset)
            .padding(.vertical, Theme.Space.xl)
        }
        .onAppear { viewer = feedback.viewer }
        .alert("Couldn’t update recommendations", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Check your profile and try again.") }
    }
}

extension MetaPreview {
    var recommendationIdentity: [String] { [type, id] }
}

extension RecommendationFeedback {
    /// Keep the unfiltered models intact for explicit smart collections, pins and restores.
    func visibleInterests(_ model: ForYouRowsModel, store: ForYouStore) -> [ForYouRowsModel.Row] {
        guard let mask, store.ready, let profile = ProfileStore.shared.activeID, store.profileID == profile else { return [] }
        let rows = model.interestRows
        let current = model.interestRowItems(from: rows, profileID: profile, interests: store.interests)
        return zip(rows, current).compactMap { row, items in
            let filtered = mask.visible(items)
            guard !filtered.isEmpty else { return nil }
            return .init(id: row.id, eyebrow: row.eyebrow, title: row.title, items: filtered)
        }
    }

    func visibleSuggestions(_ suggestions: HomeTaste.Visible) -> HomeTaste.Visible {
        guard let mask else { return .init() }
        var result = HomeTaste.Visible()
        result.top = mask.visible(suggestions.top)
        if let rail = suggestions.watched {
            let items = mask.visible(rail.items)
            if !items.isEmpty {
                let title = items.first == rail.items.first ? rail.title : String(localized: "Because You Watched")
                result.watched = CuratedCollection(id: rail.id, title: title, items: items)
            }
        }
        return result
    }
}
