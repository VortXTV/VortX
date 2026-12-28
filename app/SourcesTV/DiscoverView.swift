import SwiftUI

/// Discover, driven by the **stremio-core** engine (`CatalogWithFilters`): pick a type, catalog, and
/// genre, see the full grid. Each chip carries the engine's own `request`, dispatched back on tap.
struct DiscoverView: View {
    @VisibleCore private var core   // observed only while this tab is on screen (EngineObservation.swift)
    @EnvironmentObject private var theme: ThemeManager
    @EnvironmentObject private var account: StremioAccount
    @EnvironmentObject private var vortxSync: VortXSyncManager   // VortX-primary front door: a VortX sign-in unlocks the tabs even with no Stremio account connected
    @AppStorage(TabBarPrefs.hideLive) private var hideLiveTab = false   // also hide Live types from the Discover type filter (#117 per-tab key)
    @StateObject private var focusOwner = FocusedItemOwner()   // owned, not observed: focus re-renders only the hero
    private var focusModel: FocusedItemModel { focusOwner.model }
    @ObservedObject private var catalogPrefs = CatalogPreferences.shared
    @ObservedObject private var apiKeys = ApiKeys.shared
    @ObservedObject private var collectionsHub = CollectionsHubModel.shared
    private var showCollectionsHub: Bool { catalogPrefs.showCollectionsDiscover }
    /// Presents the advanced filter panel (genre / year / age rating / duration / seasons / upcoming).
    @State private var showTogether = false
    @StateObject private var draws = DiscoverDrawSession()
    private var showFilters: Bool { draws.editor != nil }
    private var query: DiscoverQuery { draws.query }
    @State private var filteredFill = CoreDiscover.FilteredFill()
    @State private var detail: CoreDiscover.ReturnTarget?
    @State private var posterReturn = TVPosterReturn<CoreDiscover.ReturnTarget>()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.engineObservationActive) private var engineActive
    @FocusState private var focusedTitle: [String]?
    /// Cinematic landscape cards (TMDB key required) are wider, so fewer per row; portrait keeps 6-up.
    private var columns: [GridItem] {
        catalogPrefs.landscapeCards && apiKeys.hasTMDB
            ? Array(repeating: GridItem(.fixed(kLandscapeCardWidth), spacing: Theme.Space.lg), count: 3)
            : Array(repeating: GridItem(.fixed(kPosterWidth), spacing: Theme.Space.lg), count: 6)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                // The living backdrop: art owns the screen, details pinned above the strip. The
                // title, chips, and grid all live in the bottom strip and tuck under the hero.
                BrowseHeroBackdrop(model: focusModel, detailsBottom: 520)
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: Theme.Space.md) {
                            Color.clear.frame(height: 0).scrollToTopAnchor()   // re-select Discover tab -> scroll here
                            titleRow(hasCatalog: core.discover != nil)
                            if showCollectionsHub, CollectionsHubModel.isAvailable {
                                TVCollectionsHub(model: collectionsHub)
                            }
                            if let discover = core.discover {
                                typeChips(discover.selectable.types)
                                catalogChips(discover.selectable.catalogs)
                                genreChips(discover.selectable.extra)
                                results(discover)
                            } else if account.isSignedIn || vortxSync.isSignedIn {
                                BigSpinner()
                                    .padding(Theme.Space.xxl).frame(maxWidth: .infinity)
                            } else {
                                CoreEmptyState.signedOut
                            }
                        }
                        .padding(.top, Theme.Space.sm)
                        .padding(.bottom, Theme.Space.xl)
                    }
                    .task(id: detail) {
                        guard detail == nil, !showFilters, !showTogether, draws.route == nil, engineActive, scenePhase == .active,
                              let key = posterReturn.begin(canRestore) else { return }
                        proxy.scrollTo(key, anchor: .center)
                    }
                    .onPosterRemoteMove { down, failed in
                        if canMoveToPosters, posterReturn.hasSelection {
                            posterReturn.remoteMove(down: down, failed: failed)
                        }
                    }
                    .onChange(of: firstRequestedPoster) { _, target in
                        guard let target, let filter = currentFilter, let item = visibleReturn(target),
                              let key = posterReturn.beginFirst(target, key: item.catalogIdentity, filter: filter, canRestore)
                        else { return }
                        proxy.scrollTo(key, anchor: .center)
                    }
                    .onChange(of: focusedTitle) { previous, current in
                        if posterReturn.hasSelection { posterReturn.focusMoved(from: previous, to: current) }
                    }
                    .onChange(of: engineActive && scenePhase == .active) { _, active in
                        if !active && detail == nil { posterReturn.cancel() }
                    }
                    .onDisappear { if detail == nil { posterReturn.cancel() } }
                }
                .heroBottomStrip()
                // Re-selecting the active Discover tab scrolls back to the top.
                .scrollToTopOnBump(TabScrollKeys.discover)
            }
            .background(Theme.Palette.canvas.viewerBackground().ignoresSafeArea())
            .background(TVTabStackAnchor(tab: 1))
            .modifier(DiscoverDrawDestination(draws: draws))
            .navigationDestination(item: $detail) { target in
                DetailView(type: target.type, id: target.id)
            }
        }
        .onAppear { if core.discover == nil { core.loadDiscover() }; seed(); if showCollectionsHub { collectionsHub.load() } }
        .onChange(of: core.discover?.items.first?.id) { seed() }
        .onChange(of: showCollectionsHub) { _, show in if show { collectionsHub.load() } }   // no clear() on toggle-off: render is gated on showCollectionsHub, and clear() blanked the shared hub for Home too
        .onChange(of: core.discover?.pageGeneration) { _, generation in
            if posterReturn.hasSelection { posterReturn.validate(canRestore) }
            guard generation != nil else { return }
            if core.discover?.catalog.count == 1 { filteredFill = .init() }
            seed()
            autoFillFilteredGrid()
        }
        .onChange(of: query) {
            if let currentFilter { posterReturn.changedFilter(currentFilter) }
            else { posterReturn.cancel() }
            filteredFill = .init()
            focusModel.resetFocus()
            seed()
            autoFillFilteredGrid()
        }
        .sheet(item: $draws.editor) { draft in
            if let discover = core.discover {
                DiscoverFilterEditor(draft: draft, draws: draws) { filters in
                    DiscoverFilterPanel(f: filters, genreOptions: genreOptions(discover), showSeasons: isSeriesContext(discover))
                }
            }
        }
    }

    /// Load another Discover page when an active filter has left the visible grid thin and the catalog still
    /// has pages. No-op with no filters, at the catalog end, or while a page is already loading.
    private func autoFillFilteredGrid() {
        let filters = query
        guard filters.isActive, filters.permitsAutomaticPaging, let discover = core.discover, core.discoverHasNextPage else { return }
        let shownCount = draws.matching(discover).count
        if filteredFill.claim(visibleCount: shownCount) { core.loadDiscoverNextPage(for: discover) }
    }

    private var canMoveToPosters: Bool {
        detail == nil && !showFilters && !showTogether && draws.route == nil && engineActive && scenePhase == .active
    }

    private var firstRequestedPoster: CoreDiscover.ReturnTarget? {
        guard canMoveToPosters, posterReturn.wantsFirst(cardFocused: focusedTitle != nil),
              let discover = core.discover, let first = draws.matching(discover).first else { return nil }
        return discover.returnTarget(for: first)
    }

    /// The old catalogue can still be mounted when Down arrives. Match the exact
    /// provider, type, catalogue and genre before moving into the replacement grid.
    private var currentFilter: [String]? {
        guard let discover = core.discover, let request = discover.catalog.first?.request else { return nil }
        let genre = discover.selectable.extra.first { $0.name.caseInsensitiveCompare("genre") == .orderedSame }
        let selected = genre?.options.first(where: \.selected)?.value
        return [request.base, request.path.type, request.path.id] + (selected.map { [$0] } ?? [])
    }

    private func select(_ request: CoreRequest, changed: Bool) {
        if changed {
            focusModel.resetFocus()
            let genre = request.path.extra.first { $0.first?.caseInsensitiveCompare("genre") == .orderedSame }
            let value = genre?.dropFirst().first
            posterReturn.changedFilter([request.base, request.path.type, request.path.id] + (value.map { [$0] } ?? []))
        } else {
            posterReturn.cancel()
        }
        core.selectDiscover(request)
    }

    private func canRestore(_ target: CoreDiscover.ReturnTarget) -> Bool {
        guard let item = visibleReturn(target), let discover = core.discover else { return false }
        return discover.items.lazy.filter { $0.catalogIdentity == item.catalogIdentity }.prefix(2).count == 1
    }

    private func visibleReturn(_ target: CoreDiscover.ReturnTarget) -> CoreMeta? {
        guard let item = core.discover?.restoredTitle(target) else { return nil }
        let filters = query
        return !filters.isActive || filters.matches(item, now: Date()) ? item : nil
    }

    private func seed() {
        let first = core.discover.flatMap { draws.matching($0).first }
        focusModel.seedIfEmpty(first?.focusedHero)
    }

    private func typeChips(_ types: [CoreSelectableType]) -> some View {
        // With Live TV turned off, hide its content types (tv / channel / events / ...) from the Discover
        // type filter too, so a disabled Live surface leaves no orphan "Channel" pill (owner report).
        let shown = hideLiveTab ? types.filter { !LiveTypes.contains($0.type) } : types
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(shown) { type in
                    Button {
                        select(type.request, changed: !type.selected)
                    } label: { Text(type.type.capitalized) }
                        .buttonStyle(ChipButtonStyle(selected: type.selected))
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
        }
    }

    private func catalogChips(_ catalogs: [CoreSelectableCatalog]) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Space.sm) {
                ForEach(catalogs) { catalog in
                    Button {
                        select(catalog.request, changed: !catalog.selected)
                    } label: { Text(catalog.catalog).lineLimit(1) }
                        .buttonStyle(ChipButtonStyle(selected: catalog.selected))
                }
            }
            .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
        }
    }

    /// Genre filter chips, only when the selected catalog declares a "genre" extra.
    @ViewBuilder private func genreChips(_ extra: [CoreSelectableExtra]) -> some View {
        if let genre = extra.first(where: { $0.name.caseInsensitiveCompare("genre") == .orderedSame }),
           !genre.options.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) {
                    ForEach(genre.options) { option in
                        Button {
                            select(option.request, changed: !option.selected)
                        } label: { Text(AddonTerms.localize(option.label)).lineLimit(1) }
                            .buttonStyle(ChipButtonStyle(selected: option.selected))
                    }
                }
                .padding(.horizontal, Theme.Space.screenEdge).padding(.vertical, Theme.Space.xs)
            }
        }
    }

    /// The screen title plus the Filters entry (with an active-count badge). The button appears only once a
    /// catalog is loaded, so it can hand the panel the current catalog's genre + type context.
    @ViewBuilder private func titleRow(hasCatalog: Bool) -> some View {
        let filters = query
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.md) {
            Text("Discover").screenTitleStyle()
            Spacer(minLength: Theme.Space.md)
            if hasCatalog {
                PickTogetherButton(presented: $showTogether, draws: draws, isActive: engineActive && detail == nil && !showFilters && draws.route == nil,
                                   onBegin: { posterReturn.cancel() }) { item in
                    guard detail == nil, engineActive else { return }
                    detail = core.discover?.returnTarget(for: item)
                }
                if let page = core.discover?.pageGeneration {
                    DiscoverPickButton(draws: draws, page: page, query: filters,
                                       isActive: engineActive && detail == nil && !showFilters && !showTogether)
                }
                Button { posterReturn.cancel(); draws.edit() } label: {
                    Label(filters.isActive ? "Filters (\(filters.activeCount))" : "Filters",
                          systemImage: "line.3.horizontal.decrease.circle")
                }
                .buttonStyle(ChipButtonStyle(selected: filters.isActive))
            }
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    /// The results section: a filtered-grid summary + the poster grid. While the first page is still loading
    /// (no items yet) it shows the spinner; once items exist but a filter matches none of them it shows a
    /// clear empty state instead of an endless spinner.
    @ViewBuilder private func results(_ discover: CoreDiscover) -> some View {
        let filters = query
        let raw = discover.items
        let shown = draws.matching(discover)
        if filters.isActive, !raw.isEmpty {
            filterSummary(shown: shown.count)
                .task(id: draws.expiration) { await draws.refreshAtBoundary() }
        }
        if discover.hasFailedPage, !discover.isLoadingPage {
            VStack(spacing: Theme.Space.md) {
                Text("Couldn’t load this catalog. Try again.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                Button {
                    posterReturn.cancel()
                    core.retryDiscover(discover)
                } label: { Text("Retry") }
                .buttonStyle(ChipButtonStyle(selected: false))
            }
            .padding(Theme.Space.xxl).frame(maxWidth: .infinity)
        }
        if raw.isEmpty {
            if discover.isLoadingPage {
                BigSpinner().padding(Theme.Space.xxl).frame(maxWidth: .infinity)
            } else if !discover.hasFailedPage {
                Text(discover.selectable.catalogs.isEmpty ? "No catalogs are available." : "No results in this catalog.")
                    .font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
                    .padding(Theme.Space.xxl).frame(maxWidth: .infinity)
            }
        } else if shown.isEmpty {
            emptyFiltered
        } else {
            gridOf(shown, discover: discover)
        }
        if filters.isActive, core.discoverHasNextPage {
            Button("Load more") {
                posterReturn.cancel()
                filteredFill = .init()
                core.loadDiscoverNextPage(for: discover)
            }
            .buttonStyle(ChipButtonStyle(selected: false))
            .padding(.horizontal, Theme.Space.screenEdge)
        }
    }

    /// A compact "N shown" line with a one-tap Clear, shown only while a filter is active.
    private func filterSummary(shown: Int) -> some View {
        let viewer = SearchHistoryStore.currentViewer(includingKids: true)
        return HStack(spacing: Theme.Space.sm) {
            Text("\(shown) shown").font(Theme.Typography.label).foregroundStyle(Theme.Palette.textSecondary)
            Button { draws.clear(for: viewer) } label: { Text("Clear filters") }
                .buttonStyle(ChipButtonStyle(selected: false))
            DiscoverReviewButton(draws: draws, page: core.discover?.pageGeneration, query: query,
                                 isActive: canMoveToPosters)
        }
        .padding(.horizontal, Theme.Space.screenEdge)
    }

    private var emptyFiltered: some View {
        let viewer = SearchHistoryStore.currentViewer(includingKids: true)
        return VStack(spacing: Theme.Space.md) {
            Text("No results match your filters.").font(Theme.Typography.body).foregroundStyle(Theme.Palette.textSecondary)
            Button { draws.clear(for: viewer) } label: { Text("Clear filters") }
                .buttonStyle(ChipButtonStyle(selected: false))
        }
        .padding(Theme.Space.xxl).frame(maxWidth: .infinity)
    }

    private func gridOf(_ shown: [CoreMeta], discover: CoreDiscover) -> some View {
        LazyVGrid(columns: columns, spacing: Theme.Space.xl) {
            ForEach(shown, id: \.catalogIdentity) { item in
                PosterCard(title: item.name, poster: item.poster, type: item.type, id: item.id,
                           width: kPosterWidth, landscapeWidth: kLandscapeCardWidth, menu: .catalog,
                           onFocus: { focusModel.focus(item.focusedHero) },
                           onDetails: {
                               guard detail == nil, let target = discover.returnTarget(for: item),
                                     visibleReturn(target) != nil else { return }
                               posterReturn.select(target, key: item.catalogIdentity)
                               detail = target
                           })
                    .id(item.catalogIdentity)
                    .focused($focusedTitle, equals: item.catalogIdentity)
                    .whenPosterVisible(posterReturn.ticket(for: item.catalogIdentity)) { ticket in
                        guard detail == nil, !showFilters, !showTogether, draws.route == nil, engineActive, scenePhase == .active,
                              posterReturn.finish(ticket, key: item.catalogIdentity, canRestore) else { return }
                        focusedTitle = item.catalogIdentity
                    }
                    // Infinite scroll: load the next catalog page when focus reaches the last VISIBLE card
                    // (same shared engine path the touch grid uses). With a filter on, the last visible card
                    // is the last MATCH; the auto-fill onChange handlers keep paging past a filtered-out tail.
                    .onAppear {
                        if query.permitsAutomaticPaging, item.catalogIdentity == shown.last?.catalogIdentity {
                            core.loadDiscoverNextPage(for: discover)
                        }
                    }
            }
        }
        .padding(.horizontal, Theme.Space.screenEdge)
        .padding(.top, Theme.Space.sm)
    }

    // MARK: - Filter option context

    /// The genre labels offered by the filter panel: the engine's declared genre extra options first, then any
    /// genres present in the loaded items, then a curated anime supplement when the catalog is anime. Deduped
    /// case-insensitively, keeping first-seen order so the engine's own vocabulary leads.
    private func genreOptions(_ discover: CoreDiscover) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        func add(_ g: String) {
            let trimmed = g.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, seen.insert(trimmed.lowercased()).inserted else { return }
            out.append(trimmed)
        }
        if let extra = discover.selectable.extra.first(where: { $0.name.caseInsensitiveCompare("genre") == .orderedSame }) {
            for opt in extra.options { if let v = opt.value { add(AddonTerms.localize(v)) } }
        }
        for item in discover.items { for g in (item.genres ?? []) { add(g) } }
        if isAnimeContext(discover) { for g in DiscoverFilterOptions.animeGenres { add(g) } }
        return out
    }

    /// Whether the current catalog is anime: an explicit "anime" type, an anime id scheme on the loaded items,
    /// or an "Anime" genre tag. Drives the anime-genre supplement in `genreOptions`.
    private func isAnimeContext(_ discover: CoreDiscover) -> Bool {
        if discover.selectable.types.first(where: { $0.selected })?.type.caseInsensitiveCompare("anime") == .orderedSame { return true }
        let animeSchemes = ["kitsu:", "anilist:", "mal:", "anidb:"]
        if discover.items.prefix(16).contains(where: { m in animeSchemes.contains { m.id.lowercased().hasPrefix($0) } }) { return true }
        return discover.items.prefix(24).contains { ($0.genres ?? []).contains { $0.caseInsensitiveCompare("anime") == .orderedSame } }
    }

    /// Whether to show the season-count section (series / anime catalogs).
    private func isSeriesContext(_ discover: CoreDiscover) -> Bool {
        guard let t = discover.selectable.types.first(where: { $0.selected })?.type.lowercased() else { return false }
        return t == "series" || t == "anime"
    }
}

