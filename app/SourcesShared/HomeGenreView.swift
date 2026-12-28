import SwiftUI

private enum HomeGenreHistoryKey: EnvironmentKey {
    static let defaultValue = HomeWatchHistory()
}

extension EnvironmentValues {
    var homeGenreHistory: HomeWatchHistory {
        get { self[HomeGenreHistoryKey.self] }
        set { self[HomeGenreHistoryKey.self] = newValue }
    }
}

#if os(macOS)
private enum HomeGenreFocusKey: EnvironmentKey {
    static var defaultValue: FocusState<MacBrowseFocus?>.Binding? { nil }
}

extension EnvironmentValues {
    var homeGenreFocus: FocusState<MacBrowseFocus?>.Binding? {
        get { self[HomeGenreFocusKey.self] }
        set { self[HomeGenreFocusKey.self] = newValue }
    }
}

/// Publish focus targets only. The visible page owns the provider metadata.
enum HomeGenreKeyboard: PreferenceKey {
    static let defaultValue: [String: [String]] = [:]
    static func reduce(value: inout [String: [String]], nextValue: () -> [String: [String]]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
    static func header(_ row: String) -> String { "\u{1F}open:" + row }
    static func item(_ meta: CoreMeta) -> String { "\u{1F}title:" + meta.type + ":" + meta.id }
}

private struct HomeGenreTarget: ViewModifier {
    let row: String
    let item: String
    var proxy: ScrollViewProxy?
    @Environment(\.homeGenreFocus) private var focus

    func body(content: Content) -> some View {
        if let focus {
            let target = MacBrowseFocus.card(rail: HomeCataloguePresentation.genreRail(row), item: item)
            let selected = focus.wrappedValue == target
            content.focusable().focused(focus, equals: target)
                .macFocusRing(selected)
                .onValueChange(of: selected) { active in
                    if active { proxy?.scrollTo(item, anchor: .center) }
                }
        } else { content }
    }
}
#endif

/// Keep the configured endpoint in memory only. Each page retains the original viewer,
/// registry generation, row and layout revision through dispatch and publication.
@MainActor private struct HomeGenreVisit {
    let row: String
    let filter: HomeCatalogueLayout.Genre
    let owner: HomeCatalogueStore.Owner
    let revision: UUID
    let generation: UUID
    let reader: CoreBridge.NativePlaybackReadCapability
    let source: HomeGenreCatalogues.Entry
    let results = HomeGenreResults()

    var current: Bool {
        let store = HomeCatalogueStore.shared
        guard !source.isLive || !LiveStationPrivacy.restrictsListings,
              store.owner == owner, store.revision == revision, store.layout.genres[row] == filter,
              !HomeRailPreferences.shared.isHidden(.addonCatalogs), store.layout.visible(row),
              reader.isCurrent(registryGeneration: generation),
              source.isEnabled(disabled: ProfileStore.activeDisabledAddons()),
              !CatalogPrefsStore.hidden().contains(where: { HomeCatalogueLayout.catalogue($0) == row })
        else { return false }
        if let folder = store.layout.members[row] {
            return store.window.expanded == folder && store.layout.visible(folder)
        }
        return true
    }

    func load() {
        results.load(source, filter: filter, current: {
            guard current, let demand = CoreBridge.shared.homeCatalogueDemand else { return false }
            return demand.groups.contains { $0.id == row || ($0.id == demand.window.expanded && $0.children.contains(row)) }
        }, permitted: { [reader, generation, source] in
            reader.isCurrent(registryGeneration: generation) && !ProfileStore.activeIsKids()
                && source.isEnabled(disabled: ProfileStore.activeDisabledAddons())
        })
    }
}

struct HomeGenreView: View {
    let row: String
    let filter: HomeCatalogueLayout.Genre
    let owner: HomeCatalogueStore.Owner
    let revision: UUID
    let isActive: Bool
    let page: HomeReleasePage?
    let ordered: [CoreMeta]?
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var liveProtection = LiveTVPreferences.shared
    @ObservedObject private var stationPrivacy = LiveStationPrivacy.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @State private var visit: HomeGenreVisit?
    @State private var appeared = false
    @State private var saveFailed = false

    var body: some View {
        VStack(alignment: .leading) {
            if let visit, visit.current {
                HomeGenrePage(visit: visit, results: visit.results, grid: false, page: page, ordered: ordered)
            } else if appeared, isActive, scenePhase == .active, owner == store.owner, revision == store.revision {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    Text("This genre filter is unavailable. Check the add-on or clear the filter.")
                        .font(Theme.Typography.body)
                    Button("Clear genre") { clear() }.buttonStyle(ChipButtonStyle())
                        #if os(macOS)
                        .modifier(HomeGenreTarget(row: row, item: HomeGenreKeyboard.header(row)))
                        .preference(key: HomeGenreKeyboard.self, value: [row: [HomeGenreKeyboard.header(row)]])
                        #endif
                    if saveFailed { Text("Could not save this layout. Reopen Home layout and try again.") }
                }
                .padding(.horizontal, Theme.Space.screenInset)
            } else if isActive && owner == store.owner {
                ProgressView().accessibilityLabel("Loading catalogue")
            }
        }
        .onAppear { appeared = true; refresh() }
        .onDisappear { appeared = false; visit?.results.cancel() }
        .onValueChange(of: scenePhase) { _ in refresh() }
        .onValueChange(of: liveProtection.protectionRevision) { _ in refresh() }
        .onValueChange(of: isActive) { _ in refresh() }
        .onValueChange(of: prefs.hidden) { _ in refresh() }
        .onValueChange(of: rails.isHidden(.addonCatalogs)) { _ in refresh() }
        .onReceive(CoreBridge.shared.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in refresh() }
        .onReceive(CoreBridge.shared.homeProfilePublished) { _ in refresh() }
        .onReceive(NotificationCenter.default.publisher(for: VortXSyncManager.credentialScopeDidChangeNote)
            .receive(on: DispatchQueue.main)) { _ in refresh() }
    }

