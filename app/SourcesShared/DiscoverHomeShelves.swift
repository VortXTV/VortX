import SwiftUI

/// Reuse the Home board publication, profile, watch history and visibility
/// admission used by cast matches. A configured or personal catalogue is never
/// a candidate, even when its individual cards have public-looking IDs.
@MainActor private struct DiscoverHomeVisit {
    struct Key: Equatable {
        let board: CastMatchVisit.Key
        let viewer: RecommendationFeedback.Viewer
        let saved: [DiscoverDraws.Saved]
        let order: [String]
        let hidden: Set<HomeWatchKey>
        let clock: UUID
    }
    let key: Key
    let rows: [CoreBoardRow]
    let mask: RecommendationFeedback.Mask

    static func capture(_ viewer: RecommendationFeedback.Viewer, saved: [DiscoverDraws.Saved],
                        history: HomeWatchHistory, request: HomeWatchRequest?, clock: UUID) -> Self? {
        let store = HomeCatalogueStore.shared, core = CoreBridge.shared
        guard !saved.isEmpty, let visit = CastMatchVisit.capture(for: viewer),
              visit.key.owner.target == viewer.target,
              store.layout.watching.visibility != .hide || (request != nil && request == store.watchRequest)
        else { return nil }
        let hidden = CatalogPreferences.shared.hidden, layout = store.layout
        var eligible: [String: String] = [:]
        for addon in core.addons where PickTogether.publicOrigin(addon.transportUrl)
            && PickTogether.safeCatalog(addon.manifest.name)
            && core.installedSearchChoice(for: addon.transportUrl)?.explicitOnly == false {
            for catalog in addon.manifest.catalogs where catalog.permitsHome &&
                (catalog.type == "movie" || catalog.type == "series") && PickTogether.safeCatalog(catalog.id)
                && PickTogether.safeCatalog(catalog.name ?? catalog.id) {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                if !hidden.contains(key), layout.admitsCatalogue(key) { eligible[key] = catalog.type }
            }
        }
        let rows = visit.rows.filter {
            eligible[$0.id] == $0.type && !$0.pageFailed && !$0.pageIncomplete && PickTogether.safeCatalog($0.title)
        }
        guard !rows.isEmpty else { return nil }
        let key = Key(board: visit.key, viewer: viewer, saved: saved, order: rows.map(\.id),
                      hidden: history.releaseExclusions, clock: clock)
        return Self(key: key, rows: rows, mask: visit.mask)
    }

    func project() async -> DiscoverHomePage? {
        let saved = key.saved, region = key.board.region, hidden = key.hidden, rows = rows, mask = mask
        return await withTaskGroup(of: DiscoverHomePage.self) { group in
            group.addTask(priority: .utility) {
                var excluded = Set<String>()
                for value in hidden {
                    let aliases = CatalogueAdmission.aliases(type: value.type, id: value.id).union([value.id])
                    excluded.formUnion(aliases.map { value.type + ":" + $0 })
                }
                return DiscoverHomePage(saved: saved, rows: rows, region: region, now: Date()) { type, id in
                    !excluded.contains(type + ":" + id) && mask.allows(type: type, id: id)
                }
            }
            return await group.next()
        }
    }
}

extension DiscoverHomePage.Card: HomeWatchCard {}

#if os(macOS)
enum DiscoverShelfKeyboard: PreferenceKey {
    typealias Targets = DiscoverHomePage.Targets
    static let defaultValue: [Targets] = []
    static func reduce(value: inout [Targets], nextValue: () -> [Targets]) { value += nextValue() }
}
#endif

struct DiscoverHomeShelves: View {
    let owner: HomeCatalogueStore.Owner
    let isActive: Bool
    let history: HomeWatchHistory
    let request: HomeWatchRequest?
    let onOpen: (HomeSurpriseRoute) -> Void
    @Environment(\.scenePhase) private var phase
    @ObservedObject private var feedback = RecommendationFeedback.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @State private var clock = UUID()
    @State private var selection: (viewer: RecommendationFeedback.Viewer, saved: [DiscoverDraws.Saved])?
    @State private var snapshot: (key: DiscoverHomeVisit.Key, page: DiscoverHomePage)?
    @State private var reviewing: DiscoverHomePage.Row?
    #if os(macOS)
    @Environment(\.homeReleaseFocus) private var focus
    #endif

    private func visit() -> DiscoverHomeVisit? {
        guard isActive, phase == .active, owner == store.owner, let selection,
              selection.viewer == feedback.viewer else { return nil }
        return DiscoverHomeVisit.capture(selection.viewer, saved: selection.saved, history: history,
                                         request: request, clock: clock)
    }