// MARK: - Filter panel (tvOS)

/// Classic chips participate in the same cancellable draft as terms and metadata.
struct DiscoverFilterPanel: View {
    @Binding var f: DiscoverFilters
    let genreOptions: [String]
    let showSeasons: Bool

    private func update(_ change: (inout DiscoverFilters) -> Void) {
        var next = f
        change(&next)
        f = next
    }

    var body: some View {
        if !genreOptions.isEmpty { genreSection }
        yearSection
        ageSection
        durationSection
        if showSeasons { seasonSection }
    }

    private var genreSection: some View {
        section("Genres", caption: "Tap to include, tap again to exclude.") {
            ForEach(genreOptions, id: \.self) { g in
                let state = f.genreState(g)
                Button { update { $0.cycleGenre(g) } } label: {
                    HStack(spacing: 6) {
                        Text(g).lineLimit(1)
                        if state == .include { Image(systemName: "plus") }
                        else if state == .exclude { Image(systemName: "minus") }
                    }
                }
                .buttonStyle(ChipButtonStyle(
                    selected: state != .off,
                    accent: state == .exclude ? Theme.Palette.danger : Theme.Palette.accent,
                    accentText: state == .exclude ? Theme.Palette.danger : Theme.Palette.accent))
            }
        }
    }

