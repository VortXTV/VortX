import SwiftUI

/// A filtered Home row can lend its already displayed page while the original
/// visit is still admitted. A preference carries no search, transport or loader.
struct HomeReleasePage: Equatable, Sendable {
    let origin: ObjectIdentifier
    let count: Int
    let read: @MainActor @Sendable () -> [CoreMeta]?

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.origin == rhs.origin && lhs.count == rhs.count }
}

enum HomeReleasePages: PreferenceKey {
    static let defaultValue: [String: HomeReleasePage] = [:]
    static func reduce(value: inout [String: HomeReleasePage], nextValue: () -> [String: HomeReleasePage]) {
        value.merge(nextValue(), uniquingKeysWith: { _, next in next })
    }
}

#if os(macOS)
private enum HomeReleaseFocusKey: EnvironmentKey {
    static var defaultValue: FocusState<MacBrowseFocus?>.Binding? { nil }
}

extension EnvironmentValues {
    var homeReleaseFocus: FocusState<MacBrowseFocus?>.Binding? {
        get { self[HomeReleaseFocusKey.self] }
        set { self[HomeReleaseFocusKey.self] = newValue }
    }
}

enum HomeReleaseKeyboard: PreferenceKey {
    static let rail = "\u{1F}releases"
    static let defaultValue: [String] = []
    static func reduce(value: inout [String], nextValue: () -> [String]) {
        value += nextValue()
    }
}
#endif

@MainActor struct HomeReleaseVisit {
    struct Key: Equatable {
        let owner: HomeCatalogueStore.Owner
        let registry, layout, clock: UUID
        let generations: [String: String]
        let sources: [String]
        let filtered: [String: HomeReleasePage]
        let selection, history: UInt64
        let excluded: Set<HomeWatchKey>
        let zone: TimeZone
    }

    let key: Key
    let sources: [HomeReleases.Source]

    static func capture(owner: HomeCatalogueStore.Owner, presentation: HomeCataloguePresentation? = nil,
                        history: HomeWatchHistory, watchRequest: HomeWatchRequest?,
                        filtered: [String: HomeReleasePage], clock: UUID) -> Self? {
        let store = HomeCatalogueStore.shared, core = CoreBridge.shared
        guard store.owner == owner, !HomeRailPreferences.shared.isHidden(.addonCatalogs),
              let board = core.currentHomeReleaseBoard else { return nil }
        let layout = store.layout
        guard !layout.releaseSources.isEmpty,
              layout.watching.visibility != .hide || watchRequest == store.watchRequest else { return nil }
        let hidden = CatalogPrefsStore.hidden(), disabled = ProfileStore.activeDisabledAddons()
        let visible = presentation ?? HomeCataloguePresentation(board: core.boardRows, layout: layout,
                                                                hidden: hidden, demand: core.homeCatalogueDemand)
        let requested = visible.releaseIDs(layout: layout, expanded: store.window.expanded)
        guard !requested.isEmpty else { return nil }
        var installed: [String: String] = [:]
        for addon in core.addons where !disabled.contains(ProfileAddonPreferencesPolicy.identity(addon.transportUrl)) {
            for catalog in addon.manifest.catalogs where catalog.permitsHome && (catalog.type == "movie" || catalog.type == "series") {
                let key = CatalogLayoutKey.make(base: addon.transportUrl, type: catalog.type, id: catalog.id)
                guard !hidden.contains(key) else { continue }
                let row = HomeCatalogueLayout.catalogue(key)
                if layout.releaseSources.contains(row) { installed[row] = catalog.type }
            }
        }
        var generations: [String: String] = [:]
        var borrowed: [String: HomeReleasePage] = [:]
        let sources = requested.compactMap { id -> HomeReleases.Source? in
            guard let type = installed[id] else { return nil }
            if let row = visible.rows[id] {
                guard row.type == type, board.admits(row) else { return nil }
                generations[id] = row.pageGeneration
                return .init(row: id, type: type, items: row.items)
            }
            guard let page = filtered[id], let items = page.read(), !items.isEmpty else { return nil }
            borrowed[id] = page
            return .init(row: id, type: type, items: Array(history.visible(items).prefix(12)))
        }
        guard !sources.isEmpty else { return nil }
        let key = Key(owner: owner, registry: board.registry, layout: store.revision, clock: clock,
                      generations: generations,
                      sources: sources.map(\.row), filtered: borrowed, selection: store.releaseRevision,
                      history: store.watchRevision, excluded: history.releaseExclusions, zone: .current)
        return Self(key: key, sources: sources)
    }
}

struct HomeReleaseRail: View {
    let owner: HomeCatalogueStore.Owner
    let presentation: HomeCataloguePresentation
    let history: HomeWatchHistory
    let watchRequest: HomeWatchRequest?
    let filtered: [String: HomeReleasePage]
    let onOpen: (HomeSurpriseRoute) -> Void
    @Environment(\.scenePhase) private var phase
    @State private var clock = UUID()
    @State private var snapshot: (key: HomeReleaseVisit.Key, releases: HomeReleases)?
    #if os(macOS)
    @Environment(\.homeReleaseFocus) private var focus
    #endif