    private func clear() {
        guard owner == store.owner, revision == store.revision, store.layout.genres[row] == filter else { return }
        var layout = store.layout
        layout.setGenre(nil, for: row)
        saveFailed = !store.save(layout, for: owner, retainingWindow: true)
    }

    private func refresh() {
        if visit?.current == false { visit?.results.retire(); visit = nil }
        guard appeared, isActive, scenePhase == .active else { visit?.results.cancel(); return }
        guard store.owner == owner, store.revision == revision, let profile = profiles.active else { return }
        if visit == nil {
            let core = CoreBridge.shared
            guard let generation = core.nativeAddonOrderGeneration(for: profile),
                  let reader = core.captureNativePlaybackReadCapability(owner.target),
                  let source = HomeGenreCatalogues(installed: core.addonsForManagement,
                      disabled: ProfileStore.activeDisabledAddons(), only: [row]).entries[row],
                  source.url(for: filter) != nil else { return }
            let next = HomeGenreVisit(row: row, filter: filter, owner: owner, revision: revision,
                                      generation: generation, reader: reader, source: source)
            guard next.current else { return }
            visit = next
        }
        if let visit, !visit.results.loaded && !visit.results.failed { visit.load() }
    }
}

/// The rail and its grid share the first page. No artwork, enrichment or stream request
/// is made for a provider-supplied title. Detail navigation requires a separate selection.
private struct HomeGenrePage: View {
    let visit: HomeGenreVisit
    @ObservedObject var results: HomeGenreResults
    let grid: Bool
    var page: HomeReleasePage?
    var ordered: [CoreMeta]?
    @Environment(\.homeCatalogueShape) private var homeCatalogueShape
    #if os(tvOS)
    @ObservedObject private var apiKeys = ApiKeys.shared
    #endif
    @State private var gridOrder = HomeCatalogueGridOrder()
    @Environment(\.homeGenreHistory) private var watchHistory
    @ObservedObject private var store = HomeCatalogueStore.shared
    @ObservedObject private var liveProtection = LiveTVPreferences.shared
    @ObservedObject private var stationPrivacy = LiveStationPrivacy.shared
    @ObservedObject private var profiles = ProfileStore.shared
    @ObservedObject private var prefs = CatalogPreferences.shared
    @ObservedObject private var rails = HomeRailPreferences.shared
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        let history = results.items.first.map { LiveTypes.contains($0.type) } == true ? HomeWatchHistory() : watchHistory
        let cards = displayed(history)
        Group {
            if !visit.current {
                Text("These catalogues changed. Return to Home and try again.")
            } else if grid {
                ScrollView {
                    VStack(alignment: .leading, spacing: Theme.Space.md) {
                        Text(verbatim: title.addonDisplayText).screenTitleStyle()
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: min(cardWidth, 240), maximum: 360))], spacing: Theme.Space.md) {
                            ForEach(cards, id: \.catalogIdentity) { item in card(item) }
                        }
                        controls(empty: cards.isEmpty)
                    }
                    .padding(Theme.Space.screenInset)
                }
                .background(Theme.Palette.canvas.ignoresSafeArea())
            } else {
                VStack(alignment: .leading, spacing: Theme.Space.sm) {
                    NavigationLink {
                        HomeGenrePage(visit: visit, results: results, grid: true)
                            #if os(macOS)
                            .macBackAffordance()
                            #endif
                    } label: {
                        Label(title, systemImage: "line.3.horizontal.decrease.circle")
                            .font(Theme.Typography.cardTitle)
                    }
                    .buttonStyle(ChipButtonStyle())
                    .accessibilityLabel("Open \(title.addonDisplayText)")
                    #if os(macOS)
                    .modifier(HomeGenreTarget(row: visit.row, item: HomeGenreKeyboard.header(visit.row)))
                    .preference(key: HomeGenreKeyboard.self, value: [
                        visit.row: [HomeGenreKeyboard.header(visit.row)] + cards.prefix(12).map(HomeGenreKeyboard.item)
                    ])
                    #endif
                    if !cards.isEmpty {
                        ScrollViewReader { proxy in
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: Theme.Space.md) {
                                    ForEach(cards.prefix(12), id: \.catalogIdentity) { item in
                                        card(item).frame(width: cardWidth)
                                            #if os(macOS)
                                            .modifier(HomeGenreTarget(row: visit.row, item: HomeGenreKeyboard.item(item), proxy: proxy))
                                            .id(HomeGenreKeyboard.item(item))
                                            #endif
                                    }
                                }
                                .padding(Theme.Space.sm)
                            }
                        }
                    } else { controls(empty: true) }
                }
                .padding(.horizontal, Theme.Space.screenInset)
            }
        }
        .preference(key: HomeReleasePages.self, value: releasePage)
        .onDisappear { if grid { results.cancel() } }
        .onValueChange(of: scenePhase) { phase in if phase != .active { results.cancel() } }
        .onReceive(CoreBridge.shared.$addons.dropFirst().receive(on: DispatchQueue.main)) { _ in
            if !visit.current { results.retire() }
        }
    }

    private func displayed(_ history: HomeWatchHistory) -> [CoreMeta] {
        let ranking = store.layout[style: visit.row].ranking
        let source: [CoreMeta]
        if grid {
            source = gridOrder.ranked(results.items, by: ranking, region: prefs.homeCatalogueRegion)
        } else if let ordered, page?.origin == ObjectIdentifier(results), page?.count == results.items.count {
            source = ordered
        } else {
            source = results.items
        }
        return history.visible(source.excludingUnboundLive(LiveStationPrivacy.membership, provider: visit.source.stationProvider))
    }

    private var releasePage: [String: HomeReleasePage] {
        let style = store.layout[style: visit.row]
        guard !grid, store.layout.releaseSources.contains(visit.row) || store.layout.hideRepeats || style.ranking != .provider,
              visit.current, !results.items.isEmpty else { return [:] }
        let page = HomeReleasePage(origin: ObjectIdentifier(results), count: results.items.count) { [visit] in
            visit.current ? visit.results.items.excludingUnboundLive(LiveStationPrivacy.membership, provider: visit.source.stationProvider) : nil
        }
        return [visit.row: page]
    }

    private var title: String { "\(visit.source.title) · \(visit.filter.value)" }
    private var landscape: Bool {
        #if os(tvOS)
        homeCatalogueShape.landscape(default: prefs.landscapeCards && apiKeys.hasTMDB)
        #else
        homeCatalogueShape.landscape(default: prefs.landscapeCards)
        #endif
    }
    private var cardWidth: CGFloat {
        #if os(tvOS)
        landscape ? 380 : 250
        #else
        landscape ? 228 : 152
        #endif
    }

    @ViewBuilder private func controls(empty: Bool) -> some View {
        if results.busy {
            ProgressView().accessibilityLabel("Loading catalogue")
            Button("Cancel") { results.cancel() }.buttonStyle(ChipButtonStyle())
        } else if results.failed || !results.loaded {
            if results.failed { Text("Couldn’t load this genre. Check the add-on and try again.") }
            Button("Retry") { visit.load() }.buttonStyle(ChipButtonStyle())
        } else if results.items.isEmpty {
            Text("No titles for this genre.")
        } else if results.offset != nil {
            Button("Load more") { visit.load() }.buttonStyle(ChipButtonStyle())
        } else if empty && store.layout.hideRepeats {
            Text("No additional titles to show.")
        } else if empty {
            Text("Watched titles are hidden.")
        } else if results.items.count >= XperienceCatalogClient.maximumItems {
            Text("Showing the first \(results.items.count) titles.")
        }
    }

    private func card(_ item: CoreMeta) -> some View {
        NavigationLink {
            if visit.current, ![item].excludingUnboundLive(LiveStationPrivacy.membership, provider: visit.source.stationProvider).isEmpty {
                #if os(tvOS)
                DetailView(type: item.type, id: item.id)
                #else
                iOSDetailView(id: item.id, type: item.type, title: item.name)
                    #if os(macOS)
                    .macBackAffordance()
                    #endif
                #endif
            }
        } label: {
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                Image(systemName: item.type == "series" ? "tv" : "film")
                    .foregroundStyle(Theme.Palette.accent).accessibilityHidden(true)
                    .opacity(!LiveTypes.contains(item.type) && watchHistory.dims(item) ? 0.62 : 1)
                Text(verbatim: item.name.addonDisplayText).font(Theme.Typography.cardTitle).lineLimit(3)
                if let year = item.releaseInfo { Text(verbatim: year.addonDisplayText).font(Theme.Typography.label) }
                if let genres = item.genres, !genres.isEmpty {
                    Text(verbatim: genres.prefix(2).map(\.addonDisplayText).joined(separator: " · ")).font(Theme.Typography.label)
                        .foregroundStyle(Theme.Palette.textSecondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: (landscape ? cardWidth * 9 / 16 : cardWidth * 1.5) - Theme.Space.md * 2,
                   alignment: .leading)
            .padding(Theme.Space.md).vortxSettingsCard()
        }
        .buttonStyle(RowFocusStyle())
        .accessibilityLabel(Text(verbatim: item.name.addonDisplayText))
        .posterTitleMenu(type: item.type, id: item.id, title: item.name)
        .posterTrailerWhile { visit.current }
    }
}