    private var yearSection: some View {
        section("Release years", caption: "Pick a decade, or two to span a range. Upcoming requires a known future release date.") {
            ForEach(DiscoverFilterOptions.decades) { d in
                Button { toggleDecade(d) } label: { Text(d.label) }
                    .buttonStyle(ChipButtonStyle(selected: selectedDecades.contains(d.id)))
            }
            Button { update { $0.upcomingOnly.toggle() } } label: {
                Label("Upcoming only", systemImage: "clock")
            }
            .buttonStyle(ChipButtonStyle(selected: f.upcomingOnly))
        }
    }

    private var ageSection: some View {
        section("Age rating", caption: nil) {
            ForEach(DiscoverFilterOptions.ageRatings, id: \.self) { r in
                Button {
                    update { if $0.ageRatings.contains(r) { $0.ageRatings.remove(r) } else { $0.ageRatings.insert(r) } }
                } label: { Text(r) }
                    .buttonStyle(ChipButtonStyle(selected: f.ageRatings.contains(r)))
            }
        }
    }

    private var durationSection: some View {
        section("Duration", caption: nil) {
            ForEach(DiscoverFilterOptions.durationBuckets) { b in
                Button { toggleDuration(b) } label: { Text(b.label) }
                    .buttonStyle(ChipButtonStyle(selected: f.minMinutes == b.min && f.maxMinutes == b.max && (b.min != nil || b.max != nil)))
            }
        }
    }