    private func visit(_ projection: HomeCataloguePresentation? = nil) -> HomeReleaseVisit? {
        guard phase == .active else { return nil }
        return HomeReleaseVisit.capture(owner: owner, presentation: projection, history: history,
                                        watchRequest: watchRequest, filtered: filtered, clock: clock)
    }

    var body: some View {
        let current = visit(presentation)
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            if let snapshot, snapshot.key == current?.key, snapshot.releases.refresh > Date(),
               !snapshot.releases.cards.isEmpty {
                rail(snapshot.releases.cards, key: snapshot.key)
            }
        }
        .task(id: current?.key) {
            guard let current else { snapshot = nil; return }
            await refresh(current)
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in clock = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in clock = UUID() }
    }

    /// Wait only until the next actual release or civil midnight. A change of viewer,
    /// visible rows, watch history or clock cancels both the local projection and its timer.
    private func refresh(_ input: HomeReleaseVisit) async {
        let key = input.key, sources = input.sources, history = history
        while !Task.isCancelled {
            let now = Date()
            let result = await withTaskGroup(of: HomeReleases.self) { group in
                group.addTask(priority: .utility) {
                    HomeReleases(sources: sources, history: history, now: now, zone: key.zone)
                }
                return await group.next()
            }
            guard let result, !Task.isCancelled, visit()?.key == key else { return }
            snapshot = (key, result)
            do { try await Task.sleep(for: .seconds(max(0.1, result.refresh.timeIntervalSinceNow))) }
            catch { return }
        }
    }

    private func open(_ card: HomeReleases.Card, key: HomeReleaseVisit.Key) {
        guard let snapshot, snapshot.key == key, snapshot.releases.refresh > Date(),
              snapshot.releases.cards.contains(where: { $0.focusID == card.focusID && $0.row == card.row }),
              let access = RandomPickUIAccess.capture(profiles: .shared, core: .shared),
              visit()?.key == key else { return }
        let preview = MetaPreview(id: card.id, type: card.type, name: card.name,
                                  poster: nil, posterShape: nil, popularity: nil)
        onOpen(.init(item: HomeSurpriseItem(preview), access: access))
    }

    private func rail(_ cards: [HomeReleases.Card], key: HomeReleaseVisit.Key) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text("Latest releases").sectionTitleStyle()
                .padding(.horizontal, Theme.Space.screenInset)
                .accessibilityAddTraits(.isHeader)
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(alignment: .top, spacing: Theme.Space.md) {
                        ForEach(cards, id: \.focusID) { card in
                            button(card, key: key, proxy: proxy).id(card.focusID)
                        }
                    }
                    .padding(.horizontal, Theme.Space.screenInset)
                    .padding(.vertical, Theme.Space.sm)
                }
            }
        }
        #if os(macOS)
        .preference(key: HomeReleaseKeyboard.self, value: cards.map(\.focusID))
        #elseif os(tvOS)
        .focusSection()
        #endif
    }

    @ViewBuilder private func button(_ card: HomeReleases.Card, key: HomeReleaseVisit.Key,
                                     proxy: ScrollViewProxy) -> some View {
        let day = card.today ? Text("Today") : Text("Yesterday")
        let kind = card.type == "series" ? Text("Series") : Text("Movie")
        let action = Button { open(card, key: key) } label: {
            VStack(alignment: .leading, spacing: Theme.Space.sm) {
                day.font(Theme.Typography.label).foregroundStyle(Theme.Palette.accent)
                Text(verbatim: card.name).font(Theme.Typography.cardTitle)
                    .foregroundStyle(Theme.Palette.textPrimary).lineLimit(3)
                Label { kind } icon: {
                    Image(systemName: card.type == "series" ? "tv" : "film")
                        .opacity(history.dims(card) ? 0.62 : 1)
                }
                .font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            }
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
            .padding(Theme.Space.md).vortxSettingsCard()
            #if os(tvOS)
            .frame(width: 340)
            #else
            .frame(width: 198)
            #endif
        }
        .buttonStyle(RowFocusStyle())
        .accessibilityLabel(Text(verbatim: card.name))
        .accessibilityValue(Text("\(kind), \(day)"))
        .accessibilityHint("Opens details")
        .posterTitleMenu(type: card.type, id: card.id, title: card.name)
        .posterTrailerWhile {
            guard let snapshot else { return false }
            return snapshot.key == key && snapshot.releases.refresh > Date() && visit()?.key == key
                && snapshot.releases.cards.contains { $0.focusID == card.focusID && $0.row == card.row }
        }
        #if os(macOS)
        if let focus {
            let target = MacBrowseFocus.card(rail: HomeReleaseKeyboard.rail, item: card.focusID)
            let selected = focus.wrappedValue == target
            action.focusable().focused(focus, equals: target).macFocusRing(selected)
                .onValueChange(of: selected) { active in
                    if active { proxy.scrollTo(card.focusID, anchor: .center) }
                }
        } else { action }
        #else
        action
        #endif
    }
}