    var body: some View {
        let current = visit()
        VStack(alignment: .leading, spacing: Theme.Space.lg) {
            if let snapshot, current?.key == snapshot.key, snapshot.page.refresh > Date() {
                ForEach(snapshot.page.rows) { row in rail(row, key: snapshot.key) }
            }
        }
        .onAppear(perform: reload)
        .onValueChange(of: feedback.viewer) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: DiscoverDraws.changed)) { _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)) { _ in clock = UUID() }
        .task(id: current?.key) {
            reviewing = nil
            guard let current else { snapshot = nil; return }
            while !Task.isCancelled {
                guard let page = await current.project(), !Task.isCancelled, visit()?.key == current.key else { return }
                snapshot = (current.key, page)
                do { try await Task.sleep(for: .seconds(max(0.1, page.refresh.timeIntervalSinceNow))) }
                catch { return }
                reviewing = nil
            }
        }
        .sheet(item: $reviewing) { row in
            if let current {
                DiscoverMatchReview(row: row) {
                    reviewing?.id == row.id && valid(row, key: current.key)
                }
            } else {
                Color.clear.onAppear { reviewing = nil }
            }
        }
    }

    private func reload() {
        reviewing = nil
        guard let viewer = feedback.viewer, store.owner == owner, viewer.target == owner.target else {
            selection = nil
            return
        }
        selection = (viewer, DiscoverDraws.local.read(for: viewer).filter(\.onHome))
    }

    private func valid(_ row: DiscoverHomePage.Row, key: DiscoverHomeVisit.Key) -> Bool {
        guard let snapshot, snapshot.key == key, snapshot.page.refresh > Date(),
              snapshot.page.rows.contains(row),
              visit()?.key == key else { return false }
        return DiscoverDraws.local.read(for: key.viewer).filter(\.onHome) == key.saved
    }

    private func open(_ card: DiscoverHomePage.Card, row: DiscoverHomePage.Row, key: DiscoverHomeVisit.Key) {
        guard let access = RandomPickUIAccess.capture(profiles: .shared, core: .shared),
              access.target == owner.target, valid(row, key: key),
              snapshot?.page.rows.first(where: { $0.id == row.id })?.cards.contains(where: { $0.focusID == card.focusID }) == true
        else { return }
        let item = MetaPreview(id: card.id, type: card.type, name: card.name, poster: nil, posterShape: nil, popularity: nil)
        onOpen(.init(item: HomeSurpriseItem(item), access: access))
    }

    private func rail(_ row: DiscoverHomePage.Row, key: DiscoverHomeVisit.Key) -> some View {
        let action = row.reviewID
        return VStack(alignment: .leading, spacing: Theme.Space.sm) {
            ViewThatFits(in: .horizontal) {
                HStack { title(row); Spacer(); review(row, key: key, id: action) }
                VStack(alignment: .leading) { title(row); review(row, key: key, id: action) }
            }
            .padding(.horizontal, Theme.Space.screenInset)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Space.md) {
                        ForEach(row.cards, id: \.focusID) { card in
                            target(card.focusID, row: row, proxy: proxy) {
                                Button { open(card, row: row, key: key) } label: { label(card) }
                                    .buttonStyle(RowFocusStyle())
                                    .accessibilityHint("Opens details")
                            }
                            .id(card.focusID)
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.vertical, Theme.Space.sm)
                }
            }
        }
        #if os(macOS)
        .preference(key: DiscoverShelfKeyboard.self, value: [row.targets])
        #elseif os(tvOS)
        .focusSection()
        #endif
    }

    private func title(_ row: DiscoverHomePage.Row) -> some View {
        Text(verbatim: row.name).sectionTitleStyle().lineLimit(2).accessibilityAddTraits(.isHeader)
    }

    private func review(_ row: DiscoverHomePage.Row, key: DiscoverHomeVisit.Key, id: String) -> some View {
        target(id, row: row) {
            Button {
                guard valid(row, key: key) else { return }
                reviewing = row
            } label: { Label("Why & share", systemImage: "square.and.arrow.up") }
            .buttonStyle(ChipButtonStyle())
            .accessibilityValue(Text(verbatim: row.name))
            .accessibilityHint("Review matching titles and preview public IDs before sharing")
        }
    }

    private func label(_ card: DiscoverHomePage.Card) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Label {
                if card.type == "series" { Text("Series") } else { Text("Movie") }
            } icon: {
                Image(systemName: card.type == "series" ? "tv" : "film")
                    .opacity(history.dims(card) ? 0.62 : 1)
            }
            .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Text(verbatim: card.name.addonDisplayText).font(Theme.Typography.cardTitle)
                .foregroundStyle(Theme.Palette.textPrimary).lineLimit(3)
        }
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
        .padding(Theme.Space.md)
        .vortxSettingsCard()
        #if os(tvOS)
        .frame(width: 340)
        #else
        .frame(width: 198)
        #endif
    }

    @ViewBuilder private func target<Content: View>(_ id: String, row: DiscoverHomePage.Row,
                                                    proxy: ScrollViewProxy? = nil,
                                                    @ViewBuilder content: () -> Content) -> some View {
        #if os(macOS)
        if let focus {
            let target = MacBrowseFocus.card(rail: row.rail, item: id)
            let active = focus.wrappedValue == target
            content().focusable().focused(focus, equals: target).macFocusRing(active)
                .onValueChange(of: active) { selected in
                    if selected { proxy?.scrollTo(id, anchor: .center) }
                }
        } else { content() }
        #else
        content()
        #endif
    }
}