    private var seasonSection: some View {
        section("Seasons", caption: nil) {
            ForEach(DiscoverFilterOptions.seasonBuckets) { b in
                Button { toggleSeasons(b) } label: { Text(b.label) }
                    .buttonStyle(ChipButtonStyle(selected: f.minSeasons == b.min && f.maxSeasons == b.max && (b.min != nil || b.max != nil)))
            }
        }
    }

    /// A titled block: an eyebrow label + optional caption over a horizontal chip scroller (the established
    /// Discover chip idiom, so focus and rhythm match the type / catalog / genre rows).
    @ViewBuilder private func section<Content: View>(_ title: String, caption: String?, @ViewBuilder _ chips: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Space.sm) {
            Text(LocalizedStringKey(title)).eyebrowStyle()
            if let caption {
                Text(LocalizedStringKey(caption)).font(Theme.Typography.label).foregroundStyle(Theme.Palette.textTertiary)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Space.sm) { chips() }
                    .padding(.vertical, Theme.Space.xs)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: decade + bucket selection

    /// Decades fully inside the current [minYear, maxYear] window read as selected, so two far-apart picks
    /// light up the whole span between them (a range).
    private var selectedDecades: Set<Int> {
        guard let lo = f.minYear, let hi = f.maxYear else { return [] }
        return Set(DiscoverFilterOptions.decades.filter { $0.start >= lo && $0.end <= hi }.map(\.id))
    }
    private func toggleDecade(_ d: DiscoverFilterOptions.Decade) {
        var sel = selectedDecades
        if sel.contains(d.id) { sel.remove(d.id) } else { sel.insert(d.id) }
        let chosen = DiscoverFilterOptions.decades.filter { sel.contains($0.id) }
        update {
            $0.minYear = chosen.map(\.start).min()
            $0.maxYear = chosen.map(\.end).max()
        }
    }
    private func toggleDuration(_ b: DiscoverFilterOptions.Bucket) {
        let on = f.minMinutes == b.min && f.maxMinutes == b.max
        update { $0.minMinutes = on ? nil : b.min; $0.maxMinutes = on ? nil : b.max }
    }
    private func toggleSeasons(_ b: DiscoverFilterOptions.Bucket) {
        let on = f.minSeasons == b.min && f.maxSeasons == b.max
        update { $0.minSeasons = on ? nil : b.min; $0.maxSeasons = on ? nil : b.max }
    }
}
